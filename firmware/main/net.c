/**
 * @file net.c
 * @brief WiFi STA（带 AP 配网兜底）、MQTT 上报、HTTP OTA。
 *
 * 设计要点：
 *   - 蓝牙侧完全不受影响：WiFi 只是另一条射频路径，MiBeacon 广播照旧。
 *   - 上报 topic 与 ESPHome MQTT 完全一致，NAS 网关 / 网页 / Mac App 不用改。
 *   - 传感器 state 不设 retain：否则网关重连时会把旧值当成新数据写进历史
 *     （时间戳是网关收包时刻），出现假尖峰。只有 status 用 retain。
 *   - OTA 走 HTTP POST /ota，写另一个 OTA 分区，失败还能回滚上一版。
 */
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

#include "esp_event.h"
#include "esp_http_server.h"
#include "esp_log.h"
#include "esp_netif.h"
#include "esp_app_desc.h"
#include "esp_ota_ops.h"
#include "esp_system.h"
#include "esp_timer.h"
#include "esp_wifi.h"
#include "mqtt_client.h"
#include "nvs.h"
#include "nvs_flash.h"

#include "app_config.h"
#include "calib.h"
#include "led.h"
#include "net.h"
#include "sensors.h"

static const char *TAG = "NET";

static esp_mqtt_client_handle_t s_mqtt;
static httpd_handle_t s_httpd;
static esp_timer_handle_t s_reconn_timer;
static bool s_have_ip;
static bool s_ap_on;
static bool s_wifi_started;
static int  s_fail_count;
static char s_ip[20] = "-";
static bool s_mqtt_up;

/* ---------------- 设备 ID / MQTT 前缀 ----------------
 * 同一台 NAS 下要挂多台传感器时，每台的 topic 前缀必须不同，
 * 否则网关会把两台的读数混进同一台设备。默认沿用旧前缀，
 * 已装好的那台 OTA 之后数据/历史不断；新加的那台在配网页里改 ID。 */
#define ID_NVS_NS      "t3id"
#define ID_KEY_PREFIX  "prefix"
#define PREFIX_MAX     24

static char s_prefix[32] = AIRDECK_PREFIX;
static char s_status_topic[48];

