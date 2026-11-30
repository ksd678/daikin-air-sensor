/**
 * @file calib.c
 * @brief 校准系数：默认值 = 原 ESPHome yaml，存 NVS，可经 MQTT 修改。
 */
#include "calib.h"
#include "app_config.h"

#include <string.h>

#include "esp_log.h"
#include "nvs.h"
#include "nvs_flash.h"

static const char *TAG = "CALIB";

static calib_t s_c;
static bool s_loaded;

static void save_float(nvs_handle_t h, const char *key, float v)
{
    nvs_set_blob(h, key, &v, sizeof(v));
}

void calib_init(void)
{
    s_c.temp_offset = 6.0f;
    s_c.hum_mul     = 1.4f;
    s_c.tvoc_mul    = 3.0f;
    s_c.tvoc_max    = 10000.0f;

    nvs_handle_t h;
    if (nvs_open(CAL_NVS_NS, NVS_READONLY, &h) == ESP_OK) {
        float v;
        size_t len = sizeof(v);
        if (nvs_get_blob(h, "toff", &v, &len) == ESP_OK)  s_c.temp_offset = v;
        len = sizeof(v);
        if (nvs_get_blob(h, "hmul", &v, &len) == ESP_OK)  s_c.hum_mul = v;
        len = sizeof(v);
        if (nvs_get_blob(h, "tvmul", &v, &len) == ESP_OK) s_c.tvoc_mul = v;
        len = sizeof(v);
        if (nvs_get_blob(h, "tvmax", &v, &len) == ESP_OK) s_c.tvoc_max = v;
        nvs_close(h);
        ESP_LOGI(TAG, "loaded: toff=%.2f hmul=%.2f tvmul=%.2f tvmax=%.0f",
                 s_c.temp_offset, s_c.hum_mul, s_c.tvoc_mul, s_c.tvoc_max);
    } else {
        ESP_LOGI(TAG, "defaults: toff=%.2f hmul=%.2f tvmul=%.2f tvmax=%.0f",
                 s_c.temp_offset, s_c.hum_mul, s_c.tvoc_mul, s_c.tvoc_max);
    }
    s_loaded = true;
}

const calib_t *calib_get(void)
{
    if (!s_loaded) calib_init();
    return &s_c;
}

static float clampf(float v, float lo, float hi)
{
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

int calib_set(const char *key, float v)
{
    if (!s_loaded) calib_init();

    nvs_handle_t h;
    if (nvs_open(CAL_NVS_NS, NVS_READWRITE, &h) != ESP_OK) {
        ESP_LOGE(TAG, "nvs open failed");
        return -1;
    }

    int rc = 0;
    if (strcmp(key, "temperature_offset") == 0) {
        s_c.temp_offset = clampf(v, 0.0f, 20.0f);
        save_float(h, "toff", s_c.temp_offset);
    } else if (strcmp(key, "humidity_multiply") == 0) {
        s_c.hum_mul = clampf(v, 0.5f, 2.0f);
        save_float(h, "hmul", s_c.hum_mul);
    } else if (strcmp(key, "tvoc_multiply") == 0) {
        s_c.tvoc_mul = clampf(v, 0.5f, 10.0f);
        save_float(h, "tvmul", s_c.tvoc_mul);
    } else if (strcmp(key, "tvoc_max") == 0) {
        s_c.tvoc_max = clampf(v, 1000.0f, 60000.0f);
        save_float(h, "tvmax", s_c.tvoc_max);
    } else {
        rc = -1;
    }

    if (rc == 0) {
        nvs_commit(h);
        ESP_LOGI(TAG, "set %s = %.2f", key, v);
    }
    nvs_close(h);
    return rc;
}

float calib_temp_c(int16_t raw_x10)
{
    if (!s_loaded) calib_init();
    return (float)raw_x10 / 10.0f - s_c.temp_offset;
}

float calib_hum_pct(uint16_t raw_x10)
{
    if (!s_loaded) calib_init();
    float h = ((float)raw_x10 / 10.0f) * s_c.hum_mul;
    if (h < 0.0f) h = 0.0f;
    if (h > 100.0f) h = 100.0f;
    return h;
}

float calib_tvoc(uint16_t raw_ppb)
{
    if (!s_loaded) calib_init();
    float v = (float)raw_ppb * s_c.tvoc_mul;
    if (v > s_c.tvoc_max) v = s_c.tvoc_max;
    return v;
}
