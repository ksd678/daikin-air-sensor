/**
 * @file net.h
 * @brief WiFi（含配网页）+ MQTT 上报 + HTTP OTA。
 */
#pragma once

#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

void net_start(void);

bool net_wifi_ok(void);
bool net_mqtt_ok(void);
int  net_rssi(void);
const char *net_ip(void);
/** 当前设备 ID（MQTT topic 前缀），默认 airdeck-daikin，可在配网页 /id 修改 */
const char *net_prefix(void);

/** 发布到 <prefix>/sensor/<eid>/state；decimals=0 按整数发 */
void net_publish_sensor(const char *eid, float v, int decimals);

#ifdef __cplusplus
}
#endif
