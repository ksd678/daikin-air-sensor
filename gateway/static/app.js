'use strict';

const $ = (s) => document.querySelector(s);
const SHOT = location.search.includes('shot=1');
const MONO = '"SF Mono",ui-monospace,Menlo,monospace';

const DEFAULT_ORDER = [
  'sensor-daikin_co2_sensor', 'sensor-daikin_pm2_5_sensor', 'sensor-daikin_pm10_sensor',
  'sensor-daikin_tvoc_sensor', 'sensor-daikin_temperature_sensor',
  'sensor-daikin_humidity_sensor', 'sensor-daikin_eco2_sensor', 'sensor-daikin_signal',
];
const HIDDEN_DEFAULT = new Set(['sensor-daikin_eco2_sensor']);

const COLORS = {
  ok: '#5FD3A6', warn: '#E8B25A', bad: '#E8735A', calm: '#7C9FB0', iris: '#9C8CF0',
  dim: '#5D6E78',
};

const S = {
  devices: [], visible: {}, order: [], retentionDays: 7, dev: null,
  live: null, lastHello: 0,
};
let sparkCache = {};
let detail = { eid: null, span: 3600, points: [], hover: null, pinch: null };
let settingsOpen = false;

/* ---------------------------------------------------------------- 工具 */
function fmt(v, d) {
  if (v === null || v === undefined || Number.isNaN(v)) return '––';
  return Number(v).toFixed(d ?? 0);
}
function currentDevice() {
  return S.devices.find((d) => d.dev === S.dev) || S.devices[0] || null;
}
function entity(eid) {
  const d = currentDevice();
  return d && d.entities ? d.entities[eid] : null;
}
function sensorList() {
  const d = currentDevice();
  if (!d || !d.entities) return [];
  const ids = d.entities ? Object.keys(d.entities).filter((k) => k.startsWith('sensor-')) : [];
  const order = (S.order && S.order.length ? S.order : DEFAULT_ORDER).filter((k) => ids.includes(k));
  for (const k of ids) if (!order.includes(k)) order.push(k);
  return order;
}
function isVisible(eid) {
  const v = S.visible[eid];
  if (v === false) return false;
  if (v === true) return true;
  return !HIDDEN_DEFAULT.has(eid);
}
function metricName(e) {
  return (e && e.name) || '—';
}
function decimals(e) {
  return e && Number.isFinite(e.decimals) ? e.decimals : 0;
}
function statusOf(eid, v) {
  if (v === null || v === undefined) return { t: '无数据', c: COLORS.dim };
  const n = Number(v);
  switch (eid) {
    case 'sensor-daikin_co2_sensor':
    case 'sensor-daikin_eco2_sensor':
      if (n < 800) return { t: '优', c: COLORS.ok };
      if (n < 1000) return { t: '良', c: COLORS.ok };
      if (n < 1500) return { t: '偏高', c: COLORS.warn };
      return { t: '很差', c: COLORS.bad };
    case 'sensor-daikin_pm2_5_sensor':
      if (n <= 15) return { t: '优', c: COLORS.ok };
      if (n <= 35) return { t: '良', c: COLORS.ok };
      if (n <= 75) return { t: '偏高', c: COLORS.warn };
      return { t: '差', c: COLORS.bad };
    case 'sensor-daikin_pm10_sensor':
      if (n <= 30) return { t: '优', c: COLORS.ok };
      if (n <= 50) return { t: '良', c: COLORS.ok };
      if (n <= 150) return { t: '偏高', c: COLORS.warn };
      return { t: '差', c: COLORS.bad };
    case 'sensor-daikin_tvoc_sensor':
      if (n <= 200) return { t: '优', c: COLORS.ok };
      if (n <= 600) return { t: '良', c: COLORS.ok };
      if (n <= 1000) return { t: '偏高', c: COLORS.warn };
      return { t: '差', c: COLORS.bad };
    case 'sensor-daikin_temperature_sensor':
      if (n < 18) return { t: '偏冷', c: COLORS.warn };
      if (n <= 26) return { t: '舒适', c: COLORS.ok };
      if (n <= 29) return { t: '偏热', c: COLORS.warn };
      return { t: '炎热', c: COLORS.bad };
    case 'sensor-daikin_humidity_sensor':
      if (n >= 70) return { t: '潮湿', c: COLORS.warn };
      if (n > 60) return { t: '偏湿', c: COLORS.warn };
      if (n >= 40) return { t: '舒适', c: COLORS.ok };
      if (n >= 30) return { t: '偏干', c: COLORS.warn };
      return { t: '干燥', c: COLORS.warn };
    case 'sensor-daikin_signal':
      if (n > -60) return { t: '好', c: COLORS.ok };
      if (n > -75) return { t: '一般', c: COLORS.warn };
      return { t: '弱', c: COLORS.bad };
    default:
      return { t: '', c: COLORS.calm };
  }
}
/* WiFi 信号：常规「圆点 + 三道弧」图标，点亮几道弧随 RSSI 变化。
   信号卡片主显示是图标，dBm 数值放在旁边做参考。 */
function wifiLevel(v) {
  const n = Number(v);
  if (!Number.isFinite(n)) return 0;
  if (n > -60) return 3;
  if (n > -75) return 2;
  return 1;
}
function wifiSvg(v, color) {
  const lv = wifiLevel(v);
  const arc = (need, d) =>
    `<path d="${d}" fill="none" stroke="${lv >= need ? color : 'rgba(255,255,255,.13)'}" stroke-width="2.6" stroke-linecap="round"/>`;
  return '<svg viewBox="0 0 24 20" width="32" height="27" aria-hidden="true">' +
    arc(3, 'M4.93 8.57A11 11 0 0 1 19.07 8.57') +
    arc(2, 'M7.18 11.25A7.5 7.5 0 0 1 16.82 11.25') +
    arc(1, 'M9.43 13.94A4 4 0 0 1 14.57 13.94') +
    `<circle cx="12" cy="17" r="1.7" fill="${lv >= 1 ? color : 'rgba(255,255,255,.25)'}"/></svg>`;
}
/* 颜色区间说明（和 statusOf 的阈值一一对应）。
 * CO₂ 是主页的主指标，图例直接印在卡片上；其余指标放详情弹窗。 */
