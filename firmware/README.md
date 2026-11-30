# t3pro_hybrid —— 米家温湿度计 3 Pro + NAS 双上报

给大金 BRY88AB151K / BRY88AA151K 空气传感器（经典 ESP32）用的固件：
一次采样，同时喂给米家和自建网关。

```
                       ┌──► BLE MiBeacon ──► 米家网关 ──► 米家 App / 小爱
大金 BRY88AB151K ──────┤
                       └──► WiFi + MQTT ───► AirDeck 网关 ──► 网页 / Mac App
```

- 米家侧：温度、湿度、CO₂、电量（3 Pro 的 spec 只有这四个槽位）
- 网关侧：温度、湿度、CO₂、PM2.5、PM10、eCO₂、TVOC、WiFi 信号
- 两边用**同一次采样、同一套校准**，同一条温度在米家和网页上是一个数
- 板载 LED：总开关 + CO₂ / PM2.5 / TVOC 三路灯 + 状态灯，阈值可远程改
- OTA：HTTP 上传固件，A/B 双分区，刷坏自动回滚
- 多台：设备 ID（MQTT 前缀）可在配网页修改，接同一个网关不会互相串数据

本工程派生自上游仓库 `louliangsheng/daikin-air-sensor` 的
`miot-t3pro/esp32/t3pro_adv`，新增了 WiFi/MQTT 上报、校准、LED、OTA 和配网页，
详见根目录 README 的「与上游的关系」和 [NOTICE](../NOTICE.md)。

## 编译

需要 **ESP-IDF v5.4.x**（在 v5.4.5 上验证）。为什么不用 IDF 6：t3pro 的加密后端
用的是 mbedTLS 3.x 的 ECDH / CCM / HMAC 接口，IDF 6 升到 mbedTLS 4.x 后这些
legacy 接口被移除，`miot_port_esp32.c` 编不过。

先填配置：

```bash
cp main/app_config.example.h main/app_config.h
$EDITOR main/app_config.h      # MQTT 地址、账号、密码、设备 ID
```

`app_config.h` 在 `.gitignore` 里，不会进仓库。

```bash
./build.sh
# 产物：
#   build/t3pro_hybrid.bin             OTA 用
#   build/t3pro_hybrid-factory.bin     整片烧录用（含 bootloader/分区表）
```

`build.sh` 处理了 IDF 5.4 在 macOS 上的两个小坑：cmake 不在 PATH，以及 IDF 的
Python 虚拟环境版本与系统 `python3` 不一致。`IDF_PATH` 默认 `~/esp/esp-idf-5.4`，
装在别处就 `export IDF_PATH=...` 后再跑。

## 首次烧录（必须串口）

1. 拆机，短接板上 GPIO0–GND 焊盘后上电（板载 LED 不亮 = 进入 BOOT）
2. USB-TTL 接 RXD / TXD / GND，115200
3. 整片擦除再写入（会清掉旧的米家身份，需要重新添加）：

```bash
idf.py -p /dev/tty.usbserial-XXXX erase-flash
idf.py -p /dev/tty.usbserial-XXXX flash monitor
```

之后的升级都走 OTA，不用再拆。建议在路由器里给这块板子绑定固定 IP，
`curl http://<设备IP>/ota` 才不会找不到设备。

## 配网

首次上电没有 WiFi 凭据，设备会开热点：

1. 手机连 `AirSensor`（无密码）
2. 浏览器打开 `http://192.168.4.1`
3. 填 SSID / 密码，保存后自动重启

之后随时可以打开 `http://<设备IP>/` 改 WiFi、改设备 ID、看状态、OTA。
连续 3 次连不上路由器时，它会自己重新开热点。

配网页的密码框不回显（页面源码里读不到 WiFi 密码）；留空表示沿用已保存的密码。

## 设备 ID（多台时）

「设备 ID」就是 MQTT 前缀，默认 `airdeck-daikin`，存在 NVS（`t3id/prefix`）：

- 同一网关下每台必须不同，例如 `airdeck-bedroom`、`airdeck-living`；
- 只允许 `a-z 0-9 - _`，1–24 个字符；
- 改完自动重启，以新前缀上报；网关会自动发现成一台新设备，网页里再改显示名称；
- 不填/没存过时沿用 `airdeck-daikin`。

## 米家添加

米家 App → 右上角 `+` → 添加设备 → 等 `MJWSD07MMC` 出现 → 短接一下 GPIO0–GND
（或按面板键）→ 绑定完成。绑定后串口能看到 `bound=1` / `session established`。

面板键长按 5 秒只清**米家身份**（重新配对用），WiFi 凭据、校准系数和设备 ID 都保留。

## LED 与阈值

| 灯 | GPIO |
| --- | --- |
| 总开关 | —（`switch/daikin_led_indicator`） |
| CO₂ | 4 |
| PM2.5 | 33 |
| TVOC | 32 |
| 状态灯 | 25 |

阈值通过 `number/daikin_threshold_co2`、`_pm2_5`、`_tvoc` 下发，存在 NVS，掉电保留。
网页「灯光测试」里的三个开关是 60 秒手动覆盖，方便验收灯珠。

## OTA

```bash
curl --data-binary @build/t3pro_hybrid.bin -H 'Expect:' http://<设备IP>/ota
```

`-H 'Expect:'` 是必要的：curl 对大 POST 会先发 `Expect: 100-continue`，ESP-IDF 的
HTTP 服务不实现这个握手，会白等一秒。设备写另一个分区并重启，失败自动回滚；
更新期间 BLE 广播会短暂中断，米家那几秒不显示属正常。

## 状态

```bash
curl http://<设备IP>/status
```

返回当前固件版本、设备 ID、IP、WiFi/MQTT 状态、RSSI、分区、堆、校准系数，
以及 LED 的调试字段 `led_ind / led_out / led_ok / led_val / led_th / led_hold`。

## 体积

app 约 1.2 MB，放在 1700 K 的 OTA 槽里（余 28%）。经典 ESP32 的 IRAM 只有
128 KB，NimBLE + WiFi 一起上会溢出，所以关掉了 WiFi 的 IRAM 加速
（`CONFIG_ESP_WIFI_IRAM_OPT=n`）；本固件 10 秒才发一次 MQTT，吞吐无所谓。