static bool prefix_valid(const char *s)
{
    size_t n = strlen(s);
    if (n == 0 || n > PREFIX_MAX) return false;
    for (size_t i = 0; i < n; i++) {
        char c = s[i];
        if (!((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '_')) return false;
    }
    return true;
}

static void prefix_load(void)
{
    nvs_handle_t h;
    size_t n = sizeof s_prefix;
    if (nvs_open(ID_NVS_NS, NVS_READONLY, &h) == ESP_OK) {
        if (nvs_get_str(h, ID_KEY_PREFIX, s_prefix, &n) != ESP_OK || !prefix_valid(s_prefix)) {
            snprintf(s_prefix, sizeof s_prefix, "%s", AIRDECK_PREFIX);
        }
        nvs_close(h);
    }
    snprintf(s_status_topic, sizeof s_status_topic, "%s/status", s_prefix);
}

static void prefix_save(const char *s)
{
    nvs_handle_t h;
    if (nvs_open(ID_NVS_NS, NVS_READWRITE, &h) != ESP_OK) return;
    nvs_set_str(h, ID_KEY_PREFIX, s);
    nvs_commit(h);
    nvs_close(h);
}

const char *net_prefix(void) { return s_prefix; }

static void http_server_start(void);   /* 定义在后面 */

/* ---------------- WiFi 凭据 ---------------- */
static bool creds_load(char *ssid, size_t slen, char *pass, size_t plen)
{
    nvs_handle_t h;
    if (nvs_open(WIFI_NVS_NS, NVS_READONLY, &h) != ESP_OK) return false;
    size_t a = slen, b = plen;
    bool ok = nvs_get_str(h, WIFI_KEY_SSID, ssid, &a) == ESP_OK;
    if (ok) ok = nvs_get_str(h, WIFI_KEY_PASS, pass, &b) == ESP_OK;
    nvs_close(h);
    return ok && ssid[0];
}

static void creds_save(const char *ssid, const char *pass)
{
    nvs_handle_t h;
    if (nvs_open(WIFI_NVS_NS, NVS_READWRITE, &h) != ESP_OK) return;
    nvs_set_str(h, WIFI_KEY_SSID, ssid);
    nvs_set_str(h, WIFI_KEY_PASS, pass);
    nvs_commit(h);
    nvs_close(h);
}

/* ---------------- MQTT ---------------- */
static void mqtt_publish(const char *topic, const char *data, int retain)
{
    if (!s_mqtt) return;
    esp_mqtt_client_publish(s_mqtt, topic, data, 0, 0, retain);
}

static const char *calib_key_value(const char *eid)
{
    static char buf[24];
    const calib_t *c = calib_get();
    if (strcmp(eid, "temperature_offset") == 0)  snprintf(buf, sizeof buf, "%.1f", c->temp_offset);
    else if (strcmp(eid, "humidity_multiply") == 0) snprintf(buf, sizeof buf, "%.2f", c->hum_mul);
    else if (strcmp(eid, "tvoc_multiply") == 0)  snprintf(buf, sizeof buf, "%.1f", c->tvoc_mul);
    else if (strcmp(eid, "tvoc_max") == 0)       snprintf(buf, sizeof buf, "%.0f", c->tvoc_max);
    else {
        float th;
        if (!led_threshold(eid, &th)) return NULL;
        snprintf(buf, sizeof buf, "%.0f", th);
    }
    return buf;
}

static void publish_number_state(const char *eid)
{
    const char *v = calib_key_value(eid);
    if (!v) return;
    char t[128];
    snprintf(t, sizeof t, "%s/number/daikin_%s/state", s_prefix, eid);
    mqtt_publish(t, v, 0);
}

void net_publish_sensor(const char *eid, float v, int decimals)
{
    char t[128], val[32];
    if (decimals <= 0) snprintf(val, sizeof val, "%d", (int)(v < 0 ? v - 0.5f : v + 0.5f));
    else               snprintf(val, sizeof val, "%.*f", decimals, v);
    snprintf(t, sizeof t, "%s/sensor/%s/state", s_prefix, eid);
    mqtt_publish(t, val, 0);
}

static void publish_status(const char *st)
{
    mqtt_publish(s_status_topic, st, 1);
}

static void publish_calib_states(void)
{
    publish_number_state("temperature_offset");
    publish_number_state("humidity_multiply");
    publish_number_state("tvoc_multiply");
    publish_number_state("tvoc_max");
}

/* 灯光相关：总开关 / 三路灯 / 状态灯 + 三个阈值。
 * state 用 retain=1 覆盖掉 broker 里旧 ESPHome 遗留的值，否则网页上会
 * 一直显示一套“点了没反应”的假开关。 */
static void publish_switch_state(const char *eid, bool on)
{
    char t[128];
    snprintf(t, sizeof t, "%s/switch/daikin_%s/state", s_prefix, eid);
    mqtt_publish(t, on ? "ON" : "OFF", 1);
}

static void publish_led_states(void)
{
    static const char *const ids[] = {
        "led_indicator", "led_co2", "led_pm25", "led_tvoc", "led_status",
    };
    for (size_t i = 0; i < sizeof ids / sizeof ids[0]; i++) {
        bool on;
        if (led_switch_state(ids[i], &on)) publish_switch_state(ids[i], on);
    }
    publish_number_state("threshold_co2");
    publish_number_state("threshold_pm2_5");
    publish_number_state("threshold_tvoc");
}

static void handle_command(const char *topic, int tlen, const char *data, int dlen)
{
    if (tlen <= 0 || tlen >= 128 || dlen <= 0 || dlen >= 24) return;

    char t[128], val[24];
    memcpy(t, topic, (size_t)tlen); t[tlen] = 0;
    memcpy(val, data, (size_t)dlen); val[dlen] = 0;

    /* switch 命令：<prefix>/switch/daikin_led_xxx/command，payload ON/OFF */
    char *sp = strstr(t, "/switch/");
    if (sp) {
        char *seid = sp + strlen("/switch/");
        char *ss = strchr(seid, '/');
        if (!ss || strcmp(ss, "/command") != 0) return;
        *ss = 0;
        if (strncmp(seid, "daikin_", 7) == 0) seid += 7;
        bool on = strcasecmp(val, "ON") == 0 || strcmp(val, "1") == 0 || strcasecmp(val, "true") == 0;
        bool off = strcasecmp(val, "OFF") == 0 || strcmp(val, "0") == 0 || strcasecmp(val, "false") == 0;
        if (!on && !off) {
            ESP_LOGW(TAG, "reject switch %s = '%s'", seid, val);
            return;
        }
        if (!led_set_switch(seid, on)) ESP_LOGW(TAG, "unknown switch %s", seid);
        return;  /* led_set_switch 会通过回调把新状态发回去 */
    }

    char *p = strstr(t, "/number/");
    if (!p) return;
    char *eid = p + strlen("/number/");
    char *slash = strchr(eid, '/');
    if (!slash || strcmp(slash, "/command") != 0) return;
    *slash = 0;
    if (strncmp(eid, "daikin_", 7) == 0) eid += 7;

    char *end = NULL;
    float v = strtof(val, &end);
    /* "nan"/"inf"/乱码写进 NVS 会让温湿度整条链路变成 NaN，先挡掉；
     * "abc" 这种 strtof 返回 0 的也要挡（否则会被 clamp 成最小值写进 NVS）。 */
    if (end == val || (*end != 0 && *end != ' ' && *end != '\t' && *end != '\r' && *end != '\n') ||
        !isfinite(v)) {
        ESP_LOGW(TAG, "reject %s = '%s'", eid, val);
        return;
    }
    if (led_set_threshold(eid, v)) {
        publish_number_state(eid);
        return;
    }
    if (calib_set(eid, v) == 0) publish_number_state(eid);
}

/* ESPHome 的 button 走 <prefix>/button/<obj>/press（网关就是这么发的）：
 * 网页上的「CO2 校准」「重启」两个按钮原来会发到这里，v1 不实现就等于点了没反应。 */
static void handle_button(const char *topic, int tlen)
{
    if (tlen <= 0 || tlen >= 128) return;
    char t[128];
    memcpy(t, topic, (size_t)tlen); t[tlen] = 0;

    if (strstr(t, "/button/daikin_co2_calibration/press")) {
        bool ok = daikin_sensors_calibrate_co2(400);
        ESP_LOGW(TAG, "CO2 calibration (400ppm) -> %s", ok ? "ok" : "failed");
    } else if (strstr(t, "/button/daikin_restart/press")) {
        ESP_LOGW(TAG, "restart requested over MQTT");
        vTaskDelay(pdMS_TO_TICKS(200));
        esp_restart();
    }
}

static void mqtt_event(void *arg, esp_event_base_t base, int32_t id, void *data)
{
    (void)arg; (void)base;
    esp_mqtt_event_handle_t ev = (esp_mqtt_event_handle_t)data;

    switch ((esp_mqtt_event_id_t)id) {
    case MQTT_EVENT_CONNECTED: {
        ESP_LOGI(TAG, "mqtt connected (heap free %u, min %u)",
                 (unsigned)esp_get_free_heap_size(),
                 (unsigned)esp_get_minimum_free_heap_size());
        s_mqtt_up = true;
        publish_status("online");
        char t[128];
        snprintf(t, sizeof t, "%s/number/+/command", s_prefix);
        esp_mqtt_client_subscribe(s_mqtt, t, 1);
        snprintf(t, sizeof t, "%s/switch/+/command", s_prefix);
        esp_mqtt_client_subscribe(s_mqtt, t, 1);
        snprintf(t, sizeof t, "%s/button/+/press", s_prefix);
        esp_mqtt_client_subscribe(s_mqtt, t, 1);
        publish_calib_states();
        publish_led_states();
        break;
    }
    case MQTT_EVENT_DISCONNECTED:
        ESP_LOGW(TAG, "mqtt disconnected");
        s_mqtt_up = false;
        break;
    case MQTT_EVENT_DATA:
        /* ev->topic 不保证以 NUL 结尾，两个 handler 内部各自按 topic_len 拷贝后再解析 */
        if (!ev->topic) break;
        /* ★保留消息（retain=1）是 broker 在订阅时重放的历史命令，不是新指令。
         * 一旦有人误把 button/daikin_restart/press 发成 retained，设备每次连上
         * MQTT 都会重启，OTA 也传不完；number 命令同理会在每次重连时把校准改回去。
         * 命令按定义是一次性事件，重放一律忽略。 */
        if (ev->retain) {
            ESP_LOGW(TAG, "ignore retained command (%.*s)", ev->topic_len, ev->topic);
            break;
        }
        handle_button(ev->topic, ev->topic_len);
        if (ev->data) handle_command(ev->topic, ev->topic_len, ev->data, ev->data_len);
        break;
    default:
        break;
    }
}

static void mqtt_start(void)
{
    if (s_mqtt) {
        esp_mqtt_client_reconnect(s_mqtt);
        return;
    }
    esp_mqtt_client_config_t cfg = {0};
    cfg.broker.address.uri = MQTT_URI;
    cfg.credentials.username = MQTT_USERNAME;
    cfg.credentials.authentication.password = MQTT_PASSWORD;
    cfg.session.keepalive = 30;
    cfg.session.last_will.topic = s_status_topic;
    cfg.session.last_will.msg = "offline";
    cfg.session.last_will.msg_len = 7;
    cfg.session.last_will.qos = 1;
    cfg.session.last_will.retain = 1;

    s_mqtt = esp_mqtt_client_init(&cfg);
    if (!s_mqtt) {
        ESP_LOGE(TAG, "mqtt init failed");
        return;
    }
    esp_mqtt_client_register_event(s_mqtt, ESP_EVENT_ANY_ID, mqtt_event, NULL);
    esp_mqtt_client_start(s_mqtt);
    ESP_LOGI(TAG, "mqtt start -> %s", MQTT_URI);
}

/* ---------------- AP 配网 ---------------- */
static void ap_start(void)
{
    if (s_ap_on) return;
    http_server_start();        /* 没有 httpd 就没有配网页 */
    wifi_config_t ap = {0};
    strncpy((char *)ap.ap.ssid, AP_SSID, sizeof ap.ap.ssid - 1);
    ap.ap.ssid_len = strlen(AP_SSID);
    ap.ap.channel = 6;
    ap.ap.max_connection = 2;
    ap.ap.authmode = WIFI_AUTH_OPEN;
    if (s_wifi_started) esp_wifi_set_mode(WIFI_MODE_APSTA);
    esp_err_t err = esp_wifi_set_config(WIFI_IF_AP, &ap);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "ap config: %s", esp_err_to_name(err));
        return;
    }
    s_ap_on = true;
    ESP_LOGW(TAG, "AP '%s' up (open) — 浏览器打开 192.168.4.1 配网", AP_SSID);
}

