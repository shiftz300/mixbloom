# MixBloom 架构与验收

0.1.0 本地原型。已实现系统输入、输出管理和按应用调音。下文区分已测行为与实机验收目标。

**首版只交付一个 MixBloom.app，使用公开 API，不安装音频驱动、系统插件或后台服务。** 输出选择包含 macOS 已连接的蓝牙耳机。LHDC V5 和 LDAC 保留为无驱动可行性实验，见第 5 节。

## 1. 用户实际看到什么

```text
  MixBloom                     [开关]
  ───────────────────────────────────
  🔊  🎙
    BlackHole 2ch
    MacBook Pro 扬声器    🔊 ───●──  62%
    XD05 Pro
    蓝牙耳机             🔊 ────●─  80%
  ───────────────────────────────────
  应用
    Safari               🔊 ──●───  40%
    音乐                  🔊 ─────● 100%
    Ableton Live                Bypass
  ───────────────────────────────────
  偏好设置…
```

示意数值、设备音量能力与耳机状态仅用于排版。实际以 HAL 的可写属性、当前输出和耳机协商结果为准。

- 面板顶部与菜单栏右键菜单共用 MixBloom 开关。关闭后停止应用调音和自定义蓝牙发送，保留系统蓝牙和设备控制。
- 点设备名切换默认媒体输出。点喇叭静音，拖滑杆只调该行，不连带切换输出。设备没有可写音量或静音属性时分别隐藏对应控件，不加全局软件增益。麦克风标签仅管理输入设备、静音和可写输入增益，不录制麦克风。切换标签不改变设备。系统提示音输出保持原样。
- 应用行只列有输出活动的应用，合并能明确归属的辅助进程。显示原生图标、名称、静音、0–100% 音量。右键勾选「Bypass（始终直通）」后以只读状态替换该行的音量控件。不为了电平表采集音频。
- 首版把「输出选择」定义为系统默认输出。应用自己指定声卡时尊重它的选择。跨设备逐应用分流涉及独立时钟，即便标称采样率相同也可能漂移，暂不提供。无 EQ、增益放大、音效、设备优先级和多输出。
- 设置默认显示「通用」和「蓝牙」，支持登录时打开、直通应用列表、蓝牙自动切换及编码参数。在「通用」勾选「实验性选项」后，单独显示编码测试标签页。原生外观、键盘导航、VoiceOver。菜单栏使用系统喇叭图标，跟随当前输出的音量与静音属性。

## 2. 技术栈和模块

建议以 Apple Silicon、macOS 14.2+ 为开发基线。14.2 是公开 Process Tap 创建接口的起点，最低支持版本由实测决定。

| 模块 | 技术栈 | 职责与限制 |
| --- | --- | --- |
| App / UI | Swift 6、AppKit、SwiftUI、Observation | LSUIElement、NSStatusItem、无箭头 NSPanel 承载 NSHostingView，独立设置窗口。主线程只展示快照、发送意图 |
| CoreAudio | Core Audio HAL、AudioObject 属性监听、NSWorkspace | 枚举输入、输出、进程和实际使用设备，读取能力，监听热插拔、默认输出、格式和进程生命周期。设备写操作经 AudioCoordinator 串行执行，输入与输出分开 |
| Mixer | Swift 串行控制队列、CATapDescription、私有 Aggregate Device | 根据直通策略决定何时建立或销毁每个应用的会话。只绑定该应用正在使用的同一输出流 |
| GainRT | C11、AudioDeviceIOProc、无锁原子量 | 只做 Float32 乘法、静音与短增益斜坡。实时回调不分配、不加锁、不调用 Swift/ObjC、不查 HAL、不写日志 |
| 系统集成 | ServiceManagement、UserDefaults、OSLog | 保存每个应用的 Bypass、音量和静音偏好，不持久化 PID、AudioObjectID 或音频。无数据库、常驻守护进程和定时扫描 |
| 构建 / 测试 | Swift Package Manager、Checks、原生回环测试 | 单个应用 target，直接编译实时 C 文件，另设测试 target。无需额外 UI 框架或上游完整构建系统 |

