# 派生关系与第三方代码说明

## 上游仓库

本项目基于 [louliangsheng/daikin-air-sensor](https://github.com/louliangsheng/daikin-air-sensor)
二次开发。上游仓库包含拆机刷机教程、ESPHome 配置（含 PM2005 / PM2105 / CM1106 /
ZE08-CH2O 头文件），以及把设备伪装成米家温湿度计 3 Pro 的 `miot-t3pro` 固件。

检查时上游仓库**没有附 LICENSE 文件**，因此上游代码默认保留所有权利。
本仓库中的派生部分（`firmware/main/app_main.c`、`gatt_miot.c`、`sensors.c` 等
来自 `miot-t3pro/esp32/t3pro_adv`）版权归原作者所有，本项目没有对其重新授权。

如果你是上游作者，希望调整署名方式或移除相关代码，请开 issue 联系。

## 第三方头文件与参考

| 内容 | 来源 |
| --- | --- |
| PM2105 / PM2005 头文件 | [严泽远 / nixieclock](https://github.com/nixieclock) |
| ZE08-CH2O 甲醛头文件 | [MiWyf/ze08-ch2o-esphome](https://github.com/miwyf/ze08-ch2o-esphome) |
| CM1106 头文件 | [LeoDJ/ESPHome_Nodes](https://github.com/LeoDJ/ESPHome_Nodes) |
| miot-t3pro ESP32 移植 | [MYHealer](https://github.com/MYHealer)（上游 PR #17） |
| 拆机刷机教程 | C佬，[B 站视频](https://www.bilibili.com/video/BV1PY4y1y7sE) |

## 本仓库原创部分

`gateway/`、`mac/`，以及 `firmware/` 中新增的 `net.c`、`led.c`、`calib.c`
和相应头文件、构建脚本、网页资源，由本项目编写，采用 MIT 许可证（见 LICENSE）。
