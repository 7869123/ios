# iOS 27 跨 App 音频与 PiP 字幕 PoC

## 最新补充（2026-12-10）：L06 字幕帧排版（尚未编译，真机未验证）

技术诊断 · 未验收。PiP 字幕帧现在检查 `CVPixelBufferLockBaseAddress` 的返回值和基址，失败时不绘制也不解锁，并在入队前解锁。显示文本不再固定截取最后 90 个字符，而是用与绘制相同的字体、矩形和选项测量，取能放下的最长尾部（`captionTail`：截断处加「…」，西文按词、中文按字，最多考虑最后 1000 个字符）。新增可移植测试 `CaptionFrameTests`（6 项）。PiP 中的实际显示效果尚未在真机验证（清单 15.30）。

## 最新补充（2026-12-09）：Astra 整仓复核 P01–P06（尚未编译，真机未验证）

依据对 main `4b04a11` 的整仓复核修改；定位仍是「技术诊断 · 未验收」。下列改动还没有经过 core-linux / poc-sdk 编译和测试。

| 发现 | 修正 | 可移植测试 |
|---|---|---|
| P01 自动轮转吞掉识别失败，把临时文本当最终文本 | 新增 `SpeechRequestLedger`，每个请求单独记录 partial / final / failed / 主动结束；收到 final 才进入下一个请求，报错或到期仍没有 final 判为中断，partial 保持临时标记，界面显示「自动轮转中断 N 段，未收到最终结果」；任务完成但结果未到时等到 2 秒截止 | `SpeechSessionTests` |
| P02 最终回调与音频封口之间的丢包窗口 | 投递逻辑移到 `SealableAudioDelivery`：回调先在独立 `endLock` 下写结束标记（按请求集合记录，旧请求的迟到回调不会覆盖当前请求的标记），再尝试 `lock.try()`；`drain` 每取一个包都复核请求令牌和结束标记 | `SpeechSessionTests` |
| P03 新会话重新显示上一会话字幕 | `SessionScopedText` 按会话归属字幕；PiP 每次 stop / prepare 重置占位文字；`PoCSession.start` 重置翻译状态和资源列表 | `SpeechSessionTests` |
| P04 PiP 停止不等系统确认 | `PictureInPictureLedger` 按 controller 身份记录；`SubtitlePiPProbe.stop()` 改为 `async -> Bool`、`prepare()` 改为 `async throws`，停止时等系统停止 / 失败回调或 `isPictureInPictureActive == false`，3 秒没确认返回 false 并显示可重试的失败；启动完成在停止之后会再停一次；用户关掉 PiP 也会记录 | `SpeechSessionTests` |
| P05 采集启动 / 停止等待没有截止时间 | `waitForValue(of:timeout:)`、`DeadlineRace`；`ScreenAudioProbe.release` 等 startCapture、stopCapture 各最多 5 秒，超时显示失败并保留所有权、禁止重启；迟到成功自动完成一次释放；`ProbeLifecycle` 新增 `releaseTimeout`、`retryFailedRelease` 等；`PoCSession` 外层 20 秒 | `ReleaseDeadlineTests` |
| P06 资源释放失败被界面隐藏 | 新增公开 `CaptureSessionStatus`、`CaptureResource`，`PoCSession.status` 列出未确认释放的资源（采集、画中画、识别、翻译）；Host 用单独一行红字显示，非空闲时禁用「授权并采集」，释放失败时停止按钮为「再次停止并释放」 | `ReleaseDeadlineTests` |

- 公开接口：`SubtitlePiPProbe.prepare()` → `async throws`，`stop()` → `async -> Bool`（`@discardableResult`）；`PoCSession.status`；新类型 `CaptureSessionStatus`、`CaptureResource`。
- 已知限制：PiP 停止 3 秒没确认时只能手动再次停止，不会在系统迟到确认后自动收尾；PoCSession 释放已超过 20 秒外层期限但还没结束时，采集迟到完成的那次通知仍可能被忽略（释放结束时会读到最终状态，影响很小）。
- 需要验证：`build_poc` 编译；真机上 Speech、ScreenCaptureKit、AVKit 回调时序，以及 2 / 3 / 5 / 20 秒这些截止时间是否合适。

