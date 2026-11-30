/**
 * @file sensors.c
 * @brief 大金 BRY88AB151K 板载传感器驱动
 *
 * HDC1080：TI 标准流程 —— 写指针 0x00 → 等转换（≤15ms）→ 连读 4 字节。
 * CM1106：查询帧 {0x11,0x01,0x01,CRC}，应答 8 字节，ppm=DF1<<8|DF2。
 *
 * ★自适应总线定位（修复温湿度无应答）：
 *   开机与运行期失败时都扫描 th_bus(19/21) 与 pm_bus(23/22)，
 *   自动把 HDC1080(0x40) 挂到实际应答的那条总线上；
 *   同时打印 SDA/SCL 空闲电平与引脚预留状态，区分
 *   「总线卡死 / 引脚被占 / 设备不在 / 地址不对」四类故障。
 */
#include "sensors.h"

#include <math.h>
#include <string.h>

#include "calib.h"

#include "nvs.h"

#include "driver/gpio.h"
#include "driver/i2c_master.h"
#include "driver/uart.h"
#include "esp_log.h"
#include "esp_private/esp_gpio_reserve.h"
#include "esp_rom_sys.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"
#include "freertos/task.h"

static const char *TAG = "DAIKIN_SENS";

#define I2C_SDA        19
#define I2C_SCL        21
#define PM_SDA         23
#define PM_SCL         22
#define HDC1080_ADDR   0x40
#define HDC1080_CONV_MS 20

#define CM_UART        UART_NUM_1
#define CM_TX_PIN      17
#define CM_RX_PIN      16
#define CM_BAUD        9600
#define CM_RESP_TIMEOUT_MS 300

static i2c_master_bus_handle_t s_bus;       /* 实际挂 HDC1080 的总线 */
static i2c_master_dev_handle_t s_hdc;
static bool s_i2c_ok;
static bool s_uart_ok;
static SemaphoreHandle_t s_cm_mtx;          /* CM1106 的 UART 归主循环和 MQTT 任务共用 */
static SemaphoreHandle_t s_i2c_mtx;         /* 两条位敲总线共用一个锁（主循环/iaq/pm） */
static int  s_th_fail_streak;
static uint32_t s_last_diag;
static bool s_diag_running;

static uint8_t cm_crc(const uint8_t *buf, int len)
{
    uint8_t sum = 0;
    for (int i = 0; i < len; i++) sum += buf[i];
    return (uint8_t)(256 - sum);
}

/** 扫描一条总线，返回发现数；found_addrs 可为 NULL */
static int i2c_scan_on(i2c_master_bus_handle_t bus, uint8_t *found_addrs, int max_n)
{
    int found = 0;
    char list[80];
    size_t pos = 0;
    list[0] = '\0';
    for (uint8_t addr = 0x08; addr <= 0x77; addr++) {
        if (i2c_master_probe(bus, addr, pdMS_TO_TICKS(15)) == ESP_OK) {
            if (found < max_n && found_addrs) found_addrs[found] = addr;
            found++;
            if (pos < sizeof(list) - 6) {
                pos += snprintf(list + pos, sizeof(list) - pos, " %02X", addr);
            }
        }
    }
    ESP_LOGI(TAG, "i2c scan: %d dev%s", found, found ? list : " (empty)");
    return found;
}

/** 打印总线静态状态：引脚预留 + 空闲电平（卡死/被占一目了然） */
static void diag_bus_state(void)
{
    ESP_LOGI(TAG, "diag: rsv 19=%d 21=%d 23=%d 22=%d | idle SDA19=%d SCL21=%d SDA23=%d SCL22=%d",
             (int)esp_gpio_is_reserved(BIT64(19)),
             (int)esp_gpio_is_reserved(BIT64(21)),
             (int)esp_gpio_is_reserved(BIT64(23)),
             (int)esp_gpio_is_reserved(BIT64(22)),
             gpio_get_level(19), gpio_get_level(21),
             gpio_get_level(23), gpio_get_level(22));
}

/* ---------------- bit-bang I2C 探针（绕开 I2C 外设） ----------------
 * 判据：总线空闲高 + 位敲发 START/地址后第 9 个时钟读 SDA：
 *   SDA=0 → 设备 ACK（硬件通，问题在驱动）
 *   SDA=1 → 无 ACK（线没接到设备 / 设备没上电）
 */
#define BB_HALF_US  5   /* ~100kHz：半周期 5µs */

static void bb_delay(void)
{
    esp_rom_delay_us(BB_HALF_US);
}

/** 位敲探测一个 7-bit 地址；返回 0=ACK, 1=NACK, 2=总线异常 */
static int bb_probe(int sda, int scl, uint8_t addr7)
{
    /* 配成开漏 GPIO，先释放两线 */
    gpio_config_t io = {
        .pin_bit_mask = (1ULL << sda) | (1ULL << scl),
        .mode = GPIO_MODE_INPUT_OUTPUT_OD,
        .pull_up_en = GPIO_PULLUP_ENABLE,
        .pull_down_en = false,
    };
    gpio_config(&io);
    gpio_set_level(sda, 1);
    gpio_set_level(scl, 1);
    bb_delay();

    if (gpio_get_level(sda) == 0 || gpio_get_level(scl) == 0) {
        return 2;                       /* 空闲就低：总线被拉死 */
    }

    /* START: SDA 1→0 while SCL=1 */
    gpio_set_level(sda, 0); bb_delay();
    gpio_set_level(scl, 0); bb_delay();

    /* 地址字节 MSB first，R/W=0（写） */
    uint8_t byte = (uint8_t)(addr7 << 1);
    for (int i = 7; i >= 0; i--) {
        gpio_set_level(sda, (byte >> i) & 1);
        bb_delay();
        gpio_set_level(scl, 1); bb_delay();
        gpio_set_level(scl, 0); bb_delay();
    }

    /* 第 9 时钟读 ACK：释放 SDA，抬 SCL，读电平 */
    gpio_set_level(sda, 1);
    bb_delay();
    gpio_set_level(scl, 1); bb_delay();
    int ack = gpio_get_level(sda);      /* 0 = ACK */
    gpio_set_level(scl, 0); bb_delay();

    /* STOP: SDA 0→1 while SCL=1 */
    gpio_set_level(sda, 0); bb_delay();
    gpio_set_level(scl, 1); bb_delay();
    gpio_set_level(sda, 1); bb_delay();

    return ack == 0 ? 0 : 1;
}

