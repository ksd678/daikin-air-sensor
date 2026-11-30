# AirDeck

大金 BRY88AA151K / BRY88AB151K 空气传感器的完整自建方案：
**一块固件同时上报米家和自建网关，网关存历史、出网页，Mac 菜单栏随时看。**

> 本项目基于 [louliangsheng/daikin-air-sensor](https://github.com/louliangsheng/daikin-air-sensor)
> 二次开发。原仓库提供拆机、刷机、ESPHome 配置和 `miot-t3pro` 固件；
> 本仓库在此基础上增加了 WiFi/MQTT 混合固件、NAS 网关、网页和 Mac App，
> 以及指示灯、阈值、OTA、多设备等一整套配套。与上游的关系和致谢见文末。

## 能做什么

- **全量指标**：温度、湿度、CO₂、PM2.5、PM10、eCO₂、TVOC、WiFi 信号
  （甲醛模块需要原仓库的 ESPHome 方案；本固件不读甲醛）
- **两条上报链路**：蓝牙 MiBeacon 进米家 App / 小爱；WiFi + MQTT 进自己的网关
- **网页（PWA）**：实时卡片、2 小时折线、点开看 1h/6h/24h/7d 大图、悬停读数、滚轮缩放、
  最低/平均/最高、阈值告警；iPhone 可「添加到主屏幕」
- **Mac 菜单栏 App**：状态栏直接显示选中的指标，点开是 CO₂ 圆环 + 曲线 + 指标网格，
  可看历史、切换设备、开关灯、下发阈值
- **LED 指示**：CO₂ / PM2.5 / TVOC 三路灯随阈值亮灭，总开关和三路阈值都能远程改
- **多台汇聚**：主卧、客厅、书房各放一台，用「设备 ID」区分，网页和 Mac 都能切换，
  历史和开关互不串
- **OTA**：网页上传固件，A/B 双分区，刷坏自动回滚，不用再拆机
- **配网**：`AirSensor` 热点 + 网页，可改 WiFi、设备 ID，查看状态

## 架构

```
                      ┌── BLE MiBeacon ──► 米家网关 ──► 米家 App / 小爱
 大金空气传感器 ──────┤
 (ESP32, t3pro_hybrid)└── WiFi + MQTT ───► AirDeck 网关（NAS / 常开主机）
                                              │  mosquitto + SQLite
                                              ├── HTTP / SSE ──► 手机网页（PWA）
                                              └── ESPHome API ─► Mac App
```

传感器只需要能**主动连出**到网关的 1883 端口，两边不在同一网段也可以
（例如设备在 192.168.31.x、NAS 在 192.168.1.x）。网关不需要反向访问设备。

## 目录

```
.
├── firmware/     # t3pro_hybrid：米家 + MQTT 双上报固件（ESP-IDF 5.4）
├── gateway/      # NAS 网关：server.py + 网页 + docker-compose
├── mac/          # Mac 菜单栏 App（SwiftUI）
├── NOTICE.md     # 派生关系与第三方代码说明
└── README.md
```

## 快速开始

### 1. 网关（NAS / 软路由 / 树莓派）

要求 Docker + Docker Compose。

```bash
cd gateway
cp .env.example .env
$EDITOR .env      # 设置一个足够长的 MQTT 密码

mkdir -p mosquitto data
docker run --rm -v "$PWD/mosquitto:/mosquitto/config" eclipse-mosquitto:2 \
  mosquitto_passwd -c -b /mosquitto/config/passwd airdeck '<同样的密码>'
chmod 644 mosquitto/passwd

docker compose up -d
```

浏览器打开 `http://<网关IP>:8420`。详细说明见 [gateway/README.md](gateway/README.md)。

> 不需要自己发布 Docker 镜像：compose 直接使用官方 `eclipse-mosquitto` 和
> `python:3.12-slim`，代码以只读方式挂载，升级就是拉代码 + 重启容器。

### 2. 固件

要求 ESP-IDF 5.4.x（v5.4.5 验证过）。

```bash
cd firmware
cp main/app_config.example.h main/app_config.h
$EDITOR main/app_config.h     # MQTT 地址、账号、密码，设备 ID
./build.sh
```

首次刷写必须串口整片擦除（`idf.py erase-flash flash`），之后都用 OTA。
上电没配网会开 `AirSensor` 热点，浏览器开 `192.168.4.1` 填 WiFi 和「设备 ID」。
完整步骤见 [firmware/README.md](firmware/README.md)。

### 3. Mac App

从 [Releases](../../releases) 下载 `AirDeck-<版本>.dmg`，拖进「应用程序」。
第一次打开若被 Gatekeeper 拦，右键 →「打开」。

打开后点齿轮 →「设备」→「从 NAS 网关添加」，填 `http://<网关IP>:8420`，
点「读取」，列出网关上所有传感器，逐台添加即可。

也可以自己构建：`cd mac && ./build.sh`，详见 [mac/README.md](mac/README.md)。

### 4. 再多加一台

新设备配网时，在配网页把「设备 ID」改成不重复的名字（例如 `airdeck-living`），
保存后自动重启。网关会自动发现成一台新设备：

- 网页左上角切换，设置 → 设备里改成「客厅 / 主卧 / 书房」；
- Mac App 设备页「从 NAS 网关添加」里重新读取，添加新的那台。

两台用同一个设备 ID 会混成一台，这是唯一要避免的事。

## 与上游的关系 / 我们改了什么

原仓库 [louliangsheng/daikin-air-sensor](https://github.com/louliangsheng/daikin-air-sensor)
主要包含：

- 拆机、刷机教程和引脚说明；
- 根目录的 **ESPHome 配置**（`daikin-bry88ab151k*.yaml`、PM2005 / PM2105 /
  CM1106 / ZE08-CH2O 头文件）；
- `miot-t3pro/`：把设备伪装成米家温湿度计 3 Pro 的固件，数据进米家云。

本仓库在它基础上新增（没有改动原仓库的 ESPHome 方案）：

| 模块 | 新增内容 |
| --- | --- |
| `firmware/` | `t3pro_hybrid`：在 `t3pro_adv` 基础上加 WiFi + MQTT 双上报；NVS 校准；LED 三路灯 + 阈值；网页配网 / 改设备 ID / OTA；`/status` 自检；A/B 分区 OTA 回滚 |
| `gateway/` | MQTT 采集 → SQLite 历史（原始点 + 分钟聚合）→ HTTP/SSE；多设备发现、改名、删除；ESPHome 兼容接口；网页 PWA 全套（曲线、缩放、告警、设置、灯控） |
| `mac/` | SwiftUI 菜单栏 App：实时面板、历史曲线、分段着色、颜色区间图例、WiFi 图标、多设备、可从 NAS 网关导入、面板高度自适应 |
| 文档 | 双链路上报说明、多台部署、接口文档、固件/网关/App 各自 README |

固件部分派生自上游 `miot-t3pro/esp32/t3pro_adv`（作者 MYHealer 的 PR），
本次在 `t3pro_hybrid` 中扩展，版权归原作者，详见 [NOTICE.md](NOTICE.md)。

本仓库不复制上游的 ESPHome YAML 和传感器头文件——想用原来的 ESPHome 方案，
请直接去[原仓库](https://github.com/louliangsheng/daikin-air-sensor)获取。

## 安全与隐私

- 网关**没有登录**，只适合局域网使用，不要把 8420 和 1883 映射到公网；
- Mosquitto 关闭匿名，只有 `airdeck` 账号能收发；
- 固件配网页也在局域网内，没有密码，别把设备管理页面暴露出去；
- 仓库里不含任何真实地址、账号或密码：
  - 固件的 `main/app_config.h` 在 `.gitignore` 里，模板是 `app_config.example.h`；
  - 网关的 `.env`、`mosquitto/passwd`、`data/` 都在 `.gitignore` 里。

## 排查

| 现象 | 先看 |
| --- | --- |
| 网页卡「连接中」 | `docker compose ps`；8420 是否被占 |
| 设备离线 | `docker compose logs --tail=50 web`；设备 `/status` 里 `mqtt` 是否为 true |
| 网页有数据但 Mac 没数据 | `curl http://<网关IP>:8420/api/state`；Mac 里 host 是否指对 |
| 灯不亮 | 网页「灯光测试」先手动开；再看 `/status` 的 `led_ok / led_val / led_th` |
| 米家搜不到设备 | 首次烧录是否 `erase-flash`；面板键短按唤醒 |
| OTA 传不动 | 命令要带 `-H 'Expect:'`；设备 IP 是否变化 |

## 致谢

- [louliangsheng/daikin-air-sensor](https://github.com/louliangsheng/daikin-air-sensor)：
  原仓库的拆机教程、ESPHome 配置和 `miot-t3pro` 固件，是本项目的基础；
- [MYHealer](https://github.com/MYHealer)：`miot-t3pro` 的 ESP32 移植（上游 PR #17），
  `t3pro_adv` 是混合固件的起点；
- [严泽远 / nixieclock](https://github.com/nixieclock)：PM2105 头文件；
- [MiWyf](https://github.com/miwyf)：ZE08-CH2O 甲醛传感器头文件；
- [LeoDJ](https://github.com/LeoDJ)：CM1106 CO₂ 头文件；
- C佬的[拆机刷机视频教程](https://www.bilibili.com/video/BV1PY4y1y7sE)。

## 许可证

`gateway/`、`mac/` 和 `firmware/` 中由本项目新写的代码采用 MIT（见 [LICENSE](LICENSE)）。
`firmware/` 中派生自上游 `miot-t3pro` / `t3pro_adv` 的部分版权归原作者，
上游仓库当前未附许可证，本项目不对其重新授权；如需商用或再分发，请先联系原作者。
