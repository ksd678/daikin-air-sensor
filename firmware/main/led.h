/**
 * @file led.h
 * @brief 三色指示灯 + 灯光总开关 + 点亮阈值（对齐原 ESPHome yaml 的
 *        switch: DAIKIN LED Indicator / number: DAIKIN Threshold *）。
 *
 * 灯珠（见 daikin-bry88ab151k.yaml）：CO2=GPIO4，TVOC/CH2O=GPIO32，
 * PM2.5=GPIO33，状态灯=GPIO25，均为高电平点亮。
 */
#pragma once

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*led_pub_fn)(const char *eid, bool on);

void led_init(void);

/** 自动判定用的发布回调（由 net.c 注册，把 switch state 发到 MQTT） */
void led_set_publisher(led_pub_fn fn);

/** 每轮采样后调用；*_ok=false 表示这次没有有效读数，保持上一次的值 */
void led_update(float co2, bool co2_ok,
                float pm25, bool pm25_ok,
                float tvoc, bool tvoc_ok);

/** switch 命令，eid 形如 "led_indicator"/"led_co2"/"led_pm25"/"led_tvoc"/"led_status" */
bool led_set_switch(const char *eid, bool on);

/** number 命令，eid 形如 "threshold_co2"/"threshold_pm2_5"/"threshold_tvoc" */
bool led_set_threshold(const char *eid, float v);

/** 查询当前状态，给 net.c 在连上 MQTT 后补发 */
bool led_switch_state(const char *eid, bool *on);
bool led_threshold(const char *eid, float *v);

/** /status 里带一段灯的现场状态，方便远程排查（不要加换行） */
void led_debug(char *buf, size_t n);

#ifdef __cplusplus
}
#endif