static const char *bb_str(int r)
{
    return r == 0 ? "ACK" : (r == 1 ? "NACK" : "BUS-STUCK");
}

/** 配置引脚为开漏并释放两线（位敲前置） */
static void bb_release(int sda, int scl)
{
    gpio_config_t io = {
        .pin_bit_mask = (1ULL << sda) | (1ULL << scl),
        .mode = GPIO_MODE_INPUT_OUTPUT_OD,
        .pull_up_en = GPIO_PULLUP_ENABLE,
        .pull_down_en = false,
    };
    gpio_config(&io);
    gpio_set_level(sda, 1);
    gpio_set_level(scl, 1);
    bb_delay();
}

/** 全地址位敲扫描，只打印 ACK 的设备；返回发现数 */
static int bb_scan_full(int sda, int scl, const char *name)
{
    int found = 0;
    char list[96];
    size_t pos = 0;
    list[0] = '\0';
    bb_release(sda, scl);
    if (gpio_get_level(sda) == 0 || gpio_get_level(scl) == 0) {
        ESP_LOGE(TAG, "bb %s: BUS-STUCK (SDA=%d SCL=%d)", name,
                 gpio_get_level(sda), gpio_get_level(scl));
        return -1;
    }
    for (uint16_t a = 0x08; a <= 0x77; a++) {
        if (bb_probe(sda, scl, (uint8_t)a) == 0) {
            found++;
            if (pos < sizeof(list) - 6) {
                pos += snprintf(list + pos, sizeof(list) - pos, " 0x%02X", a);
            }
        }
    }
    ESP_LOGI(TAG, "bb %s: %d dev%s", name, found, found ? list : " (none)");
    return found;
}

/* ---- 位敲读写原语（绕开坏掉的 I2C 外设） ---- */

/** 发 START + addr+(R/W)，rw=0 写 / rw=1 读；成功返回 0，NACK 返回 1 */
static int bb_start_rw(int sda, int scl, uint8_t addr7, int rw)
{
    bb_release(sda, scl);
    gpio_set_level(sda, 0); bb_delay();          /* START */
    gpio_set_level(scl, 0); bb_delay();
    uint8_t byte = (uint8_t)((addr7 << 1) | (rw & 1));
    for (int i = 7; i >= 0; i--) {
        gpio_set_level(sda, (byte >> i) & 1);
        bb_delay();
        gpio_set_level(scl, 1); bb_delay();
        gpio_set_level(scl, 0); bb_delay();
    }
    gpio_set_level(sda, 1); bb_delay();
    gpio_set_level(scl, 1); bb_delay();
    int ack = gpio_get_level(sda);
    gpio_set_level(scl, 0); bb_delay();
    return ack == 0 ? 0 : 1;
}

/** 写方向 START（兼容旧调用） */
static int bb_start_w(int sda, int scl, uint8_t addr7)
{
    return bb_start_rw(sda, scl, addr7, 0);
}

/** 读一字节并回 ACK(ack=1)/NACK(ack=0) */
static uint8_t bb_read_byte(int sda, int scl, int send_ack)
{
    uint8_t v = 0;
    gpio_set_level(sda, 1);                       /* 释放 SDA */
    for (int i = 0; i < 8; i++) {
        gpio_set_level(scl, 1); bb_delay();
        v = (uint8_t)((v << 1) | (gpio_get_level(sda) & 1));
        gpio_set_level(scl, 0); bb_delay();
    }
    gpio_set_level(sda, send_ack ? 0 : 1); bb_delay();  /* ACK 位 */
    gpio_set_level(scl, 1); bb_delay();
    gpio_set_level(scl, 0); bb_delay();
    gpio_set_level(sda, 1); bb_delay();
    return v;
}

/** 写一字节，返回 0=ACK */
static int bb_write_byte(int sda, int scl, uint8_t b)
{
    for (int i = 7; i >= 0; i--) {
        gpio_set_level(sda, (b >> i) & 1);
        bb_delay();
        gpio_set_level(scl, 1); bb_delay();
        gpio_set_level(scl, 0); bb_delay();
    }
    gpio_set_level(sda, 1); bb_delay();
    gpio_set_level(scl, 1); bb_delay();
    int ack = gpio_get_level(sda);
    gpio_set_level(scl, 0); bb_delay();
    return ack == 0 ? 0 : 1;
}

/** STOP */
static void bb_stop(int sda, int scl)
{
    gpio_set_level(sda, 0); bb_delay();
    gpio_set_level(scl, 1); bb_delay();
    gpio_set_level(sda, 1); bb_delay();
}

