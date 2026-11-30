/**
 * @file led.c
 * @brief 指示灯控制：总开关 + 三路阈值自动点亮 + 手动测试。
 *
 * 原 ESPHome yaml 里的逻辑（binary_sensor: co2lambda / pm25lambda /
 * tvocch2olambda）全部搬到这里：总开关打开后，读数超过各自阈值对应的
 * 灯就亮。阈值和总开关存 NVS（原 yaml 是 restore_value / restore_default_off，
 * 这里默认打开总开关，刷完就能直接用）。
 */
#include "led.h"

#include <math.h>
#include <stdint.h>
#include <string.h>

#include "driver/gpio.h"
#include "esp_log.h"
#include "esp_timer.h"
#include "nvs.h"

#define TAG          "led"
#define LED_NVS_NS   "t3led"

#define PIN_CO2      4    /* 原 yaml: switch co2led    pin 4  */
#define PIN_PM25     33   /* 原 yaml: switch pm25led   pin 33 */
#define PIN_TVOC     32   /* 原 yaml: switch tvocch2oled pin 32 */
#define PIN_STATUS   25   /* 原 yaml: status_led       pin 25 */

/* 手动测试（网页里的“灯光测试”）保持时间 */
#define MANUAL_HOLD_US (60LL * 1000 * 1000)

enum { IDX_CO2 = 0, IDX_PM25 = 1, IDX_TVOC = 2, IDX_N = 3 };

static const char *const LED_ID[IDX_N]  = { "led_co2", "led_pm25", "led_tvoc" };
static const char *const TH_ID[IDX_N]   = { "threshold_co2", "threshold_pm2_5", "threshold_tvoc" };
static const int         LED_PIN[IDX_N] = { PIN_CO2, PIN_PM25, PIN_TVOC };

/* 阈值的允许范围（跟网页滑块一致，防止误发一个离谱的值把灯永久点亮） */
static const float TH_MIN[IDX_N] = { 400.0f, 0.0f, 0.0f };
static const float TH_MAX[IDX_N] = { 5000.0f, 200.0f, 20000.0f };

typedef struct {
    bool  ind;                  /* 灯光总开关 */
    bool  status_on;            /* 状态灯（手动） */
    float th[IDX_N];            /* 点亮阈值 */
    float val[IDX_N];           /* 最近一次有效读数 */
    bool  valid[IDX_N];
    bool  out[IDX_N];           /* 当前实际输出 */
    int64_t hold_until[IDX_N];  /* 手动测试到期时间（esp_timer 微秒） */
    bool  hold_val[IDX_N];
} led_state_t;

static led_state_t s;
static led_pub_fn  s_pub;

/* ---------------- NVS ---------------- */

static void load(void)
{
    s.ind = true;                       /* 默认打开，原 yaml 是 RESTORE_DEFAULT_OFF */
    s.th[IDX_CO2]  = 1000.0f;
    s.th[IDX_PM25] = 50.0f;
    s.th[IDX_TVOC] = 1000.0f;

    nvs_handle_t h;
    if (nvs_open(LED_NVS_NS, NVS_READONLY, &h) != ESP_OK) return;
    uint8_t u8;
    if (nvs_get_u8(h, "ind", &u8) == ESP_OK) s.ind = u8 != 0;
    float th[IDX_N];
    size_t sz = sizeof th;
    if (nvs_get_blob(h, "th", th, &sz) == ESP_OK && sz == sizeof th) {
        for (int i = 0; i < IDX_N; i++) {
            if (isfinite(th[i]) && th[i] >= TH_MIN[i] && th[i] <= TH_MAX[i]) s.th[i] = th[i];
        }
    }
    nvs_close(h);
}

static void save(void)
{
    nvs_handle_t h;
    if (nvs_open(LED_NVS_NS, NVS_READWRITE, &h) != ESP_OK) {
        ESP_LOGW(TAG, "nvs open failed, settings not saved");
        return;
    }
    nvs_set_u8(h, "ind", s.ind ? 1 : 0);
    nvs_set_blob(h, "th", s.th, sizeof s.th);
    nvs_commit(h);
    nvs_close(h);
}

/* ---------------- 输出 ---------------- */

static void publish(const char *eid, bool on)
{
    if (s_pub) s_pub(eid, on);
}

static void apply(void)
{
    int64_t now = esp_timer_get_time();
    for (int i = 0; i < IDX_N; i++) {
        bool autoon = s.ind && s.valid[i] && s.val[i] > s.th[i];
        bool on = (now < s.hold_until[i]) ? s.hold_val[i] : autoon;
        if (on == s.out[i]) continue;
        s.out[i] = on;
        gpio_set_level(LED_PIN[i], on ? 1 : 0);
        publish(LED_ID[i], on);
        ESP_LOGI(TAG, "%s -> %s (val=%.0f th=%.0f ind=%d)",
                 LED_ID[i], on ? "ON" : "OFF",
                 (double)s.val[i], (double)s.th[i], (int)s.ind);
    }
    gpio_set_level(PIN_STATUS, s.status_on ? 1 : 0);
}

