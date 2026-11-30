/**
 * @file app_config.example.h
 * @brief 本地配置模板。复制成 app_config.h 后填入自己的信息，app_config.h 不要提交。
 *
 *   cp main/app_config.example.h main/app_config.h
 */
#pragma once

/* ---------- AirDeck 网关（NAS / 常开主机） ---------- */
/* 同一 NAS 下的每台传感器用不同的前缀；设备 ID 也可以在配网页 /id 里改 */
#define AIRDECK_PREFIX      "airdeck-daikin"
#define MQTT_URI            "mqtt://192.168.1.10:1883"
#define MQTT_USERNAME       "airdeck"
#define MQTT_PASSWORD       "change-me"

/* ---------- 本机 ---------- */
#define FW_VERSION          "hybrid-0.4"
#define HTTP_PORT           80
#define AP_SSID             "AirSensor"
#define WIFI_NVS_NS         "t3wifi"
#define CAL_NVS_NS          "t3cal"
#define WIFI_KEY_SSID       "ssid"
#define WIFI_KEY_PASS       "pass"

/* ---------- 采样 ---------- */
#define CO2_WARMUP_MS       180000   /* CM1106 上电 3 分钟内固定 550ppm，不上报 */
#define SAMPLE_PERIOD_MS    10000    /* 10 秒一轮 */