/**
 * 位敲读 HDC1080：写指针 0x00 → 等 20ms → 读 4 字节（温+湿）。
 * 成功写入出参并返回 true。
 */
static bool bb_read_hdc1080(int sda, int scl, int16_t *temp_x10, uint16_t *hum_x10)
{
    if (bb_start_w(sda, scl, HDC1080_ADDR) != 0) {
        bb_stop(sda, scl);
        return false;
    }
    if (bb_write_byte(sda, scl, 0x00) != 0) {     /* 指向温度寄存器 */
        bb_stop(sda, scl);
        return false;
    }
    bb_stop(sda, scl);
    vTaskDelay(pdMS_TO_TICKS(HDC1080_CONV_MS));

    /* ★读数据必须用读地址（R/W=1），不是写地址 —— 否则设备 NACK */
    if (bb_start_rw(sda, scl, HDC1080_ADDR, 1) != 0) {
        bb_stop(sda, scl);
        return false;
    }
    uint8_t t_h = bb_read_byte(sda, scl, 1);
    uint8_t t_l = bb_read_byte(sda, scl, 1);
    uint8_t h_h = bb_read_byte(sda, scl, 1);
    uint8_t h_l = bb_read_byte(sda, scl, 0);       /* 最后 NACK */
    bb_stop(sda, scl);

    uint16_t t_raw = (uint16_t)((t_h << 8) | t_l);
    uint16_t h_raw = (uint16_t)((h_h << 8) | h_l);
    if (t_raw == 0x0000 || t_raw == 0xFFFF) return false;
    float t = ((float)t_raw / 65536.0f) * 165.0f - 40.0f;
    float h = ((float)h_raw / 65536.0f) * 100.0f;
    if (t < -40.0f || t > 85.0f) return false;
    if (h < 0.0f) h = 0.0f;
    if (h > 100.0f) h = 100.0f;
    *temp_x10 = (int16_t)(t * 10.0f + (t >= 0 ? 0.5f : -0.5f));
    *hum_x10 = (uint16_t)(h * 10.0f + 0.5f);
    return true;
}

/** 记住位敲可用的温湿度总线（找不到硬件驱动时的备用路径） */
static int s_bb_sda = -1, s_bb_scl = -1;

/** 对两条总线做全地址位敲，锁定温湿度芯片所在总线 */
static void bb_scan_all(void)
{
    vTaskDelay(pdMS_TO_TICKS(100));   /* 传感器上电就绪裕量 */

    int n1 = bb_scan_full(I2C_SDA, I2C_SCL, "bb 19/21");
    int n2 = bb_scan_full(PM_SDA, PM_SCL, "bb 23/22");

    /* 0x40 单独重试一次（冷启动偶发不应答） */
    int r40 = bb_probe(I2C_SDA, I2C_SCL, HDC1080_ADDR);
    ESP_LOGI(TAG, "bb 0x40 retry on 19/21 -> %s", bb_str(r40));
    if (r40 == 0) {
        s_bb_sda = I2C_SDA; s_bb_scl = I2C_SCL;
    } else {
        r40 = bb_probe(PM_SDA, PM_SCL, HDC1080_ADDR);
        ESP_LOGI(TAG, "bb 0x40 retry on 23/22 -> %s", bb_str(r40));
        if (r40 == 0) { s_bb_sda = PM_SDA; s_bb_scl = PM_SCL; }
    }
    if (s_bb_sda >= 0) {
        ESP_LOGI(TAG, "HDC1080 reachable via bitbang on %d/%d", s_bb_sda, s_bb_scl);
    } else {
        ESP_LOGW(TAG, "HDC1080 0x40 not ACKing anywhere (n19=%d n23=%d)", n1, n2);
    }
}

/** 临时建一条总线扫描后销毁（不与常驻 bus 冲突） */
static int scan_pins(int sda, int scl, const char *name, uint8_t *found, int max_n)
{
    i2c_master_bus_config_t cfg = {
        .i2c_port = -1,
        .sda_io_num = sda,
        .scl_io_num = scl,
        .clk_source = I2C_CLK_SRC_DEFAULT,
        .glitch_ignore_cnt = 7,
        .flags.enable_internal_pullup = true,
    };
    i2c_master_bus_handle_t bus;
    esp_err_t err = i2c_new_master_bus(&cfg, &bus);
    if (err != ESP_OK) {
        ESP_LOGW(TAG, "%s init fail: %s", name, esp_err_to_name(err));
        return -1;
    }
    ESP_LOGI(TAG, "%s (%d/%d):", name, sda, scl);
    int n = i2c_scan_on(bus, found, max_n);
    i2c_del_master_bus(bus);
    return n;
}

/**
 * 定位 0x40：先扫 19/21，再扫 23/22。
 * 返回 true 表示找到并已创建 s_bus/s_hdc。
 */