/* ---------------- 对外接口 ---------------- */

void led_init(void)
{
    gpio_config_t cfg = {
        .pin_bit_mask = (1ULL << PIN_CO2) | (1ULL << PIN_PM25) |
                        (1ULL << PIN_TVOC) | (1ULL << PIN_STATUS),
        .mode = GPIO_MODE_OUTPUT,
        .pull_up_en = GPIO_PULLUP_DISABLE,
        .pull_down_en = GPIO_PULLDOWN_DISABLE,
        .intr_type = GPIO_INTR_DISABLE,
    };
    gpio_config(&cfg);
    for (int i = 0; i < IDX_N; i++) gpio_set_level(LED_PIN[i], 0);
    gpio_set_level(PIN_STATUS, 0);

    load();
    memset(s.out, 0, sizeof s.out);
    memset(s.valid, 0, sizeof s.valid);
    memset(s.hold_until, 0, sizeof s.hold_until);
    ESP_LOGI(TAG, "led init: indicator=%d th co2=%.0f pm25=%.0f tvoc=%.0f",
             (int)s.ind, (double)s.th[IDX_CO2], (double)s.th[IDX_PM25],
             (double)s.th[IDX_TVOC]);
}

void led_set_publisher(led_pub_fn fn)
{
    s_pub = fn;
}

void led_update(float co2, bool co2_ok, float pm25, bool pm25_ok,
                float tvoc, bool tvoc_ok)
{
    float v[IDX_N] = { co2, pm25, tvoc };
    bool  ok[IDX_N] = { co2_ok, pm25_ok, tvoc_ok };
    for (int i = 0; i < IDX_N; i++) {
        if (!ok[i] || !isfinite(v[i])) continue;
        s.val[i] = v[i];
        s.valid[i] = true;
    }
    apply();
}

bool led_set_switch(const char *eid, bool on)
{
    if (strcmp(eid, "led_indicator") == 0) {
        s.ind = on;
        if (!on) memset(s.hold_until, 0, sizeof s.hold_until);  /* 总闸关掉，测试也一起停 */
        save();
        apply();
        publish("led_indicator", on);
        ESP_LOGI(TAG, "indicator %s", on ? "ON" : "OFF");
        return true;
    }
    if (strcmp(eid, "led_status") == 0) {
        s.status_on = on;
        apply();
        publish("led_status", on);
        return true;
    }
    for (int i = 0; i < IDX_N; i++) {
        if (strcmp(eid, LED_ID[i]) != 0) continue;
        s.hold_until[i] = esp_timer_get_time() + MANUAL_HOLD_US;
        s.hold_val[i] = on;
        apply();
        ESP_LOGI(TAG, "%s manual test %s (60s)", eid, on ? "ON" : "OFF");
        return true;
    }
    return false;
}

bool led_set_threshold(const char *eid, float v)
{
    if (!isfinite(v)) return false;
    for (int i = 0; i < IDX_N; i++) {
        if (strcmp(eid, TH_ID[i]) != 0) continue;
        if (v < TH_MIN[i]) v = TH_MIN[i];
        if (v > TH_MAX[i]) v = TH_MAX[i];
        s.th[i] = v;
        save();
        apply();
        ESP_LOGI(TAG, "%s = %.0f", eid, (double)v);
        return true;
    }
    return false;
}

bool led_switch_state(const char *eid, bool *on)
{
    if (!on) return false;
    if (strcmp(eid, "led_indicator") == 0) { *on = s.ind; return true; }
    if (strcmp(eid, "led_status") == 0)    { *on = s.status_on; return true; }
    for (int i = 0; i < IDX_N; i++) {
        if (strcmp(eid, LED_ID[i]) == 0) { *on = s.out[i]; return true; }
    }
    return false;
}

bool led_threshold(const char *eid, float *v)
{
    if (!v) return false;
    for (int i = 0; i < IDX_N; i++) {
        if (strcmp(eid, TH_ID[i]) == 0) { *v = s.th[i]; return true; }
    }
    return false;
}

void led_debug(char *buf, size_t n)
{
    int64_t now = esp_timer_get_time();
    int hold[IDX_N];
    for (int i = 0; i < IDX_N; i++)
        hold[i] = now < s.hold_until[i] ? (int)((s.hold_until[i] - now) / 1000000) : 0;
    snprintf(buf, n,
             "\"led_ind\":%d,\"led_out\":[%d,%d,%d],\"led_ok\":[%d,%d,%d],"
             "\"led_val\":[%.0f,%.0f,%.0f],\"led_th\":[%.0f,%.0f,%.0f],"
             "\"led_hold\":[%d,%d,%d]",
             (int)s.ind,
             (int)s.out[0], (int)s.out[1], (int)s.out[2],
             (int)s.valid[0], (int)s.valid[1], (int)s.valid[2],
             (double)s.val[0], (double)s.val[1], (double)s.val[2],
             (double)s.th[0], (double)s.th[1], (double)s.th[2],
             hold[0], hold[1], hold[2]);
}