```text
NSStatusItem → SwiftUI 面板 → AppModel (@MainActor)
                              ↓ 用户操作 ↑ 状态快照
                              ▼
                       AudioCoordinator ← HAL / NSWorkspace 事件
                       ├─ OutputController   默认输出、硬件控制
                       └─ MixerPolicy        按应用读取 Bypass、判断格式
                          └─ TapSession      每个需要衰减的应用一份
```

控制队列串行处理所有变更。监听通知合并后重新读取 HAL，以进程对象集合、设备 UID、输出流和采样率判断是否需要重建。默认设备以 HAL 回读为准。应用滑块显示已保存的目标，创建或运行失败时显示直通及重试入口。没有调音会话时，MixBloom 不启动音频 I/O。

## 3. 两条音频路径

| 情况 | 实际路径 | MixBloom 持有的资源 |
| --- | --- | --- |
| 该应用开启 Bypass，或 100% 且未静音 | 应用 → macOS → 原输出 | 该应用零 Tap、零聚合设备、零 IOProc，其他应用独立 |
| 用户主动衰减或静音 | 指定应用和设备流 → 私有 Tap → 私有聚合设备的 IOProc → 同一输出 | 每个受控应用一套会话。其他应用保留原路径 |

两条路径均可使用系统蓝牙输出。文中的「私有」仅指 Core Audio 对象限创建进程可见。Tap 和临时聚合设备均由公开 API 创建，随会话销毁，不安装 HAL 插件，不发布常驻输出。

### 应用调音的生命周期

1. 先按应用身份读取 Bypass，命中立即返回。其余应用按实际输出 UID、独占状态和流格式判断。首版只支持单输出、单立体声流、兼容的 Float32 布局。聚合输出、多通道、归属不明或格式不兼容时显示「暂不可调」。不展开用户聚合设备，不回退到全局或立体声混缩 Tap。
2. 首次需要调音时，通过系统音频捕获授权流程创建指定进程组、设备 UID 和流的私有 Tap。使用 `.mutedWhenTapped`，仅在读取期间抑制原声。配置包含该 Tap 和同一输出的私有聚合设备，以原输出为时钟，不开启漂移补偿。禁用物理输入并核对格式，失败即回收。私有聚合设备永不设为默认。
3. 新建聚合设备后异步检查流是否就绪，间隔 10 毫秒，等待上限 400 毫秒。等待期间切换 Bypass 会取消该应用的待建会话，其他应用与蓝牙发送不必等待。启动前再次核对设备 UID、独占状态、进程输出和采样率，按最新的音量启动 IOProc。拖动只更新目标增益，不重建会话。禁止 EQ、限幅、重采样和跨时钟缓冲追赶。该约束针对 MixBloom 自身，无法保证 macOS、应用或硬件内部不转换。
4. 恢复 100% 且取消静音、应用停止输出或退出、用户为该应用开启 Bypass、其输出格式变化、设备消失或睡眠时，仅对受影响会话停止 I/O，销毁 IOProc、聚合设备、Tap，释放监听和回调上下文。创建中途失败也逆序清理。旧会话未释放前不启动新会话，不做双路交叉淡化。
5. 应用重新播放、重启、设备重新就绪或唤醒后，自动重新匹配已保存规则。只有非 Bypass、需要调音且设备格式兼容的应用才建会话。独占结束或格式稳定后依事件自动重试一次，失败等待下一次有效状态变化。无全局开关、无手动恢复步骤。

**静音的边界**　用户把已静音的应用设为 Bypass，或会话因设备失效而释放时，该应用可能恢复原音量。恢复静音规则前也可能短暂出声。仅启动或退出 Bypass 应用不会释放其他应用的会话。