static bool locate_hdc1080(void)
{
    uint8_t found[8];

    /* 优先原 ESPHome th_bus 引脚 */
    int n = scan_pins(I2C_SDA, I2C_SCL, "th_bus 19/21", found, 8);
    int hit = -1;
    for (int i = 0; i < n && i < 8; i++) if (found[i] == HDC1080_ADDR) hit = 0;
    int sda = I2C_SDA, scl = I2C_SCL;

    if (hit < 0) {
        /* 备选 pm_bus 引脚 —— 若板子布线与 yaml 相反会落在这里 */
        n = scan_pins(PM_SDA, PM_SCL, "pm_bus 23/22", found, 8);
        for (int i = 0; i < n && i < 8; i++) if (found[i] == HDC1080_ADDR) { hit = 1; break; }
        if (hit >= 0) { sda = PM_SDA; scl = PM_SCL; }
    }

    if (hit < 0) {
        ESP_LOGE(TAG, "HDC1080 0x40 NOT FOUND on 19/21 nor 23/22");
        return false;
    }
    ESP_LOGI(TAG, "HDC1080 located on %d/%d", sda, scl);

    i2c_master_bus_config_t bus_cfg = {
        .i2c_port = -1,
        .sda_io_num = sda,
        .scl_io_num = scl,
        .clk_source = I2C_CLK_SRC_DEFAULT,
        .glitch_ignore_cnt = 7,
        .flags.enable_internal_pullup = true,
    };
    if (i2c_new_master_bus(&bus_cfg, &s_bus) != ESP_OK) {
        ESP_LOGE(TAG, "bus create fail on %d/%d", sda, scl);
        return false;
    }
    i2c_device_config_t dev_cfg = {
        .dev_addr_length = I2C_ADDR_BIT_LEN_7,
        .device_address = HDC1080_ADDR,
        .scl_speed_hz = 100000,
    };
    if (i2c_master_bus_add_device(s_bus, &dev_cfg, &s_hdc) != ESP_OK) {
        ESP_LOGE(TAG, "hdc1080 add fail");
        return false;
    }
    return true;
}

bool daikin_sensors_init(void)
{
    diag_bus_state();
    bb_scan_all();              /* 位敲先行：全地址扫描 + 锁定 0x40 所在总线 */
    /* 位敲能找到 0x40 就直接用位敲路径（硬件 I2C 外设当前不可靠） */
    if (s_bb_sda >= 0) {
        s_i2c_ok = true;
        ESP_LOGI(TAG, "TH path: bitbang on %d/%d (hw i2c skipped)", s_bb_sda, s_bb_scl);
    } else {
        s_i2c_ok = locate_hdc1080();   /* 位敲没找到才试外设（大概率也空） */
    }

    /* ---- CM1106 @ UART1 ---- */
    uart_config_t uart_cfg = {
        .baud_rate = CM_BAUD,
        .data_bits = UART_DATA_8_BITS,
        .parity = UART_PARITY_DISABLE,
        .stop_bits = UART_STOP_BITS_1,
        .flow_ctrl = UART_HW_FLOWCTRL_DISABLE,
        .source_clk = UART_SCLK_DEFAULT,
    };
    esp_err_t err = uart_driver_install(CM_UART, 512, 512, 0, NULL, 0);
    if (err == ESP_OK) err = uart_param_config(CM_UART, &uart_cfg);
    if (err == ESP_OK) err = uart_set_pin(CM_UART, CM_TX_PIN, CM_RX_PIN,
                                          UART_PIN_NO_CHANGE, UART_PIN_NO_CHANGE);
    s_uart_ok = (err == ESP_OK);
    if (!s_uart_ok) ESP_LOGE(TAG, "cm1106 uart init failed: %s", esp_err_to_name(err));
    if (!s_cm_mtx) s_cm_mtx = xSemaphoreCreateMutex();

    ESP_LOGI(TAG, "init done: hdc1080=%d cm1106=%d", s_i2c_ok, s_uart_ok);
    return s_i2c_ok || s_uart_ok;
}

/** 读数连续失败时的运行期复诊（每 60s 最多一次） */
static void mayberediag(void)
{
    if (s_diag_running || !s_th_fail_streak) return;
    uint32_t now = (uint32_t)(esp_timer_get_time() / 1000);
    if (s_th_fail_streak < 3 && s_last_diag != 0) return;
    if (s_last_diag && (now - s_last_diag) < 60000) return;
    s_last_diag = now;
    s_diag_running = true;
    ESP_LOGW(TAG, "TH fail streak=%d -> re-diag", s_th_fail_streak);
    diag_bus_state();
    /* 在已建总线上复扫（若总线还活着） */
    if (s_i2c_ok && s_bus) {
        ESP_LOGI(TAG, "rescan on live bus:");
        i2c_scan_on(s_bus, NULL, 0);
    }
    s_diag_running = false;
}

static bool hdc1080_read(int16_t *temp_x10, uint16_t *hum_x10)
{
    /* 主路径：位敲（硬件外设当前全 timeout，位敲已被 0x58 ACK 证明可靠） */
    if (s_bb_sda >= 0) {
        if (bb_read_hdc1080(s_bb_sda, s_bb_scl, temp_x10, hum_x10)) {
            s_th_fail_streak = 0;
            return true;
        }
        s_th_fail_streak++;
        ESP_LOGW(TAG, "bb hdc1080 fail#%d", s_th_fail_streak);
        mayberediag();
        return false;
    }

    /* 后备：硬件 I2C 外设 */
    if (!s_i2c_ok || !s_hdc) return false;

    uint8_t reg = 0x00;
    esp_err_t err = i2c_master_transmit(s_hdc, &reg, 1, pdMS_TO_TICKS(50));
    if (err != ESP_OK) {
        s_th_fail_streak++;
        ESP_LOGW(TAG, "hdc1080 tx: %s (fail#%d)", esp_err_to_name(err), s_th_fail_streak);
        mayberediag();
        return false;
    }
    vTaskDelay(pdMS_TO_TICKS(HDC1080_CONV_MS));

    uint8_t buf[4];
    err = i2c_master_receive(s_hdc, buf, 4, pdMS_TO_TICKS(50));
    if (err != ESP_OK) {
        s_th_fail_streak++;
        ESP_LOGW(TAG, "hdc1080 rx: %s (fail#%d)", esp_err_to_name(err), s_th_fail_streak);
        mayberediag();
        return false;
    }

    uint16_t t_raw = ((uint16_t)buf[0] << 8) | buf[1];
    uint16_t h_raw = ((uint16_t)buf[2] << 8) | buf[3];
    float t = ((float)t_raw / 65536.0f) * 165.0f - 40.0f;
    float h = ((float)h_raw / 65536.0f) * 100.0f;

    if (t_raw == 0x0000 || t_raw == 0xFFFF) return false;
    if (t < -40.0f || t > 85.0f) return false;
    if (h < 0.0f) h = 0.0f;
    if (h > 100.0f) h = 100.0f;

    *temp_x10 = (int16_t)(t * 10.0f + (t >= 0 ? 0.5f : -0.5f));
    *hum_x10 = (uint16_t)(h * 10.0f + 0.5f);
    s_th_fail_streak = 0;
    return true;
}

