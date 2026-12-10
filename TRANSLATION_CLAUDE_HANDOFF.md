# Claude 接线交接：翻译底层增量

## 最新验证：05508ba 全部编译 job 通过

[42739095920](https://github.com/7869123/ios/actions/runs/42739095920) completed / success：Core Linux/macOS 各 82 通过/1 live 跳过，AppleServices 5/1 Keychain 跳过，Media Linux 92/4、macOS 108/5，生命周期两个宿主各 14 通过。Apple 双 SDK、iOS 27.1 PoC Swift 6 模拟器编译/iphoneos Archive/未签名 IPA/13 项预安装检查及 App 编译/Archive/未签名 IPA 成功。26 个记录的命令退出码均为 0，[35 份日志、哈希、Artifact、警告和完整命令](validation/translation-completeness/attempt-2/README.md)。
本次用户授权编译/修复重试直到通过，只触发一次 run，没有修改生产代码、测试、UI、PoC 或工具，没有合并。接口使用方式不变。App 的 LocalToolViews.swift:55、113、189 与 WallpaperViews.swift:223 仍有 MainActor/Sendable 闭包警告，请 Claude 独立审查；此记录不授权跨分支同步。真实 API、iOS Keychain、ASR 缓存补送/语言包/边界质量、跨 App 捕获、PiP/后台与签名安装仍未验证。

## 修复内容（已获上方真实编译/测试验证）

首轮日志的 7 处错误已在 `6aa6f64` 拆开宏/throwing 读取。后续只改 Core SubtitleSegmenter：当 ASR 修正与已提交前缀不符，丢弃旧的未提交尾句并推进 sequence/timestamp；不修订已发布字幕，final 结束该 utterance，后续兼容 partial 可重新积累尾句。新增 2 个同步测试声明、3 组场景，不删除旧断言。当前 Core 83 个声明，本次 Linux/macOS 各 82 通过、1 跳过。
**无公开类型或签名变化；行为变化是旧尾句不再被静默 flush/下一轮/迟到 final 重放。** Claude 的调用方式不变，不需修改 UI。该修复已获最新 CI 验证，不再引用首轮 build=0 作为唯一证据。[逐项修复审查](validation/translation-completeness/repair-review.md)。

## 边界与证据

- 开发基线为 `7ff41115adf3b6c0e80e54c9af6d566712f48399`，独立分支 `codex/translation-completeness`；只读审计提交 `c178776`，P0 源码提交 `659de51`。后续以本分支提交历史为准。
- 先读 `AGENTS.md`、本文件、`TRANSLATION_AUDIT.md`、`POC_TRANSLATION_PLAN.md`，再读 Core/AppleServices 源码与测试。
- 仓库所有者本轮重新分配底层工作给 Codex，UI/UX 仍归 Claude。没有修改 Apps、壁纸、资源、workflow、scripts 或媒体生产实现。不把本交接当作跨分支合并授权。
- **首轮真实 CI 42647207277：0ee791b 的 Linux Core 生产源码编译成功，测试模块编译失败，Core 测试执行 0；Apple/App/PoC SDK 被依赖阻断。** 测试宏修复为 6aa6f64，只改三份测试表达式，@Test/#expect/#require 数量及生产源码不变；修复未复验。实际日志见 validation/translation-completeness/attempt-1/；本轮一次 CI 已使用，重跑需确认。没有创建 PR 或合并任何分支。
- 所有者随后单独授权了 PoC 两处逻辑文件：LocalSpeechProbe / PoCSession 已加入三语参数、50 秒轮转/最多 2 秒排空与字幕队列接线，**现已通过 iOS 27.1 SDK 编译，运行时仍未验证**。Host UI、采集和 PiP 实现没有改；不能描述成跨 App 采集已可用。
- 之后用户明确要求“加入缓存机制”，源码 `2272e99`。下面的缓存小节取代旧空窗说明；Core 队列测试与 PoC SDK 现已通过，真正音频补送和识别质量仍需设备验证。

## 组合入口

继续复用唯一 `AIUtilityServices`：`configurations` / `translation` / `ocr` / `budget` 保留，并新增：

| 属性 | 用途 |
|---|---|
| `preferences: TranslationPreferences` | 两套提示词、独立语言、按供应商/模型保存推理设置 |
| `openAIUsage: OpenAIUsageLedger` | OpenAI 实际响应的当前会话及本机历史累计用量 |
| `deepSeekBalance: DeepSeekBalanceMonitor` | 官方余额、阈值、前台检查、低余额事件 |
| `screenshots: ScreenshotTranslationWorkflow` | 区域 OCR → 编辑草稿 → 显式文字翻译 |
| `translation.diagnostics` | 有界、内存中的阶段耗时与安全错误枚举 |

`AIUtilityServices(localDataDirectory:)` 可注入测试目录；默认稳定存放于 Application Support 下的 AIUtility/Configuration，不使用临时目录，也不改 Keychain service。正常应用升级保留数据；删除 App 不承诺保留。
一个进程中复用同一组服务，不为每个页面另建 coordinator/账本/设置 actor。未来 App Intent 若在另一进程执行，必须再审查跨进程配置事务，当前只提供调用接口，**没有注册任何 Shortcut/App Intent**。

## 提示词与语言

```swift
import AIUtilityCore
import AIUtilityAppleServices

// services 是 App 已持有的唯一 AIUtilityServices。
let prompt = try await services.preferences.prompt(for: .videoSubtitle)
try await services.translation.savePrompt(editedPrompt, for: .videoSubtitle) // 会拒绝疑似凭据或邮箱
try await services.preferences.restoreDefaultPrompt(for: .videoSubtitle)
let languages = TranslationLanguages(source: .japanese, target: .english)
try await services.preferences.saveLanguages(languages, for: .videoSubtitle)
let result = try await services.translation.translate(
    sourceText, provider: selectedProvider, feature: .videoSubtitle)
```

- `.videoSubtitle` / `.discordScreenshot` 分开保存、恢复；模板支持 `{{sourceLanguage}}` / `{{targetLanguage}}`，无占位符时仍追加明确语言参数。默认指令忠实保留语义、语气、称呼；不续写/总结/解释，不随意删减成人或敏感表达，无法准确翻译片段可用「■■」，只输出译文。
- 提示词随正常生成请求发送，不增加预热调用。OCR/ASR 文本只在 user/input 字段；固定指令声明它是待译数据。分层不保证模型绝不会受提示注入影响。
- `SupportedLanguage` 为 zh-CN / en / ja / ko（韩语后加）；`SourceLanguage.automatic` 只在 `translation.supportsAutomaticTextDetection` 为 true 时开放。Apple 使用真实 NaturalLanguage、限制到支持语言且拒绝低置信度；Speech 自动语言选择没有实现。
- 同语直接返回原文，不读取凭据、不预留 API 预算。手动源语言可离线走此路径；自动检测需要本地检测器成功。
- 新的 typed overload 省略 `languages` 时自动读取该功能偏好；可传 `languages` 作本次覆盖，不改变模型绑定。
- 旧 `translate(_:targetLanguage:provider:feature:...)` 入口仍可调用，常见中英日目标名称映射到 typed 路径；其他历史目标名称继续保留。旧 UI 的目标语言参数会覆盖已保存目标，**Claude 应迁移到 typed overload 并绑定语言偏好**。App 内已有 `TranslationLanguage` 不需被重写；新 Core 类型特意用了不同名称避免冲突。
- `maxOutputTokens` 变为可选参数（默认 nil），省略时读取模型预算，原有传 Int 的调用仍兼容；持有旧完整函数类型的调用方需调整。

## 推理设置

```swift
let capabilities = ReasoningCapabilities.forModel(modelID, provider: provider)
let settings = try await services.preferences.reasoningSettings(provider: provider, model: modelID)
try await services.preferences.saveReasoning(
    .high, provider: provider, model: modelID, totalOutputTokens: 32_768)
```

- 默认 Auto，不发送任何推理字段。只展示 `capabilities.efforts`，不要展示 `ReasoningEffort.allCases`。未知模型可正常使用 Auto；不支持的显式档位在网络前失败，不伪造能力。
- OpenAI 为 Responses `reasoning.effort`；DeepSeek 为 Chat Completions `reasoning_effort`；Anthropic 为 `output_config.effort` + adaptive thinking。没有混用三家参数，也不发送手动 `budget_tokens`。
- 已核对的精确模型别名/快照在 `ReasoningConfiguration.swift`；后续扩展需更新官方依据与线格式测试，不按名称前缀猜测。没有把模型目录列出等同于支持某个档位。
- 用户必须显式保存总输出预算（16…65,536），不因切换强度静默加费。思考与可见译文共用供应商总输出额度。`suggestedTotalOutputTokens` 只是提示，不是保证；高档位可能仍截断。继续返回 `outputTruncated`，不自动重发放大预算。
- 会话调用预算仍限制每次请求的保守预留（默认总额 65,536），高单次上限会更快耗尽预算；不修改现有 Key/模型验证的真实生成事务。
- 固定交接文案：**「推理强度越高，通常需要更长的处理时间，并可能消耗更多 Token，但有助于提高复杂内容的理解和翻译准确性。实际效果因模型而异。」** Low：优先响应速度，适合实时字幕。High 及更高：可能增加延迟和 API 费用。不得保证更准确。

官方依据：[OpenAI 推理及输出预算](https://developers.openai.com/api/docs/guides/reasoning)、[GPT-5.1](https://developers.openai.com/api/docs/models/gpt-5.1)、[GPT-5.4](https://developers.openai.com/api/docs/models/gpt-5.4)、[o3](https://developers.openai.com/api/docs/models/o3)、[o4-mini](https://developers.openai.com/api/docs/models/o4-mini)、[DeepSeek Chat Completions](https://api-docs.deepseek.com/api/create-chat-completion/)、[Claude effort](https://platform.claude.com/docs/en/build-with-claude/effort)。以上是文档核对，不是账户权限/真实模型调用通过。

## 连续字幕的 Core 接口

```swift
let pipeline = SubtitleTranslationSession(engine: services.translation)
let events = try await pipeline.events() // 先订阅，再 start
let session = try await pipeline.start(provider: provider, languages: languages)
try await pipeline.ingest(transcript, session: session)
try await pipeline.flushStable(at: elapsedSeconds, session: session)
await pipeline.pause() // 取消并等待当前请求结束；不自动恢复旧音频
// 恢复、跳转、换模型/供应商/语言：重新 start，替换 session handle。
await pipeline.stop()
await pipeline.closeEventStreams() // 控制器销毁/丢弃本次订阅时关闭，下一次先重新订阅。
```

- `SpeechTranscript` 包含新识别请求的 `utteranceID`、请求内递增 `sequence`、累计文本、isFinal，以及同一播放会话的**单调递增经过秒数**。识别请求轮转时不能把 timestamp 归零；播放跳转需新 pipeline session。
- partial 只提交连续两次稳定的标点前缀/长度达到上限的段；稳定静默至少 1.2 秒且至少 8 字符才 flush；final 提交剩余文字。不按每个字符调用翻译。
- 同一 utterance 的重复/过期事件及已提交前缀修订不重复发送；不跨新 utterance 粗暴删除真实重复台词。生产端需避免轮转重放同一音频。
- 修正触及已提交前缀时，旧未提交尾句一并失效，不能再 flush；只接受之后带原已提交前缀的新尾句，final 结束该 utterance。已发布译文不被覆盖，不承诺恢复无法对齐的修正内容。该补修与新增回归已通过 Linux/macOS Core 测试。
- 2026-12-05：若修正只改了已提交前缀的标点、大小写或个别词（忽略空白和标点、不区分大小写比较，差异不超过已提交内容字符的 1/4 且最多 48 处），把已确认分段边界映射到新文本：边界内不再发送，边界后的新句子照常经下一次一致的 partial、flush 或 final 发出；纯标点剩余不单独成段；改动更大的修正仍按上一条失效处理。本条尚未经 CI 编译/测试验证。
- 默认段长 240、累计识别 4096 字符、待译 8 段；单 worker FIFO，溢出明确发 dropped 事件。可调策略有硬上限，不无限保留上下文。
- `SubtitleEvent.translated` 含 session、ordinal、译文与耗时；failed 为安全错误枚举；dropped/stopped 独立。显示端仍应检查 session/ordinal，丢弃已退出会话事件。有界事件流可能丢掉过旧 UI 事件，不是字幕归档服务。
- 模型/Key 事务提交会让 TranslationEngine 主动取消该供应商旧请求；输入文本/译文不写磁盘。已到供应商的请求仍可能计费。
- 暂停/中断应调用 stop/pause；恢复显式 start。没有自动播放控制、麦克风或屏幕后台截图。独立 PoC 已按另行授权接上管线，正式 App 尚未接线。
- Apple `AppleSpeechLanguageSupport.capabilities()` 提供三种 Locale 的本机能力快照，不弹权限、不开始采集。supportsOnDeviceRecognition 不能当作语言包一定可用；运行时仍需检查权限/语言包/设备并处理错误。
- PoC 新增 `PoCSession(..., sourceLanguage: SupportedLanguage)`，保留原 targetLanguage 字符串调用；接受三种目标语言的名称/代码，其他目标在有翻译引擎时明确拒绝。正式控制器应先读取保存的语言，手动选择 ASR 源，不给 Speech 使用 automatic。
- 识别轮转只在旧任务 completed 后新建，最多等待 2 秒；此间未投递音频现改为有界缓存，详见下一小节。没有重叠回放、格式转换或无缝识别保证。未知识别错误停止；停止后 Speech 资源未确认则现有生命周期禁止重启。
- 既有 Host 默认 engine=nil，并用 speech.caption 显示原文；其原文到 PiP 的显示绑定本轮未改。正式接入真实引擎时，Claude 需避免该绑定覆盖译文，不能只创建 pipeline 就假定正式字幕界面已接通。

### ASR 音频缓存（新增）

- 新增 Core 公开类型 AudioRolloverPolicy、AudioRolloverBuffer<Payload: Sendable>、BufferedAudioPacket、AudioRolloverSnapshot、AudioBufferPhase/Failure/AudioEnqueueResult。不是持久化格式，也不改变 SpeechTranscript、翻译提示词、Key 或模型接口。
- 单拥有者应串行调用 start → enqueue/takeNext → beginRollover → enqueue → resume/takeNext → stop；每次 start 生成新 UUID，所有读写/停止都带 session。过期 session 不能清空/消费新会话。
- enqueue 的 makePayload 闭包仅在容量、格式、时间校验通过后运行；异常进入 failed 并清理未投递数据。失败不能 resume，显式重新 start 才重置。调用方不得复制队列后创建两个消费者。
- PoC 使用 NSLock 保护拥有权、一个串行 Speech worker 逐包投递；新实时数据排在积压包之后，不绕过队列。轮转前已投递的包不再缓存或重放，避免产生额外重复翻译。
- 请求 token / 非阻塞回调交接收尾为 `42a1bec`：final/error 回调只尝试立即封住对应旧请求，绝不等待投递锁；锁忙时由原 MainActor 双代次检查接续轮转，避免同步回调重入 append 的死锁。旧请求回调不能封住新请求。不保证已 append 给旧请求的全部音频都已被识别。
- 默认同时限制为 5 秒（音频量与未投递时间跨度）、8 MiB PCM 字节、512 包；这是上限，不是固定等待。8 MiB 不含对象开销/系统 Speech 缓冲。普通实时输入积压同样受限；容量超限明确停止并报 capacityExceeded。
- PoC 用 CMBlockBufferCreateContiguous + AlwaysCopyData，再创建独立 PCM sample buffer；保留格式/采样数/PTS，不在磁盘写音频，不把原缓冲裸指针跨回调保存。帧复制本身与 API 可用性仍需真实 SDK/运行时验证。
- LocalSpeechProbe 新增只读 `audioBufferSnapshot`：phase、failure、queuedPackets/Bytes/Duration、accepted/dequeued/duplicate/discardedPackets、peakQueuedBytes、sourceGapSeconds。仅元数据；dequeued 不表示识别成功，sourceGap 表示输入本来有缺口，不是假装缓存能补回。
- 正式控制器的停止、跳转、来源/语言切换和系统中断应通过原 PoCSession.stop 清空音频后再显式重启。单独暂停 Core 翻译管线不会替代停止音频生产者。UI 本轮不改。
- 不保证识别器能追平实时输入，也不保证跨词切分准确。若要少量重叠音频，需先加基于音频时间范围的文字去重并另行审核，不能用相同文字粗暴删除真实重复台词。
- 缓存新增 13 个 Core 回归已在 Linux/macOS 通过；后续分段修复后 Core 总数 83（82 通过/1 跳过）。1000 次轮转测试是纯队列场景，不是设备长时 ASR。PoC SDK 已编译，仍需实机检查缺字、重复、延迟、内存和清理。

官方符号依据：[数据强制复制](https://developer.apple.com/documentation/coremedia/cmblockbuffercreatecontiguous(allocator:sourcebuffer:blockallocator:customblocksource:offsettodata:datalength:flags:blockbufferout:))、[PCM sample buffer 创建](https://developer.apple.com/documentation/coremedia/cmaudiosamplebuffercreatereadywithpacketdescriptions(allocator:databuffer:formatdescription:samplecount:presentationtimestamp:packetdescriptions:samplebufferout:))。文档核对不等于 SDK 编译成功。

## DeepSeek 余额

```swift
let events = try await services.deepSeekBalance.lowBalanceEvents()
try await services.deepSeekBalance.setThreshold(Decimal(5), for: .CNY)
let state = try await services.deepSeekBalance.refresh() // 手动刷新
let foreground = try await services.deepSeekBalance.checkWhileActive() // 默认至少间隔 300 秒
let snapshot = await services.deepSeekBalance.snapshot() // 2026-12-09 起为 async
let alerts = await services.deepSeekBalance.pendingLowBalanceAlerts() // 持久的待展示提醒
try await services.deepSeekBalance.dismissLowBalanceAlert(alerts[0])
```

- [官方 GET /user/balance](https://api-docs.deepseek.com/api/get-user-balance/)，复用唯一 DeepSeek Key，不调用模型验证、不自动充值。
- Decimal 金额、币种、isAvailable、更新时间、状态分别返回。失败抛安全错误，可再读 snapshot：保留最近成功余额和原更新时间，但 status 为 failed；nil 或 failed 不是零。
- 阈值按 CNY/USD 分开，不做汇率转换。持续低余额只发一次事件，升过阈值后重新进入低余额才再提醒；抑制状态持久化。修改阈值会开启新提醒周期。
- 先订阅再刷新；若提醒状态无法持久保存，返回 `alertPersistenceFailed=true`，提醒仍在本次运行中显示（2026-12-09 前是不发事件），不反复发提醒；余额本身仍可用。
- 账户绑定（2026-12-09，Astra 复核 #6～#8）：余额、更新时间、5 分钟节流、已通知状态和待展示提醒都绑定到账户指纹（每次安装随机盐的 SHA-256，截取 128 位，Core 内部实现，已与标准向量核对；从不保存 Key）。配置版本变化时重新比对，Key 更换或删除就清空这些状态、保留阈值；只换模型不清空。查询期间 Key 变了，旧 Key 的结果或失败一律按 `.cancelled` 丢弃，不写入、不节流新账户。偏好文件升为 v2（salt / account / pending），v1 只保留阈值，余额仍低时会重新提醒一次。
- 待展示提醒按币种持久化（与已通知状态同一次写入，然后才发事件），没有订阅者或 App 退出都不丢；用户关闭、余额回升、阈值修改、Key 更换或删除时撤销。`lowBalanceEvents()` 只是实时信号，界面以 `pendingLowBalanceAlerts()` 为准；首页按币种逐条显示、逐条关闭。
- 自动查余额不再要求所有绑定模型都在目录里：`KeyStatus.allowsBalanceCheck` 对可用和暂时无法验证都放行，只有 Key 被拒或未配置时暂停。无法验证的 DeepSeek Key 按新增的 `KeyRecheckBackoff` 在 1、5、15、30 分钟后自动重检，之后停止，直到手动「重新检测」或配置变化；余额卡片显示暂停或受限的原因。前台每 60 秒检查一轮，余额查询仍最多 5 分钟一次。
- 公开接口：`snapshot()` 改为 async；新增 `pendingLowBalanceAlerts()`、`dismissLowBalanceAlert(_:)`、`KeyRecheckBackoff`；`LowBalanceEvent` 为 Equatable。测试：`DeepSeekBalanceAccountTests`（10 项）。
- Claude 只在前台使用期间安排 checkWhileActive；离开前台停止调度。不注册后台常驻、推送服务器或通知 UI。

## OpenAI 用量

- `await services.openAIUsage.snapshot()` 返回 session、lifetime（无法加载时为 nil）、persistence、untrackedResponses。按**响应模型 ID**统计，缺少时退回请求模型 ID。
- actual input/output/total/reasoning tokens 取 Responses usage；reasoning 已含在 output，不重复加总。`responsesWithReasoningDetail` 区分没有该细分与返回零。
- `responsesWithoutUsage` 单独累计；不估算、不记为实际零用量。已收到完整 JSON 的截断/拒绝也会记录实际 usage；401/网络中断/取消而未收到 usage 无法知道实际计费量。
- `GenerationResult.usage` 是可选实际用量，原 outputTokens 保留。统计/磁盘失败不影响正常译文；损坏历史显示 unavailable，不覆盖旧文件、也不冒充零。
- 只记录本工具自身收到的响应；不是账户仪表盘，不需要 Admin Key。没有 Anthropic 用量账本。

## 截图区域与手动触发接口

```swift
let region = try OCRRegion(x: 0.1, y: 0.2, width: 0.8, height: 0.5)
let draft = try await services.screenshots.recognize(
    imageData: selectedImageData, source: .japanese, region: region)
let edited = try await services.screenshots.edit(editedText, draft: draft.id)
let output = try await services.screenshots.translate(draft: edited.id, provider: provider)
await services.screenshots.cancel()
```

- Vision 坐标在**应用 EXIF 方向后的图像**，左下角原点、0…1。UI 左上角的框必须转换 y = 1 - top - height；不能直接传视图像素或忽略缩放留白。提供合成图区域回归测试，真实方向/截图质量仍需设备验收。
- `VisionOCRService` 额外实现 `RegionOCRService`；原 OCRService 方法不变，直接 OCR 调用兼容。manual 语言必须在 Vision 实际支持列表内；多语言识别用真实自动检测属性。
- 草稿只有本地文字/识别行/耗时，id 用于拒绝过期编辑；修改后返回新 id。后续翻译复用编辑稿，不重复 OCR；并行操作明确 busy。
- cancel 等待生产者确认，清除处理中资源、保留草稿；clear 同时清草稿。失败后可编辑重试，不自动上传或自动重试 OCR→AI 整条链。
- 快捷指令、App Intents 注册、区域选择界面、系统结果卡片均由 Claude 在此接口上接入，不能宣称本分支已提供系统快捷入口。

## 性能、安全与验证

- `translateMeasured` 返回译文、是否请求 API、总 duration；diagnostics 只收集阶段、数字和安全枚举，容量默认 128 / 最大 512。
- 自动记录 OCR、翻译 API、字幕入队到结果耗时；**没有采集端时间戳就不称音频端到端延迟**。speechRecognition 阶段接口存在但当前 PoC 未接入，不伪造 ASR 耗时。
- 网络超时和不确定传输错误不自动重发；仅限流/overloaded 有限重试，尊重 Retry-After 与会话预算。原配置事务的全部测试保留。
- 不记录源文本/译文/提示词值/Key/图片/音频；测试只用内置合成常量与脚本响应，不运行付费 API。
- 本地版本 1 文档为 additive decode，缺少新增推理字段可迁移；损坏或未来版本拒绝覆盖，写入失败保留旧配置。LocalDataStore 不是凭据存储。

已在本次获批 CI 执行的真实验证入口（完整命令和退出码见 attempt-2）：

```sh
swift build --package-path Packages/AIUtilityCore
swift test --package-path Packages/AIUtilityCore
swift test --package-path Packages/AIUtilityAppleServices
swift test --package-path PoCs/iOS27Capture
bash scripts/ci_apple.sh
bash scripts/ci_app.sh
```

现有 workflow 已包含 Core/Media/生命周期和 AppleServices 测试、双 SDK 构建、App Archive/未签名 IPA；本批无工具变化。首次 42647207277 在测试模块编译阶段失败；用户随后批准相同输入的修复/重验直至通过，42739095920 已全部通过。build_apple=true、build_poc=true、publish_previews=false、live_checks=false；不运行真实 AI API、真实私密媒体测试，不上传缓存或敏感用户输入。不因本次成功自动合并或继续新一批 CI。

## Claude 的第一项接线任务（已完成）

设置页已按 `.videoSubtitle` / `.discordScreenshot` 读取/保存/恢复 prompt 与 languages，TranslationPanel 使用 typed `translateMeasured`（2026-11-14）。

## 2026-11-15 Claude 代修（所有者授权「帮 Codex 修完」）

代码检查中归 Core / AppleServices 的问题由 Claude 在 Claude 分支上修复，未读取或修改 Codex 分支：

- `VisionOCRService` 接受最多 4 种语言（「自动检测」传全部 4 种，原上限 3 导致必然失败）；超过 16 384 像素边长或 4000 万像素的图按比例缩小后识别，不再拒绝。
- `AppleTextLanguageDetector` 设置 `languageConstraints`（简中、繁中、英、日、韩）：短句不再因置信度分散被拒；繁体中文仍明确拒绝（不当作简体）。
- `ConfigurationCoordinator.removeKey(provider:)` 新增：删除共享 Key 与两个绑定，不联网，增加绑定 revision；编辑中返回 configurationBusy。`CredentialStore` 新增 `remove(provider:)` 要求（扩展默认实现抛 unsupportedPlatform，Keychain 与测试存储已实现）。
- `APIKey` 去掉首尾空白和换行；内部空白与控制字符仍拒绝。
- 脱敏：Bearer 只匹配至少 16 个字符且含数字的令牌，普通英文「bearer + 单词」不再被替换。
- `SubtitleSegmenter`：窗口已满而唯一的句末标点太靠前时在窗口处切分，不再一直等到静默或 final。
- `AIUtilityServices`：DeepSeek 余额查询使用独立计数（600 次 / 0 token），不再占用翻译的 100 次会话请求。翻译预算语义未改（失败不返还、成功也不结算）；App 把每次启动的输出预留调到 524 288。
- 新增测试：Bearer 与普通英文、Key 去空白、删除 Key、分段不卡住、OCR 四种语言、超高图缩小、短句与繁中检测。原有测试未删除或放宽。

## Key 检测与配置版本

- Core 新增公开类型 `KeyCheckTracker`（纯逻辑，无 I/O）：每家供应商一个配置版本，`configurationChanged(_:)` 在每次提交的保存、替换 Key、切换模型、删除后递增；`begin(_:)` 发起检测并取代同一家仍在进行的旧检测；`finish(_:)` 只接受同一家最新一次、且发起后配置版本未变的检测结果。App 的 Key 状态（首页胶囊、设置页「Key 状态」）用它丢弃过期结果，检测本身另外比对 `ConfigurationCoordinator.bindingRevision(provider:)` 前后是否一致。现有接口未改。

- 2026-12-06：字幕已确认边界对齐到改写文本后，如果落在一个词中间（例如已确认的 world 被改写成 worlds、We 被改写成 We'll），边界移到这个词的末尾，下一段不再以已确认词的残片开头；不用空格分词的文字（中日文）不延伸。实际入口同样处理：停顿时 flush 出的段落以一个词结尾（如 world），之后识别把这个词补长（worlds），补上的字母归入已确认的词，不会作为下一段的开头；长度到上限的强制切分不受影响。

## 提示词与正文的隐私保护（2026-12-09，Astra 复核 P1-02、#12、#5）

- 正文和提示词共用一套检测（Core 内部 `SensitiveContent`）：所有供应商已保存的 Key（原文精确匹配）、Bearer 令牌、`sk-` / `sk_live` / `sk_test` 等、`key-` / `api_` / `token-` / `secret_` 加 16 位以上含数字的串、AWS / GitHub / Google / Slack / Hugging Face / JWT 常见格式、`api_key: …` / `password=…` 赋值写法、连续 32 位以上且字母数字混合的串、邮箱。边界按 ASCII 判断，中日文后面紧跟的 Key 也能找到；只提到「API key」「token」「password」等词而不带值的提示词不会命中。
- 保存提示词：设置页改为调用新增的 `TranslationEngine.savePrompt(_:for:)`，它把所有已保存 Key 带进检查；`TranslationPreferences.savePrompt(_:for:rejecting:)` 新增带默认值的参数，命中时在读写文件之前抛 `.privacyViolation`，原提示词逐字节不变。新增 `TranslationPrompts.containsSensitiveContent(_:)`，设置页读到旧的可疑提示词时显示警告。
- 发送前：提示词也走同一套检测，命中处替换为 `<redacted>`，以前存下的可疑提示词也会被清理。正文脱敏的保护范围从「当前 Key」扩大到所有已保存 Key 和上面的格式规则。
- 占位符：`RedactedText` 每一次出现分配独立占位符（新增 `init(_:keys:policy:)`，旧 `init(_:key:policy:)` 保留）；恢复时每个占位符必须恰好出现一次，丢失、重复、改写或编造都按 `.privacyViolation` 拒绝整次结果。
- 读不到的 Key（2026-12-09，复核 `043294a` 跟进）：`savePrompt` 和每次翻译读取各供应商已保存的 Key 时，只有「没有保存」的供应商才跳过；已保存但当前读不出（如 Keychain 暂不可用）时抛 `.storageFailure`，提示词不落盘、请求不发出，原设置不变。读取期间任一供应商的 Key 发生变化会重读（最多 3 次，仍在变化抛 `.configurationBusy`）；发送前再核对一次，其他供应商的 Key 在此期间变化也抛 `.configurationBusy`。设置页对这两种错误分别提示「稍后再试」「请再保存一次」。测试 `unreadableKeyOfAnotherProviderStopsSavingAndSendingUntilReadable`。
- 已知取舍：git SHA、SHA-256、不带横线的 32 位 UUID、长 base64 这类串和无前缀的 hex Key 区分不开，正文里会被替换成占位符再恢复，提示词里会被拒绝保存；占位符越多，模型改坏占位符导致整次失败的可能越大，需用真实请求观察。每次翻译会读取各供应商已保存的 Key，字幕高频翻译时的延迟需真机测量。
- 设置页提示词编辑：新增公开的 `TranslationPromptEditor`，每个功能各存一份草稿，读取 / 保存 / 恢复带凭证，只有该功能最新一次操作的结果写回；保存或恢复进行中锁定功能选择器和编辑框；另一个功能有未保存修改时会提示。
- 测试：`PromptPrivacyTests`（11 项）。原有隐私测试未删除或放宽。

## 字幕分段边界（2026-12-09，Astra 复核 #13、#14、P3-08）

- `SubtitleSegmenter` 新增 `published` 边界，和 `consumed` 分开：两者之间是没发出去的部分（吸收进上一个已发布单词的字母、对齐后跳过的空白和标点）。识别结果撤回临时词尾（例如「Good daydreaming」改成「Good day now.」）时退回到已发布边界，新词照常发出，不算重复。
- 已发布的词尾被撤回到词边界（例如已发「Good morning all」又回退成「Good morning 」）时按原有作废规则处理：保留已发布内容，这次部分结果计一次 `duplicateEvents`，识别器重新说出这个词时不会再发一次。
- 恰好切满一个窗口、切点在文本末尾且落在单词中间时，同样保护词尾（去掉了 `!windowFull` 条件）；文本中间的强制切分仍不吸收。
- 取消：`flushStable` 在推进分段器之前先检查取消；`ingest` 在副本上推进，成功后写回并入队，两步不可分，取消不会悄悄吃掉还没入队的文字。公开签名不变。
- 已知取舍（未改）：已发布的最后一个词被换成别的词又改回来时，偶尔会重发这个词；改成反方向会有丢字风险，现在偏向不丢字。
- 测试：`SubtitleBoundaryTests`（全部走 ingest / flush / stop 实际入口）。审查时用 Python 移植新旧分段器跑了全部 116 条分段断言和每组 3 万例随机输入：不丢字、段首不出现残词。

## 截图文字、多窗口与语言偏好（2026-12-09，Astra 复核 #1～#4、#5 推理部分）

- Core 新增公开类型（都在 `TranslationPreferences.swift`，纯值类型，Linux 可测）：`ScreenshotTextDraft`（截图文字与图片版本绑定、手动修改与待确认的识别结果、上一版恢复）、`OwnedOperations<Key>`（共享操作按发起者归属）、`TranslationLanguageSelections`（按功能、带版本的语言读取与保存）。
- 截图文字：新图识别失败、取消或还没识别时，旧文字保留但标为来自另一张图，翻译按钮禁用，页面给出「重新识别 / 仍使用这段文字」。文字被手动改过时，新识别结果先挂起，显示「替换为识别结果 / 保留我的修改」；识别结果为空不清空文字；每次替换都可「恢复上一版文字」。
- 多窗口：识别和按功能区分的翻译，其进行中状态与任务都放在共享的 `AppModel`，同一项操作在所有窗口里同时只有一个；只有发起的页面显示「取消」，页面消失只取消自己发起的任务，其他窗口显示「另一个窗口正在识别 / 翻译」；结果只在任务仍是当前那一个时写回。不再在页面消失时调用共享的 `screenshots.cancel()`。
- 语言：翻译页、OCR 和设置页共用 `AppModel.languageSelections` 里按功能保存的一份语言（新视图 `SharedLanguagePickers`，旧的 `TranslationLanguagePickers` 已删除）；只有用户修改才写盘，同一功能的多次保存按顺序写、只汇报最新一次；迟到的读取不会覆盖新选择或写到另一个功能；读取失败用默认值并提示，翻译按钮不会一直禁用；保存失败后本次运行继续用所选语言。OCR 不再自己读磁盘。
- 推理设置卡片：读取和保存的结果只写回发起时的供应商 / 模型，加载和保存期间控件禁用。
- 测试：`TranslationPageStateTests`。SwiftUI 层（双窗口、Split View 重建）没有自动化测试，需 iPad 多窗口实测。

## 译文来源、用量与存储错误（2026-12-10，Astra 复核 App P3-01/02/06/07/10–15）

尚未编译。译文现在记录来源 `TranslationOutputOrigin`（原文、语言对、供应商、模型、配置版本、是否实际调用模型）；同一段原文换了目标语言、供应商或 Key/模型后，旧译文单独标注，不再当作当前结果。截图载入期间（共享 `LoadedScreenshot.loading` 令牌）不能识别或翻译旧图，较新的选择取代较旧的载入。OpenAI 用量把「响应缺少 usage」（`sessionResponsesWithoutUsage` / `lifetimeResponsesWithoutUsage`）与「未能计入任何模型」（`untrackedResponses`）分开显示，模型没有实际用量时显示「用量未知」。DeepSeek 低余额统一用 `LowBalanceEvent.isLow`（等于阈值也提醒），文案改为「等于或低于」。`TranslationEngine` 在最终版本检查和占位符恢复之后才记录诊断结果。OpenAI / Anthropic 响应中所选类型的文本块有一个缺少文本，整个响应即为 `malformedResponse`。删除 Key 后清空未提交的候选 Key。存储错误按操作区分钥匙串 / 设置文件，只有 `invalidRequest` 才提示参数问题。壁纸切换会报告旧图删除失败并在下次启动重试，壁纸预览使用本窗口的 `\.windowSize`。新增测试 `ReviewP3CoreTests`（5 项）。