/* ---------------- WiFi 事件 ---------------- */
/* ★重连不能在事件回调里 vTaskDelay：这个回调跑在默认事件循环任务上，
 * 阻塞它会把 IP_EVENT / MQTT 事件一起卡住。改成一次性定时器触发。 */
static void reconnect_cb(void *arg)
{
    (void)arg;
    esp_wifi_connect();
}

static void wifi_event(void *arg, esp_event_base_t base, int32_t id, void *data)
{
    (void)arg;
    if (base == WIFI_EVENT && id == WIFI_EVENT_STA_START) {
        esp_wifi_connect();
    } else if (base == WIFI_EVENT && id == WIFI_EVENT_STA_DISCONNECTED) {
        s_have_ip = false;
        s_fail_count++;
        /* 原因码是排查"连不上"的唯一线索：
         * 201 NO_AP_FOUND（压根没扫到/2.4G 没开） 202 AUTH_FAIL（密码错）
         * 15 4WAY_TIMEOUT（多半是 WPA3/混合模式） 205 CONNECTION_FAIL */
        {
            const wifi_event_sta_disconnected_t *d = (const wifi_event_sta_disconnected_t *)data;
            ESP_LOGW(TAG, "wifi drop reason=%d (201=no ap, 202=auth fail, 15=4way timeout)",
                     d ? d->reason : -1);
        }
        if (s_fail_count >= 3) {          /* 连续 3 次（约 3 秒）连不上就开配网热点；ap_start 自身幂等 */
            ESP_LOGW(TAG, "wifi fail x%d -> opening setup AP", s_fail_count);
            ap_start();
        }
        if (!esp_timer_is_active(s_reconn_timer)) {
            esp_timer_start_once(s_reconn_timer, 1000 * 1000);
        }
    } else if (base == IP_EVENT && id == IP_EVENT_STA_GOT_IP) {
        ip_event_got_ip_t *e = (ip_event_got_ip_t *)data;
        snprintf(s_ip, sizeof s_ip, IPSTR, IP2STR(&e->ip_info.ip));
        s_have_ip = true;
        s_fail_count = 0;
        ESP_LOGI(TAG, "got ip %s", s_ip);
        http_server_start();      /* 开机时没堆起不来，这里补一次（幂等） */
        mqtt_start();
    }
}