static bool cm1106_read_locked(uint16_t *co2_ppm)
{
    uint8_t cmd[4] = { 0x11, 0x01, 0x01, 0x00 };
    cmd[3] = cm_crc(cmd, 3);

    uart_flush_input(CM_UART);
    if (uart_write_bytes(CM_UART, cmd, 4) != 4) return false;

    uint8_t resp[8];
    int got = uart_read_bytes(CM_UART, resp, 8, pdMS_TO_TICKS(CM_RESP_TIMEOUT_MS));
    if (got != 8) return false;
    if (resp[0] != 0x16 || resp[1] != 0x05 || resp[2] != 0x01) return false;
    if (resp[7] != cm_crc(resp, 7)) return false;

    uint16_t ppm = ((uint16_t)resp[3] << 8) | resp[4];
    /* CM1106 量程 400~5000ppm；超出说明帧错位，别拿去上报 */
    if (ppm < 300 || ppm > 10000) return false;
    *co2_ppm = ppm;
    return true;
}

static bool cm1106_read(uint16_t *co2_ppm)
{
    if (!s_uart_ok) return false;
    if (s_cm_mtx) xSemaphoreTake(s_cm_mtx, portMAX_DELAY);
    bool ok = cm1106_read_locked(co2_ppm);
    if (s_cm_mtx) xSemaphoreGive(s_cm_mtx);
    return ok;
}

/** 单点校准：把当前浓度记为 ppm（cm1106.h 的 CM1106CalibrateSwitch 等价物） */
bool daikin_sensors_calibrate_co2(uint16_t ppm)
{
    if (!s_uart_ok) return false;
    if (ppm < 400 || ppm > 2000) return false;

    uint8_t cmd[6] = { 0x11, 0x03, 0x03, (uint8_t)(ppm >> 8), (uint8_t)(ppm & 0xFF), 0x00 };
    cmd[5] = cm_crc(cmd, 5);

    if (s_cm_mtx) xSemaphoreTake(s_cm_mtx, portMAX_DELAY);
    uart_flush_input(CM_UART);
    bool ok = false;
    if (uart_write_bytes(CM_UART, cmd, 6) == 6) {
        uint8_t resp[4];
        int got = uart_read_bytes(CM_UART, resp, 4, pdMS_TO_TICKS(CM_RESP_TIMEOUT_MS));
        ok = (got == 4 && resp[0] == 0x16 && resp[1] == 0x01 && resp[2] == 0x03 &&
              resp[3] == cm_crc(resp, 3));
    }
    if (s_cm_mtx) xSemaphoreGive(s_cm_mtx);
    ESP_LOGI(TAG, "cm1106 calibrate %uppm -> %s", ppm, ok ? "ok" : "failed");
    return ok;
}

/* ===================== PM2105 @ 0x28, SDA23/SCL22 =====================
 * 协议（pm2105.h 逆向）：P1=0x16 帧头, P2 长度, P3 状态, P4/P5 保留,
 * P6/P7 = PM2.5（大端）, P8/P9 = PM10。一次读 12 字节，与 ESPHome 一致。 */
#define PM2105_ADDR   0x28
static int s_pm_fail;
static int s_pm_state = -1;             /* 上一帧的 P3，只在变化时打日志 */