## 最新补充（2026-12-02）：0417536 复核的三项竞态修正（SDK 编译与可移植测试通过，真机未验证）

依据独立只读复核（被复核提交 `0417536`）的三项高优先级发现与细化验收条件修改；定位仍是「技术诊断 · 未验收」。

| 发现 | 修正 | 可移植测试（core-linux / poc-sdk 的 `swift test`） |
|---|---|---|
| 旧启动任务能使新翻译会话失效：A 迟到调用 `pipeline.start()`，或拿到旧 handle 后迟到调用无条件 `pipeline.stop()` | 新增 `TranslationPipelineGate`：订阅与 start 在一个受跟踪的开启任务里完成，start 前在主 actor 复核会话；任何新开启或释放都先取消并等待在途开启；删除 A 的无条件 `pipeline.stop()`，改由拒绝 A 的那次释放（`gate.close()`）在 A 的开启结束后停止 pipeline，新会话只能在释放完成后开始 | 两个暂停点（订阅后、拿到 handle 后）分别验证：恢复 A 后 B 的标记输入仍产出 B 的译文、A 的迟到输入被忽略；`close()` 等待在途开启 |
| 系统终止通知可能被迟到的启动结果覆盖，或被停止状态过滤 | 新增 `CaptureStopLedger`（按会话 + 流身份）：`didStopWithError` 在任何阶段都记录；迟到的 startCapture 成功不覆盖已记录的终止；确认在调用前到达则跳过 `stopCapture()`；调用已发出、收到确认后即使调用报错也算释放完成，无需重试；普通取消后启动才成功且系统未确认时只调用一次；旧流通知不匹配新流 | 五种顺序各一项 |
| 共享 Speech 入口缺少采集代次检查 | `SpeechAudioSink` 增加采集代次（`CaptureGenerationGate`）：每个流 `attachCapture()`，释放成功后 `detachCapture()`；`append(_:capture:)` 第一步检查代次，旧流的 PCM（格式兼容或不兼容）在格式与时间戳校验前丢弃，不改变当前会话的队列、投递或故障状态 | 代次门本身；`SpeechAudioSink` 依赖 Speech / CoreMedia，只在 iOS 编译，注入 PCM 与轮转前后按序各投递一次仍需 iOS 27 运行时验证（未确认） |