/* ---------------- HTTP：配网 / 状态 / OTA ---------------- */
static int url_decode(char *dst, size_t dlen, const char *src)
{
    size_t o = 0;
    while (*src && o + 1 < dlen) {
        if (*src == '%' && src[1] && src[2]) {
            char h[3] = {src[1], src[2], 0};
            dst[o++] = (char)strtol(h, NULL, 16);
            src += 3;
        } else if (*src == '+') {
            dst[o++] = ' ';
            src++;
        } else {
            dst[o++] = *src++;
        }
    }
    dst[o] = 0;
    return (int)o;
}

/** HTML 转义（SSID 里可能有 & < > "，直接拼进页面会坏版/能注入） */
static void html_escape(char *dst, size_t dlen, const char *src)
{
    size_t o = 0;
    for (; *src && o + 6 < dlen; src++) {
        switch (*src) {
        case '&':  o += (size_t)snprintf(dst + o, dlen - o, "&amp;"); break;
        case '<':  o += (size_t)snprintf(dst + o, dlen - o, "&lt;");  break;
        case '>':  o += (size_t)snprintf(dst + o, dlen - o, "&gt;");  break;
        case '"':  o += (size_t)snprintf(dst + o, dlen - o, "&quot;"); break;
        case '\'': o += (size_t)snprintf(dst + o, dlen - o, "&#39;"); break;
        default:   dst[o++] = *src; break;
        }
    }
    dst[o] = 0;
}

/** 扫描并生成 <option> 列表；加密方式和信道直接打在选项里，方便判断连不上的原因 */
static int wifi_scan_options(char *out, size_t n)
{
    out[0] = 0;
    wifi_scan_config_t sc = {0};
    if (esp_wifi_scan_start(&sc, true) != ESP_OK) return 0;
    uint16_t num = 8;
    wifi_ap_record_t recs[8];
    if (esp_wifi_scan_get_ap_records(&num, recs) != ESP_OK) return 0;
    size_t o = 0;
    int shown = 0;
    for (int i = 0; i < num && shown < 8; i++) {
        if (recs[i].ssid[0] == 0) continue;
        char e[100];
        html_escape(e, sizeof e, (const char *)recs[i].ssid);
        const char *sec = recs[i].authmode == WIFI_AUTH_OPEN       ? "开放" :
                          recs[i].authmode == WIFI_AUTH_WPA3_PSK   ? "WPA3" :
                          recs[i].authmode >= WIFI_AUTH_WPA2_PSK   ? "WPA2" :
                                                                     "其他加密";
        int w = snprintf(out + o, n - o,
                         "<option value=\"%s\">%s — %d dBm ch%d %s</option>",
                         e, e, recs[i].rssi, recs[i].primary, sec);
        if (w < 0 || (size_t)w >= n - o) break;
        o += (size_t)w;
        shown++;
    }
    return shown;
}

