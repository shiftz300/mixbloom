# 蓝牙发送与 BlueBloom 的实现对照

对照基线为项目构建脚本锁定的 [BlueBloom v1.1.3](https://github.com/Ryan83602/bluebloom-lhdc/tree/c68eb01f6897453fb66394047ad6603f4c8a33e8/Engine)。以下对照基于源码。真机数据来自 MixBloom，未在这台 Mac 上安装或运行 BlueBloom 做性能对测。

## 最影响使用的差异

| 优先级 | BlueBloom 的处理方式 | MixBloom 的差距与本轮处理 |
| --- | --- | --- |
| 高 · 首连 | [等待系统发布耳机，释放原音频通道后利用尚未断开的底层连接](https://github.com/Ryan83602/bluebloom-lhdc/blob/v1.1.3/Engine/A2DPSource.m#L542-L601) | 之前每轮都和系统同时申请 AVDTP，可能拿到一个能打开却不回应 Discover 的通道。[Direct.m](../Experiments/Bluetooth/Direct.m) 现在先让两个公开 API 客户端参与建链，等系统发布耳机后再交接。前两轮尝试交接，最后一轮保留原路径。仍会短暂中断耳机。 |
| 高 · 拥塞 | [非阻塞写入、保留未完成的包、按实际时间更新速率](https://github.com/Ryan83602/bluebloom-lhdc/blob/v1.1.3/Engine/MediaStreamer.m#L510-L636)。[采集积压超过 400 ms 时只留最近约 100 ms](https://github.com/Ryan83602/bluebloom-lhdc/blob/v1.1.3/Engine/SystemAudio.m#L344-L359) | 原先发送时钟落后 200 ms 就退出，可能突然恢复外放。[BluetoothStream.swift](../Sources/BloomCore/BluetoothStream.swift) 现在区分迟到和长时间无进展。[Probe.m](../Experiments/Bluetooth/Probe.m) 的菜单直连路径在未编码队列超过约 300 ms 时保留最近约 100 ms，保留换档指令，限制追赶速度。极端拥塞时仍可能听到跳音。 |
| 高 · 写入确认 | [独立传输线程检测停止写入](https://github.com/Ryan83602/bluebloom-lhdc/blob/v1.1.3/Engine/MediaStreamer.m#L586-L636)，[尝试在同一信令链路重建媒体流](https://github.com/Ryan83602/bluebloom-lhdc/blob/v1.1.3/Engine/A2DPSource.m#L1994-L2025) | [媒体写入](../Experiments/Bluetooth/MediaWrites.h) 已改用公开的异步接口，最多四包在途，按标识处理乱序回调，首包和换档等待写完成。持续失败仍回退原输出。后续可单独重建媒体通道，减少整机断连。 |
| 中 · 自适应 | [V5 滤除短突发，持续积压时降档](https://github.com/Ryan83602/bluebloom-lhdc/blob/v1.1.3/Engine/LhdcEncoder.m#L125-L170)，[失败后延迟升档](https://github.com/Ryan83602/bluebloom-lhdc/blob/v1.1.3/Engine/BitrateAdapter.m#L155-L193) | 新增可选 V5 自适应，从 400 kbps 开始，按设备能力与包长筛选。固定档不自动改变。LDAC 使用经过时间和待处理帧估算队列深度。尚未实现跨连接记忆不稳定档位。 |
| 中 · 空闲功耗 | [静音约四秒后暂停媒体传输](https://github.com/Ryan83602/bluebloom-lhdc/blob/v1.1.3/Engine/A2DPSource.m#L2075-L2095) | 直连期间没有应用播放也会发送静音，可能增加耗电并影响多设备切换。后续可在无合格应用时自动挂起、恢复，保留 Bypass，不增加菜单按钮。 |

## 保留的设计选择

- [BlueBloom 的 ClassicXPC](https://github.com/Ryan83602/bluebloom-lhdc/blob/v1.1.3/Engine/ClassicXPC.h#L1-L13) 直接使用 bluetoothd 私有协议。MixBloom 使用公开 IOBluetooth，由两个按需退出的进程分别持有信令和媒体通道。没有加入驱动或常驻服务。
- [上游无驱动采集路径](https://github.com/Ryan83602/bluebloom-lhdc/blob/v1.1.3/Engine/SystemAudio.m#L92-L145) 使用全局 Tap、漂移补偿，另有格式转换逻辑。MixBloom 只合并同一输出上符合条件的应用，不捕获 Bypass，不改硬件采样率，不加入 EQ 或重采样。其他设备、系统提示音和直通应用仍可能从原输出发声。
- 蓝牙写入成功只能证明发送端提交了包。切换时先等首包再显示选中状态。实际解码、听感和长时间续航需要单独验收。

## 本轮真机记录

Moondrop Golden Ages 2，LHDC V5，96 kHz，独立全零 PCM 测试应用。只使用临时偏好。

| 轮次 | 首次尝试 | 发送端结果 | 退出 |
| --- | --- | --- | --- |
| 1 | 接通 | 1,137 包。自适应升至 500 kbps，手动切至 320 kbps，Bypass 通过 | 系统立体声恢复 |
| 2 | 接通 | 1,143 包。自适应升至 500 kbps，手动切至 320 kbps，Bypass 通过 | 系统立体声恢复 |
| 3 | 接通 | 1,261 包。默认输出发生变化，发送停止，未完成换档 | 系统立体声恢复 |

三轮编码进程均报告积压丢弃 0 帧。该计数不覆盖无线丢包、耳机解码或上游采集缺口。第三轮按未通过完整流程记录。样本量不足以估算可靠性。LDAC 先前已通过菜单测试，本轮未在新时序下重测 LDAC 耳机。复测方法见[架构与验收](architecture.md#设备行端到端测试)。