static bool pm2105_read(uint16_t *pm25, uint16_t *pm10)
{
    bb_release(PM_SDA, PM_SCL);
    if (bb_start_rw(PM_SDA, PM_SCL, PM2105_ADDR, 1) != 0) {
        bb_stop(PM_SDA, PM_SCL);
        if (s_pm_fail++ % 60 == 0) ESP_LOGW(TAG, "pm2105 no ack (#%d)", s_pm_fail);
        return false;
    }
    uint8_t buf[12];
    for (int i = 0; i < 12; i++) buf[i] = bb_read_byte(PM_SDA, PM_SCL, i < 11);
    bb_stop(PM_SDA, PM_SCL);

    if (buf[0] != 0x16) {
        if (s_pm_fail++ % 60 == 0) ESP_LOGW(TAG, "pm2105 bad frame hdr=0x%02X (#%d)", buf[0], s_pm_fail);
        return false;
    }
    /* P3 是传感器状态：0x80 = 本次检测完成（P6-P9 有效）；1 关机、2 故障、
     * 3 检测中，其他值同样无效。原 ESPHome 代码只在 0x80 时 publish，
     * 否则开机那一帧的 0/stale 值会被当成 PM2.5=0 写进历史曲线。 */
    if (buf[2] != 0x80) {
        if (s_pm_state != buf[2]) {
            s_pm_state = buf[2];
            /* 检测中每轮都会经过 0x03，正常现象，默认日志级别下不刷屏 */
            ESP_LOGD(TAG, "pm2105 state 0x%02X (%s) — values not valid",
                     buf[2], buf[2] == 3 ? "detecting" : "closed/fault");
        }
        return false;                 /* 不是总线故障，别计 s_pm_fail */
    }
    if (s_pm_state != 0x80) {
        s_pm_state = 0x80;
        ESP_LOGI(TAG, "pm2105 state 0x80 — PM values valid");
    }
    s_pm_fail = 0;
    uint16_t p25 = (uint16_t)(((uint16_t)buf[5] << 8) | buf[6]);
    uint16_t p10 = (uint16_t)(((uint16_t)buf[7] << 8) | buf[8]);
    /* 帧错位时数值会离谱（几万），宁可不报也别污染历史曲线 */
    if (p25 > 1000 || p10 > 1000) {
        if (s_pm_fail++ % 60 == 0) ESP_LOGW(TAG, "pm2105 implausible pm25=%u pm10=%u", p25, p10);
        return false;
    }
    *pm25 = p25;
    *pm10 = p10;
    return true;
}

/* PM 读取必须 1Hz：PM2105 每完成一次测量只给一帧 P3=0x80，其余时间是 0x03
 * 「检测中」（NAS 上旧 ESPHome 的历史曲线是每 10 秒一个点，和 1 秒轮询+只在
 * 0x80 时 publish 完全吻合）。如果把 P3 判断放在 10 秒一次的主循环里，几乎
 * 每次都撞在 0x03 上，PM 会永远不出值。这里单独起任务抓帧并缓存最近一次
 * 有效值，主循环只读缓存。 */
static volatile uint16_t s_pm25_cache;
static volatile uint16_t s_pm10_cache;
static volatile bool     s_pm_ok;
static uint32_t          s_pm_last_ms;
static uint32_t          s_pm_warn_ms;

static void pm_task(void *arg)
{
    (void)arg;
    s_pm_last_ms = (uint32_t)(esp_timer_get_time() / 1000);
    for (;;) {
        uint16_t a = 0, b = 0;
        xSemaphoreTake(s_i2c_mtx, portMAX_DELAY);
        bool ok = pm2105_read(&a, &b);
        xSemaphoreGive(s_i2c_mtx);

        uint32_t now = (uint32_t)(esp_timer_get_time() / 1000);
        if (ok) {
            s_pm25_cache = a;
            s_pm10_cache = b;
            s_pm_last_ms = now;
            s_pm_ok = true;
        } else if (now - s_pm_last_ms > 60000) {
            if (s_pm_ok) {
                /* 一分钟没抓到有效帧：别继续显示冻结值 */
                s_pm_ok = false;
                ESP_LOGW(TAG, "pm2105 no valid frame for 60s — stop reporting PM");
            } else if (now - s_pm_warn_ms > 60000) {
                s_pm_warn_ms = now;
                ESP_LOGW(TAG, "pm2105 still no valid frame — check 23/22 bus or sensor state");
            }
        }
        vTaskDelay(pdMS_TO_TICKS(1000));
    }
}

/* ===================== SGP30 @ 0x58, SDA19/SCL21 =====================
 * 按 ESPHome 的初始化/补偿/基线策略实现，保证与网页上的 TVOC/eCO2 一致：
 *   - 1Hz 连续测量（传感器内部算法要求）
 *   - 湿度补偿用「校准后」的温湿度（与原 yaml 的 compensation 一致）
 *   - baseline 每小时存 NVS，掉电/OTA 后恢复
 * 本板 I2C 外设不可靠，全部走位敲（bb_*）。 */
#define SGP30_ADDR        0x58
#define SGP30_CMD_FEATURES 0x202F
#define SGP30_CMD_IAQ_INIT 0x2003
#define SGP30_CMD_MEASURE  0x2008
#define SGP30_CMD_SET_HUM  0x2061
#define SGP30_CMD_GET_BASE 0x2015
#define SGP30_CMD_SET_BASE 0x201E

#define IAQ_NVS_NS   "t3iaq"
#define IAQ_KEY_ECO2 "eco2"
#define IAQ_KEY_TVOC "tvoc"

static volatile uint16_t s_iaq_eco2;
static volatile uint16_t s_iaq_tvoc;
static volatile bool     s_iaq_ok;
static uint16_t s_sgp_base_eco2;
static uint16_t s_sgp_base_tvoc;
static float    s_last_temp_c = NAN;
static float    s_last_hum_pct = NAN;
static int      s_iaq_fail;

static uint8_t sgp_crc(uint8_t a, uint8_t b)
{
    uint8_t crc = 0xFF;
    uint8_t data[2] = {a, b};
    for (int i = 0; i < 2; i++) {
        crc ^= data[i];
        for (int b_i = 0; b_i < 8; b_i++) {
            crc = (crc & 0x80) ? (uint8_t)((crc << 1) ^ 0x31) : (uint8_t)(crc << 1);
        }
    }
    return crc;
}

/* SGP30 和 HDC1080 在同一条 19/21 上。正常情况下 bb_scan_all() 已经把
 * s_bb_sda 锁到这条线；万一 0x40 探测失败（s_bb_sda = -1），这里回落到
 * yaml 里的 th_bus 引脚，至少不会因为一个探测失败连 TVOC 都丢掉。 */
