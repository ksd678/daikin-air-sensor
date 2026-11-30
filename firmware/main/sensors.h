/**
 * @file sensors.h
 * @brief 大金 BRY88AB151K 板载传感器读数（HDC1080 / CM1106 / PM2105 / SGP30）
 *
 * 引脚与原 ESPHome 配置一致：
 *   HDC1080 + SGP30  I2C  SDA=19 SCL=21（地址 0x40 / 0x58）
 *   PM2105           I2C  SDA=23 SCL=22（地址 0x28）
 *   CM1106           UART1 RX=16 TX=17  9600 8N1
 *
 * 三条总线全部走位敲（本板 I2C 外设不可靠，见 sensors.c 注释）。
 */
#ifndef DAIKIN_SENSORS_H
#define DAIKIN_SENSORS_H

#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/** 读数结果位掩码 */
#define DAIKIN_SENS_TH   0x01   /* 温湿度有效 */
#define DAIKIN_SENS_CO2  0x02   /* CO2 有效 */
#define DAIKIN_SENS_PM   0x04   /* PM2.5/PM10 有效 */
#define DAIKIN_SENS_IAQ  0x08   /* SGP30 eCO2/TVOC 有效 */

typedef struct {
    int16_t  temp_x10;    /* 0.1℃（未校准） */
    uint16_t hum_x10;     /* 0.1%（未校准） */
    uint16_t co2_ppm;
    uint16_t pm25;
    uint16_t pm10;
    uint16_t eco2;
    uint16_t tvoc;
} daikin_reading_t;

/** 初始化总线与 CM1106；返回是否至少一路可用 */
bool daikin_sensors_init(void);

/** 读一轮温湿度 / CO2 / PM；IAQ 只拷贝 1Hz 任务的最近结果 */
int daikin_sensors_read(daikin_reading_t *out);

/** 启动 SGP30 的 1Hz 采样任务（IAQ 算法要求连续采样） */
void daikin_sensors_start_iaq(void);

/**
 * CM1106 单点校准：把当前环境浓度当作 ppm（默认 400，须在室外/洁净空气中执行）。
 * 对应原来 ESPHome 的 "DAIKIN CO2 Calibration" 按钮。
 */
bool daikin_sensors_calibrate_co2(uint16_t ppm);

#ifdef __cplusplus
}
#endif
#endif /* DAIKIN_SENSORS_H */