验证：[Actions 46891006734](https://github.com/7869123/ios/actions/runs/46891006734)（源 `c3852ce`）core-linux 与 poc-sdk 的 PoC `swift test` 各 24 项通过（含新增 10 项），poc-sdk 的 xcodegen、模拟器 build、iphoneos Release Archive 与未签名 PoC IPA 成功，改动文件无新警告。实际触发时序仍需 iOS 27 真机验证（清单 15.22、15.23）。

补充（2026-12-05，UTC−5；保留上述三项修正，只补一种顺序）：**停录失败后系统确认迟到**。原先 `stopCapture()` 报错且系统尚未确认时，ScreenAudioProbe 与 PoCSession 都停在释放失败；之后迟到的 `stream(_:didStopWithError:)` 虽被 `CaptureStopLedger` 记录，却因生命周期不再接受该会话被忽略，用户必须再点一次「停止」。现由 `ProbeLifecycle.finishFailedRelease` 判断：确认按会话 + 流身份匹配当前流、且采集处于释放失败时，自动重试一次释放（账本已记系统停止，跳过 `stopCapture()`，直接成功），再经终止回调让 PoCSession 完成自己的释放（采集已停止即成功）；采集一行恢复「已停止；无真机结论」，若第四行是「系统资源释放返回错误；…」则换回「音频中断、路由变化或媒体服务重置；已停止，请手动重新授权」。旧流 / 旧会话的确认不影响新流；确认到达时仍在停止中（含 `stopCapture()` 在途）或运行中，沿用原逻辑，不重复释放。新增可移植测试 4 项（CaptureOwnershipTests 3 项、ProbeLifecycleTests 1 项）。本补充源码尚未编译，未运行 CI（需所有者同意后手动触发），真机未验证。

## 最新：本批 SDK / Archive / 未签名 IPA 通过，真机未验证

被测源 `05508ba`，[42739095920](https://github.com/7869123/ios/actions/runs/42739095920) completed / success，poc-sdk job 129575894124。Xcode 27.1（27A9275）、iOS 27.1：xcodegen=0、模拟器 build=0、iphoneos Release Archive=0，Archive 确认 -swift-version 6。可移植生命周期 14 通过/0 跳过/0 失败，未签名 PoC IPA 打包和 13 项预安装检查成功。
预安装检查验证二进制真实 ScreenAudioProbe/PoCSession 符号、ScreenCaptureKit/Speech/AVKit 链接、权限/后台模式声明，以及未引入麦克风。iOS 27.1 Simulator SDK 没有 ScreenCaptureKit，不能把模拟器编译当作采集验证；iphoneos 代码已真实编译，但未在 iPad 执行。[完整命令、哈希、日志及 IPA 链接](validation/translation-completeness/attempt-2/README.md)。
Core 有界队列的 13 个测试及字幕分段回归已在 Linux/macOS 执行通过；LocalSpeechProbe 的 PCM 拷贝/投递、三语语言包、轮转追平/边界缺字/重复、内存和停止确认仍需运行时验证。跨 App 捕获、PiP/后台、签名安装与 iPad mini 6 均未验证。
当前警告：PoCSession.swift:147 的 InterruptionType 在 iOS 27 弃用；SubtitlePiPProbe.swift:73、89、90、118 的 display-layer API 在 iOS 18 弃用，需后续迁移。未修改这些生命周期/PiP 行为消除警告。用户本轮批准编译修复直至通过，但只需 1 个新 run；没有源码追加改动或合并。首轮失败证据保留在 attempt-1，下方“尚未编译”均为此前阶段历史。

## 最新补充：轮转缓存源码（2272e99，尚未编译/运行）

用户在审阅缓存说明后明确授权加入。默认 5 秒 / 8 MiB PCM 数据 / 512 包；客户端单 FIFO 顺序投递，新请求开始后补送轮转期间未投递音频。Core 的 AudioRolloverBuffer 提供有界状态、会话代次和数字快照；LocalSpeechProbe 深拷贝 PCM，不长时间保留采集池缓冲，不重放已交给旧请求的包。

停止/中断/失败清空缓存；超限或格式/时间不兼容明确停止。采集、PiP、Host UI、原生命周期类、权限和后台模式没有改动。新增 13 个纯逻辑测试声明，实际执行 0；新 CoreMedia 调用、Swift 6 SDK 编译、音频副本完整性/时间戳、ASR 积压消化和长期运行均未验证。

必须在设备上测识别空窗是否消除、跨词边界是否丢字、是否重复字幕，以及客户端/系统内存与延迟。缓存不能恢复系统未采到的音频；8 MiB 不包含对象开销或 Speech 内部缓冲，不能称为整个 ASR 的硬内存上限。没有加入重叠重放/转码，不承诺无缝连续识别。

[获批缓存方案](POC_TRANSLATION_PLAN.md) 与 [当前验证状态](validation/translation-completeness/README.md)。下节的“未投递空窗”是 12ed6bf 的历史状态，现已由缓存源码取代，但尚未验证。

## 本轮获批翻译接线：新源码尚未 SDK 验证

所有者先审阅方案后，明确批准仅修改 LocalSpeechProbe.swift 和 PoCSession.swift，源码提交 `12ed6bf`。本轮没有改 Host UI、ScreenAudioProbe、ProbeLifecycle、SubtitlePiPProbe、权限或后台模式。

- 按 zh-CN / en-US / ja-JP 选择本地 Speech；无自动多语 ASR、无云端/麦克风回退。默认 Host 仍是英文、engine=nil 诊断，不因接口新增而宣称三语实机通过。
- 每次识别独立 epoch 和递增事件序号；约 50 秒轮转、等待旧任务 completed 最多 2 秒。双代次拒绝旧回调，未知识别错误停止，停止释放未确认进入原生命周期的 releaseFailed 机制。
- 稳定 partial/final 经有界流进入 Core 的有限分段 FIFO，防重复 final/请求乱序；停止取消排队和在途请求。系统中断仍停止，显式授权后再开始，不自动恢复采集。
- **轮转排空期间未投递音频，存在丢字/空窗风险**。PCM 8–192 kHz / 1–2 声道检查不等于 Speech 一定接受该设备格式；无格式转换。若需连续音频缓冲或更换 ASR 路线，应另行设计和授权。
- 原生命周期 14 项测试源码保留；新增 Core 分段回归不执行 Apple Speech。新代码的 Swift 6 / SDK Archive、Speech 取消完成语义、语言包、至少 30 分钟识别、中断/路由、PiP/跨 App 后台均**未验证**。

[获批方案及验收矩阵](POC_TRANSLATION_PLAN.md)、[本轮验证状态](validation/translation-completeness/README.md)。下文 SDK 成功是历史结果，不能用于新提交；需用户确认后再运行新 CI。

**已完成 iOS 27.1 SDK 模拟器构建、iphoneos 未签名 Archive 与 IPA 打包，尚未签名、安装或真机测试，不能认定跨 App 能力成功。** 用户首台目标为 iPad mini 6 / iPadOS 27.2（用户提供，未实机核验）。历史构建证据为 [42366153728](https://github.com/7869123/ios/actions/runs/42366153728)。

2026-11-08 更新：最终源码 `680f3d2` 已在 [42378051064](https://github.com/7869123/ios/actions/runs/42378051064) 通过 Swift 6 iphoneos Archive、Simulator 构建、未签名 IPA 打包和 13 项预安装检查；Linux/macOS 各 14 项生命周期回归通过。Swift 6 delegate 隔离、会话身份、共用停止屏障和停止失败禁止重启已实现并编译。**尚无系统采集、Speech、PiP 或中断处理的真机测试。**

当前结论以 [ENGINEERING_REVIEW.md](ENGINEERING_REVIEW.md) 及 [证据](validation/engineering-audit/README.md) 为准。下文保留前期调查记录；其中“未编译”“Swift 5 模式”和旧生命周期问题属于历史描述，已修代码与仍需运行时验证的范围见首节，不应混用。

普通 AppleServices 与 SwiftUI App 已在 [42354651780](https://github.com/7869123/ios/actions/runs/42354651780) 通过 iOS SDK 26.5 编译，macOS 两项 Vision 测试通过；这些不包含此 PoC。该 runner（macos-latest，Xcode 26.6）最高只有 iOS 26.5 SDK，这就是 PoC 编译检查一直失败的原因；poc-sdk 现改用 `xcode-27` runner，见下节。本文采集/Speech/PiP 符号及生命周期问题仍待处理。

2026-11-07 已通过的是 [Linux Core CI](https://github.com/7869123/ios/actions/runs/42335206895)，该次 apple 和 poc-sdk 均为 skipped。Core 单测通过没有验证本文件任何 iOS 采集、Speech、PiP 或系统权限结论；下列 SDK 符号和生命周期风险仍待处理。

## 2026-11-07 CI runner 与官方资料复核

**PoC 的 SDK 编译之前一直没有成功，原因是 runner 镜像而非源码：** `poc-sdk` job 原先使用 `macos-latest`，该标签目前指向 macOS 26 镜像，最高只有 iOS 26.5 SDK（`iphoneos26.5`），“Require iOS 27 SDK” 检查必然失败，PoC 源码从未进入编译。现已改为 `runs-on: xcode-27`（actions/runner-images 提供 `xcode-27` / `xcode-27-xlarge`，仅 arm64；镜像 README 列出 Xcode 27.0 beta 27A5228h 与 iOS 27.0 SDK `iphoneos27.0`）。镜像 README 快照写 macOS 26.5.2，而 2026-10-15 GitHub 公告称该镜像已 GA 且运行在 macOS 27，二者不一致；workflow 现在先记录 `sw_vers`、`xcodebuild -version`、`xcodebuild -showsdks`，以实际运行日志为准。首次编译结果记录在对应 PR 中；编译通过也只代表 Simulator SDK 类型检查，不代表签名、安装或真机能力。

已确认的资料边界：

- `SCContentSharingPicker`（及 iOS 上的 ScreenCaptureKit 采集路径）是 **iOS 27 beta API**，声明与行为可能在正式版前变化，编译诊断需对照当次 SDK 版本记录。
- Apple 官方 iOS 示例只采集**屏幕画面和麦克风**。**目前没有任何官方示例证明 iOS 上能采到其他 App 播放的音频**；`capturesAudio` 文档存在不等于跨 App 系统音频可用，这正是本 PoC 需要真机回答的核心问题。
- `com.apple.developer.persistent-content-capture` **只适用于 macOS**（VNC 类持续屏幕采集），iOS 用不到，本工程不应也不需要申请或声明它。

### xcode-27 首次真实编译结果（2026-11-07）

- 实测环境：macOS 27.0.1、Xcode 27.1（27A9275）、`iphoneos27.1` / `iphonesimulator27.1`（不是 README 写的 27.0 beta）。
- Simulator 构建退出 65：ScreenCaptureKit 在 Simulator SDK 不可导入，`PoCSession` / `ScreenAudioProbe` 被 `#if canImport(ScreenCaptureKit)` 剔除，Host 找不到类型。PoC 只能用 iphoneos SDK 验证编译。
- iphoneos archive 首次真实编译两文件，报 `SCStream.updateContentFilter` 与 `SCStreamConfiguration.minimumFrameInterval` 在 iOS 上 unavailable。已修正：删去 `minimumFrameInterval`（屏幕帧本就丢弃）；采集中收到选择器范围更新时忽略并提示先停止，不再调用 `updateContentFilter`。
- 尚余 warning：SubtitlePiPProbe 的 PiP delegate conformance 跨 main actor 隔离（Swift 6 下为错误）；`AVSampleBufferDisplayLayer` 的 enqueue/flush/status 等自 iOS 18 弃用。

### 安装前审查（2026-11-07）

模拟器条件编译已修复（仅 Host 在无 ScreenCaptureKit 时显示占位界面，真机采集代码不变），并新增 `NSScreenCaptureUsageDescription`（防御性添加，iOS 是否强制要求未确认）。Bundle ID、Info.plist、隐私说明、后台模式、entitlements 与免费 Personal Team 结论见 [INSTALL_PREFLIGHT.md](INSTALL_PREFLIGHT.md)。

### 待真机验证的新增风险

1. **音频会话类别**：SubtitlePiPProbe 当前使用 `.playback` + `.moviePlayback` + `.mixWithOthers`。`.playback` 与 `.playAndRecord` 在后台存活、与来源 App 混音/打断、路由及采集是否被系统静音方面可能不同；需在 iPad 上分别对比后台采集持续性与 RMS。
2. **历史重复 stop 风险已修复代码路径**：当前共用异步释放屏障、每轮 callback 身份及 picker 注册标志阻止重复清理；停止异常保留句柄并阻止开始，显式停止才重试。14 项回归与 Swift 6 SDK 构建已通过；系统真实停止/错误码行为仍需 iPad 验证。
3. **Host 的 ASR 语言写死为 en-US**：`LocalSpeechProbe.start(locale:)` 默认 `en-US`，PoCSession 调用时未传入语言，Host 也不能选择。需改为目标内容语言（例如日语/中文来源素材）并确认对应本地语言包支持 on-device 识别。

## 第二轮静态审计：需真实 SDK 核对的符号

本轮仅审阅代码和官方资料，没有 Apple SDK。`#if canImport` / `@available` 只控制源码条件，不证明这些调用已编译；Swift 5 模式、`@preconcurrency` 与 `@unchecked Sendable` 也不证明线程安全。

| 文件 / API | Apple SDK 编译时必须核对 | 设备运行时必须核对 |
|---|---|---|
| ScreenAudioProbe：`SCContentSharingPicker.shared`、`SCContentSharingPickerConfiguration`、`showsMicrophoneControl`、`showsCameraControl`、`add/remove`、`isActive`、`present()` | iOS 27 声明、选择器配置类型及 MainActor 标注 | 整屏选择、授权拒绝、取消、其他 App 范围 |
| `SCContentSharingPickerObserver` 三个回调、`SCStreamDelegate.stream(_:didStopWithError:)` | Swift 参数标签、isolation、filter/stream 的 Sendable 声明 | 取消和旧回调是否可能晚于新会话 |
| `SCStream(filter:configuration:delegate:)`、`addStreamOutput`、`.screen/.audio`、`startCapture/stopCapture`（`updateContentFilter` 在 iOS 不可用，已移除） | iOS 可用性、async/throws 导入、输出协议签名 | 后台存活、音频来源与停止行为 |
| `SCStreamConfiguration.capturesAudio/excludesCurrentProcessAudio/sampleRate/channelCount/width/height`（`minimumFrameInterval` 在 iOS 不可用，已移除） | iOS 27 属性可用性、类型与范围 | 16×16 屏幕配置能否启动（帧率无法限制）；实际采样率；不采自身音频 |
| `CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer`、`CMAudioFormatDescriptionGetStreamBasicDescription`、`UnsafeMutableAudioBufferListPointer` | 参数标签、可选指针、内存对齐与 retained block buffer 生命周期 | PCM 格式、端序、Float 对齐、RMS；非 float 格式目前不测 RMS |
| LocalSpeechProbe：`requestAuthorization`、`supportsOnDeviceRecognition`、`requiresOnDeviceRecognition`、`recognitionTask`、`appendAudioSampleBuffer/endAudio` | Speech 协议隔离、buffer API 签名 | 本地语言包、后台支持、时长限制、PCM 接受情况、partial/final 时机 |
| SubtitlePiPProbe：`AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer:playbackDelegate:)`、`isPictureInPicturePossible`、所有 playback/delegate 方法 | AVKit 签名和 completionHandler 的隔离/Sendable 标注 | 真正出现 PiP 且字幕跨 App 刷新；系统控件行为 |
| `CMTimebaseCreateWithSourceClock`、`CMTimebaseSetTime/SetRate`、`CMSampleBufferCreateReadyWithImageBuffer`、`displayLayer.enqueue` | CoreMedia 指针与返回码、SDK 弃用情况 | PTS 单调性、seek/暂停/切后台后的时间基准 |
| `AVAudioSession.setCategory(.playback, .moviePlayback, .mixWithOthers)`、`setActive`；`UIBackgroundModes: screen-capture/audio` | SDK 对模式和值的支持 | 来源 App 音频是否受影响；锁屏、蓝牙、来电与权限 |
| AppleServices：`SecItemCopyMatching/Update/Add`、`VNRecognizeTextRequest.cancel`、`VNImageRequestHandler(data:options:)`、ImageIO 属性读取 | Swift 6 桥接、VNRequest Sendable/隔离、Keychain 属性合法性 | 真实原子更新、锁屏访问、OCR EXIF 方向和语言支持 |

### 历史识别的生命周期问题（最新修复与验证见首节）

1. `PoCSession.start()` 等待 Speech 授权期间如发生 stop → start，旧 start 的 catch 仍可能清理新会话；LocalSpeechProbe 的 revision 只能保护其自身回调，不能替代外层生命周期编号。
2. `PoCSession.stop()` 在 await capture.stop 后再停 Speech/PiP；如果另一 start 已进入，旧 stop 可能结束新 Speech/PiP。`ScreenAudioProbe.stop()` 同样在 await 后清空属性，需结合会话身份重构并以 Apple 测试验收。
3. picker cancel/update 没有会话编号，旧回调可能影响新会话；stream didStop 的身份检查不能覆盖所有 picker 竞态。
4. PiP stop 后仍保留 controller/timebase，未阻止晚到 delegate 回调更新状态；Timer、controller、contentSource、delegate 的生命周期和资源释放需查 SDK 所有权语义并测试。
5. 音频 callback 内同步 append 到 Speech，需验证延迟/背压；`@unchecked Sendable` 只基于队列和锁假设，不能证明 SDK 对象跨线程使用安全。
6. 单段 Speech、final 后手动重启、默认 Host 仅源字幕仍是原有 PoC 边界；没有实现无限连续识别或完成实时字幕产品。

本轮没有对未经编译的 Apple 状态机做大范围重写，也没有把风险隐藏成“通过”。Core 的配置取消测试不能覆盖 Apple 状态机。下一步应先在 iOS 27 SDK 修复具体编译诊断，再以可控制延迟的生命周期测试及 iPad mini 6 复现这些竞态。

## 官方依据及可确认边界

2026-11-07 阅读了 [Apple 的 iOS 27 ScreenCaptureKit 示例](https://developer.apple.com/documentation/screencapturekit/capturing-screen-content-on-ios) 及其官方 DocC JSON。示例描述 iOS 27 的系统选择器、SCStream 与后台模式，但只采集屏幕画面与麦克风，未演示采集其他 App 的音频。代码使用 SCContentSharingPicker 授权，不通过私有 API 或悄悄录制。

另核对 [capturesAudio](https://developer.apple.com/documentation/screencapturekit/scstreamconfiguration/capturesaudio) 与 [AVKit sample-buffer ContentSource](https://developer.apple.com/documentation/avkit/avpictureinpicturecontroller/contentsource-swift.class/init(samplebufferdisplaylayer:playbackdelegate:))。这些文档说明有相应接口；是否能在目标 iPad 后台持续收到其他 App 的非静音音频、持续本地识别并刷新字幕 PiP，仍是本 PoC 要验证的问题。

没有声明 `com.apple.developer.persistent-content-capture`：该 [VNC 持续采集权限](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.persistent-content-capture) 只适用于 macOS，iOS 用不到，本工程不需要它。本诊断工程验证普通系统选择器路径；若签名或运行时提示额外能力要求，应记录原始系统分类并按官方流程处理。

## 已写的诊断路径（已通过 SDK 构建，等待设备）

`PoCs/iOS27Capture` 独立 Swift Package + XcodeGen Host，与生产 AppleServices 分离。

1. Host 的“授权并采集”先请求 Speech 权限，检查识别器可用且支持本地识别，设置 requiresOnDeviceRecognition=true；不回退到云 ASR。
2. 系统选择器让用户选择整个屏幕，关闭麦克风/摄像头选项。SCStream 开启 capturesAudio、排除自身音频，目标 48 kHz 单声道，同时接收并丢弃小尺寸屏幕帧。iOS 不提供 minimumFrameInterval，不能声称已限制屏幕帧率。
3. 串行队列接收 .audio CMSampleBuffer，直接交给本地 Speech；只发布缓冲数、样本数、格式与 RMS 指标。32-bit float PCM 才计算 RMS，其他格式标为不可测，不假装非静音。
4. 本地 ASR 的 partial text 显示在诊断页；Host 预览层与 PiP 字幕每 0.5 秒生成一张真实 CVPixelBuffer/CMSampleBuffer，交给 AVSampleBufferDisplayLayer。
5. PiP 使用 AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer:playbackDelegate:)；isPictureInPicturePossible 为真才允许启动。收到系统回调只显示回调事实，不将整条链路标成验收成功。
6. PoCSession 可注入真实 TranslationEngine，对 final 语音段使用 videoSubtitle 的已保存模型。新任务取消旧翻译，序号阻止迟到结果覆盖新字幕。默认 Host 没有 Key，明确只做本地英文 ASR 诊断。
7. “停止”撤销选择器观察、停止 SCStream、取消语音/翻译并关闭 PiP；SDK 停止/音频停用异常时保留失败状态，阻止开始，允许用户显式重试。原始音视频和转写不写文件，不输出文本日志。

Host 是最小技术诊断界面，不是正式产品 UI。本轮没有花时间复刻游戏界面。

## 明确未解决的技术问题

- 是否能采到不同 App 实际播放的音频，是否受 DRM、来源、音频路由或系统策略限制。
- iPad mini 6 上后台采集、Speech 和 PiP 是否能同时持续工作。
- 本地 Speech 的语言包安装、时长限制、最终分段频率与格式兼容。本版是**单次识别会话**：final 或错误后提示重启，不伪装为可无限连续运行的字幕系统。
- partial 的源字幕可实时刷新；自动翻译只处理 final。长段落的翻译延迟尚未解决，默认 Host 也未开启翻译。
- PiP 的字幕专用画面是否满足平台行为和最终分发要求，是否被后台调度、音频会话或其他 App 音频打断。播放会话采用 mixWithOthers，仍需测量其影响。
- 手机旋转、系统选择器变更、Seek、倍速、蓝牙路由、来电、锁屏、DRM 静音、错误恢复、内存和耗电。
- 新 SDK 的回调隔离已在 Swift 6 / SDK 27.1 核验；回调传递身份，不传 SCStream。剩余使用锁或串行队列保护的 unchecked Sendable 与系统框架线程行为仍需运行时验证，编译通过不能证明这些语义。

## 构建与真机安装

完整命令见 [BUILD.md](BUILD.md)。需要 Mac、包含 iOS 27 SDK 的 Xcode、XcodeGen 和可用于此 iPad 的开发签名。生成工程后在 Xcode 选择开发团队和 iPad mini 6。签名权限不可用时记录为阻碍，不能把模拟器或语法检查当真机验证。

Info.plist 已声明 NSSpeechRecognitionUsageDescription 与 UIBackgroundModes 的 audio / screen-capture。PoC 不采麦克风、不保存相册、不访问摄像头，因此未声明相应无关权限。不要绕过系统选择器授权。

## iPad mini 6 / 27.2 验收矩阵

以下项目目前全部为**未执行**。每次测试记录设备型号、系统 Build、Xcode/SDK 版本、签名方式、来源 App 与版本、音频路由、持续时长、结果及证据文件位置。记录统计即可，避免把私人内容写进报告。

| 场景 | 要观察的证据 | 当前结果 |
|---|---|---|
| 拒绝/取消选择器和 Speech 授权 | 不继续采集，无残留任务，状态可解释 | 未执行 |
| 前台播放已知无 DRM 的英文素材 | buffers/samples 增长，RMS 非零，识别与已知文本对应 | 未执行 |
| 切到另一 App，连续 5 分钟 | 采集与识别持续性；如识别限时结束需如实记录 | 未执行 |
| 默认本地 ASR → PiP | 系统 PiP 回调且窗口肉眼可见、内容随语音变化 | 未执行 |
| 已保存 Key → final 文本翻译 → PiP | 使用 videoSubtitle 绑定，字幕实际翻译，延迟/调用量可测 | 未执行 |
| X / B 站 / Safari 的普通内容 | 分别确认音频非静音与识别；来源不能互相代替 | 未执行 |
| DRM/受保护播放与静音 | 不将缓冲存在当作有效音频成功；明确来源限制 | 未执行 |
| Seek、倍速、暂停与继续 | 不显示迟到翻译；记录时间轴问题 | 未执行 |
| 蓝牙与扬声器切换、来电、锁屏 | 可控中断与恢复；Keychain 锁定行为 | 未执行 |
| 取消/超时/无效 Key/无效模型 | 不改原配置、停止后不继续产生新请求 | 未执行 |
| 重复启动/停止与 15 分钟资源观察 | 无明显内存累积、正确释放、耗电/温度可记录 | 未执行 |

只有在目标设备上完成所需场景并保留证据后，才能将对应单项改为通过；某一个 startCapture 或 PiP 回调成功不能代表整个实时字幕能力成功。