static int bb_sda(void) { return s_bb_sda >= 0 ? s_bb_sda : I2C_SDA; }
static int bb_scl(void) { return s_bb_sda >= 0 ? s_bb_scl : I2C_SCL; }

static bool sgp_write(uint16_t cmd, const uint8_t *payload, int n)
{
    int sda = bb_sda(), scl = bb_scl();
    if (sda < 0) return false;
    if (bb_start_rw(sda, scl, SGP30_ADDR, 0) != 0) { bb_stop(sda, scl); return false; }
    if (bb_write_byte(sda, scl, (uint8_t)(cmd >> 8)) != 0 ||
        bb_write_byte(sda, scl, (uint8_t)(cmd & 0xFF)) != 0) {
        bb_stop(sda, scl);
        return false;
    }
    for (int i = 0; i < n; i++) {
        if (bb_write_byte(sda, scl, payload[i]) != 0) { bb_stop(sda, scl); return false; }
    }
    bb_stop(sda, scl);
    return true;
}

static bool sgp_read_words(uint16_t *out, int n)
{
    int sda = bb_sda(), scl = bb_scl();
    if (sda < 0) return false;
    if (bb_start_rw(sda, scl, SGP30_ADDR, 1) != 0) { bb_stop(sda, scl); return false; }
    for (int i = 0; i < n; i++) {
        uint8_t hi = bb_read_byte(sda, scl, 1);
        uint8_t lo = bb_read_byte(sda, scl, 1);
        uint8_t crc = bb_read_byte(sda, scl, i < n - 1);
        if (crc != sgp_crc(hi, lo)) { bb_stop(sda, scl); return false; }
        out[i] = (uint16_t)(((uint16_t)hi << 8) | lo);
    }
    bb_stop(sda, scl);
    return true;
}

/** 与 ESPHome 相同的绝对湿度补偿（输入为校准后的 ℃ / %） */
static void sgp_set_humidity(float t, float rh)
{
    float ah;
    if (t < 0) {
        ah = 216.67f * ((rh * 0.061121f * expf((23.036f - t / 333.7f) * (t / (279.82f + t)))) /
                        (273.15f + t));
    } else {
        ah = 216.67f * ((rh * 0.061121f * expf((18.678f - t / 234.5f) * (t / (257.14f + t)))) /
                        (273.15f + t));
    }
    uint8_t full = (uint8_t)floorf(ah);
    uint8_t dec = (uint8_t)floorf((ah - floorf(ah)) * 256.0f);
    uint8_t p[3] = {full, dec, sgp_crc(full, dec)};
    sgp_write(SGP30_CMD_SET_HUM, p, 3);
}

static void sgp_baseline_save(void)
{
    uint16_t e, t;
    if (!sgp_write(SGP30_CMD_GET_BASE, NULL, 0)) return;
    vTaskDelay(pdMS_TO_TICKS(20));
    uint16_t w[2];
    if (!sgp_read_words(w, 2)) return;
    e = w[0]; t = w[1];
    if (e == s_sgp_base_eco2 && t == s_sgp_base_tvoc) return;

    nvs_handle_t h;
    if (nvs_open(IAQ_NVS_NS, NVS_READWRITE, &h) != ESP_OK) return;
    nvs_set_u16(h, IAQ_KEY_ECO2, e);
    nvs_set_u16(h, IAQ_KEY_TVOC, t);
    nvs_commit(h);
    nvs_close(h);
    s_sgp_base_eco2 = e;
    s_sgp_base_tvoc = t;
    ESP_LOGI(TAG, "sgp30 baseline saved eco2=0x%04X tvoc=0x%04X", e, t);
}

static void sgp_baseline_load(void)
{
    nvs_handle_t h;
    if (nvs_open(IAQ_NVS_NS, NVS_READONLY, &h) != ESP_OK) return;
    uint16_t e = 0, t = 0;
    if (nvs_get_u16(h, IAQ_KEY_ECO2, &e) == ESP_OK && nvs_get_u16(h, IAQ_KEY_TVOC, &t) == ESP_OK &&
        e && t) {
        s_sgp_base_eco2 = e;
        s_sgp_base_tvoc = t;
    }
    nvs_close(h);
    if (s_sgp_base_eco2 && s_sgp_base_tvoc) {
        uint8_t p[6] = {(uint8_t)(s_sgp_base_tvoc >> 8), (uint8_t)s_sgp_base_tvoc, 0,
                        (uint8_t)(s_sgp_base_eco2 >> 8), (uint8_t)s_sgp_base_eco2, 0};
        p[2] = sgp_crc(p[0], p[1]);
        p[5] = sgp_crc(p[3], p[4]);
        sgp_write(SGP30_CMD_SET_BASE, p, 6);
        ESP_LOGI(TAG, "sgp30 baseline restored eco2=0x%04X tvoc=0x%04X",
                 s_sgp_base_eco2, s_sgp_base_tvoc);
    }
}

static bool sgp_init(void)
{
    uint16_t w[1];
    if (!sgp_write(SGP30_CMD_FEATURES, NULL, 0)) return false;
    vTaskDelay(pdMS_TO_TICKS(20));
    if (!sgp_read_words(w, 1)) return false;
    if ((w[0] >> 12) != 0) {
        ESP_LOGE(TAG, "sgp30 featureset 0x%04X not supported", w[0]);
        return false;
    }
    if (!sgp_write(SGP30_CMD_IAQ_INIT, NULL, 0)) return false;
    vTaskDelay(pdMS_TO_TICKS(20));
    sgp_baseline_load();
    return true;
}