const RANGES = {
  'sensor-daikin_co2_sensor': [['优', '<800', COLORS.ok], ['良', '800–1000', COLORS.ok], ['偏高', '1000–1500', COLORS.warn], ['差', '>1500', COLORS.bad]],
  'sensor-daikin_eco2_sensor': [['优', '<800', COLORS.ok], ['良', '800–1000', COLORS.ok], ['偏高', '1000–1500', COLORS.warn], ['差', '>1500', COLORS.bad]],
  'sensor-daikin_pm2_5_sensor': [['优', '≤15', COLORS.ok], ['良', '15–35', COLORS.ok], ['偏高', '35–75', COLORS.warn], ['差', '>75', COLORS.bad]],
  'sensor-daikin_pm10_sensor': [['优', '≤30', COLORS.ok], ['良', '30–50', COLORS.ok], ['偏高', '50–150', COLORS.warn], ['差', '>150', COLORS.bad]],
  'sensor-daikin_tvoc_sensor': [['优', '≤200', COLORS.ok], ['良', '200–600', COLORS.ok], ['偏高', '600–1000', COLORS.warn], ['差', '>1000', COLORS.bad]],
  'sensor-daikin_temperature_sensor': [['偏冷', '<18', COLORS.warn], ['舒适', '18–26', COLORS.ok], ['偏热', '26–29', COLORS.warn], ['炎热', '>29', COLORS.bad]],
  'sensor-daikin_humidity_sensor': [['干燥', '<30', COLORS.warn], ['偏干', '30–40', COLORS.warn], ['舒适', '40–60', COLORS.ok], ['偏湿', '60–70', COLORS.warn], ['潮湿', '>70', COLORS.warn]],
  'sensor-daikin_signal': [['好', '>−60', COLORS.ok], ['一般', '−75～−60', COLORS.warn], ['弱', '<−75', COLORS.bad]],
};
function legendItems(eid) {
  const rows = RANGES[eid];
  if (!rows) return '';
  return rows.map(([name, range, c]) =>
    `<span class="lg"><i style="background:${c}"></i><b>${name}</b><em>${range}</em></span>`).join('');
}
function timeAgo(ts) {
  if (!ts) return '';
  const s = Math.max(0, Math.round(Date.now() / 1000 - ts));
  if (s < 15) return '实时';
  if (s < 90) return `${s} 秒前`;
  if (s < 3600) return `${Math.round(s / 60)} 分钟前`;
  return `${Math.round(s / 3600)} 小时前`;
}
function hhmm(t) {
  const d = new Date(t * 1000);
  return String(d.getHours()).padStart(2, '0') + ':' + String(d.getMinutes()).padStart(2, '0');
}
function hhmmss(t) {
  const d = new Date(t * 1000);
  return hhmm(t) + ':' + String(d.getSeconds()).padStart(2, '0');
}
function toast(msg) {
  const el = $('#toast');
  el.textContent = msg;
  el.hidden = false;
  clearTimeout(toast._t);
  toast._t = setTimeout(() => (el.hidden = true), 1800);
}

/* ---------------------------------------------------------------- 数据 */
async function getJSON(url) {
  const r = await fetch(url, { cache: 'no-store' });
  if (!r.ok) throw new Error(r.status);
  return r.json();
}
async function postJSON(url, body) {
  const r = await fetch(url, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
  });
  const j = await r.json().catch(() => ({}));
  if (!r.ok || j.ok === false) throw new Error('命令未送达');
  return j;
}

async function loadState() {
  const j = await getJSON('/api/state');
  S.devices = j.devices || [];
  S.visible = j.visible || {};
  S.order = j.order || [];
  S.retentionDays = j.retentionDays || 7;
  if (!S.dev || !S.devices.some((d) => d.dev === S.dev)) {
    S.dev = S.devices.length ? S.devices[0].dev : null;
  }
  render();
  if (settingsOpen) renderSettings();
}

function connectLive() {
  if (S.live) S.live.close();
  const es = new EventSource('/api/live');
  S.live = es;
  es.addEventListener('hello', (ev) => {
    const j = JSON.parse(ev.data);
    S.devices = j.devices || [];
    S.visible = j.visible || S.visible;
    S.order = j.order || S.order;
    S.retentionDays = j.retentionDays || S.retentionDays;
    if (!S.dev || !S.devices.some((d) => d.dev === S.dev)) S.dev = S.devices[0]?.dev || null;
    S.lastHello = Date.now();
    render();
    if (settingsOpen) renderSettings();
  });
  es.addEventListener('state', (ev) => {
    const m = JSON.parse(ev.data);
    const d = S.devices.find((x) => x.dev === m.dev);
    if (d) {
      const e = d.entities[m.eid] || {};
      e.value = m.value;
      e.state = m.state;
      e.ts = Date.now() / 1000;
      d.entities[m.eid] = e;
      d.status = 'online';
      d.ts = e.ts;
    }
    if (m.dev === S.dev) {
      updateCard(m.eid);
      if (detail.eid === m.eid && Number.isFinite(Number(m.value))) {
        appendDetailPoint(m.value);
      }
      tickStatus();
    }
    if (settingsOpen && document.activeElement && document.activeElement.tagName !== 'INPUT') renderSettings();
  });
  es.addEventListener('device', (ev) => {
    const m = JSON.parse(ev.data);
    const d = S.devices.find((x) => x.dev === m.dev);
    if (d) d.status = m.status;
    tickStatus();
    if (settingsOpen) renderSettings();
  });
  es.onerror = () => setStatus('offline', '重连中');
}

/* ---------------------------------------------------------------- 渲染 */
function setStatus(kind, text) {
  const pill = $('#status');
  pill.className = 'pill' + (kind === 'offline' ? ' off' : kind === 'stale' ? ' stale' : '');
  $('#statusText').textContent = text;
}

