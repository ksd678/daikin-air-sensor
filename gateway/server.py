#!/usr/bin/env python3
"""AirDeck 网关：MQTT 采集大金空气传感器 → SQLite 历史 → 手机网页 / ESPHome 兼容接口。

只用 Python 标准库（含一个最小 MQTT 客户端），镜像里不需要 pip install。
"""
import json
import math
import os
import queue
import re
import socket
import sqlite3
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

PORT = int(os.environ.get("PORT", "8420"))
DB_PATH = os.environ.get("DB_PATH", "/data/history.sqlite")
MQTT_HOST = os.environ.get("MQTT_HOST", "mosquitto")
MQTT_PORT = int(os.environ.get("MQTT_PORT", "1883"))
MQTT_USER = os.environ.get("MQTT_USER", "airdeck")
MQTT_PASS = os.environ.get("MQTT_PASS", "")
TOPIC_FILTER = os.environ.get("TOPIC_FILTER", "#")
STATIC = os.path.join(os.path.dirname(os.path.abspath(__file__)), "static")

# 已知实体的展示名（object_id → 名字/单位/小数位）。未知实体走兜底规则。
KNOWN = {
    "daikin_co2_sensor": ("CO₂", "ppm", 0),
    "daikin_pm2_5_sensor": ("PM2.5", "µg/m³", 0),
    "daikin_pm10_sensor": ("PM10", "µg/m³", 0),
    "daikin_eco2_sensor": ("eCO₂", "ppm", 0),
    "daikin_tvoc_sensor": ("TVOC", "µg/m³", 0),
    "daikin_temperature_sensor": ("温度", "°C", 1),
    "daikin_humidity_sensor": ("湿度", "%", 0),
    "daikin_signal": ("信号", "dBm", 0),
}
HIDDEN_BY_DEFAULT = {"daikin_eco2_sensor"}
SWITCH_NAMES = {
    "daikin_led_indicator": "指示灯总开关",
    "daikin_led_co2": "CO₂ 灯",
    "daikin_led_pm25": "PM2.5 灯",
    "daikin_led_tvoc": "TVOC 灯",
    "daikin_led_status": "状态灯",
}
NUMBER_NAMES = {
    "daikin_threshold_co2": ("CO₂ 点亮阈值", "ppm", 100),
    "daikin_threshold_pm2_5": ("PM2.5 点亮阈值", "µg/m³", 5),
    "daikin_threshold_tvoc": ("TVOC 点亮阈值", "µg/m³", 50),
    "daikin_tvoc_max": ("TVOC 上限", "µg/m³", 1000),
    "daikin_tvoc_multiply": ("TVOC 系数", "", 0.1),
    "daikin_humidity_multiply": ("湿度系数", "", 0.01),
    "daikin_temperature_offset": ("温度偏移", "°C", 0.1),
}
BUTTON_NAMES = {
    "daikin_co2_calibration": "CO₂ 校准",
    "daikin_restart": "重启设备",
}
SENSOR_KINDS = {"sensor"}


def humanize(obj):
    base = KNOWN.get(obj)
    if base:
        return base
    text = obj
    for p in ("daikin_", "airdeck_"):
        text = text.replace(p, "")
    text = text.replace("_", " ").strip()
    return (text[:1].upper() + text[1:] if text else obj, "", 0 if "sensor" in obj else 1)