static esp_err_t root_get(httpd_req_t *req)
{
    char *page = malloc(5000);
    char *opts = malloc(1200);
    if (!page || !opts) { free(page); free(opts); return ESP_FAIL; }
    char ssid[33] = "-";
    char pass[65] = "";               /* 只用来判断有没有密码，不显示 */
    char ssid_e[160];
    creds_load(ssid, sizeof ssid, pass, sizeof pass);
    html_escape(ssid_e, sizeof ssid_e, ssid);
    wifi_scan_options(opts, 1200);
    snprintf(page, 5000,
        "<!doctype html><meta charset=utf-8><meta name=viewport content='width=device-width'>"
        "<title>AirDeck 传感器</title>"
        "<style>body{font:15px -apple-system,sans-serif;background:#0A0F13;color:#EDF4F7;padding:20px;line-height:1.6}"
        "code{background:#16222A;padding:2px 5px;border-radius:4px}"
        "input{width:100%%;padding:9px;margin:4px 0 12px;border-radius:8px;border:1px solid #2a3a44;background:#121A1F;color:#fff}"
        "button{padding:10px 16px;border-radius:8px;border:0;background:#5FD3A6;color:#0A0F13;font-weight:600}</style>"
        "<h2>AirDeck 传感器</h2>"
        "<p>固件 %s · WiFi <b>%s</b> · IP <b>%s</b> · MQTT <b>%s</b></p>"
        "<h3>换 WiFi</h3>"
        "<p>当前保存的：<b>%s</b></p>"
        "<form method=post action=/wifi>"
        "<label>选择 WiFi（现场扫描）</label><select name=ssid>%s</select>"
        "<label>或者手打（上面没有时）</label><input name=ssid_manual placeholder='区分大小写'>"
        "<label>密码</label><input name=pass type=password placeholder='%s'>"
        "<button type=submit>保存并重启</button></form>"
        "<h3>设备 ID（MQTT 前缀）</h3>"
        "<p>NAS 靠这个 ID 区分每台传感器。同一 NAS 下每台必须不同，"
        "例如 <code>airdeck-bedroom</code>、<code>airdeck-living</code>；"
        "显示名称（客厅/主卧）在网页设置里改。</p>"
        "<form method=post action=/id><label>设备 ID</label>"
        "<input name=devid value='%s' maxlength=24 placeholder='airdeck-bedroom'>"
        "<button type=submit>保存并重启</button></form>"
        "<h3>升级固件</h3>"
        "<p>Mac 上执行：</p><p><code>curl --data-binary @t3pro_hybrid.bin -H 'Expect:' http://%s/ota</code></p>"
        "<p><a style=color:#5FD3A6 href=/status>状态 JSON</a></p>",
        FW_VERSION, ssid_e, s_ip, net_mqtt_ok() ? "已连接" : "未连接",
        ssid_e, opts, pass[0] ? "已保存，留空则不改" : "无密码/开放网络",
        s_prefix, s_ip);
    httpd_resp_set_type(req, "text/html; charset=utf-8");
    esp_err_t r = httpd_resp_send(req, page, HTTPD_RESP_USE_STRLEN);
    free(opts);
    free(page);
    return r;
}

static esp_err_t wifi_post(httpd_req_t *req)
{
    /* ★一次 httpd_req_recv 可能只收到一部分 body（表单会被 URL 编码放大），
     * 只读一次会把密码截断，存进去的凭据永远是错的。循环读到 content_len。 */
    char body[768];       /* URL 编码会把一个标点放大成 3 字节：%XX */
    int total = 0;
    int timeouts = 0;       /* 超时不能无限 continue：httpd 是单任务，卡在这里
                             * 整个网页/OTA 就都挂了，只能断电恢复 */
    while (total < (int)sizeof body - 1) {
        int len = httpd_req_recv(req, body + total, sizeof body - 1 - total);
        if (len == HTTPD_SOCK_ERR_TIMEOUT) {
            if (++timeouts > 4) {
                ESP_LOGW(TAG, "wifi form: recv stalled, drop");
                return httpd_resp_send_err(req, HTTPD_408_REQ_TIMEOUT, "recv timeout");
            }
            continue;
        }
        if (len <= 0) break;
        timeouts = 0;
        total += len;
        if (total >= req->content_len) break;
    }
    if (total <= 0) return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "no body");
    body[total] = 0;
    if (total < req->content_len) {
        ESP_LOGW(TAG, "form body truncated (%d/%d)", total, req->content_len);
        return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "body too long");
    }

    char raw_ssid[256] = "", raw_pass[256] = "", ssid[64] = "", pass[96] = "";
    char *p = strstr(body, "ssid=");
    if (p) {
        p += 5;
        char *amp = strchr(p, '&');
        if (amp) *amp = 0;
        strncpy(raw_ssid, p, sizeof raw_ssid - 1);
    }
    p = strstr(body, "pass=");
    if (p) {
        p += 5;
        char *amp = strchr(p, '&');
        if (amp) *amp = 0;
        strncpy(raw_pass, p, sizeof raw_pass - 1);
    }
    url_decode(ssid, sizeof ssid, raw_ssid);
    url_decode(pass, sizeof pass, raw_pass);

    /* 扫描列表里没有时用手打的名字覆盖 */
    char raw_manual[160] = "", manual[64] = "";
    p = strstr(body, "ssid_manual=");
    if (p) {
        p += 12;
        char *amp = strchr(p, '&');
        if (amp) *amp = 0;
        strncpy(raw_manual, p, sizeof raw_manual - 1);
    }
    url_decode(manual, sizeof manual, raw_manual);
    if (manual[0]) strncpy(ssid, manual, sizeof ssid - 1);

    if (!ssid[0]) return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "ssid empty");
    if (strlen(ssid) > 32 || strlen(pass) > 64) {
        return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "ssid/pass too long");
    }

    /* 密码框不再回显（页面里能读到 WiFi 密码），留空 = 沿用旧密码。
     * 只有 SSID 也变了、密码还空着，才当成开放网络处理。 */
    if (!pass[0]) {
        char old_ssid[33] = "", old_pass[65] = "";
        if (creds_load(old_ssid, sizeof old_ssid, old_pass, sizeof old_pass) &&
            strcmp(old_ssid, ssid) == 0) {
            strncpy(pass, old_pass, sizeof pass - 1);
        }
    }

    creds_save(ssid, pass);
    httpd_resp_set_type(req, "text/html; charset=utf-8");
    httpd_resp_sendstr(req, "<meta charset=utf-8><body style='background:#0A0F13;color:#EDF4F7;font:15px sans-serif;padding:24px'>已保存，正在重启…");
    ESP_LOGW(TAG, "wifi creds saved: ssid='%s' len=%d pass_len=%d -> restart",
             ssid, (int)strlen(ssid), (int)strlen(pass));
    vTaskDelay(pdMS_TO_TICKS(600));
    esp_restart();
    return ESP_OK;
}