function tickStatus() {
  const d = currentDevice();
  if (!d) {
    setStatus('offline', '未连接');
    $('#footHost').textContent = '—';
    $('#footUpdated').textContent = '';
    return;
  }
  $('#devName').textContent = d.name;
  $('#footHost').textContent = location.host;
  let kind = 'online';
  let text = '实时';
  if (d.status === 'offline') { kind = 'offline'; text = '离线'; }
  else if (d.status === 'stale' || (d.ts && Date.now() / 1000 - d.ts > 120)) { kind = 'stale'; text = timeAgo(d.ts); }
  setStatus(kind, text);
  $('#footUpdated').textContent = d.ts ? timeAgo(d.ts) + '更新' : '';

  // 告警
  const co2 = entity('sensor-daikin_co2_sensor');
  const th = entity('number-daikin_threshold_co2');
  const limit = th && Number.isFinite(Number(th.value)) ? Number(th.value) : 1000;
  const alarm = $('#alarm');
  if (co2 && Number.isFinite(Number(co2.value)) && Number(co2.value) >= limit) {
    alarm.hidden = false;
    alarm.textContent = `CO₂ ${fmt(co2.value, 0)} ppm，超过 ${fmt(limit, 0)}，建议开窗通风`;
  } else {
    alarm.hidden = true;
  }
}

function render() {
  const grid = $('#grid');
  const d = currentDevice();
  grid.innerHTML = '';
  tickStatus();
  if (!d) {
    grid.innerHTML = '<div class="empty">还没有收到传感器数据<br>确认设备已接上 MQTT，或在设置里换个设备</div>';
    $('#devName').textContent = '未连接';
    return;
  }
  const list = sensorList().filter(isVisible);
  if (!list.length) {
    grid.innerHTML = '<div class="empty">所有指标都被隐藏了<br>到设置里打开几个</div>';
    return;
  }
  const vis = list.slice(0, 8);
  for (const eid of vis) grid.appendChild(makeCard(eid));
  refreshSparklines();
}

function makeCard(eid) {
  const e = entity(eid) || {};
  const v = e.value;
  const st = statusOf(eid, v);
  const el = document.createElement('div');
  el.className = 'card';
  el.dataset.eid = eid;
  const valueHtml = eid === 'sensor-daikin_signal'
    ? `<div class="value has-icon"><span class="wifi">${wifiSvg(v, st.c)}</span><em class="db">${fmt(v, 0)} dBm</em></div>`
    : `<div class="value"><b>${fmt(v, decimals(e))}</b><em>${e.uom || ''}</em></div>`;
  // 信号只判断强弱，设备固定不动，不需要波动曲线
  const sparkHtml = eid === 'sensor-daikin_signal' ? '' : '<canvas></canvas>';
  // 颜色区间统一放在点开的详情弹窗里（卡片格子一样大，塞图例会挤）
  el.innerHTML = `
    <div class="label">${metricName(e)}</div>
    ${valueHtml}
    <div class="state" style="color:${st.c}">${st.t}</div>
    ${sparkHtml}`;
  if (eid !== 'sensor-daikin_signal') el.addEventListener('click', () => openDetail(eid));
  return el;
}

function updateCard(eid) {
  const el = document.querySelector(`.card[data-eid="${eid}"]`);
  const e = entity(eid);
  if (!el || !e) return;
  const st = statusOf(eid, e.value);
  if (eid === 'sensor-daikin_signal') {
    const w = el.querySelector('.value .wifi');
    if (w) w.innerHTML = wifiSvg(e.value, st.c);
    const db = el.querySelector('.value .db');
    if (db) db.textContent = fmt(e.value, 0) + ' dBm';
  } else {
    const b = el.querySelector('.value b');
    if (b) b.textContent = fmt(e.value, decimals(e));
    const em = el.querySelector('.value em');
    if (em) em.textContent = e.uom || '';
  }
  const s = el.querySelector('.state');
  s.textContent = st.t;
  s.style.color = st.c;
}

/* ---------------------------------------------------------------- 小折线 */
async function refreshSparklines() {
  const d = currentDevice();
  if (!d) return;
  const now = Date.now() / 1000;
  const list = sensorList().filter(isVisible).slice(0, 8);
  for (const eid of list) {
    if (eid === 'sensor-daikin_signal') continue;  // 信号卡片不画曲线
    const key = `${d.dev}|${eid}`;
    let pts = sparkCache[key];
    if (!pts || Date.now() - (pts._at || 0) > 60000) {
      try {
        const j = await getJSON(`/api/history?dev=${encodeURIComponent(d.dev)}&eid=${encodeURIComponent(eid)}&from=${now - 3600}&to=${now}`);
        pts = j.points || [];
        pts._at = Date.now();
        sparkCache[key] = pts;
      } catch (_) { pts = pts || []; }
    }
    const card = document.querySelector(`.card[data-eid="${eid}"]`);
    if (card) drawSpark(card.querySelector('canvas'), pts, eid);
  }
}

/** 按数值阈值把折线切成若干"同色连续段"。
 *  每段的颜色取自它两端点均值所属的状态，这样曲线跨过阈值时颜色当场切换，
 *  而不是整条线跟着"当前值"变一个颜色。返回 [{s,e,c}]，s/e 是点下标。 */
function colorRuns(pts, eid) {
  const runs = [];
  if (!pts || pts.length < 2) return runs;
  const segColor = (i) => statusOf(eid, (pts[i - 1][1] + pts[i][1]) / 2).c;
  let start = 0;
  let cur = segColor(1);
  for (let i = 2; i < pts.length; i++) {
    const c = segColor(i);
    if (c !== cur) {
      runs.push({ s: start, e: i - 1, c: cur });
      start = i - 1;
      cur = c;
    }
  }
  runs.push({ s: start, e: pts.length - 1, c: cur });
  return runs;
}