# ---------------------------------------------------------------- 数据库
class HistoryDB:
    def __init__(self, path):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        self.lock = threading.RLock()
        self.c = sqlite3.connect(path, check_same_thread=False)
        self.c.row_factory = sqlite3.Row
        with self.lock:
            self.c.executescript("""
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS raw(dev TEXT, eid TEXT, ts REAL, v REAL);
            CREATE INDEX IF NOT EXISTS raw_idx ON raw(dev, eid, ts);
            CREATE TABLE IF NOT EXISTS agg(dev TEXT, eid TEXT, bucket INTEGER, v REAL, mn REAL, mx REAL,
                                           PRIMARY KEY(dev, eid, bucket));
            CREATE TABLE IF NOT EXISTS devices(dev TEXT PRIMARY KEY, name TEXT, added REAL);
            CREATE TABLE IF NOT EXISTS settings(key TEXT PRIMARY KEY, value TEXT);
            """)

    def devices(self):
        with self.lock:
            return [dict(r) for r in self.c.execute("SELECT * FROM devices ORDER BY added")]

    def touch_device(self, dev):
        with self.lock:
            self.c.execute("INSERT OR IGNORE INTO devices(dev, name, added) VALUES (?,?,?)",
                           (dev, dev, time.time()))
            self.c.commit()
        return self.device_name(dev)

    def device_name(self, dev):
        with self.lock:
            row = self.c.execute("SELECT name FROM devices WHERE dev=?", (dev,)).fetchone()
        return row["name"] if row else dev

    def rename(self, dev, name):
        with self.lock:
            self.c.execute("INSERT OR REPLACE INTO devices(dev, name, added) VALUES (?,?,COALESCE((SELECT added FROM devices WHERE dev=?),?))",
                           (dev, name, dev, time.time()))
            self.c.commit()

    def rename_all(self, names):
        with self.lock:
            for dev, name in names.items():
                self.c.execute("INSERT OR REPLACE INTO devices(dev, name, added) VALUES (?,?,COALESCE((SELECT added FROM devices WHERE dev=?),?))",
                               (dev, name, dev, time.time()))
            self.c.commit()

    def delete_device(self, dev):
        with self.lock:
            self.c.execute("DELETE FROM raw WHERE dev=?", (dev,))
            self.c.execute("DELETE FROM agg WHERE dev=?", (dev,))
            self.c.execute("DELETE FROM devices WHERE dev=?", (dev,))
            self.c.commit()

    def last_ts(self, dev, eid):
        with self.lock:
            row = self.c.execute("SELECT MAX(ts) t FROM raw WHERE dev=? AND eid=?", (dev, eid)).fetchone()
        return row["t"] or 0

    def insert(self, dev, eid, ts, v):
        with self.lock:
            self.c.execute("INSERT INTO raw(dev, eid, ts, v) VALUES (?,?,?,?)", (dev, eid, ts, v))

    def commit(self):
        with self.lock:
            self.c.commit()

    def history(self, dev, eid, frm, to):
        now = time.time()
        cut = now - 6 * 3600
        out = []
        with self.lock:
            if frm < cut:
                rows = self.c.execute(
                    "SELECT bucket, v, mn, mx FROM agg WHERE dev=? AND eid=? AND bucket>=? AND bucket<? ORDER BY bucket",
                    (dev, eid, frm, min(to, cut))).fetchall()
                prev = None
                for b, v, mn, mx in rows:
                    if mn == mx:
                        out.append((b + 30, v)); prev = v
                    elif prev is not None and abs(prev - mn) <= abs(prev - mx):
                        out.append((b + 15, mn)); out.append((b + 45, mx)); prev = mx
                    else:
                        out.append((b + 15, mx)); out.append((b + 45, mn)); prev = mn
            rows = self.c.execute(
                "SELECT ts, v FROM raw WHERE dev=? AND eid=? AND ts>=? AND ts<=? ORDER BY ts",
                (dev, eid, max(frm, cut), to)).fetchall()
            out.extend((r[0], r[1]) for r in rows)
        return downsample(out, 1400)

    def rollup(self, keep_raw=6 * 3600):
        cut = time.time() - keep_raw
        with self.lock:
            self.c.execute("""
                INSERT OR REPLACE INTO agg(dev, eid, bucket, v, mn, mx)
                SELECT dev, eid, CAST(ts/60 AS INTEGER)*60, AVG(v), MIN(v), MAX(v)
                FROM raw WHERE ts < ? GROUP BY dev, eid, CAST(ts/60 AS INTEGER)
            """, (cut,))
            self.c.execute("DELETE FROM raw WHERE ts < ?", (cut,))
            self.c.commit()

    def prune(self, days):
        cut = time.time() - max(1, days) * 86400
        with self.lock:
            self.c.execute("DELETE FROM raw WHERE ts < ?", (cut,))
            self.c.execute("DELETE FROM agg WHERE bucket < ?", (cut,))
            self.c.commit()

    def get_setting(self, key, default=None):
        with self.lock:
            row = self.c.execute("SELECT value FROM settings WHERE key=?", (key,)).fetchone()
        if not row:
            return default
        try:
            return json.loads(row["value"])
        except ValueError:
            return default

    def set_setting(self, key, value):
        with self.lock:
            self.c.execute("INSERT OR REPLACE INTO settings(key, value) VALUES (?,?)",
                           (key, json.dumps(value, ensure_ascii=False)))
            self.c.commit()