static esp_err_t id_post(httpd_req_t *req)
{
    char body[256];
    int total = 0;
    while (total < (int)sizeof body - 1) {
        int len = httpd_req_recv(req, body + total, sizeof body - 1 - total);
        if (len <= 0) break;
        total += len;
        if (total >= req->content_len) break;
    }
    if (total <= 0) return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "no body");
    body[total] = 0;

    char raw[128] = "", id[64] = "";
    char *p = strstr(body, "devid=");
    if (p) {
        p += 6;
        char *amp = strchr(p, '&');
        if (amp) *amp = 0;
        strncpy(raw, p, sizeof raw - 1);
    }
    url_decode(id, sizeof id, raw);

    /* 去首尾空白后再校验 */
    char *s = id;
    while (*s == ' ' || *s == '\t') s++;
    size_t n = strlen(s);
    while (n && (s[n - 1] == ' ' || s[n - 1] == '\t')) s[--n] = 0;

    if (!prefix_valid(s)) {
        return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST,
                                   "设备 ID 只能用 a-z 0-9 - _，长度 1~24");
    }
    httpd_resp_set_type(req, "text/html; charset=utf-8");
    if (strcmp(s, s_prefix) == 0) {
        return httpd_resp_sendstr(req,
            "<meta charset=utf-8><body style='background:#0A0F13;color:#EDF4F7;"
            "font:15px sans-serif;padding:24px'>设备 ID 没有变化。<p>"
            "<a style=color:#5FD3A6 href=/>返回</a>");
    }
    prefix_save(s);
    httpd_resp_sendstr(req,
        "<meta charset=utf-8><body style='background:#0A0F13;color:#EDF4F7;"
        "font:15px sans-serif;padding:24px'>设备 ID 已保存，正在重启…");
    ESP_LOGW(TAG, "device id -> '%s', restart", s);
    vTaskDelay(pdMS_TO_TICKS(600));
    esp_restart();
    return ESP_OK;
}

static esp_err_t status_get(httpd_req_t *req)
{
    char buf[768], led[256];
    const calib_t *c = calib_get();
    led_debug(led, sizeof led);
    snprintf(buf, sizeof buf,
             "{\"fw\":\"%s\",\"id\":\"%s\",\"ip\":\"%s\",\"wifi\":%s,\"mqtt\":%s,\"rssi\":%d,"
             "\"part\":\"%s\",\"heap\":%u,\"heap_min\":%u,"
             "\"temp_offset\":%.1f,\"hum_multiply\":%.2f,\"tvoc_multiply\":%.1f,\"tvoc_max\":%.0f,"
             "%s}",
             FW_VERSION, s_prefix, s_ip, s_have_ip ? "true" : "false",
             net_mqtt_ok() ? "true" : "false", net_rssi(),
             esp_ota_get_running_partition()->label,
             (unsigned)esp_get_free_heap_size(), (unsigned)esp_get_minimum_free_heap_size(),
             c->temp_offset, c->hum_mul, c->tvoc_mul, c->tvoc_max, led);
    httpd_resp_set_type(req, "application/json");
    return httpd_resp_send(req, buf, HTTPD_RESP_USE_STRLEN);
}