function drawSpark(cv, pts, eid) {
  const dpr = window.devicePixelRatio || 1;
  const w = cv.clientWidth || 120, h = cv.clientHeight || 34;
  cv.width = w * dpr; cv.height = h * dpr;
  const ctx = cv.getContext('2d');
  ctx.scale(dpr, dpr);
  ctx.clearRect(0, 0, w, h);
  if (!pts || pts.length < 3) return;
  const sm = smooth(pts, 3);
  const vs = sm.map((p) => p[1]);
  let lo = Math.min(...vs), hi = Math.max(...vs);
  const pad = (hi - lo) * 0.2 || Math.max(Math.abs(hi) * 0.05, 0.5);
  lo -= pad; hi += pad;
  const x = (i) => (i / (sm.length - 1)) * w;
  const y = (v) => h - ((v - lo) / (hi - lo)) * (h - 2) - 1;
  const runs = colorRuns(sm, eid);
  // 区域：逐段浅色填充，超阈值那段黄、正常那段绿
  for (const r of runs) {
    ctx.beginPath();
    ctx.moveTo(x(r.s), y(sm[r.s][1]));
    for (let i = r.s + 1; i <= r.e; i++) ctx.lineTo(x(i), y(sm[i][1]));
    const grad = ctx.createLinearGradient(0, 0, 0, h);
    grad.addColorStop(0, r.c + '3a');
    grad.addColorStop(1, r.c + '00');
    ctx.lineTo(x(r.e), h); ctx.lineTo(x(r.s), h); ctx.closePath();
    ctx.fillStyle = grad; ctx.fill();
  }
  // 线：逐段上色
  for (const r of runs) {
    ctx.beginPath();
    ctx.moveTo(x(r.s), y(sm[r.s][1]));
    for (let i = r.s + 1; i <= r.e; i++) ctx.lineTo(x(i), y(sm[i][1]));
    ctx.strokeStyle = r.c; ctx.lineWidth = 1.6; ctx.lineJoin = 'round'; ctx.lineCap = 'round';
    ctx.stroke();
  }
  const tail = runs.length ? runs[runs.length - 1].c : COLORS.dim;
  const lx = x(sm.length - 1), ly = y(sm[sm.length - 1][1]);
  ctx.beginPath(); ctx.arc(lx, ly, 2, 0, Math.PI * 2); ctx.fillStyle = tail; ctx.fill();
}

function smooth(pts, radius) {
  if (pts.length < radius * 2 + 1) return pts;
  const out = [];
  for (let i = 0; i < pts.length; i++) {
    let s = 0, n = 0;
    for (let k = -radius; k <= radius; k++) {
      const p = pts[i + k];
      if (p) { s += p[1]; n++; }
    }
    out.push([pts[i][0], s / n]);
  }
  return out;
}

/* ---------------------------------------------------------------- 详情 */
function openDetail(eid) {
  const e = entity(eid) || {};
  detail.eid = eid;
  detail.hover = null;
  detail.span = 3600;
  $('#detailTitle').textContent = metricName(e);
  $('#detailUnit').textContent = e.uom || '';
  $('#detailLegend').innerHTML = legendItems(eid);
  $('#detail').hidden = false;
  renderRanges();
  loadDetail();
}

function closeDetail() {
  $('#detail').hidden = true;
  detail.eid = null;
  detail.points = [];
  $('#tip').hidden = true;
}

function rangeList() {
  const list = [['1 小时', 3600], ['6 小时', 21600], ['24 小时', 86400]];
  if (S.retentionDays > 1) list.push([`${S.retentionDays} 天`, S.retentionDays * 86400]);
  return list;
}

function renderRanges() {
  const box = $('#detailRanges');
  box.innerHTML = '';
  for (const [label, span] of rangeList()) {
    const b = document.createElement('button');
    b.textContent = label;
    if (Math.abs(detail.span - span) < 30) b.className = 'on';
    b.addEventListener('click', () => {
      detail.span = span;
      renderRanges();
      loadDetail();
    });
    box.appendChild(b);
  }
}

async function loadDetail() {
  const dev = S.dev;
  if (!dev || !detail.eid) return;
  const now = Date.now() / 1000;
  try {
    const j = await getJSON(`/api/history?dev=${encodeURIComponent(dev)}&eid=${encodeURIComponent(detail.eid)}&from=${now - detail.span}&to=${now}`);
    detail.points = j.points || [];
  } catch (_) { detail.points = []; }
  updateDetailValue();
  updateStats();
  drawChart();
}

function updateDetailValue() {
  const e = entity(detail.eid) || {};
  const st = statusOf(detail.eid, e.value);
  $('#detailValue').textContent = fmt(e.value, decimals(e));
  const chip = $('#detailStatus');
  chip.textContent = st.t;
  chip.style.color = st.c;
  chip.style.background = st.c + '22';
}

function updateStats() {
  const pts = detail.points;
  const e = entity(detail.eid) || {};
  const d = decimals(e);
  if (!pts.length) {
    $('#stMin').textContent = $('#stAvg').textContent = $('#stMax').textContent = '—';
    return;
  }
  const vs = pts.map((p) => p[1]);
  const lo = Math.min(...vs), hi = Math.max(...vs);
  const avg = vs.reduce((a, b) => a + b, 0) / vs.length;
  $('#stMin').textContent = fmt(lo, d);
  $('#stAvg').textContent = fmt(avg, d);
  $('#stMax').textContent = fmt(hi, d);
}

function appendDetailPoint(v) {
  const now = Date.now() / 1000;
  detail.points.push([now, Number(v)]);
  const cut = now - detail.span;
  while (detail.points.length && detail.points[0][0] < cut) detail.points.shift();
  updateDetailValue();
  updateStats();
  drawChart();
}

function chartGeometry() {
  const cv = $('#chart');
  const w = cv.clientWidth, h = cv.clientHeight;
  const left = 42, bottom = 20, top = 8, right = 8;
  return { cv, w, h, plot: { x: left, y: top, w: Math.max(w - left - right, 10), h: Math.max(h - top - bottom, 10) } };
}