def downsample(pts, target):
    if len(pts) <= target * 2:
        return [[t, v] for t, v in pts]
    step = max(1, -(-len(pts) // target))
    out = []
    for i in range(0, len(pts), step):
        chunk = pts[i:i + step]
        lo = min(chunk, key=lambda p: p[1])
        hi = max(chunk, key=lambda p: p[1])
        first, second = (lo, hi) if lo[0] <= hi[0] else (hi, lo)
        out.append([first[0], first[1]])
        if hi[1] != lo[1]:
            out.append([second[0], second[1]])
    return out


# ---------------------------------------------------------------- 状态
class State:
    def __init__(self):
        self.lock = threading.RLock()
        self.devices = {}      # dev -> {"name", "status", "ts", "entities": {eid: {...}}}
        self.listeners = []    # queue.Queue

    def device(self, dev):
        with self.lock:
            d = self.devices.get(dev)
            if not d:
                d = {"name": dev, "status": "offline", "ts": 0, "entities": {}}
                self.devices[dev] = d
            return d

    def upsert(self, dev, eid, kind, obj, value, state, uom=None):
        d = self.device(dev)
        with self.lock:
            cur = d["entities"].get(eid) or {}
            cur.update({"kind": kind, "obj": obj, "value": value,
                        "state": state if state is not None else str(value), "ts": time.time()})
            if uom:
                cur["uom"] = uom
            if kind == "sensor":
                name, unit, decimals = humanize(obj)
                cur.setdefault("name", name)
                cur.setdefault("uom", unit)
                cur.setdefault("decimals", decimals)
            elif kind == "switch":
                cur.setdefault("name", SWITCH_NAMES.get(obj, obj.replace("_", " ")))
            elif kind == "number":
                name, unit, step = NUMBER_NAMES.get(obj, (obj.replace("_", " "), "", 1))
                cur.setdefault("name", name)
                cur.setdefault("uom", unit)
                cur.setdefault("step", step)
            elif kind == "button":
                cur.setdefault("name", BUTTON_NAMES.get(obj, obj.replace("_", " ")))
            d["entities"][eid] = cur
            d["ts"] = time.time()
            if kind == "sensor":
                d["status"] = "online"
        self.publish({"type": "state", "dev": dev, "eid": eid, "value": value,
                      "state": cur.get("state"), "kind": kind})

    def set_status(self, dev, status):
        d = self.device(dev)
        with self.lock:
            d["status"] = status
        self.publish({"type": "device", "dev": dev, "status": status})

    def publish(self, msg):
        with self.lock:
            dead = []
            for q in self.listeners:
                try:
                    q.put_nowait(msg)
                except Exception:
                    dead.append(q)
            for q in dead:
                self.listeners.remove(q)

    def snapshot(self):
        now = time.time()
        with self.lock:
            out = []
            for dev, d in self.devices.items():
                ents = {}
                for eid, e in d["entities"].items():
                    ents[eid] = e
                status = d["status"]
                if status == "online" and now - d["ts"] > 120:
                    status = "stale"
                out.append({"dev": dev, "name": d["name"], "status": status,
                            "ts": d["ts"], "entities": ents})
        return out


STATE = State()
DB = None


def apply_settings_defaults():
    vis = DB.get_setting("visible")
    if vis is None:
        vis = {}
    return vis


# ---------------------------------------------------------------- MQTT
class MQTT:
    """最小 MQTT 3.1.1 客户端：CONNECT/SUBSCRIBE/PUBLISH(QoS0)/PING。"""

    def __init__(self, host, port, user, pw, client_id):
        self.host, self.port = host, port
        self.user, self.pw = user, pw
        self.client_id = client_id
        self.sock = None
        self.wlock = threading.Lock()
        self.connected = threading.Event()
        self.on_message = lambda topic, payload: None
        self.on_connect = lambda: None
        self.on_disconnect = lambda: None

    # --- 编码
    @staticmethod
    def _str(s):
        b = s.encode()
        return len(b).to_bytes(2, "big") + b

    @staticmethod
    def _packet(kind, body):
        rl, n = b"", len(body)
        while True:
            d = n % 128
            n //= 128
            rl += bytes([d | (0x80 if n else 0)])
            if not n:
                break
        return bytes([kind]) + rl + body

    def _connect_packet(self):
        flags = 0x02  # clean session
        payload = self._str(self.client_id)
        if self.user:
            flags |= 0x80
            payload += self._str(self.user)
            if self.pw:
                flags |= 0x40
                payload += self._str(self.pw)
        var = self._str("MQTT") + bytes([4, flags]) + (30).to_bytes(2, "big")
        return self._packet(0x10, var + payload)

    def publish(self, topic, payload, retain=False):
        body = self._str(topic) + str(payload).encode()
        kind = 0x30 | (1 if retain else 0)
        with self.wlock:
            if not self.sock:
                return False
            try:
                self.sock.sendall(self._packet(kind, body))
                return True
            except OSError:
                return False

    # --- 运行
    def start(self):
        threading.Thread(target=self._run, daemon=True, name="mqtt").start()

    def _run(self):
        backoff = 1
        while True:
            try:
                self._session()
                backoff = 1
            except Exception as e:  # noqa
                log("mqtt 断开：%r" % (e,))
            self.connected.clear()
            try:
                self.on_disconnect()
            except Exception:
                pass
            time.sleep(backoff)
            backoff = min(backoff * 2, 30)

    def _session(self):
        s = socket.create_connection((self.host, self.port), timeout=8)
        s.settimeout(1.0)
        self.sock = s
        with self.wlock:
            s.sendall(self._connect_packet())
        # CONNACK
        pkt = self._read_packet(s)
        if not pkt or pkt[0] != 0x20:
            raise RuntimeError("CONNACK 异常")
        # SUBSCRIBE
        sub = (1).to_bytes(2, "big") + self._str(TOPIC_FILTER) + b"\x00"
        with self.wlock:
            s.sendall(self._packet(0x82, sub))
        self.connected.set()
        self.last_ping = time.time()
        log("mqtt 已连接 %s:%s" % (self.host, self.port))
        try:
            self.on_connect()
        except Exception:
            pass
        while True:
            try:
                pkt = self._read_packet(s)
            except socket.timeout:
                pkt = None
            if pkt:
                kind = pkt[0] >> 4
                if kind == 3:
                    self._handle_publish(pkt)
                elif kind == 13:
                    pass
            now = time.time()
            if now - self.last_ping > 15:
                with self.wlock:
                    s.sendall(self._packet(0xC0, b""))
                self.last_ping = now

    def _read_packet(self, s):
        head = self._recv(s, 1)
        if not head:
            raise RuntimeError("连接关闭")
        mult, n = 1, 0
        while True:
            b = self._recv(s, 1)[0]
            n += (b & 0x7F) * mult
            if not (b & 0x80):
                break
            mult *= 128
        body = self._recv(s, n) if n else b""
        return (head[0], body)

    @staticmethod
    def _recv(s, n):
        buf = b""
        while len(buf) < n:
            chunk = s.recv(n - len(buf))
            if not chunk:
                raise RuntimeError("连接关闭")
            buf += chunk
        return buf

    def _handle_publish(self, pkt):
        body = pkt[1]
        qos = (pkt[0] >> 1) & 3
        tlen = int.from_bytes(body[:2], "big")
        topic = body[2:2 + tlen].decode(errors="replace")
        i = 2 + tlen
        if qos:
            i += 2
        payload = body[i:].decode(errors="replace")
        try:
            self.on_message(topic, payload)
        except Exception as e:  # noqa
            log("处理消息失败 %s: %r" % (topic, e))


# ---------------------------------------------------------------- 业务
LAST_INSERT = {}
KNOWN_DEVICES = {}


KMQTT_SKIP = {"esphome", "homeassistant", "$SYS", "discovery"}


def on_topic(topic, payload):
    if topic.startswith("$"):
        return
    parts = topic.split("/")
    if len(parts) < 2:
        return
    dev = parts[0]
    if dev in KMQTT_SKIP:
        return
    if parts[1] == "status" and len(parts) == 2:
        if dev not in KNOWN_DEVICES:
            KNOWN_DEVICES[dev] = DB.touch_device(dev)
            STATE.device(dev)["name"] = KNOWN_DEVICES[dev]
        STATE.set_status(dev, "online" if payload.strip() in ("online", "ON") else "offline")
        return
    if len(parts) < 4:
        return
    kind, obj, attr = parts[1], parts[2], parts[3]
    if kind not in ("sensor", "switch", "number", "button", "binary_sensor", "text_sensor"):
        return
    if dev not in KNOWN_DEVICES:
        KNOWN_DEVICES[dev] = DB.touch_device(dev)
        STATE.device(dev)["name"] = KNOWN_DEVICES[dev]
    if kind == "button":
        return
    if attr != "state":
        return
    eid = "%s-%s" % (kind, obj)
    if kind == "sensor":
        try:
            v = float(payload)
        except ValueError:
            return
        STATE.upsert(dev, eid, kind, obj, v, payload)
        record(dev, eid, v)
    elif kind == "switch":
        STATE.upsert(dev, eid, kind, obj, payload.strip().upper() == "ON", payload.strip())
    elif kind == "number":
        try:
            v = float(payload)
        except ValueError:
            return
        STATE.upsert(dev, eid, kind, obj, v, payload)
    else:
        STATE.upsert(dev, eid, kind, obj, payload, payload)


def record(dev, eid, v):
    now = time.time()
    key = (dev, eid)
    # 8 秒内的连续推送只保留最后一个值，避免连接建立时一次写入大量点
    if now - LAST_INSERT.get(key, 0) < 8:
        return
    LAST_INSERT[key] = now
    DB.insert(dev, eid, now, v)


def publish_command(dev, kind, obj, action, value=None):
    if os.environ.get("DEMO") == "1":
        eid = "%s-%s" % (kind, obj)
        with STATE.lock:
            e = STATE.device(dev)["entities"].get(eid)
            if e is not None:
                if kind == "switch":
                    e["value"] = action == "turn_on"
                elif kind == "number" and value is not None:
                    e["value"] = float(value)
        STATE.publish({"type": "state", "dev": dev, "eid": eid,
                       "value": (STATE.device(dev)["entities"].get(eid) or {}).get("value"),
                       "state": ""})
        return True
    if kind == "switch":
        topic = "%s/switch/%s/command" % (dev, obj)
        payload = "ON" if action == "turn_on" else "OFF"
    elif kind == "number":
        topic = "%s/number/%s/command" % (dev, obj)
        payload = str(value)
    elif kind == "button":
        topic = "%s/button/%s/press" % (dev, obj)
        payload = "PRESS"
    else:
        return False
    return MQTT_CLIENT.publish(topic, payload)


def default_device():
    with STATE.lock:
        online = [d for d, x in STATE.devices.items() if x["status"] == "online"]
        if online:
            return sorted(online)[0]
        if STATE.devices:
            return sorted(STATE.devices)[0]
    return None


def log(msg):
    print(time.strftime("%H:%M:%S"), msg, flush=True)


# ---------------------------------------------------------------- HTTP
class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "AirDeck/1.0"

    def log_message(self, fmt, *args):
        pass

    # --- 工具
    def _send(self, code, body, ctype="application/json; charset=utf-8", extra=None):
        if isinstance(body, (dict, list)):
            body = json.dumps(body, ensure_ascii=False)
        data = body.encode() if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Cache-Control", "no-store")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def _json_body(self):
        n = int(self.headers.get("Content-Length") or 0)
        try:
            return json.loads(self.rfile.read(n) or b"{}")
        except ValueError:
            return {}

    def _sse(self, initial, source):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "keep-alive")
        self.send_header("X-Accel-Buffering", "no")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        try:
            for event in initial:
                self.wfile.write(event.encode())
            self.wfile.flush()
            last_ping = time.time()
            while True:
                try:
                    msg = source.get(timeout=1)
                    if not isinstance(msg, str):
                        msg = "data: %s\n\n" % json.dumps(msg, ensure_ascii=False)
                    self.wfile.write(msg.encode())
                    self.wfile.flush()
                except queue.Empty:
                    if time.time() - last_ping > 20:
                        self.wfile.write(b"event: heartbeat\ndata: {}\n\n")
                        self.wfile.flush()
                        last_ping = time.time()
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass
        finally:
            with STATE.lock:
                if source in STATE.listeners:
                    STATE.listeners.remove(source)
            self.close_connection = True

    # --- 路由
    def do_GET(self):
        u = urlparse(self.path)
        path = u.path
        if path in ("/", "/index.html"):
            return self._static("index.html")
        if path.startswith("/static/"):
            return self._static(path[len("/static/"):])
        if path in ("/app.js", "/style.css", "/manifest.webmanifest", "/icon.svg"):
            return self._static(path.lstrip("/"))
        if path == "/healthz":
            return self._send(200, {"ok": True})
        if path == "/api/state":
            return self._send(200, self._state_payload())
        if path == "/api/history":
            q = parse_qs(u.query)
            dev = (q.get("dev") or [default_device()])[0]
            eid = (q.get("eid") or [""])[0]
            frm = float((q.get("from") or [0])[0])
            to = float((q.get("to") or [time.time()])[0])
            if not dev or not eid:
                return self._send(400, {"error": "missing dev/eid"})
            return self._send(200, {"dev": dev, "eid": eid,
                                    "points": DB.history(dev, eid, frm, to)})
        if path == "/api/live":
            q = queue.Queue()
            with STATE.lock:
                STATE.listeners.append(q)
            hello = [{"type": "hello", **self._state_payload()}]
            return self._sse(["event: hello\ndata: %s\n\n" % json.dumps(hello[0], ensure_ascii=False)],
                             q)
        m = re.match(r"^/d/([^/]+)(?:/events)?$", path)
        if path == "/events" or m:
            return self._esphome_events(m.group(1) if m else None)
        if re.match(r"^/(sensor|switch|number|button)/[^/]+$", path):
            return self._esphome_get(path)
        m = re.match(r"^/d/([^/]+)/(sensor|switch|number|button)/([^/]+)$", path)
        if m:
            return self._esphome_get("/%s/%s" % (m.group(2), m.group(3)), m.group(1))
        return self._send(404, {"error": "not found"})

    def do_POST(self):
        u = urlparse(self.path)
        path = u.path
        q = parse_qs(u.query)
        if path == "/api/command":
            b = self._json_body()
            dev = b.get("dev") or default_device()
            kind = b.get("kind")
            obj = b.get("obj")
            action = b.get("action")
            if not (dev and kind and obj):
                return self._send(400, {"error": "missing args"})
            ok = publish_command(dev, kind, obj, action, b.get("value"))
            return self._send(200 if ok else 503, {"ok": ok})
        if path == "/api/settings":
            b = self._json_body()
            if "visible" in b:
                DB.set_setting("visible", b["visible"])
            if "retentionDays" in b:
                DB.set_setting("retentionDays", int(b["retentionDays"]))
                DB.prune(int(b["retentionDays"]))
            if "order" in b:
                DB.set_setting("order", b["order"])
            return self._send(200, {"ok": True})
        if path == "/api/device":
            b = self._json_body()
            dev = b.get("dev")
            if not dev:
                return self._send(400, {"error": "missing dev"})
            if b.get("delete"):
                DB.delete_device(dev)
                with STATE.lock:
                    STATE.devices.pop(dev, None)
                return self._send(200, {"ok": True})
            name = (b.get("name") or dev).strip() or dev
            DB.rename(dev, name)
            STATE.device(dev)["name"] = name
            return self._send(200, {"ok": True})

        # ESPHome 兼容控制接口
        m = re.match(r"^/d/([^/]+)/(switch|number|button)/([^/]+)/(turn_on|turn_off|set|press)$", path)
        dev = None
        if m:
            dev, kind, obj, action = m.groups()
        else:
            m = re.match(r"^/(switch|number|button)/([^/]+)/(turn_on|turn_off|set|press)$", path)
            if m:
                kind, obj, action = m.groups()
        if m:
            dev = dev or default_device()
            value = (q.get("value") or [None])[0]
            ok = publish_command(dev, kind, obj, action, value)
            return self._send(200 if ok else 503, {"ok": ok})
        return self._send(404, {"error": "not found"})

    # --- ESPHome 兼容
    def _esphome_events(self, dev):
        dev = dev or default_device()
        q = queue.Queue()
        with STATE.lock:
            STATE.listeners.append(q)
        initial = [self._sse_event("retry: 30000\n"),
                   "event: ping\ndata: %s\n\n" % json.dumps(
                       {"title": STATE.device(dev)["name"] if dev else "airdeck",
                        "comment": "", "ota": False, "log": False, "lang": "zh"},
                       ensure_ascii=False)]
        if dev:
            with STATE.lock:
                ents = dict(STATE.device(dev)["entities"])
            for eid, e in ents.items():
                initial.append(self._esphome_state(eid, e))
        return self._sse_replacing(initial, q, dev)

    def _sse_replacing(self, initial, q, dev):
        """和 _sse 一样，但把内部广播转成 ESPHome 的 state 事件。"""
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "keep-alive")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        try:
            payload = "".join(initial)
            self.wfile.write(payload.encode())
            self.wfile.flush()
            last_ping = time.time()
            while True:
                try:
                    msg = q.get(timeout=1)
                    if msg.get("type") == "state" and (dev is None or msg.get("dev") == dev):
                        with STATE.lock:
                            e = STATE.device(msg["dev"])["entities"].get(msg["eid"])
                        if e:
                            self.wfile.write(self._esphome_state(msg["eid"], e).encode())
                            self.wfile.flush()
                except queue.Empty:
                    pass
                if time.time() - last_ping > 20:
                    devname = STATE.device(dev)["name"] if dev else "airdeck"
                    self.wfile.write(("event: ping\ndata: %s\n\n" % json.dumps(
                        {"title": devname, "comment": "", "ota": False, "log": False, "lang": "zh"},
                        ensure_ascii=False)).encode())
                    self.wfile.flush()
                    last_ping = time.time()
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass
        finally:
            with STATE.lock:
                if q in STATE.listeners:
                    STATE.listeners.remove(q)
            self.close_connection = True

    @staticmethod
    def _sse_event(text):
        return text

    def _esphome_state(self, eid, e):
        kind = e.get("kind", "sensor")
        if kind == "sensor":
            data = {"id": eid, "name": e.get("name", eid), "icon": "", "entity_category": 0,
                    "value": e.get("value"), "state": e.get("state"), "uom": e.get("uom", "")}
        elif kind == "switch":
            on = bool(e.get("value"))
            data = {"id": eid, "name": e.get("name", eid), "icon": "", "entity_category": 0,
                    "value": on, "state": "ON" if on else "OFF"}
        elif kind == "number":
            data = {"id": eid, "name": e.get("name", eid), "icon": "", "entity_category": 0,
                    "value": e.get("value"), "state": e.get("state", str(e.get("value")))}
        else:
            data = {"id": eid, "name": e.get("name", eid), "icon": "", "entity_category": 0,
                    "value": e.get("value"), "state": e.get("state")}
        return "event: state\ndata: %s\n\n" % json.dumps(data, ensure_ascii=False)

    def _esphome_get(self, path, dev=None):
        kind, obj = path.strip("/").split("/")
        dev = dev or default_device()
        if not dev:
            return self._send(404, {"error": "no device"})
        with STATE.lock:
            e = STATE.device(dev)["entities"].get("%s-%s" % (kind, obj))
        if not e:
            return self._send(404, {"error": "not found"})
        body = {"id": "%s-%s" % (kind, obj), "value": e.get("value"),
                "state": e.get("state")}
        if kind == "sensor":
            body["uom"] = e.get("uom", "")
        return self._send(200, body)

    # --- 静态文件
    def _static(self, name):
        safe = os.path.normpath(name).lstrip("/")
        full = os.path.join(STATIC, safe)
        if not full.startswith(STATIC) or not os.path.isfile(full):
            return self._send(404, {"error": "not found"})
        ctype = {"html": "text/html; charset=utf-8",
                 "js": "application/javascript; charset=utf-8",
                 "css": "text/css; charset=utf-8",
                 "webmanifest": "application/manifest+json",
                 "svg": "image/svg+xml",
                 "png": "image/png"}.get(full.rsplit(".", 1)[-1], "application/octet-stream")
        with open(full, "rb") as f:
            return self._send(200, f.read(), ctype)

    def _state_payload(self):
        u = DB.get_setting("ui", {})
        return {
            "devices": STATE.snapshot() or [
                {"dev": d["dev"], "name": d["name"], "status": "offline", "ts": 0, "entities": {}}
                for d in DB.devices()],
            "visible": u.get("visible", {}),
            "order": u.get("order", []),
            "retentionDays": DB.get_setting("retentionDays", 7),
            "now": time.time(),
        }