static esp_err_t ota_post(httpd_req_t *req)
{
    if (req->content_len <= 0) {
        return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "need Content-Length");
    }

    const esp_partition_t *part = esp_ota_get_next_update_partition(NULL);
    if (!part) return httpd_resp_send_err(req, HTTPD_500_INTERNAL_SERVER_ERROR, "no ota slot");

    if ((size_t)req->content_len > part->size) {
        ESP_LOGE(TAG, "OTA rejected: %d bytes > slot %s (%u)",
                 req->content_len, part->label, (unsigned)part->size);
        return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "image too large");
    }

    ESP_LOGW(TAG, "OTA start: %d bytes -> %s (running %s)", req->content_len, part->label,
             esp_ota_get_running_partition()->label);

    esp_ota_handle_t hota = 0;
    esp_err_t err = esp_ota_begin(part, OTA_WITH_SEQUENTIAL_WRITES, &hota);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "ota_begin: %s", esp_err_to_name(err));
        return httpd_resp_send_err(req, HTTPD_500_INTERNAL_SERVER_ERROR, "ota_begin");
    }

    char buf[2048];
    int remaining = req->content_len;
    int timeouts = 0;                     /* 连续超时上限，防止客户端卡住时死循环 */
    while (remaining > 0) {
        int want = remaining < (int)sizeof buf ? remaining : (int)sizeof buf;
        int got = httpd_req_recv(req, buf, want);
        if (got == HTTPD_SOCK_ERR_TIMEOUT) {
            if (++timeouts > 10) {
                ESP_LOGE(TAG, "recv stalled, abort");
                esp_ota_abort(hota);
                return httpd_resp_send_err(req, HTTPD_408_REQ_TIMEOUT, "recv timeout");
            }
            continue;
        }
        if (got <= 0) {
            ESP_LOGE(TAG, "recv failed (%d)", got);
            esp_ota_abort(hota);
            return httpd_resp_send_err(req, HTTPD_500_INTERNAL_SERVER_ERROR, "recv");
        }
        timeouts = 0;
        err = esp_ota_write(hota, buf, got);
        if (err != ESP_OK) {
            ESP_LOGE(TAG, "ota_write: %s", esp_err_to_name(err));
            esp_ota_abort(hota);
            return httpd_resp_send_err(req, HTTPD_500_INTERNAL_SERVER_ERROR, "write");
        }
        remaining -= got;
    }

    err = esp_ota_end(hota);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "ota_end: %s", esp_err_to_name(err));
        return httpd_resp_send_err(req, HTTPD_500_INTERNAL_SERVER_ERROR, "image invalid");
    }

    /* 最后一道保险：确认写进去的是同一个工程的固件（防止误传 ESPHome/别的 bin）。
     * 校验不过就停在原地，boot 分区不动，设备继续跑当前版本。 */
    {
        esp_app_desc_t cur, neu;
        if (esp_ota_get_partition_description(esp_ota_get_running_partition(), &cur) != ESP_OK ||
            esp_ota_get_partition_description(part, &neu) != ESP_OK) {
            /* 读不到描述就别放行：这道保险要么确认是对的，要么不放（fail-closed） */
            ESP_LOGE(TAG, "reject image: cannot read app description");
            return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "no app description");
        }
        if (strncmp(cur.project_name, neu.project_name, sizeof(cur.project_name)) != 0) {
            ESP_LOGE(TAG, "reject image: project '%s' != running '%s'",
                     neu.project_name, cur.project_name);
            return httpd_resp_send_err(req, HTTPD_400_BAD_REQUEST, "wrong project");
        }
        ESP_LOGI(TAG, "image ok: %s %s", neu.project_name, neu.version);
    }

    err = esp_ota_set_boot_partition(part);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "set_boot: %s", esp_err_to_name(err));
        return httpd_resp_send_err(req, HTTPD_500_INTERNAL_SERVER_ERROR, "set_boot");
    }

    ESP_LOGW(TAG, "OTA ok, restarting...");
    httpd_resp_set_type(req, "text/plain");
    httpd_resp_sendstr(req, "ok, rebooting");
    vTaskDelay(pdMS_TO_TICKS(800));
    esp_restart();
    return ESP_OK;
}

/* 幂等：开机时如果没堆导致 httpd 起不来，WiFi 拿到 IP 后再试一次
 * （那时 BLE/WiFi 的临时分配已经释放）。没有 httpd 就没有 OTA 入口。 */
static void http_server_start(void)
{
    if (s_httpd) return;

    httpd_config_t cfg = HTTPD_DEFAULT_CONFIG();
    cfg.server_port = HTTP_PORT;
    cfg.stack_size = 8192;
    cfg.max_uri_handlers = 8;
    cfg.lru_purge_enable = true;

    if (httpd_start(&s_httpd, &cfg) != ESP_OK) {
        ESP_LOGE(TAG, "httpd start failed — 拿到 IP 后会重试");
        s_httpd = NULL;
        return;
    }
    httpd_uri_t root = {.uri = "/", .method = HTTP_GET, .handler = root_get};
    httpd_uri_t wifi = {.uri = "/wifi", .method = HTTP_POST, .handler = wifi_post};
    httpd_uri_t status = {.uri = "/status", .method = HTTP_GET, .handler = status_get};
    httpd_uri_t devid = {.uri = "/id", .method = HTTP_POST, .handler = id_post};
    httpd_uri_t ota = {.uri = "/ota", .method = HTTP_POST, .handler = ota_post};
    httpd_register_uri_handler(s_httpd, &root);
    httpd_register_uri_handler(s_httpd, &wifi);
    httpd_register_uri_handler(s_httpd, &status);
    httpd_register_uri_handler(s_httpd, &devid);
    httpd_register_uri_handler(s_httpd, &ota);
    ESP_LOGI(TAG, "httpd on :%d", HTTP_PORT);
}