function drawChart() {
  const g = chartGeometry();
  const dpr = window.devicePixelRatio || 1;
  g.cv.width = g.w * dpr; g.cv.height = g.h * dpr;
  const ctx = g.cv.getContext('2d');
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  ctx.clearRect(0, 0, g.w, g.h);
  const { plot } = g;
  const pts = detail.points;
  const e = entity(detail.eid) || {};
  const dcount = decimals(e);
  const color = statusOf(detail.eid, e.value).c;
  const now = Date.now() / 1000;
  const t0 = now - detail.span;

  // Y 范围：5%–95% 分位 + 边距，异常值不裁掉（会画成顶/底三角标记）
  const vs = pts.map((p) => p[1]).sort((a, b) => a - b);
  let yLo = 0, yHi = 1;
  if (vs.length > 4) {
    yLo = vs[Math.floor((vs.length - 1) * 0.05)];
    yHi = vs[Math.floor((vs.length - 1) * 0.95)];
  } else if (vs.length) {
    yLo = vs[0]; yHi = vs[vs.length - 1];
  }
  if (yHi - yLo < 0.001) { const m = Math.max(Math.abs(yHi) * 0.02, 1); yLo -= m; yHi += m; }
  const pad = (yHi - yLo) * 0.18;
  yLo -= pad; yHi += pad;

  ctx.font = `9px ${MONO}`;
  ctx.textBaseline = 'middle';
  for (let i = 0; i <= 4; i++) {
    const f = i / 4;
    const y = plot.y + plot.h * (1 - f);
    ctx.strokeStyle = 'rgba(255,255,255,.06)';
    ctx.lineWidth = 0.7;
    ctx.beginPath(); ctx.moveTo(plot.x, y); ctx.lineTo(plot.x + plot.w, y); ctx.stroke();
    ctx.fillStyle = '#5D6E78';
    ctx.textAlign = 'right';
    ctx.fillText(fmt(yLo + (yHi - yLo) * f, dcount), plot.x - 6, y);
  }
  for (let i = 0; i <= 3; i++) {
    const f = i / 3;
    const x = plot.x + plot.w * f;
    ctx.strokeStyle = 'rgba(255,255,255,.045)';
    ctx.beginPath(); ctx.moveTo(x, plot.y); ctx.lineTo(x, plot.y + plot.h); ctx.stroke();
    ctx.fillStyle = '#5D6E78';
    ctx.textAlign = i === 0 ? 'left' : i === 3 ? 'right' : 'center';
    ctx.fillText(hhmm(t0 + detail.span * f), x, plot.y + plot.h + 10);
  }

  if (pts.length < 2) {
    ctx.fillStyle = '#5D6E78';
    ctx.textAlign = 'center';
    ctx.font = `11px ${MONO}`;
    ctx.fillText('还没有足够的记录', plot.x + plot.w / 2, plot.y + plot.h / 2);
    return;
  }

  const X = (t) => plot.x + Math.min(Math.max((t - t0) / detail.span, 0), 1) * plot.w;
  const Y = (v) => plot.y + plot.h - (Math.min(Math.max(v, yLo), yHi) - yLo) / (yHi - yLo) * plot.h;

  /* 按阈值分段上色：越过阈值的那一段当场变色，正常那一段保持绿色。
   * 不再用"当前值"决定整条线的颜色。 */
  let runs = colorRuns(pts, detail.eid);
  if (runs.length > 600) runs = [{ s: 0, e: pts.length - 1, c: color }];  /* 极端抖动时退回单色，避免画上千段 */
  const baseY = plot.y + plot.h;

  // 区域（分段浅色渐变）
  for (const r of runs) {
    ctx.beginPath();
    ctx.moveTo(X(pts[r.s][0]), Y(pts[r.s][1]));
    for (let i = r.s + 1; i <= r.e; i++) ctx.lineTo(X(pts[i][0]), Y(pts[i][1]));
    const grad = ctx.createLinearGradient(0, plot.y, 0, baseY);
    grad.addColorStop(0, r.c + '3d');
    grad.addColorStop(1, r.c + '00');
    ctx.lineTo(X(pts[r.e][0]), baseY);
    ctx.lineTo(X(pts[r.s][0]), baseY);
    ctx.closePath();
    ctx.fillStyle = grad; ctx.fill();
  }

  // 线（分段：先粗光晕再细实线）
  for (const r of runs) {
    ctx.beginPath();
    ctx.moveTo(X(pts[r.s][0]), Y(pts[r.s][1]));
    for (let i = r.s + 1; i <= r.e; i++) ctx.lineTo(X(pts[i][0]), Y(pts[i][1]));
    ctx.strokeStyle = r.c + '55'; ctx.lineWidth = 4; ctx.lineJoin = 'round'; ctx.lineCap = 'round'; ctx.stroke();
    ctx.strokeStyle = r.c; ctx.lineWidth = 1.8; ctx.stroke();
  }

  // 超范围标记
  const rawHi = Math.max(...pts.map((p) => p[1]));
  const rawLo = Math.min(...pts.map((p) => p[1]));
  if (rawHi > yHi) {
    for (const p of pts) {
      if (p[1] <= yHi) continue;
      const x = X(p[0]);
      ctx.beginPath(); ctx.moveTo(x, plot.y + 1); ctx.lineTo(x - 3, plot.y + 7); ctx.lineTo(x + 3, plot.y + 7);
      ctx.closePath(); ctx.fillStyle = statusOf(detail.eid, p[1]).c; ctx.fill();
    }
  }
  if (rawLo < yLo) {
    for (const p of pts) {
      if (p[1] >= yLo) continue;
      const x = X(p[0]);
      const y = plot.y + plot.h;
      ctx.beginPath(); ctx.moveTo(x, y - 1); ctx.lineTo(x - 3, y - 7); ctx.lineTo(x + 3, y - 7);
      ctx.closePath(); ctx.fillStyle = statusOf(detail.eid, p[1]).c + 'bb'; ctx.fill();
    }
  }

  // 最后一个点（用它自己的值上色，跟曲线末端一致）
  const last = pts[pts.length - 1];
  const lastC = statusOf(detail.eid, last[1]).c;
  ctx.beginPath(); ctx.arc(X(last[0]), Y(last[1]), 5, 0, Math.PI * 2);
  ctx.fillStyle = lastC + '33'; ctx.fill();
  ctx.beginPath(); ctx.arc(X(last[0]), Y(last[1]), 2.4, 0, Math.PI * 2);
  ctx.fillStyle = lastC; ctx.fill();

  // 悬停
  if (detail.hover !== null) {
    const i = detail.hover;
    const p = pts[i];
    if (p) {
      const x = X(p[0]), y = Y(p[1]);
      const pc = statusOf(detail.eid, p[1]);
      ctx.strokeStyle = pc.c + '77'; ctx.lineWidth = 0.8; ctx.setLineDash([3, 3]);
      ctx.beginPath(); ctx.moveTo(x, plot.y); ctx.lineTo(x, plot.y + plot.h); ctx.stroke();
      ctx.setLineDash([]);
      ctx.beginPath(); ctx.arc(x, y, 3, 0, Math.PI * 2); ctx.fillStyle = pc.c; ctx.fill();
      const tip = $('#tip');
      tip.hidden = false;
      tip.textContent = `${hhmmss(p[0])}  ${fmt(p[1], dcount)} ${e.uom || ''}  ·  ${pc.t}`;
      const left = Math.min(Math.max(x, 70), g.w - 70);
      tip.style.left = left + 'px';
      tip.style.top = y + 'px';
    }
  } else {
    $('#tip').hidden = true;
  }
}