技术依据见 [Apple 的 Core Audio Tap 示例](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps)、[读取期间静音的语义](https://developer.apple.com/documentation/coreaudio/catapmutebehavior/mutedwhentapped) 和 [系统音频用途声明](https://developer.apple.com/documentation/bundleresources/information-property-list/nsaudiocaptureusagedescription)。

## 4. Bypass 按应用持久生效

**实体设备验收目标为同一台 XD05 Pro 上 Live 直通、Safari 40%、音乐静音同时生效。** Bypass 只跳过指定应用的调音。用户主动调整设备音量、选择蓝牙输出等设备级行为仍对该输出生效。

### 配置与优先级

- 名单由用户维护，不硬编码 DAW，不自动保留整台声卡。可以从应用行勾选，也可以在设置里通过 .app 选择器预先加入尚未启动的应用。
- `AppRules` 用 UserDefaults 按宿主 Bundle ID 保存 `{bypass, volume, muted}`，默认关闭 Bypass、100%、未静音。进程号和 HAL 对象只用于当前会话。可靠归属的 helper 跟随宿主，无法确认归属的进程保持直通，不能按显示名称猜测。
- 启动时先加载规则再订阅并枚举音频进程。创建或重建前复核当前规则。用户开启 Bypass 时先使该应用的待建任务失效，再回收它自己的会话。保留原音量与静音偏好，取消勾选后自动应用。
- 优先级依次为「Bypass → 不兼容或独占时临时直通 → 100% 且未静音时原路播放 → 按保存值调音」。临时不可用不会改写用户规则，UI 区分「Bypass」与「暂不可调」。

| 事件 | Live 已设 Bypass | Safari 已设 40%，同一输出 |
| --- | --- | --- |
| 登录、重启 MixBloom、应用更换 PID | 从首次发现起跳过，永不加入 Tap 进程列表 | 有输出且已授权后自动应用 40% |
| Live 打开、退出、重开音频引擎，设备仍可共享且格式不变 | 不建会话，不改设备 | 原会话继续运行，不重建、不跳回 100% |
| Live 引起实际设备格式变化、断连或独占 | 保持直通 | 仅在该会话实际失效或不兼容时释放。设备重新可共享且格式稳定后自动恢复 40% |
| 在 Live 上切换 Bypass | 仅更新 Live 自身规则与会话 | 不受影响 |

不写物理设备采样率、时钟源、缓冲大小或 Hog Mode，不重启 coreaudiod，不抢回默认输出。Bypass 不能保证其他应用的 I/O 不影响声卡独占。若共享模式下 Safari 的聚合设备妨碍 Live 重新打开，视为实现缺陷，优先排查会话持有与释放，不能通过关闭其他应用调音来通过验收。

FineTune v1.9.0 的 [AudioEngine](https://github.com/ronitsingh10/FineTune/blob/v1.9.0/FineTune/Audio/Engine/AudioEngine.swift) 存在重置音量仍保留 Tap 的路径，[ProcessTapController](https://github.com/ronitsingh10/FineTune/blob/v1.9.0/FineTune/Audio/Engine/ProcessTapController.swift) 支持切换时同时持有新旧聚合设备。其[排障文档](https://github.com/ronitsingh10/FineTune/blob/v1.9.0/guide/troubleshooting.md)也提到 DAW 兼容性。这些是测试线索，尚未定位本机故障原因。

## 5. 蓝牙耳机与无驱动增强实验

### 首版直接使用系统输出

已连接并由 macOS 发布的蓝牙耳机与 USB DAC 共用 `AudioCoordinator`。HAL 提供名称、设备 UID、传输类型和音量能力。「连接时切换输出」默认关闭，启用后仅响应新增的单个蓝牙输出，不在启动时重选已有设备。选择耳机只切换默认媒体输出，系统负责连接、协商与编码。没有可靠的协商结果就不展示编码名称。耳机断开或切换通话模式时，按实际设备和格式变化处理相关会话，不主动抢回输出。

无需安装 BlueBloom、BlackHole 或自研驱动。无需额外的蓝牙扫描、连接服务、驱动安装器或管理员权限。应用调音仍需系统音频捕获授权。

### LHDC V5 与 LDAC 的验证顺序

BlueBloom-LHDC 的 [SystemAudio.m](https://github.com/Ryan83602/bluebloom-lhdc/blob/v1.1.3/Engine/SystemAudio.m#L92-L135) 提供无驱动路径，但会使用全局立体声 Tap，读取期间抑制原输出，且聚合设备开启了漂移补偿。直接复用会把 Bypass 应用也纳入处理范围。因此不采用这条路径。上游 [ClassicXPC](https://github.com/Ryan83602/bluebloom-lhdc/blob/v1.1.3/Engine/ClassicXPC.h) 另外依赖 bluetoothd 的私有协议。移除驱动本身无法消除这项依赖。

1. **先验证传输。** 在独立实验中仅使用公开 [IOBluetooth L2CAP](https://developer.apple.com/documentation/iobluetooth/iobluetoothdevice/openl2capchannelsync%28_%3Awithpsm%3Adelegate%3A%29) 接口，用本地测试信号分别验证 AVDTP 协商、LHDC V5 与 LDAC 编码、稳定传输、断开和交还系统。能打开通道不代表能与 macOS 的 A2DP 管理共存。
2. **再验证音源。** 只对明确选中的非 Bypass 测试进程做定向 Tap，检查增益只应用一次、原输出无重复播放、采样率一致、长时间无累积漂移。不能把全局采集、重采样或拦截 DAW 当作后备方案。
3. **最后验证输出语义。** 定向发送只证明特定应用可以出声，本身不会创建可供 macOS 或 DAW 选择的系统输出。若只能做应用内转发，须另行评审，不把它伪装成系统默认输出。未同时满足无驱动、公开接口、Bypass 与输出选择要求前，正式版继续走原生蓝牙，不引入隐藏兼容路径。

本地应用内置按需运行的 CodecProbe 测试程序。设置页直接传入编码器、采样率及码率，默认只编码离线静音信号。选择已连接的耳机作为测试目标时，使用公开接口尝试协商和发送静音包。退出或超时后结束测试进程。编码器不接入日常系统播放，不加载上游驱动和私有蓝牙协议。

### 设备行直接切换

耳机行的调节按钮使用 AppKit 原生菜单，沿按钮右边缘向下展开。第一层列出系统、LHDC V5 和 LDAC。自定义编码开始发送后，菜单底部显示采样率及当前档位，展开子菜单可切换自适应或固定码率。

选择「系统」走原生蓝牙链路。明确点选 LDAC 或 LHDC V5 时，MixBloom 按当前默认输出的实际采样率连接指定耳机。耳机本身已是默认输出时，预期系统回退到内置扬声器。如果回退结果与预期不一致则停止发送。只有首包写入成功才勾选编码并保存参数。菜单只改码率时，下一批完整编码帧切换档位，延续 RTP 时钟与包序号，不重连。按设备保存的设置不会在开机时自行接管耳机。

`Direct.m` 在同一个 CodecProbe 包内按需运行两个临时进程，分别持有 PSM 25 的信令和媒体通道。只对用户点选的设备断开重连。检测到耳机输入正被使用时拒绝接管。两个客户端先参与建链，前两轮等待系统发布立体声后再交接，最后一轮保留建链后直接打开信道的路径。发现超时可在原信道重试一次。信道占用或超时最多尝试三轮。能力不匹配直接回退，不偷偷替换编码。取消、切换、退出或协商失败后关闭媒体流并尝试恢复系统立体声。不会强制覆盖用户期间选择的其他默认设备。

传输期间 macOS 可能移除原蓝牙设备。面板临时保留耳机行和停止入口。菜单里的耳机音量和静音作用于发送混音。只收集同一默认输出上支持调音、未开启 Bypass 的应用。每个应用先做已有增益，再合并立体声 PCM，最后一次转换为 24 位。空闲时发送静音保持连接。Bypass、其他设备、系统提示音和无法建立 Tap 的应用仍可能从原输出发声。系统音频捕获权限是应用转发的必要条件。不会向系统注册新的输出设备，也不会更改 macOS 的全局蓝牙编码。

面板显示且有蓝牙输出时，后台读取 `system_profiler SPBluetoothDataType -json` 报告，默认每分钟更新一次。关闭面板即停止刷新。只解析已连接设备的电量，优先匹配地址，无法从 UID 获取地址时才按唯一名称匹配。优先显示总电量，其次显示左右耳中较低的一侧。

系统当前选中名称唯一的蓝牙耳机时，刷新间隔缩短到 15 秒。每次刷新后通过 `log show` 查询最近 3 秒内 bluetoothd 的 AuLQ 诊断，仅读取与设备名匹配的活动链路编码和码率。诊断缺失、格式变化或匹配不唯一时不写入新值。MixBloom 直接发送时，使用编码器在首包、切换档位和自适应调速后回报的码率。

电量和系统编码、码率按设备 UID 缓存在内存中。重新打开面板时先显示本次连接上次读到的值，后台刷新后仅更新发生变化的项目。无有效读数时保留缓存，首次读取前留空。设备断开或系统唤醒后清空相应缓存。自定义编码接管时清除该耳机的系统编码缓存。

### 实验性定向发送

耳机选择与离线编码共用 CodecProbe。若 HAL UID 带蓝牙地址则仅按地址匹配，设备改名后仍可识别。地址不可用时仅接受唯一的已连接同名设备。使用公开 IOBluetooth 信道，按事务号接收单包或分片 AVDTP 响应。错误提示区分信令通道、媒体通道、端点占用、编码不兼容、配置拒绝、打开拒绝、启动拒绝、响应超时和包大小限制。LDAC 使用 679 字节的编码工作区，按实际通道 MTU 将完整编码帧重新分组，每个 RTP 包独立写入帧数、序列号和时间戳。V5 按实际编码帧长度加 14 字节包头检查，同时满足编码器自身的最小缓冲要求。

独立的单应用模式保留原有路径。在设置页选定编码、采样率与码率后，右键正在播放且未开启 Bypass 的应用，选择「蓝牙发送」和目标耳机。同一时间仅发送一个应用，路由不持久化。当前实现要求耳机已连接、有空闲端点且输出采样率完全一致。蓝牙由 macOS 占用时可能无法建立第二条通道，不会强制断开。此功能不会创建系统输出设备，也不接管全局音频。

编码进程先协商、打开媒体通道并初始化编码器，主程序收到就绪消息后才将指定应用的 Tap 转到预分配的单生产者单消费者队列。增益只处理一次，正常发送时本地回放缓冲置零。控制队列读取 PCM 并转换为 24 位立体声整数，通过本地 socket 交给编码进程，不改采样率。首个媒体包收到写完成回调后才显示发送状态。切换 Bypass、进程或路由改变、队列积压、发送失败或编码器退出时回到原路径。断开可能恢复外放。

### 蓝牙媒体写入

`MediaWrites.h` 使用公开的 IOBluetooth `writeAsync:length:refcon:`。每个发送进程只有一条媒体流，最多同时占用四个独立的 1,000 字节缓冲区。提交前复制整包并分配递增标识，只有匹配通道与标识的回调才能释放槽位。迟到的重复回调不会影响已复用的槽位。自适应码率估算计入尚未完成的帧。AVDTP 信令仍按请求、响应顺序独立处理。

队列满时，发送进程运行事件循环等待，不阻塞 Core Audio 的 IOProc。只有未被系统接受的临时资源错误才重试。同一包等待 500 毫秒仍无写完成回调时，向主程序报告超时并退出发送。收到错误回调后不重发已接受的包。首包、码率变更首批数据、正常结束都等待在途写入完成。完成回调只确认本机蓝牙栈的写入结果，无法验证耳机端解码。

## 6. 登录启动与授权

「登录时打开 MixBloom」仅在右上角齿轮打开的设置页中提供。用户开启后使用 [SMAppService.mainApp](https://developer.apple.com/documentation/servicemanagement/smappservice/mainapp) 注册，关闭即注销。读回系统状态，待批准时提供系统设置入口。登录后只显示菜单栏图标，不打开窗口、不切换设备、不自动接管耳机。没有登录前的后台进程。

仅切换输出、调设备音量无需启用应用调音。首次调应用音量时说明 `NSAudioCaptureUsageDescription`，拒绝后保留输出面板。登录启动与音频授权相互独立。不请求麦克风权限，不保存音频。

## 7. Apache-2.0 与源代码边界

MixBloom 原创代码采用 Apache-2.0。按文件和实际链接清单核对依赖，保留第三方原许可证、版权、修改说明和必要 NOTICE。下表中蓝牙组件仅供独立实验评估。

| 来源 | 处理 |
| --- | --- |
| [FineTune v1.9.0](https://github.com/ronitsingh10/FineTune/blob/v1.9.0/LICENSE) | GPLv3。仅参考功能和故障现象，从 Apple 公开接口独立实现，禁止复制、翻译或链接上游实现 |
| [Blue Bloom 原始代码](https://github.com/Ryan83602/bluebloom-lhdc/blob/v1.1.3/LICENSE) | MIT。仅评估公开协议相关实现，保留归属。排除上游驱动、ClassicXPC 与完整构建 |
| [LHDC V5](https://github.com/Ryan83602/bluebloom-lhdc/blob/v1.1.3/third_party/README.md) | liblhdcv5 以 Apache-2.0 提供，另有 BSD FFT 声明。LHDC 家族仅接入 V5，独立实现编码器注册 |
| [LDAC](https://android.googlesource.com/platform/external/libldac/+/refs/heads/main/) | 使用 AOSP 的 Sony libldac 编码器与自适应码率模块，Apache-2.0，保留 LICENSE 和 NOTICE |
| 其余编码器 | 完整上游构建含 GPLv3 的 LHDC V2–V4 / LLAC，排除相关源文件、依赖、符号与静态库。不带 aptX 等其他自带编码器。两种增强编码均不可用时保留 macOS 原生蓝牙 |

见 [Apache 基金会的 GPL 兼容性说明](https://www.apache.org/licenses/GPL-compatibility.html) 与 [BlueBloom 的构建依赖](https://github.com/Ryan83602/bluebloom-lhdc/blob/v1.1.3/Engine/BUILD.bazel)。发布前独立核对编码器分发涉及的专利和商标要求，开源许可清单不替代这一步。

## 8. 文件结构

主程序与集成测试共用音频核心。蓝牙实验独立编译。调试用回环入口由 DEBUG 条件编译隔离。

```text
mixbloom/
├── Package.swift
├── Sources/
│   ├── MixBloom/
│   │   ├── main.swift                 # 菜单栏、窗口、睡眠和退出
│   │   ├── AppModel.swift             # 主线程快照、登录项与偏好
│   │   └── UI/{Panel,SettingsView}.swift
│   ├── BloomCore/
│   │   ├── Bluetooth.swift            # 编码参数及连接切换策略
│   │   ├── HeadsetBattery.swift       # 蓝牙耳机电量
│   │   ├── BluetoothStream.swift      # 定向发送与编码器握手
│   │   ├── HAL.swift                  # 设备与进程枚举、属性读写
│   │   ├── Rules.swift                # 按应用保存规则与会话决策
│   │   ├── AudioCoordinator.swift     # 监听、串行调度与资源回收
│   │   ├── TapSession.swift            # 定向 Tap 与临时聚合设备
│   │   └── LoopbackCheck.swift         # 仅调试
│   ├── GainRT/{GainRT.c,include/GainRT.h}
│   └── Checks/main.swift
├── Resources/{Info.plist,Icon/Mark.png}
├── Tests/{SilentSource.c,DeviceReopen.c,BluetoothProbe.m,HeadsetReconnect.m}
├── Experiments/Bluetooth/{Probe.m,Direct.m,MediaWrites.h}
├── scripts/{build.sh,Icon.swift,smoke.sh,bluetooth.sh}
├── README.md
├── LICENSE
└── NOTICE
```

## 9. 实施与验收顺序

| 阶段 | 先验证什么 | 通过标准 |
| --- | --- | --- |
| P0 Bypass 与调音并行 | 用 Ableton Live 12 Suite 建立无 MixBloom 的重开基线。一次勾选 Live Bypass，Safari 40%、音乐静音，三者共享同一设备。重启应用、MixBloom 和登录会话，切换内置与 USB DAC，在支持的采样率和缓冲大小下反复重开引擎 | 每种可用组合 20 轮。Live 零 Tap，相对基线无新增失败。共享格式不变时检查 Safari 会话 ID 和增益、音乐静音均不变。实际格式切换后自动恢复。全过程无需手动切换，不写物理设备格式 |
| P1 原生面板 | 默认输出、固定音量设备、BlackHole、设备拔插、外部切换、登录项、拒绝授权 | 无调音时零音频 I/O，菜单开关不改变路由。登录不弹窗，拒绝权限后仍可选输出 |
| P2 应用音量 | 多进程应用、并发调音、静音、拖动至 100%、退出、睡眠唤醒、HAL 重启与每步创建失败 | 无重复播放、无遗留会话，故障时显示真实状态。长时间同设备播放检查帧数、丢帧和时钟漂移，不兼容的设备保持直通 |
| P3 原生蓝牙 | 在没有第三方音频驱动的系统上验证耳机选择、音量、断连、重连和切换通话模式 | 与系统输出列表一致，只有一行，无常驻虚拟设备。安装和移除不改动 HAL 目录，无提权提示 |
| 单独实验 | 先测公开蓝牙传输，再测定向音源，最后核对系统输出语义 | LHDC V5 和 LDAC 分别记录结果。实验失败不影响原生蓝牙，不增加驱动或私有 API |

### 本机已验证

- 在 macOS 27.3.1 上构建、签名并打开原生面板。可枚举五个输出，XD05 Pro 为当前输出。未调整默认设备或硬件采样率。
- 使用已有的 BlackHole 2ch 测试。三轮独立创建和回收都在回调中匹配到已知 PCM 标记，检查了左右声道 40% 增益与静音。并行打开和退出 Bypass 测试进程 20 轮，原会话身份保持，随后测试开启 Bypass 回收会话和关闭 Bypass 恢复增益。
- 两个独立编码器均以 48 kHz、24 bit 双声道静音输入完成 48,000 帧离线编码与 RTP 封包。MTU 为 679 字节，LDAC 125 包，LHDC V5 100 包。设置页提供的 71 组参数均已通过离线编码测试。未进行耳机端解码与试听。
- 通过 BlackHole 将测试进程的实时 PCM 经增益、环形队列、本地 socket 送进两种编码器。离线接收端确认首包，检查了编码器退出、主动停止、100% 释放和控制器重启。未验证耳机端收包和实际音量。
- 在 XD05 Pro 和 MacBook Pro 扬声器分别运行 20 次无测试 Tap 的 HAL 重开，再各运行 20 次保持 40% 调音会话的 HAL 重开，80 次均成功。两台设备均为 96 kHz、512 帧，使用静音输出，FineTune 保持运行。基线只表示未启用测试 Tap。
- Live 12.4.3 在原本没有输入和输出设备的状态下打开了一次 XD05 Pro，随后恢复 No Device。Live 显示 96 kHz、64 Samples。监视器确认 Live 与测试进程同设备，原调音会话保持。界面自动化中断，不能计为 20 轮 Live 验收。
- BlackHole 44.1 kHz 实时回环。LHDC V5 和 LDAC 在本地接收端各持续发送约 45 秒，分别向编码进程写入 1,984,512 和 1,986,730 帧。LDAC 运行期间人为延迟另一测试应用的就绪检查 450 毫秒，随后取消、重建、静音并直通第二个应用，原会话保持。另测了模拟 HAL 重启后恢复原增益。这些测试不能代表无线传输或实际系统休眠。
- 模拟耳机验证了重名和断连、分片响应、无空闲端点、配置被拒、信令和媒体通道错误、MTU 限制及结束清理。两种编码各校验了 48,000 帧的包长度、序号和时间戳。
- Moondrop Golden Ages 2 由 macOS 管理时，直接打开 PSM 25 得到 L2CAP 454。独立重连实验使用两个临时进程，在基础连接建立前分别注册 IOBluetooth 客户端，分开处理信令和媒体。耳机在 LHDC 模式下报告了 SBC、AAC、LHDC V5 和一个旧版 LHDC 端点。在 LDAC 模式下报告了 SBC、AAC 和 LDAC。
- 一轮 V5 实测通过配置、打开和启动，按 44.1 kHz、400 kbps、MTU 672 提交了 91 个静音包，共 43,680 帧。发送后额外重连一次才恢复系统 A2DP。最后一轮复测在 Discover 超时，系统立体声已恢复。两次均保留 XD05 Pro 输出和 MacBook Pro 麦克风输入。静音写入成功只验证发送端，未验证解码、听感或稳定播放。
- LDAC 模式首次打开媒体通道返回 454，再次测试时完成配置、打开和启动。44.1 kHz、自适应起始 606 kbps、MTU 672 下提交 228 个静音包，共 43,776 帧。测试程序完成系统立体声恢复，随后恢复原耳机麦克风，XD05 Pro 仍为默认输出。未验证持续播放或耳机端解码。
- 设备行端到端验收使用实际 SwiftUI 菜单和独立静音应用，其他应用全部排除。Moondrop Golden Ages 2 在 LDAC 模式、XD05 Pro 96 kHz 下通过。最后一轮先遇到发现超时和媒体通道失败，第三轮自动接通，发送 996 个包、774,400 帧。测试中开启和关闭 Bypass，自适应切换至 330 kbps，选择「系统」并验证立体声设备重新出现。另一次开发测试在三轮失败后回退，仍有连接竞争风险。
- 同一副耳机切回 LHDC V5 后，首次菜单测试三次发现超时，自动回退。第二轮在第三次尝试接通，96 kHz 下发送 807 个静音包、774,720 帧（8.07 秒）。测试应用开启并关闭 Bypass，码率从 400 切到 320 kbps，未重连。选择「系统」后 A2DP 立体声恢复，默认输出仍为 XD05 Pro，默认输入仍为 MacBook Pro 麦克风。两种编码均已验证菜单发送和换档，未验证耳机端解码或实际听感。
- 未完成独占模式、睡眠唤醒、真实登录、稳定重连及长期播放。Live 多轮及跨采样率验收暂缓。

- 调整交接时序后的三轮 LHDC V5 菜单复测均在首次尝试接通。前两轮通过 Bypass、自适应、固定档和恢复。第三轮默认输出变化后停止发送。见 [BlueBloom 源码对照与复测数据](bluebloom-review.md)。

- 异步写入验收使用同一副耳机的 LHDC V5 模式，两轮各提交 1,144 个静音包，均收到 1,144 次成功回调，未丢弃积压输入。第二轮观测到最大提交调用时长 0.38 ms，最长完成等待 15.44 ms。LDAC 通过模拟接收端验证，尚未在异步版本上真机复测。

### 复测命令

调试包写到 `.build/integration`，不覆盖正在使用的发布版。所有调音规则仅用于测试进程，测试脚本不写硬件格式。

```sh
scripts/bluetooth.sh --check-transport   # 模拟耳机，检查信令、封包和断开
scripts/smoke.sh                         # 已安装 BlackHole 2ch 时运行
MIXBLOOM_SOAK_SECONDS=45 scripts/smoke.sh # 每种编码持续发送 45 秒到本地接收端
scripts/smoke.sh --device "XD05 Pro"     # 仅支持无输入流的内置或 USB 输出
scripts/smoke.sh --watch "XD05 Pro" com.ableton.live
# 手动在目标应用中重开设备后，在另一终端停止监视
touch .build/integration/stop-watch
```

`--watch` 只监视目标应用，测试进程发出全零 PCM，超时 15 分钟自动退出。


### 设备行端到端测试

以下命令需要 macOS 14.4 及以上，会断开重连指定的耳机。测试只把全零 PCM 测试进程纳入路由，使用临时偏好，结束后交还系统。根据耳机当前公布的编码选择 `ldac` 或 `v5`。

```sh
scripts/smoke.sh --menu "Moondrop Golden Ages 2" ldac
```

### 独立耳机诊断

`Tests/HeadsetReconnect.m` 只启用额外的命令行诊断入口，发布包与测试工具共用 Direct.m 中的连接逻辑。先把默认输入、输出和系统提示音切到其他设备，停止耳机上的播放及通话。检查命令只读取设备状态。

```sh
scripts/bluetooth.sh --reconnect-test --inspect "Moondrop Golden Ages 2"
```

以下命令会断开指定耳机并重连，按指定编码试发静音。若系统未恢复立体声，工具最多再做一次普通重连。末行分别记录测试返回值和系统输出端点，端点为 0 表示尚未恢复。

```sh
scripts/bluetooth.sh --reconnect-test --once "Moondrop Golden Ages 2"
# 只验证 LDAC 时用以下命令替代上一条
scripts/bluetooth.sh --reconnect-test --ldac "Moondrop Golden Ages 2"
```