/* ---------------- 对外状态 ---------------- */
bool net_wifi_ok(void) { return s_have_ip; }
bool net_mqtt_ok(void) { return s_mqtt_up; }
const char *net_ip(void) { return s_ip; }

int net_rssi(void)
{
    wifi_ap_record_t ap;
    if (!s_have_ip || esp_wifi_sta_get_ap_info(&ap) != ESP_OK) return 0;
    return ap.rssi;
}

/* ---------------- 启动 ---------------- */
void net_start(void)
{
    /* 先读设备 ID：MQTT topic、LWT、配网页都要用 */
    prefix_load();

    /* 灯的状态变化（阈值触发/手动测试）要即时回到 MQTT */
    led_set_publisher(publish_switch_state);

    /* 这一整段都不再 ESP_ERROR_CHECK：任何一步失败（尤其是堆不够）都只降级为
     * "没有 WiFi/OTA、蓝牙照常"，绝不让设备进入启动复位循环。 */
    esp_err_t err = esp_netif_init();
    if (err == ESP_OK) err = esp_event_loop_create_default();
    if (err != ESP_OK && err != ESP_ERR_INVALID_STATE) {
        ESP_LOGE(TAG, "netif/event init failed: %s — 无 WiFi", esp_err_to_name(err));
        return;
    }
    if (!esp_netif_create_default_wifi_sta() || !esp_netif_create_default_wifi_ap()) {
        ESP_LOGE(TAG, "netif create failed — 无 WiFi");
        return;
    }

    const esp_timer_create_args_t targs = {
        .callback = reconnect_cb,
        .name = "wifi_reconn",
    };
    if (esp_timer_create(&targs, &s_reconn_timer) != ESP_OK) {
        ESP_LOGE(TAG, "timer create failed — 无 WiFi");
        return;
    }

    wifi_init_config_t ic = WIFI_INIT_CONFIG_DEFAULT();
    /* ★这里不能 ESP_ERROR_CHECK：BLE 已经占了一大块堆，万一 WiFi 初始化时
     * 内存不够，abort 会变成启动即复位（还得拆机救）。失败就只降级成"没有
     * WiFi/OTA、蓝牙照常"，串口留一条明确日志。 */
    esp_err_t werr = esp_wifi_init(&ic);
    if (werr != ESP_OK) {
        ESP_LOGE(TAG, "wifi init failed (%s) — 蓝牙/MiBeacon 继续，WiFi/OTA 不可用",
                 esp_err_to_name(werr));
        return;
    }
    err = esp_event_handler_instance_register(WIFI_EVENT, ESP_EVENT_ANY_ID,
                                              wifi_event, NULL, NULL);
    if (err == ESP_OK)
        err = esp_event_handler_instance_register(IP_EVENT, IP_EVENT_STA_GOT_IP,
                                                  wifi_event, NULL, NULL);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "event handler register failed: %s — 无 WiFi", esp_err_to_name(err));
        return;
    }

    http_server_start();

    char ssid[33] = "", pass[65] = "";
    if (!creds_load(ssid, sizeof ssid, pass, sizeof pass)) {
        ESP_LOGW(TAG, "no wifi creds -> AP setup mode");
        wifi_config_t ap = {0};
        strncpy((char *)ap.ap.ssid, AP_SSID, sizeof ap.ap.ssid - 1);
        ap.ap.ssid_len = strlen(AP_SSID);
        ap.ap.channel = 6;
        ap.ap.max_connection = 2;
        ap.ap.authmode = WIFI_AUTH_OPEN;
        esp_wifi_set_mode(WIFI_MODE_AP);
        esp_wifi_set_config(WIFI_IF_AP, &ap);
        err = esp_wifi_start();
        if (err != ESP_OK) {
            ESP_LOGE(TAG, "wifi start (AP) failed: %s", esp_err_to_name(err));
            return;
        }
        s_wifi_started = true;
        s_ap_on = true;
        ESP_LOGW(TAG, "connect to '%s' and open http://192.168.4.1", AP_SSID);
        return;
    }

    wifi_config_t cfg = {0};
    /* 32 字节的 SSID 合法（IDF 允许不带结尾 0），用 strncpy(...,-1) 会截成 31
     * 字节，这种路由器名就永远连不上。密码 64 字节同理按实际长度拷贝。 */
    size_t sl = strlen(ssid), pl = strlen(pass);
    if (sl > sizeof cfg.sta.ssid) sl = sizeof cfg.sta.ssid;
    if (pl > sizeof cfg.sta.password) pl = sizeof cfg.sta.password;
    memcpy(cfg.sta.ssid, ssid, sl);
    memcpy(cfg.sta.password, pass, pl);
    cfg.sta.threshold.authmode = WIFI_AUTH_OPEN;
    cfg.sta.pmf_cfg.capable = true;

    esp_wifi_set_mode(WIFI_MODE_STA);
    esp_wifi_set_config(WIFI_IF_STA, &cfg);
    err = esp_wifi_start();
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "wifi start (STA) failed: %s", esp_err_to_name(err));
        return;
    }
    s_wifi_started = true;
    esp_wifi_set_ps(WIFI_PS_MIN_MODEM);     /* 省电也降温，蓝牙侧更稳 */
    ESP_LOGI(TAG, "wifi start, ssid '%s'", ssid);
}