function nearestIndex(clientX) {
  const g = chartGeometry();
  const rect = g.cv.getBoundingClientRect();
  const x = clientX - rect.left;
  if (x < g.plot.x - 2 || x > g.plot.x + g.plot.w + 2) return null;
  const now = Date.now() / 1000;
  const t0 = now - detail.span;
  const t = t0 + ((x - g.plot.x) / g.plot.w) * detail.span;
  const pts = detail.points;
  let lo = 0, hi = pts.length - 1;
  while (lo < hi) {
    const mid = (lo + hi) >> 1;
    if (pts[mid][0] < t) lo = mid + 1; else hi = mid;
  }
  if (lo > 0 && Math.abs(pts[lo - 1][0] - t) < Math.abs(pts[lo][0] - t)) lo--;
  return lo;
}

/* ---------------------------------------------------------------- 手势 */
function bindChart() {
  const cv = $('#chart');
  cv.addEventListener('pointermove', (ev) => {
    if (ev.pointerType === 'touch' && detail.pinch) return;
    const i = nearestIndex(ev.clientX);
    if (i === null) { detail.hover = null; drawChart(); return; }
    detail.hover = i;
    drawChart();
  });
  cv.addEventListener('pointerleave', () => {
    detail.hover = null;
    drawChart();
  });
  cv.addEventListener('wheel', (ev) => {
    ev.preventDefault();
    zoomBy(ev.deltaY > 0 ? 1.22 : 0.82);
  }, { passive: false });

  const dist = (a, b) => Math.hypot(a.clientX - b.clientX, a.clientY - b.clientY);
  const pts = new Map();
  cv.addEventListener('pointerdown', (ev) => {
    if (ev.pointerType === 'touch') {
      pts.set(ev.pointerId, ev);
      if (pts.size === 2) {
        const [a, b] = [...pts.values()];
        detail.pinch = { d: dist(a, b) };
      }
    }
  });
  cv.addEventListener('pointermove', (ev) => {
    if (!pts.has(ev.pointerId)) return;
    pts.set(ev.pointerId, ev);
    if (pts.size === 2 && detail.pinch) {
      const [a, b] = [...pts.values()];
      const d = dist(a, b);
      if (detail.pinch.d > 0) {
        const ratio = d / detail.pinch.d;
        if (Math.abs(ratio - 1) > 0.02 && !detail.pinch.done) {
          zoomBy(1 / ratio, true);
          detail.pinch = { d: d, done: true };
          setTimeout(() => { if (detail.pinch) detail.pinch.done = false; }, 120);
        }
      }
    }
  });
  const up = (ev) => {
    pts.delete(ev.pointerId);
    if (pts.size < 2) detail.pinch = null;
  };
  cv.addEventListener('pointerup', up);
  cv.addEventListener('pointercancel', up);
}

let zoomTimer = null;
function zoomBy(factor, immediate) {
  const min = 300, max = S.retentionDays * 86400;
  detail.span = Math.min(Math.max(detail.span * factor, min), max);
  renderRanges();
  drawChart();
  clearTimeout(zoomTimer);
  zoomTimer = setTimeout(loadDetail, immediate ? 0 : 220);
}

/* ---------------------------------------------------------------- 设置 */
function numberRow(kind, obj, defRange) {
  const eid = `${kind}-${obj}`;
  const e = entity(eid);
  if (!e) return null;
  const name = e.name || obj;
  const unit = e.uom || '';
  const step = defRange.step;
  const val = Number.isFinite(Number(e.value)) ? Number(e.value) : defRange.min;
  const row = document.createElement('div');
  row.className = 'row';
  row.innerHTML = `<span class="name">${name}</span>
    <input type="range" min="${defRange.min}" max="${defRange.max}" step="${step}" value="${val}">
    <span class="val">${fmt(val, step < 1 ? 2 : 0)}</span>`;
  const input = row.querySelector('input');
  const valEl = row.querySelector('.val');
  input.addEventListener('input', () => { valEl.textContent = fmt(input.value, step < 1 ? 2 : 0); });
  input.addEventListener('change', async () => {
    try {
      await postJSON('/api/command', { dev: S.dev, kind: 'number', obj, action: 'set', value: input.value });
      toast('已下发');
    } catch (e2) { toast('下发失败'); }
  });
  return row;
}

function switchRow(obj) {
  const eid = `switch-${obj}`;
  const e = entity(eid);
  if (!e) return null;
  const row = document.createElement('div');
  row.className = 'row';
  const on = !!e.value;
  row.innerHTML = `<span class="name">${e.name || obj}</span><div class="switch ${on ? 'on' : ''}"></div>`;
  const sw = row.querySelector('.switch');
  sw.addEventListener('click', async () => {
    const next = !sw.classList.contains('on');
    sw.classList.toggle('on', next);
    try {
      await postJSON('/api/command', { dev: S.dev, kind: 'switch', obj, action: next ? 'turn_on' : 'turn_off' });
    } catch (e2) {
      sw.classList.toggle('on', !next);
      toast('操作失败');
    }
  });
  return row;
}

