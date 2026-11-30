# AirDeck 网关（NAS / 常开主机）

一台常开的小主机（NAS、软路由、树莓派都行）负责三件事：

1. 用 **Mosquitto** 收传感器通过 MQTT 推上来的数据；
2. 用 **server.py** 把数据存进 SQLite，并提供历史查询和实时 SSE；
3. 把网页（PWA）和 ESPHome 兼容接口一起发出去，手机和 Mac App 都连它。

```
传感器 ──MQTT──► mosquitto ──► server.py ──HTTP/SSE──► 手机网页 / Mac App
                                  │
                                  └── SQLite（原始点 + 分钟聚合）
```

只用 Python 标准库（含一个最小 MQTT 客户端），镜像里不需要 `pip install`。

## 功能

- 实时读数卡片、2 小时小折线、点开看 1h / 6h / 24h / 7d 大图（悬停读数、滚轮缩放）
- 最低 / 平均 / 最高，CO₂ 超阈值告警
- LED 指示灯开关、点亮阈值下发（对应固件里的灯）
- 多台传感器：按 MQTT 前缀分设备，网页左上角切换，可改显示名称、删除
- 网页设置里可以改保留天数；iPhone「添加到主屏幕」可当 PWA 用

## 目录

```
gateway/
├── server.py                 # 网关 + 网页服务
├── static/                   # index.html / app.js / style.css / PWA 图标
├── docker-compose.yml        # mosquitto + web 两个容器
├── mosquitto/
│   └── mosquitto.conf        # 关闭匿名，只允许 airdeck 账号
├── .env.example              # MQTT 密码模板
└── data/                     # 运行时生成：history.sqlite、mqtt 持久化（不提交）
```

## 部署

要求：Docker + Docker Compose。

```bash
cd gateway
cp .env.example .env
$EDITOR .env                 # 改 MQTT_PASS

# 生成 MQTT 密码文件（把 <password> 换成和 .env 里一样的值）
mkdir -p mosquitto data
docker run --rm -v "$PWD/mosquitto:/mosquitto/config" eclipse-mosquitto:2 \
  mosquitto_passwd -c -b /mosquitto/config/passwd airdeck '<password>'
chmod 644 mosquitto/passwd

docker compose up -d
```

浏览器打开 `http://<主机IP>:8420`。手机在同一局域网时可「添加到主屏幕」。

> 国内拉取镜像慢的话，把 compose 里的 `eclipse-mosquitto:2` / `python:3.12-slim`
> 换成可用的镜像源即可（文件里有注释）。

### 环境变量

| 变量 | 默认 | 说明 |
| --- | --- | --- |
| `PORT` | `8420` | 网页/接口端口 |
| `DB_PATH` | `/data/history.sqlite` | SQLite 路径 |
| `MQTT_HOST` | `mosquitto` | broker 地址 |
| `MQTT_PORT` | `1883` | broker 端口 |
| `MQTT_USER` | `airdeck` | 用户名 |
| `MQTT_PASS` | 空 | 密码，必须和 mosquitto 一致 |
| `TOPIC_FILTER` | `#` | 订阅过滤器 |
| `DEMO` | 未设置 | `DEMO=1` 时不连 MQTT，造一台假设备用于预览 |

### 常用运维

```bash
sudo docker compose ps
sudo docker compose logs -f web
sudo docker compose restart web     # 改了 server.py 之后
sudo docker compose down
```

两个容器都是 `restart: unless-stopped`，主机重启后自动拉起。

## 数据

| 层 | 内容 | 保留 |
| --- | --- | --- |
| raw | 原始采样（8 秒内合并成一条） | 6 小时 |
| agg | 每分钟均值 / 最小值 / 最大值 | `retentionDays`，默认 7 天，设置页可改 |

备份直接停服务拷 `data/history.sqlite` 即可。

## 接口

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| GET | `/api/state` | 所有设备当前状态 |
| GET | `/api/history?dev=&eid=&from=&to=` | 历史点（自动降采样到约 1400 点） |
| GET | `/api/live` | SSE 实时推送 |
| POST | `/api/command` | `{"dev":"…","kind":"switch","obj":"…","action":"turn_on"}` |
| GET/POST | `/api/settings` | 读/写显示、排序、保留天数 |
| POST | `/api/device` | 改名 / 删除设备 |
| GET | `/events`、`/d/<dev>/events` | ESPHome 兼容 SSE（Mac App / HA 用） |
| GET | `/d/<dev>/sensor/<obj>` | 单实体当前值 |

## 多台传感器

每台固件用不同的 MQTT 前缀（即「设备 ID」）上报，网关按第一段 topic 分设备，历史、开关互不混。
设备 ID 在固件的配网页里改，显示名称在网页「设置 → 设备」里改。详见根目录 README。

## 安全

- 服务只在局域网用，**没有任何登录**，不要把 8420 映射到公网。
- Mosquitto 关闭匿名，只允许 `airdeck` 账号；
- `.env`、`mosquitto/passwd`、`data/` 都在 `.gitignore` 里，不会进仓库。