static bool sgp_measure(uint16_t *eco2, uint16_t *tvoc)
{
    if (!sgp_write(SGP30_CMD_MEASURE, NULL, 0)) return false;
    /* SGP30 要求测完 ≥12ms 才能读；FreeRTOS tick 是 100Hz，pdMS_TO_TICKS(15)
     * 只有 1 个 tick = 10ms，读早了会拿到 NACK/旧数据。20ms 正好 2 个 tick。 */
    vTaskDelay(pdMS_TO_TICKS(20));
    uint16_t w[2];
    if (!sgp_read_words(w, 2)) return false;
    *eco2 = w[0];
    *tvoc = w[1];
    return true;
}

static void iaq_task(void *arg)
{
    (void)arg;

    /* 初始化失败不再直接退出任务：共享的位敲总线上偶尔一次 NACK 就会让
     * TVOC/eCO2 整个开机周期都缺失。前 12 次每 5 秒重试，之后每分钟一次。 */
    for (int tries = 1;; tries++) {
        xSemaphoreTake(s_i2c_mtx, portMAX_DELAY);
        bool ok = sgp_init();
        xSemaphoreGive(s_i2c_mtx);
        if (ok) break;
        if (tries == 1 || (tries % 12) == 0) {
            ESP_LOGW(TAG, "sgp30 init failed (#%d), will retry", tries);
        }
        vTaskDelay(pdMS_TO_TICKS(tries < 12 ? 5000 : 60000));
    }

    uint32_t t0 = (uint32_t)(esp_timer_get_time() / 1000);
    uint32_t last_save = t0;

    for (;;) {
        uint32_t now = (uint32_t)(esp_timer_get_time() / 1000);

        /* 湿度补偿：HDC1080 没读到过就按 25℃/50% 补偿。SGP30 的算法要求
         * 1Hz 连续采样，不能因为温湿度那一路失败就整个停测。 */
        float tc = isnan(s_last_temp_c) ? 25.0f : s_last_temp_c;
        float hc = isnan(s_last_hum_pct) ? 50.0f : s_last_hum_pct;

        xSemaphoreTake(s_i2c_mtx, portMAX_DELAY);
        sgp_set_humidity(tc, hc);
        uint16_t e, t;
        bool ok = sgp_measure(&e, &t);
        xSemaphoreGive(s_i2c_mtx);

        if (ok) {
            s_iaq_eco2 = e;
            s_iaq_tvoc = t;
            if (now - t0 > 15000) s_iaq_ok = true;   /* 跳过开机头 15s 的初始值 */
            s_iaq_fail = 0;
        } else {
            if (s_iaq_fail++ % 60 == 0) {
                ESP_LOGW(TAG, "sgp30 measure failed (#%d)", s_iaq_fail);
            }
            /* 连续 1 分钟没有任何一次成功：停止上报，别让网页/MQTT 一直显示
             * 同一个"当前值"（看起来像实时数据，其实是冻结的旧值）。*/
            if (s_iaq_fail > 60 && s_iaq_ok) {
                s_iaq_ok = false;
                ESP_LOGW(TAG, "sgp30 stale >60s — stop reporting TVOC/eCO2");
            }
        }

        if (now - last_save > 3600000UL) {   /* 每小时存一次 baseline */
            last_save = now;
            xSemaphoreTake(s_i2c_mtx, portMAX_DELAY);
            sgp_baseline_save();
            xSemaphoreGive(s_i2c_mtx);
        }
        vTaskDelay(pdMS_TO_TICKS(1000));
    }
}

void daikin_sensors_start_iaq(void)
{
    if (!s_i2c_mtx) s_i2c_mtx = xSemaphoreCreateMutex();
    xTaskCreate(iaq_task, "iaq", 4096, NULL, 3, NULL);
    xTaskCreate(pm_task, "pm", 3072, NULL, 3, NULL);
}

int daikin_sensors_read(daikin_reading_t *out)
{
    int mask = 0;
    if (!s_i2c_mtx) s_i2c_mtx = xSemaphoreCreateMutex();

    int16_t t_x10 = 0;
    uint16_t h = 0;
    uint16_t co2 = 0, pm25 = 0, pm10 = 0;

    xSemaphoreTake(s_i2c_mtx, portMAX_DELAY);
    if (hdc1080_read(&t_x10, &h)) mask |= DAIKIN_SENS_TH;
    xSemaphoreGive(s_i2c_mtx);

    /* PM 由 pm_task 1Hz 采，这里只取最近一次有效值 */
    if (s_pm_ok) {
        pm25 = s_pm25_cache;
        pm10 = s_pm10_cache;
        mask |= DAIKIN_SENS_PM;
    }

    if (cm1106_read(&co2)) mask |= DAIKIN_SENS_CO2;

    if (mask & DAIKIN_SENS_TH) {
        s_last_temp_c = calib_temp_c(t_x10);
        s_last_hum_pct = calib_hum_pct(h);
        out->temp_x10 = t_x10;
        out->hum_x10 = h;
    }
    if (mask & DAIKIN_SENS_CO2) out->co2_ppm = co2;
    if (mask & DAIKIN_SENS_PM) {
        out->pm25 = pm25;
        out->pm10 = pm10;
    }
    out->eco2 = s_iaq_eco2;
    out->tvoc = s_iaq_tvoc;
    if (s_iaq_ok) mask |= DAIKIN_SENS_IAQ;
    return mask;
}