function renderSettings() {
  const box = $('#settingsBody');
  box.innerHTML = '';
  const d = currentDevice();
  if (!d) {
    box.innerHTML = '<div class="empty">还没有设备</div>';
    return;
  }

  // 设备
  box.appendChild(sec('设备'));
  const nameRow = document.createElement('div');
  nameRow.className = 'row';
  nameRow.innerHTML = `<span class="name">名称</span>`;
  const input = document.createElement('input');
  input.type = 'text';
  input.value = d.name;
  input.style.cssText = 'flex:0 0 160px;height:30px;border-radius:8px;border:1px solid var(--stroke);background:rgba(255,255,255,.05);color:var(--frost);padding:0 9px;font:inherit;font-size:12px';
  input.addEventListener('change', async () => {
    try {
      await postJSON('/api/device', { dev: d.dev, name: input.value.trim() || d.dev });
      d.name = input.value.trim() || d.dev;
      $('#devName').textContent = d.name;
      toast('已改名');
    } catch (e) { toast('保存失败'); }
  });
  nameRow.appendChild(input);
  box.appendChild(nameRow);

  for (const dev of S.devices) {
    const row = document.createElement('div');
    row.className = 'devrow';
    row.innerHTML = `<span class="dot ${dev.status === 'online' ? 'on' : ''}"></span>
      <span class="nm">${dev.name}</span>
      <span class="host">${dev.dev}</span>`;
    if (S.devices.length > 1) {
      const del = document.createElement('button');
      del.className = 'btn danger';
      del.textContent = '移除';
      del.addEventListener('click', async () => {
        if (!confirm(`移除 ${dev.name}？历史记录会一起删除。`)) return;
        try {
          await postJSON('/api/device', { dev: dev.dev, delete: true });
          S.devices = S.devices.filter((x) => x.dev !== dev.dev);
          if (S.dev === dev.dev) S.dev = S.devices[0]?.dev || null;
          render(); renderSettings();
          toast('已移除');
        } catch (e) { toast('移除失败'); }
      });
      row.appendChild(del);
    }
    box.appendChild(row);
  }
  box.appendChild(hint('设备通过 MQTT 自动发现。新加一台传感器时，先在它的配网页（设备 IP，或没配网时的 192.168.4.1）把「设备 ID」改成不重复的名字，再填同一 WiFi，就会出现在这里；显示名称可以在这里改。'));

  // 显示指标
  box.appendChild(sec('显示哪些指标'));
  for (const eid of sensorList()) {
    const e = entity(eid) || {};
    const row = document.createElement('div');
    row.className = 'row';
    const on = isVisible(eid);
    row.innerHTML = `<span class="name">${metricName(e)}</span><div class="switch ${on ? 'on' : ''}"></div>`;
    const sw = row.querySelector('.switch');
    sw.addEventListener('click', async () => {
      const next = !sw.classList.contains('on');
      sw.classList.toggle('on', next);
      S.visible[eid] = next;
      try { await postJSON('/api/settings', { visible: S.visible }); } catch (_) { toast('保存失败'); }
      render();
    });
    box.appendChild(row);
  }

  // 顺序
  box.appendChild(sec('首页顺序'));
  const ordered = sensorList();
  ordered.forEach((eid, i) => {
    const e = entity(eid) || {};
    const row = document.createElement('div');
    row.className = 'row';
    row.innerHTML = `<span class="name">${metricName(e)}</span>`;
    const up = document.createElement('button'); up.className = 'btn'; up.textContent = '↑';
    const down = document.createElement('button'); down.className = 'btn'; down.textContent = '↓';
    up.disabled = i === 0; down.disabled = i === ordered.length - 1;
    up.style.marginRight = '6px';
    const move = async (delta) => {
      const arr = ordered.slice();
      const j = i + delta;
      [arr[i], arr[j]] = [arr[j], arr[i]];
      S.order = arr;
      await postJSON('/api/settings', { order: arr }).catch(() => {});
      render(); renderSettings();
    };
    up.addEventListener('click', () => move(-1));
    down.addEventListener('click', () => move(1));
    row.appendChild(up); row.appendChild(down);
    box.appendChild(row);
  });

  // 指示灯
  const indicator = switchRow('daikin_led_indicator');
  if (indicator) {
    box.appendChild(sec('指示灯'));
    box.appendChild(indicator);
    box.appendChild(hint('总开关只是“允许亮”，真正亮起要等 CO₂ / PM2.5 / TVOC 超过下面的阈值。'));
  }

  // 阈值
  const ths = [
    numberRow('number', 'daikin_threshold_co2', { min: 400, max: 2000, step: 100 }),
    numberRow('number', 'daikin_threshold_pm2_5', { min: 10, max: 200, step: 5 }),
    numberRow('number', 'daikin_threshold_tvoc', { min: 100, max: 3000, step: 50 }),
  ].filter(Boolean);
  if (ths.length) {
    box.appendChild(sec('点亮阈值'));
    ths.forEach((r) => box.appendChild(r));
  }

  // 灯光测试
  const tests = ['daikin_led_co2', 'daikin_led_pm25', 'daikin_led_tvoc', 'daikin_led_status']
    .map(switchRow).filter(Boolean);
  if (tests.length) {
    box.appendChild(sec('灯光测试'));
    tests.forEach((r) => box.appendChild(r));
  }

  // 其他参数
  const others = [
    numberRow('number', 'daikin_tvoc_max', { min: 5000, max: 20000, step: 1000 }),
    numberRow('number', 'daikin_tvoc_multiply', { min: 1, max: 5, step: 0.1 }),
    numberRow('number', 'daikin_humidity_multiply', { min: 1, max: 1.6, step: 0.01 }),
    numberRow('number', 'daikin_temperature_offset', { min: 0, max: 10, step: 0.1 }),
  ].filter(Boolean);
  if (others.length) {
    box.appendChild(sec('校准参数'));
    others.forEach((r) => box.appendChild(r));
  }

  // 按钮
  const hasCal = entity('button-daikin_co2_calibration');
  const hasRestart = entity('button-daikin_restart');
  if (hasCal || hasRestart) {
    box.appendChild(sec('操作'));
    const row = document.createElement('div');
    row.className = 'row';
    if (hasCal) {
      const b = document.createElement('button');
      b.className = 'btn';
      b.textContent = 'CO₂ 校准';
      b.addEventListener('click', async () => {
        if (!confirm('把当前环境 CO₂ 当作 400 ppm 基准。请确保此刻在室外或空气足够新鲜。')) return;
        try { await postJSON('/api/command', { dev: S.dev, kind: 'button', obj: 'daikin_co2_calibration', action: 'press' }); toast('已下发校准'); }
        catch (e) { toast('操作失败'); }
      });
      row.appendChild(b);
    }
    if (hasRestart) {
      const b = document.createElement('button');
      b.className = 'btn danger';
      b.style.marginLeft = '8px';
      b.textContent = '重启设备';
      b.addEventListener('click', async () => {
        if (!confirm('确定重启传感器？')) return;
        try { await postJSON('/api/command', { dev: S.dev, kind: 'button', obj: 'daikin_restart', action: 'press' }); toast('重启中'); }
        catch (e) { toast('操作失败'); }
      });
      row.appendChild(b);
    }
    row.insertAdjacentHTML('afterbegin', '<span class="name">维护</span>');
    box.appendChild(row);
  }

  // 历史保留
  box.appendChild(sec('历史保留'));
  const chips = document.createElement('div');
  chips.className = 'chips';
  for (const days of [3, 7, 30, 90]) {
    const b = document.createElement('button');
    b.textContent = `${days} 天`;
    if (S.retentionDays === days) b.className = 'on';
    b.addEventListener('click', async () => {
      S.retentionDays = days;
      try { await postJSON('/api/settings', { retentionDays: days }); toast('已保存'); } catch (_) { toast('保存失败'); }
      renderSettings();
    });
    chips.appendChild(b);
  }
  box.appendChild(chips);
  box.appendChild(hint('更早的数据按分钟压缩，曲线的最高值和最低值仍会保留。'));
}