MQTT_CLIENT = None


def demo_mode():
    """本地预览用：造一台假设备，不连 MQTT。"""
    dev = "airdeck-daikin"
    DB.touch_device(dev)
    DB.rename(dev, "大金空气传感器")
    STATE.device(dev)["name"] = "大金空气传感器"
    KNOWN_DEVICES[dev] = "大金空气传感器"

    specs = [
        ("daikin_co2_sensor", "CO₂", "ppm", 0, 720, 260, 420),
        ("daikin_pm2_5_sensor", "PM2.5", "µg/m³", 0, 12, 12, 180),
        ("daikin_pm10_sensor", "PM10", "µg/m³", 0, 18, 14, 200),
        ("daikin_tvoc_sensor", "TVOC", "µg/m³", 0, 120, 90, 300),
        ("daikin_temperature_sensor", "温度", "°C", 1, 24.2, 1.4, 300),
        ("daikin_humidity_sensor", "湿度", "%", 0, 56, 9, 260),
        ("daikin_eco2_sensor", "eCO₂", "ppm", 0, 600, 120, 330),
        ("daikin_signal", "信号", "dBm", 0, -58, 8, 240),
    ]
    now = time.time()
    with DB.lock:
        n = DB.c.execute("SELECT COUNT(*) FROM raw WHERE dev=?", (dev,)).fetchone()[0]
        if n == 0:
            rows = []
            for eid, _n, _u, _d, base, amp, phase in specs:
                for i in range(2880):
                    t = now - 86400 + i * 30
                    v = base + amp * math.sin(i / 90 + phase / 100) + amp * 0.15 * math.sin(i / 7)
                    if eid == "sensor-daikin_signal":
                        v = min(-30, max(-90, v))
                    rows.append((dev, "sensor-" + eid, t, v))
            DB.c.executemany("INSERT INTO raw(dev, eid, ts, v) VALUES (?,?,?,?)", rows)
            DB.c.commit()
    for eid, name, unit, dec, base, amp, phase in specs:
        STATE.upsert(dev, "sensor-" + eid, "sensor", eid, base, "")
    STATE.upsert(dev, "switch-daikin_led_indicator", "switch", "daikin_led_indicator", True, "ON")
    STATE.upsert(dev, "number-daikin_threshold_co2", "number", "daikin_threshold_co2", 1000, "1000")
    STATE.upsert(dev, "number-daikin_threshold_pm2_5", "number", "daikin_threshold_pm2_5", 35, "35")
    STATE.upsert(dev, "number-daikin_threshold_tvoc", "number", "daikin_threshold_tvoc", 600, "600")
    STATE.upsert(dev, "button-daikin_co2_calibration", "button", "daikin_co2_calibration", None, "")
    STATE.set_status(dev, "online")
    log("DEMO 模式：假设备已就绪")

    i = 0
    while True:
        time.sleep(4)
        i += 1
        for eid, _n, _u, _d, base, amp, phase in specs:
            v = base + amp * math.sin(i / 40 + phase / 100) + amp * 0.12 * math.sin(i / 3)
            if eid == "sensor-daikin_signal":
                v = min(-30, max(-90, v))
            STATE.upsert(dev, "sensor-" + eid, "sensor", eid, round(v, 2), "")
            if i % 2 == 0:
                record(dev, "sensor-" + eid, v)


def maintenance():
    while True:
        time.sleep(300)
        try:
            DB.rollup()
            DB.prune(DB.get_setting("retentionDays", 7))
        except Exception as e:  # noqa
            log("维护失败：%r" % (e,))


def main():
    global DB, MQTT_CLIENT
    DB = HistoryDB(DB_PATH)
    for d in DB.devices():
        STATE.device(d["dev"])["name"] = d["name"]
    if os.environ.get("DEMO") == "1":
        threading.Thread(target=demo_mode, daemon=True, name="demo").start()
    else:
        MQTT_CLIENT = MQTT(MQTT_HOST, MQTT_PORT, MQTT_USER, MQTT_PASS, "airdeck-gw")
        MQTT_CLIENT.on_message = on_topic
        MQTT_CLIENT.start()
    threading.Thread(target=maintenance, daemon=True, name="db").start()
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    server.daemon_threads = True
    log("AirDeck 网关启动，端口 %d" % PORT)
    server.serve_forever()


if __name__ == "__main__":
    main()
