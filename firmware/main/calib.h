/**
 * @file calib.h
 * @brief 与 ESPHome 配置一致的校准系数（温度偏移 / 湿度倍数 / TVOC 倍数与上限）。
 *
 * 系数存在 NVS，可通过 MQTT 的 number 命令修改，改完下一轮采样即生效，
 * 不需要重新编译。米家广播和 NAS 上报都走同一个校准结果，保证两边一致。
 */
#pragma once

#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    float temp_offset;   /* ℃，默认 6.0（原 yaml 的 temperatureoffset） */
    float hum_mul;       /* 默认 1.4（原 yaml 的 humiditymultiply） */
    float tvoc_mul;      /* 默认 3.0（原 yaml 的 tvocmultiply） */
    float tvoc_max;      /* 默认 10000（原 yaml 的 tvocmax） */
} calib_t;

void calib_init(void);
const calib_t *calib_get(void);

/** key: "temperature_offset" / "humidity_multiply" / "tvoc_multiply" / "tvoc_max"
 *  返回 0 表示接受并已存盘，-1 表示未知 key 或超范围 */
int calib_set(const char *key, float v);

float calib_temp_c(int16_t raw_x10);
float calib_hum_pct(uint16_t raw_x10);   /* 输入 0.1%，返回 % */
float calib_tvoc(uint16_t raw_ppb);

#ifdef __cplusplus
}
#endif