function sec(title) {
  const el = document.createElement('div');
  el.className = 'sec';
  el.textContent = title;
  return el;
}
function hint(text) {
  const el = document.createElement('div');
  el.className = 'row hint';
  el.textContent = text;
  return el;
}

/* ---------------------------------------------------------------- 设备菜单 */
function renderDevMenu() {
  const box = $('#devmenu');
  box.innerHTML = '';
  if (!S.devices.length) {
    box.innerHTML = '<button disabled>未发现设备</button>';
  }
  for (const d of S.devices) {
    const b = document.createElement('button');
    b.innerHTML = `<span class="dot ${d.status === 'online' ? 'on' : ''}"></span><span>${d.name}</span>` +
      (d.dev === S.dev ? '<span class="check">✓</span>' : '');
    b.addEventListener('click', () => {
      S.dev = d.dev;
      box.hidden = true;
      sparkCache = {};
      render();
    });
    box.appendChild(b);
  }
  box.hidden = !box.hidden;
}

/* ---------------------------------------------------------------- 事件 */
function bind() {
  $('#deviceBtn').addEventListener('click', (ev) => {
    ev.stopPropagation();
    renderDevMenu();
  });
  document.addEventListener('click', (ev) => {
    const box = $('#devmenu');
    if (!box.hidden && !box.contains(ev.target)) box.hidden = true;
  });
  $('#settingsBtn').addEventListener('click', () => {
    settingsOpen = true;
    renderSettings();
    $('#settings').hidden = false;
  });
  $('#settingsClose').addEventListener('click', () => {
    settingsOpen = false;
    $('#settings').hidden = true;
  });
  $('#detailClose').addEventListener('click', closeDetail);
  for (const id of ['#detail', '#settings']) {
    $(id).addEventListener('click', (ev) => {
      if (ev.target === $(id)) {
        $(id).hidden = true;
        if (id === '#detail') closeDetail();
        else settingsOpen = false;
      }
    });
  }
  bindChart();
  window.addEventListener('resize', () => {
    drawChart();
    refreshSparklines();
  });
  document.addEventListener('visibilitychange', () => {
    if (!document.hidden) { loadState(); refreshSparklines(); }
  });
  if (!SHOT) setInterval(() => {
    tickStatus();
    $('#footUpdated').textContent = currentDevice()?.ts ? timeAgo(currentDevice().ts) + '更新' : '';
  }, 1000);
  if (!SHOT) setInterval(() => { if (!document.hidden) refreshSparklines(); }, 60000);
}

/* ---------------------------------------------------------------- 启动 */
(async function main() {
  bind();
  try { await loadState(); } catch (_) {}
  if (!SHOT && !location.search.includes('noevents')) connectLive();
  const hash = decodeURIComponent(location.hash.slice(1));
  if (hash === 'settings') {
    settingsOpen = true;
    renderSettings();
    $('#settings').hidden = false;
  } else if (hash.startsWith('detail=')) {
    const eid = hash.slice(7);
    if (entity(eid)) openDetail(eid);
  }
  window.addEventListener('hashchange', () => {
    const h = decodeURIComponent(location.hash.slice(1));
    if (h === 'settings') { settingsOpen = true; renderSettings(); $('#settings').hidden = false; }
    else if (h.startsWith('detail=')) { const eid = h.slice(7); if (entity(eid)) openDetail(eid); }
    else { closeDetail(); settingsOpen = false; $('#settings').hidden = true; }
  });
  if (!SHOT) setInterval(() => {
    if (!document.hidden && Date.now() - S.lastHello > 30000 && S.live && S.live.readyState === 2) connectLive();
  }, 15000);
})();
