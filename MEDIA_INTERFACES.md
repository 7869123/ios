# 媒体模块接口约定（P0 已审核，P1 修复后 Linux 45 项通过）

记录日期：2026-11-08。依据：用户指定的
`origin/claude/ecstatic-planck-rzpvn6:TASK_MEDIA_MODULES.md`，读取版本 `a01e814`。
本轮按 `origin/claude/ecstatic-planck-rzpvn6:MEDIA_INTERFACES_REVIEW.md`
（读取版本 `b44ae48`）第 3 节 R1–R5 修订。审核意见原则认可原草案，但**不等于用户已授权进入 P1**。
再按同一审核文件 `e3526f5` 的第 3b 节 R6 拆分通用选择与站点选项；仍只修订文档，等待用户授权。
以上为 P0 修订过程记录。用户现已审核通过 `28c449d`，明确授权进入 P1，并要求触发 CI 前另行确认。
最初版本已在授权的 Linux CI 完成真实 Swift 6.0.3 编译与 42 项离线测试（全通过），
历史证据见 [验证报告](validation/media-p1/README.md)。**当前修复后的 Apple SDK、真实网络传输与 App 接线尚未验证**。
后续 Apple 源码 1ac37c8 的编译/两种 SDK 成功，但 Mac 测试 33 失败；已仅修复 Media 存储路径并新增 3 项回归。
当前修复 99b0d86 / 验证 HEAD 334cfde 的 Linux 45 项全通过，Mac/SDK 修复后未复验；
以 [Apple 验证交接](validation/media-apple/README.md) 区分版本，不把早期 SDK 编译当作修复已验证。
P1 源码/边界及交给 Claude 的验证命令见 [包说明](Packages/AIUtilityMedia/README.md)；P2–P4 契约仍是后续范围。

## 1. 范围与模块边界

| 阶段 | 后续交付 | 当前状态 |
|---|---|---|
| P0 | 本接口文档 | 用户已审核通过 28c449d |
| P1 | 自动链接路由、FIFO 单任务下载、进度/取消/从头重试、限流/去重、队列与历史原子持久化、删除文件 | Linux 45 项通过；修复后 macOS 测试与两种 iOS SDK 构建通过（run 42466209488）；真实网络未验证，不含断点续传 |
| P1b | 同一次运行内及跨重启的 Range / If-Range 断点续传、.part 续接校验 | 移出 P1；P1 后单独审核、授权 |
| P2 | 多图拼接、视频转 GIF、图片文件指纹 | 已实现于 `AIUtilityMediaApple`（Claude Code 接手后），待 macOS 测试与 iOS SDK 编译验证；未接入 App 界面 |
| P3 | B站、X、Pixiv 原图及 Ugoira；Ugoira 默认 GIF，依赖 P2；三个站点各自提交，不分优先级 | 三个解析器已实现，只用离线样例测试；未对真实站点验证，默认不注册（`DownloadConfiguration(sites:)` 显式开启）；Ugoira 在本机组装为 GIF |
| P4 | SauceNAO 反向搜图 | `SauceNAOProvider` 已实现，只用离线样例测试；真实调用只在 App 中由用户发起，尚未联网验证 |

搜图 Bot 酱仍属于既定产品范围；本轮 P4 只冻结 SauceNAO 的扩展入口，不虚构 Bot 酱的可调用接口。
统一下载任务与历史、截图翻译、实时字幕及既定前端方向均不删除。本阶段不改 UI、PoC 或 workflow。

已创建 `Packages/AIUtilityMedia`：声明 iOS 17+、macOS 14+、Swift 6 语言模式；Linux 严格并发编译已通过，Apple 兼容性仍待验证。

- `AIUtilityMedia` target：Foundation 值类型、URL 路由、解析契约、队列、网络策略、持久化；Linux 可编译测试。
- P2 拟建 `AIUtilityMediaApple` target：AVFoundation / ImageIO / CoreGraphics，承载本地处理及后续媒体组装。
  Apple 实现用条件编译隔离；不在 Linux 返回空文件或假成功。
- 不改 `AIUtilityCore` / `AIUtilityAppleServices` 的公共 API，不把媒体能力加进 `AIUtilityServices`。
  Claude 可在 AppModel 中另持有媒体模块实例。媒体模块不复用 Core 的拒绝重定向 HTTPTransport。
- Core 的 DeepSeek / Anthropic / OpenAI 单供应商单 Key、截图/字幕共享 Key 及独立模型绑定保持不变。
  下载器不索取这些 AI Key；SauceNAO 的独立凭据不得混入 AI 配置。

## 2. 公共接口总则

以下 Swift 片段为契约摘要，P1 实际源码已通过 Linux 编译，P2–P4 不代表已有实现；Apple SDK 未验证。
表中列出未展开的值类型字段；需要校验输入的公开构造器须验证参数，
失败统一为 `MediaError.invalidInput`，不能依靠调用方保证长度、有限数值或沙盒路径安全。

- 值类型均为 Sendable；ID、状态和记录快照不可变，需要存储/比较的类型另遵循 Codable / Equatable 或 Hashable。
  SiteOptions 及其站点配置是可编辑值，入队时复制为任务独立快照；后续设置修改不改变已排队任务。
- 可异步操作统一 `throws(MediaError)`；边界将 CancellationError / URLError / NSError 映射成安全分类。
  不返回原始响应体、Cookie、授权头、带令牌 URL 或任意服务端错误文本。
- `DownloadManager` actor 是唯一任务所有者；同一存储命名空间只创建一个实例。本版本不承诺跨进程调度锁。
- 所有解析、短链展开、元数据请求、下载、自动重试及下载所必需的组装共用一个活动槽，**maxConcurrent 固定为 1**。
  一个任务内的多个文件、DASH 音视频轨也串行传输，禁止在解析器内部启动游离网络 Task。
- Apple 图像/视频处理不运行在 MainActor；回调为 `@Sendable`，不保证主线程，UI 更新由 Claude 显式回 MainActor。
- 不收集遥测；除用户明确发起的 P4 单图搜图请求外，不上传用户文件。诊断只保留安全错误分类和非敏感计数。
- 本文件出现的单调进度、提交点、取消确认与错误保留都是后续实现/测试要求，不能用文档存在代替验证。

## 3. 媒体描述与临时下载计划

```swift
public enum MediaSource: String, Codable, Sendable, CaseIterable {
    case bilibili, x, pixiv, direct
}

public struct MediaItemID: Codable, Sendable, Hashable {
    public let source: MediaSource
    public let value: String
}

public struct MediaVariant: Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable { case image, video, audio, ugoira }
    public let id: String
    public let kind: Kind
    public let qualityLabel: String
    public let width: Int?
    public let height: Int?
    public let estimatedBytes: Int64?
    public let fileExtension: String
    public let requiresAssembly: Bool
}

public struct MediaItem: Sendable, Identifiable {
    public let id: MediaItemID
    public let title: String
    public let variants: [MediaVariant]
}

public enum MediaSelection: Sendable, Hashable, Codable {
    case automatic
    case variant(itemID: MediaItemID, variantID: String)
}

public struct SiteOptions: Sendable, Hashable, Codable {
    public var bilibili: BilibiliOptions
    public var pixiv: PixivOptions
    public init(bilibili: BilibiliOptions = .init(), pixiv: PixivOptions = .init())
}

public struct BilibiliOptions: Sendable, Hashable, Codable {
    public var allParts: Bool
    public init(allParts: Bool = false)
}

public struct PixivOptions: Sendable, Hashable, Codable {
    public var keepUgoiraArchive: Bool
    public init(keepUgoiraArchive: Bool = false)
}
```

| 类型 / 字段 | 含义、隔离及失败语义 |
|---|---|
| MediaSource | 来源分类，不代表该站点已实现下载；没有注册真实解析器时仍返回 unsupportedSource |
| MediaItemID | 来源 + 站点稳定内容 ID；多页内容须包含页/附件身份，避免跨站或分 P 冲突。直链使用稳定资源摘要，不用 Swift.Hasher 做持久化身份 |
| MediaVariant | 同一 item 的可选交付形式；id 须区分清晰度、格式与轨道组合，不能仅以 qualityLabel 当 ID |
| qualityLabel / title | 仅用于展示，限制长度/控制字符；不作为身份、不写日志，不自动作为磁盘路径 |
| width / height / estimatedBytes | 未知为 nil；正值且有上限。estimatedBytes 仅估计，不能冒充准确进度分母 |
| fileExtension | 输出建议扩展名，白名单验证，不接受路径、分隔符或任意服务端文件名 |
| requiresAssembly | 表示下载完还需处理；不能把原始分离轨直接标为已完成的 MP4 |
| MediaSelection | 通用清晰度/格式选择：仅 automatic / variant(itemID:variantID:)；variant 必须重新验证属于该 item。与 SiteOptions 正交，可同时指定变体和站点行为 |
| SiteOptions | Sendable/Hashable/Codable 可编辑值，包含默认初始化的 bilibili/pixiv；入队冻结副本，不持有 actor、凭据或链接 |
| BilibiliOptions | allParts 默认 false：链接指定分 P，否则第一 P；true 表示请求当前作品全部分 P，仅对 B站生效 |
| PixivOptions | keepUgoiraArchive 默认 false：Ugoira 只交付 GIF；true 额外保留原始归档和时序清单，仅对 Pixiv Ugoira 生效 |
| MediaTransferPlan | 临时 Sendable 计划：item/variant 身份、规范化后的生效选项、按序 components、assembly、可信大小/校验信息；不 Codable，不进入 UI 快照或历史 |
| MediaComponent | P1 为唯一组件 ID + 脱敏临时 URL；后续 P3 再加入文件/视频轨/音频轨/动画归档/时序元数据角色和所需请求字段。顺序下载，不自行派生并行任务 |
| MediaAssembly | 拟议枚举：passthrough / muxAudioVideo / ugoiraToGIF(keepOriginalArchive: Bool)；标明最终输出列表，不将组装留给 UI 猜测 |
| UgoiraFrame | 帧文件名和正的 delayMilliseconds；必须保留顺序/时长并验证归档内文件存在，禁止路径穿越及无限解压 |

MediaTransferPlan / MediaComponent 的真实 URL、请求头、签名参数只在当前操作内存存在；description、debugDescription、
Mirror 需要脱敏。不能把整个计划序列化为历史，也不承诺 Swift String/Data 内存能完全清零。

**已审核的默认选择规则：** 只处理当前作品直接关联的媒体，不展开作者主页、推荐流或播放列表。
B站仅显式指定页、未指定时首页；同一 X 帖子或 Pixiv 作品的直接媒体可形成一个有界多文件任务。
优先原图/最高公开可获取且当前平台能正确交付的变体；不选择会员或需额外权限的清晰度。
达到资源数量上限时返回 resourceLimitExceeded，不静默截断。P1 先支持真实直链，三站点能力在 P3 审核验证后注册。

`options.bilibili.allParts=true` 预留全部分 P 的表达方式，覆盖该作品全部分 P，不展开推荐或合集；P3 可只实现默认单 P。
对 B站，capabilities.supportsAllBilibiliParts=false 时请求 allParts=true 返回 unsupportedFormat，不能悄悄只下载第一 P。
它可以与 selection.variant 同时传入；全部分 P 的跨页变体映射、解析契约、资源上限及测试在实现该能力前补充审核，
不能把某一页的 variantID 未经校验强加给所有分 P。

P2 GIF 编码能力完成后，P3 Ugoira **默认自动按原帧时序转为 GIF**，而非以归档代替动画交付。
automatic 与 Ugoira 的 variant 选择都使用 options.pixiv.keepUgoiraArchive，默认 false；
设为 true 则额外交付原始归档 + 完整帧时序清单，三者共用该任务输出清单。
MediaAssembly.ugoiraToGIF(keepOriginalArchive:) 的参数由该生效选项决定，不由通用选择枚举携带。
转码是该任务的组装步骤，占用同一活动槽；在 GIF 完成、校验并提交前不能发布 completed。
P2 编码器缺失、平台不支持或无法正确表达原帧时序时明确失败，不能回退为归档并声称默认交付成功。
不得把不同 delayMilliseconds 统一为 fps；对 Ugoira 生效的原件保留选项纳入去重键，不能与仅 GIF 的任务误判重复。
automatic/variant 如最终选择相同内容、变体和生效选项，应归一为同一去重身份，不能重复下载。
DASH 计划包含视频/音频和显式 mux：Apple 组装器只接受本地文件；不可用时返回 unsupportedPlatform/unsupportedFormat，
不假装 Linux 已合并，不悄悄降级为无声视频。原始分轨交付如需开放，必须由用户明确选择。

**站点选项的作用域、持久化及扩展：**

- 不相关站点的选项忽略、不报错：X/直链忽略 bilibili/pixiv；B站忽略 pixiv；Pixiv 忽略 bilibili，
  非 Ugoira 的 Pixiv 原图也忽略 keepUgoiraArchive。不相关选项不改变状态、输出或去重身份。
  仅当选项对当前来源/内容有效却无法满足时才报告相应错误；通用 variant 的身份不匹配仍为 invalidSelection。
- 以最终解析来源和内容类型规范化生效选项。短链重路由前不能凭候选域名丢弃原始选项；
  解析完成后只把生效字段传入组装决策及去重键，不把完整 SiteOptions 的 Hashable 值直接当去重键。
- 队列原子持久化 MediaSelection 和 SiteOptions 的任务副本；恢复/重试沿用入队值，不受之后的默认设置变化影响。
  App 可单独 Codable 保存“默认下载选项”，然后在 enqueue 时显式传入；参数 .init() 表示固定默认值，不暗读 App 设置。
  历史只可保存生效选项摘要，不保存任何链接、临时请求或凭据。
- 新选项在对应站点 Options 中新增带默认值的字段；新站点按需增加自己的 Options，不扩充 MediaSelection 的 case。
  解码旧设置/队列时缺失的新字段采用默认值；不能只依靠合成 Codable 自动获得该兼容性，后续实现须有迁移测试。

## 4. LinkRouter 与解析器

```swift
public struct LinkRouter: Sendable {
    public init(resolvers: [any MediaResolver])
    public func source(for url: URL) -> MediaSource?
    public func resolve(_ url: URL) async throws(MediaError) -> [MediaItem]
    public func prepare(item: MediaItem, variantID: String, options: SiteOptions = .init())
        async throws(MediaError) -> MediaTransferPlan
}

public protocol MediaResolver: Sendable {
    var source: MediaSource { get }
    func canResolve(_ url: URL) -> Bool
    func resolve(_ url: URL) async throws(MediaError) -> [MediaItem]
    func prepare(item: MediaItem, variantID: String, options: SiteOptions)
        async throws(MediaError) -> MediaTransferPlan
}
```

- `source(for:)` / `canResolve` 是纯逻辑，不联网、不读文件、不创建任务；source 返回已识别来源或直链候选。
  普通 HTTPS 候选不等于媒体可下载，必须在 resolve 中核验类型；HTML 页面不能被当成视频文件成功保存。
- 按标准 URL 的 host/path 识别，不对整段 URL 做子串搜索。主机大小写/默认端口可规范化；不盲目改变路径和语义参数。
  站点域名和子域名使用显式注册表；相似域名、域名后再拼额外后缀不算原站点。
- 建议默认只接受 HTTPS，拒绝 userinfo、空主机、file/data/自定义 scheme、显式回环/私网目标。
  本地工具的沙盒 file URL 不走 LinkRouter。HTTP 支持若需要，须另行审核。
- 短链不能只按后缀猜最终来源：进入队列后有界展开、检查每次跳转，再按最终 host/path 重新路由。
  生产短链域名白名单在 P3 官方资料/公开样例核对前不宣称支持；P1 用受控假传输验证重路由及拒绝行为。
- 无合法候选或最终内容不支持为 unsupportedSource；明确登录页为 requiresLogin；公开数据结构失配为 parsingChanged。
  不以空数组、假标题或占位计划冒充解析成功，成功至少有一个合法 item/variant。
- resolve/prepare 的取消须向 HTTP 层传播，确认退出后抛 cancelled；过期回调不可交付计划。
- prepare 按来源稳定 ID 重新验证/取得临时计划；不能要求 UI 保留隐藏的网络请求上下文。
  如解析器内部缓存临时地址，缓存须由 actor 隔离且受有效期限制，不进入历史或日志。
  manager 将入队冻结的 options 显式传到 prepare，解析器仅使用其来源/内容相关字段生成组装计划。
- 这些低层接口供依赖装配和测试。**生产 UI 只向 DownloadManager 入队**；不得在入队前自行调用 resolve 形成队列外网络活动。

## 5. 下载身份、状态、进度与订阅

```swift
public struct DownloadID: Codable, Sendable, Hashable {
    public let rawValue: UUID
}

public enum DownloadState: Sendable, Equatable {
    case queued(position: Int)
    case resolving
    case running(DownloadProgress)
    case waitingToRetry(attempt: Int, delay: TimeInterval)
    case processing(DownloadProgress)
    case committing
    case cancelling
    case interrupted
    case completed(files: [DownloadedFile])
    case duplicate(existing: DownloadID)
    case deletionIncomplete(remainingFiles: [DownloadedFile])
    case failed(MediaError)
    case cancelled
}
```

| 公共类型 | 字段及契约（均为 Sendable 值） |
|---|---|
| DownloadProgress | attemptID、phase、bytesWritten、totalBytes?、fraction?；整数非负，已知比例在 0...1，不使用 NaN/Infinity |
| DownloadSnapshot | id、source?、安全展示标题、state、attemptID、状态序号 revision、创建/更新时间、已确定时的生效选项摘要；不含临时请求或凭据，不相关选项不改变状态。标题在本次运行解析后为站点标题（直链为文件名，多项时注明项数），只在内存中；未解析或重启后为 `DownloadSnapshot.genericTitle`（2026-11-14 新增公开常量） |
| DownloadQueueSnapshot | revision、按实际顺序排列的 tasks、activeID?、blockingError?；每次是完整快照，不是单一进度事件 |
| DownloadParts | 2026-12-05 新增：completed（已保存的部分数）、total?（最近一次解析出的部分数，未解析为 nil）、files（已保存部分的文件，按部分顺序）。DownloadSnapshot 与 DownloadRecord 新增 `parts: DownloadParts?`（未解析且没有已保存部分、或旧记录为 nil）。一个"部分"是一个输出文件（Pixiv 每页、X 每张图/视频各一个；B站一个链接只下载一个分 P，即一个部分；全部分 P 仍不支持）；Pixiv Ugoira 的 GIF（及保留的原始压缩包）合为一个部分 |
| DownloadedFile | 文件 ID、安全 fileName、沙盒相对位置、实际字节、媒体种类、可选 fileIdentity（实际下载的 inode 校验值）；Codable/Hashable。文件 URL 按需解析，不持久化绝对主目录 |
| DownloadRecord | id、安全来源身份/展示信息、最终状态、attempt 摘要、生效选项摘要、输出引用及时间；Codable，不能含任何链接、Cookie、授权头或 resumeData |
| EnqueueReceipt | id + disposition：created / alreadyQueued / recheckQueued / retryRequired（2026-12-09 起 `recheckQueued` 取代 `alreadyCompleted`，见下方「可信版本与重新核对」）。UI 据此提示，不能只返回 ID 隐藏重复情况 |
| CancelResult | accepted / alreadyTerminal / tooLate / notFound；accepted 只代表取消请求已生效，不声称系统资源已释放 |
| DownloadCapabilities | 实际可下载的 sources、支持的组装/本地工具能力、supportsDownloadResume、supportsAllBilibiliParts；P1 续传为 false，未实现的全部分 P 为 false，不以预留签名宣称支持 |
| DeleteResult | Sendable/Equatable 值：任务 id、deleted（本次实际删除的文件）、alreadyMissing（原已缺失）、failed（FileDeletionFailure 列表）；全部已移除或缺失且记录提交成功才算全部删除 |
| FileDeletionFailure | Sendable/Equatable 值：文件 ID + 安全 MediaError；没有绝对路径或底层错误文本。因取消而未尝试的文件用 cancelled 分类 |

queued(position:) 从 1 开始，仅计等待项；无活动任务时队首也先完成持久化再启动。
DownloadProgress 与 DownloadedFile 须符合 Equatable，保证 DownloadState 的比较契约；时间使用可持久化的时间值。

**进度口径：** 同一 attemptID、同一阶段内 bytesWritten 与已知 fraction 单调不减。
估计大小不作分母；总长度不可信或未齐时 fraction=nil，UI 显示字节/活动状态。
P1 每次自动/手动重试都产生新 attemptID；断开前字节不拼接到新尝试（单个文件仍从头传输，不续传）。
2026-12-05 起多文件任务逐部分保存：已提交的部分在之后的自动或手动重试中保留，不重新下载，只下载未完成的部分。
P1b 经单独审核后才允许续传；服务器拒绝续传而需从头传输时也必须新建 attemptID，明确重置，不用高水位伪装已保留字节。
手动重试也产生新 attemptID。下载字节完成仍不代表组装/提交完成，只有 completed 才是任务成功。
因此“全生命周期百分比永不下降”不作承诺；此项口径需用户审核后冻结。

## 6. DownloadManager（UI 主入口）

```swift
public actor DownloadManager {
    public init(configuration: DownloadConfiguration) async throws(MediaError)
    public func capabilities() -> DownloadCapabilities
    public func enqueue(link: URL, selection: MediaSelection = .automatic,
                        options: SiteOptions = .init())
        async throws(MediaError) -> EnqueueReceipt
    public func enqueue(_ item: MediaItem, variant: MediaVariant, options: SiteOptions = .init())
        async throws(MediaError) -> EnqueueReceipt
    public func cancel(_ id: DownloadID) -> CancelResult
    public func retry(_ id: DownloadID) async throws(MediaError)
    public func retryCleanup(_ id: DownloadID) async throws(MediaError)
    public func updates() -> AsyncStream<DownloadQueueSnapshot>
    public func history() async throws(MediaError) -> [DownloadRecord]
    public func clearHistory(keepingFiles: Bool = false) async throws(MediaError)
    public func deleteFiles(for id: DownloadID) async throws(MediaError) -> DeleteResult
    public func fileURL(for file: DownloadedFile) async throws(MediaError) -> URL
    public func ownedDownloads() async -> [OwnedDownload]   // 2026-12-09
    public func shutdown() async throws(MediaError)
}
```

外部访问 actor 仍须 await，即使成员签名未写 async。初始化执行存储恢复，失败不返回半初始化管理器。
App 启动时显示“媒体模块加载中”；初始化错误按 storageUnavailable 等分类显示，并允许用户重试。
失败/取消路径须释放本次持有的资源、撤销未发布观察者及任务，不能残留锁或半写入配置；
恢复写入采用原子替换，失败后旧可读状态保留。调用方可对同一命名空间安全地重新创建实例，
无需手工删除文件或重启 App；不存在两个成功实例同时持有同一命名空间的承诺。
DownloadConfiguration 指定受验证的沙盒根、有限 DownloadPolicy、真实能力装配；测试依赖通过模块内测试入口注入，
不在生产构造器默认注册 Mock 或未实现站点。
两者均为 Sendable 配置值：前者包含存储命名空间、沙盒根、策略及解析器注册；后者包含第 7 节所有有限限额与重试规则。
无效根目录/限额在初始化时失败；文件系统访问失败归 storageUnavailable，不把权限错误当 invalidInput。

| 操作 | 线程、错误与取消边界 |
|---|---|
| enqueue | actor 复制 selection/options、分配递增入队序号，顺序不按站点或方法返回快慢重排。排队信息持久化成功才回 created；失败不偷偷开始下载 |
| enqueue(item,variant) | 同一条队列、同一活动槽，复制 options 并重新校验身份/变体，不信任外部构造的描述；不能绕过解析限流 |
| cancel | 当前 actor turn 设置取消标志、发布 queued→cancelled 或 active→cancelling，并取消工作 Task，不等待网络 I/O 才更新 UI |
| retry | 只允许 failed/cancelled/interrupted，或确认输出缺失的旧 completed；不允许活动任务或正在删除的任务重试。复用任务 ID、新 attemptID，加入队尾，重新解析临时地址。2026-12-05 起只下载未完成的部分：重新解析后仍存在、文件完好（存在且大小与 inode 一致）的已保存部分直接沿用；文件缺失或校验失败的部分重新下载。没有部分记录的旧任务（旧清单）仍全部重新下载。单个文件仍从头传输 |
| retryCleanup | 仅重试已阻塞的清理，不重新解析或下载；失败继续报告 cleanupFailed 并保留阻塞状态 |
| updates | 每次调用创建独立订阅，立即交付当前完整快照，之后广播；bufferingNewest(1) 合并高频进度。取消订阅不取消任务，结束订阅须移除观察者 |
| history | 读取已提交的持久化记录，稳定排序；失败抛 storageUnavailable，不伪造空历史 |
| clearHistory | 只清除终态记录及其去重索引，不取消活动/排队任务，也不删除下载文件；写入失败保持旧历史。返回后后续快照不可重新出现旧记录。`keepingFiles: true`（2026-11-14 新增，默认 false 保持原语义）保留仍持有文件归属的终态记录（completed、deletionIncomplete，以及重新下载失败但保留了旧输出的记录），App 只用这一形式，避免文件在界面上无法再导出或删除 |
| deleteFiles | 只删除指定任务已提交且由模块拥有的输出及相应记录；排队/活动/取消清理/提交中的任务返回 invalidState。返回每文件真实结果，不能把部分失败报告为全部删除；详见下节 |
| fileURL | 校验文件仍存在、相对路径未穿越且位于授权沙盒；丢失为 outputMissing；不能返回站点文件名拼成的任意 URL |
| shutdown | 不再接收新任务，取消/等待清理，持久化队列并关闭订阅；清理失败须返回错误，不宣布已关闭 |

### 文件归属、版本与恢复（2026-12-09，Astra 复核 Media P1-01、P2-01～P2-07、App #10）

- **分项版本**：`StoredPart` 新增可选 `version`，是资源版本的摘要（去掉 fragment 的规范化地址、变体 id / 种类 / 扩展名、站点给出的宽高和大小；Ugoira 再加帧列表和是否保留 ZIP），清单里只存摘要、不存链接。重试时只有分项键、版本都一致且文件完好才沿用；作品重排、替换、中间删页时对应分项重新下载，新增页只下新页。带变动签名的地址（B 站、签名直链）版本永远对不上，会重新下载（单分项任务，偏安全）。旧清单的分项没有版本，加载正常，重试时重新下载；旧文件仍归该任务，可导出、可删除。`schemaVersion` 仍为 1。
- **早先保存的文件**：`DownloadSnapshot.retainedFiles` / `DownloadRecord.retainedFiles: [DownloadedFile]?` 列出任务拥有、但不在当前结果里的文件；App 每行显示「另有 N 个早先保存的文件」，可导出，行上没有其他删除入口时也可删除。
- **重复任务**：拥有文件的任务不会被降级为 `.duplicate`；删除原任务时保留仍拥有文件的重复行；原任务已不存在或处于归属冲突的重复行，入队时跳过，同一链接只新建一个任务。
- **旧任务文件清单**：每次启动重新核对 `legacyFiles`（仍归该任务、文件存在且身份一致），失效的剔除。
- **启动恢复**：`reconcileDeletions` 不再抛错，无法确认的文件保留、任务标为删除未完成；journal 回滚按文件隔离，无法确认身份的文件原样留在磁盘；暂存目录清理失败不阻断启动。只有清单读不出或写不进时初始化才失败。
- **删除确认**：App 删除前弹确认框，写明实际删除的全部 N 个文件、其中 M 个是早先保存的文件，并提示可先导出（采用「明确确认删除全部」，没有新增「只删当前结果」接口）。
- **历史以外的文件**：`clearHistory` 默认语义不变；新增 `ownedDownloads() -> [OwnedDownload]`（id、files、listed），列出所有拥有文件的任务，已不在历史里的 `listed == false`。App 新增「历史记录以外的文件 · N 个」一行，可导出、删除，启动、删除、清空后刷新。
- **归属一致性**：`MediaManifest.ownershipConflicts()` 在任何会删文件的恢复步骤之前执行，检查归属键是 UUID、文件路径里的任务目录与归属键一致、同一文件（按路径或 ID）不被多个任务声明、journal 属于本任务且不与已提交文件重叠、状态 / 分项 / `legacyFiles` 里的文件都在本任务归属内。有冲突的任务不回滚 journal，`deleteFiles` / `retry` 抛 `integrityMismatch`，不作为去重原件，文件仍可导出；`DownloadQueueSnapshot.ownershipConflicts: [DownloadID]` 报告冲突，App 显示红色提示。
- **导出**：App 逐个文件调用 `fileURL`，失效文件跳过，其余照常导出，并提示跳过了几个；全部失效才不弹分享。多文件组新增「单个导出」菜单。
- 测试：`VersionedPartsTests`（5）、`OwnershipTests`（9）。原有测试未改。
- ~~已知限制：去重用的任务身份不含资源版本~~：2026-12-09 已按下一节修正。

### 可信版本与重新核对（2026-12-09，复核 `043294a` 的跟进）

- **可信版本**：`MediaComponent` 新增 `contentVersion: String?`（公开 init 带默认值 nil），只由能保证「内容变了标识必变」的解析器填写：Pixiv 原图 / Ugoira 压缩包取 pximg 地址里的更新时间段加文件名（`img/YYYY/MM/DD/hh/mm/ss/<file>`），X 图片取 `/media/NAME`；其余（X 视频、B 站、直链）为 nil。这两条依据的是站点地址规则，没有对实站验证。
- **分项版本**：`resourceVersion` 改为第 2 版摘要，加入各分项的 `contentVersion`；任一分项没有可信版本时版本为 nil，该分项**不沿用**、重新下载，地址、宽高、估算大小相同也不算。旧版（第 1 版）摘要一律对不上，升级后第一次重试会重新下载（偏安全）。
- **任务级去重**：解析后判为 `.duplicate(existing:)` 还要求原任务的每个分项键、可信版本都与这次解析一致；否则这次任务自己下载。入队时同一链接已完成且文件完好，不再直接返回旧结果：返回 `recheckQueued`，同一行重新排队、重新解析，版本没变的分项直接沿用（不传输），其余重新下载，旧文件仍归该任务（`retainedFiles`）。没有可信版本的链接（直链等）再次加入会完整重新下载。
- **回滚失败保留记录**：启动恢复回滚中断保存的文件时，只有已删除、已不存在、或已不是当初发布的文件（被替换）才从 journal 移除；其他失败（权限、I/O 等）留在 journal、继续持久化，不阻断启动。`DownloadSnapshot.pendingRollback: Int` 给出待清理数，App 行上提示；下次启动、`retry`、`deleteFiles` 会再试，`retry` 在仍有残留时抛 `cleanupFailed`；`clearHistory` 不移除仍有残留的行，`deleteFiles` 在残留清完前保留该行。
- 测试：`TrustedVersionTests`（9）。`QueueTests.duplicatePendingCompletedAndIrrelevantOptions`、`OwnershipTests.deletingOriginalKeepsDuplicateRowThatOwnsFiles` 的预期从 `alreadyCompleted` 改为 `recheckQueued`（前者直链无可信版本，重新下载一次；后者版本未变，不再传输）；测试夹具 `FixtureResolver`、`PagedResolver` 改为给出可信版本，`PagedResolver(trusted: false)` 模拟没有版本的站点。

### FIFO、重复与“立即取消”

- 入队和解析都在全局 FIFO 中，运行时没有第二条隐藏的解析队列。一次只运行一个任务，包括其重试等待与后处理。
  自动退避会阻塞队首，但不让后来的任务悄悄超车；用户可取消队首，清理后调度下一项。
- 初版不提供排队重排，保留后续扩展；如以后加入，只能移动尚未运行的任务，且是显式用户操作。
- 相同规范化链接、通用选择及对实际来源/内容生效的选项重复入队，返回原 ID + 已排队/已完成提示，不创建新下载。
  不盲删 query：签名/资源语义参数必须保留在临时请求，只有经核对的跟踪参数可忽略。
  不相关选项差异不参与去重；生效选项不同则视为不同任务，例如 B站单 P/全部分 P、Ugoira 仅 GIF/保留原件。
  短链等最终来源未知时保留选项到解析完成，再判断生效字段，不能错误合并本应不同的交付。
- 短链等别名需要到队首解析后才能确定相同内容：若与已有任务的内容、变体及生效选项完全相同，终态 duplicate(existing:)；
  不再传输、不冒充新完成文件。部分重叠媒体的逐文件去重不在 P1 保证内。
- 不同明确变体或不同生效站点选项属于不同下载选择；DownloadState.duplicate(existing:) 仅用于规范化身份完全一致。
  输出已丢失不能返回 recheckQueued，须提示 retryRequired。
  clearHistory 后该记录的去重证据一并删除，再次添加可成为新任务；不保留隐形私人历史。
- **立即取消是逻辑立即可见，不是承诺系统零毫秒停止。** 下一个任务须等待传输确认退出、文件句柄关闭、清理确认；
  确认后无额外队列退避立即调度，但仍服从站点冷却时间。绝不能提前放行造成两次真实下载并行。
- 取消期间清理超时/失败：保持 cancelling + blockingError=cleanupFailed，保留句柄，不启动下一项；等待显式清理重试或退出。
  不能显示 cancelled 后仍让旧回调写盘，也不能以 Task.cancel() 被调用作为释放确认。
- 每次执行都有 generation；旧传输、解析、进度、存储回调均须匹配 ID/generation，不能改新 attempt 或新队列。

### 提交点、历史与重启

建议持久化介质为沙盒内带 schemaVersion/revision 的原子清单与小型提交日志；P1 冻结具体格式，不引入数据库承诺。
仓储串行化写入并拒绝旧 revision，避免 actor 在 await 期间发生旧快照覆盖。

- 网络写入专用 .part，不对外发布；验证完成后进入 committing。进入该状态前同一 actor turn 最后检查取消并冻结提交。
  committing 以后取消返回 tooLate，等待真实提交结果；成功后 cancelled 不能逆转 completed。
- 文件与历史不宣称操作系统跨文件原子事务。记录 prepared → 发布完整输出目录 → 提交历史；有提交日志供重启恢复。
  2026-12-05 起按"部分"提交：每个部分在自己的暂存子目录里完成（Ugoira 需全部帧压缩包在同一次尝试内下载完成后才组装），
  写 journal → 发布到 `outputs/<任务>/<部分目录>/` → 在同一次清单写入中记录该部分（`StoredTask.parts`）并加入文件归属、清除 journal。
  最后一个部分与 completed 一起提交（committing → completed，与原单文件流程相同）；提交失败只回滚 journal 中的这一部分。
  任务随后失败、取消或中断时，已提交的部分保留在文件归属中，可通过 `parts.files` + `fileURL(for:)` 导出，也可用 deleteFiles 删除。
  清单新增可选字段 `parts`（部分键为物品/变体/生效选项/组件的摘要，不含链接或标题）与 `partTotal`，schemaVersion 仍为 1：
  旧清单没有这两个字段时按"无已保存部分"读取；旧版本读取新清单会忽略它们。
  未提交的文件不可分享，崩溃后按日志清理或完成恢复，不把孤立 .part 标为 completed。
- pending FIFO 与已提交历史保存在 Documents 专用目录；临时 .part 在 Caches，允许系统清理。
  P1 的 .part 仅供当前尝试暂存，不做同进程重试续接或跨重启恢复；确认旧写入停止后清理再开始新尝试。
- 重启后所有未完成任务（运行中和仍在排队的）都变 interrupted：原始链接只在内存中，恢复后没有任何一项能自行开始（2026-11-14 起；此前排队项保持 queued，在下一次调度前一直显示「排队中」，被选中时才变 interrupted）。序号保留。用户重新提供链接（回执 retryRequired）并 retry 后入队尾，重新获取公开下载计划并下载未完成的部分（已保存部分见上，2026-12-05 起），不自动重放请求；App 把这两步合并为一次「加入队列」。中断任务的已保存部分在重启后仍可导出。
- 已验证安全来源 ID 可持久化，完整签名链接/凭据和系统 opaque resumeData 不落历史。
  若直链无法保留无敏感信息的恢复地址，则报告需要重新提供链接，不能伪装可跨重启续传。

### 删除文件、部分失败与历史清空

- deleteFiles 在 manager actor 隔离下预留该任务的删除操作，拒绝同 ID 的并发删除/retry；不影响其他任务输出。
  不把网络取消接口当文件删除；不存在的任务/文件归属记录返回 notFound，不接受任意外部路径。
  与 clearHistory 共用 revision/仓储写入顺序；清空后延迟到达的删除结果只能更新文件归属，不能恢复历史。
- 只处理已提交输出，校验相对路径、沙盒归属和文件身份；不递归删除用户目录、不删输入或其他任务共用文件。
  已缺失的输出归 alreadyMissing；实际删掉的归 deleted；每个失败/未尝试输出逐一进入 failed。
- 全部输出已移除/缺失后删除任务记录及去重索引；再次加入同一链接是新任务。
  部分删除则发布 deletionIncomplete，保留剩余文件与失败信息以便重试删除，同时移除原任务的去重证据；
  不继续显示完整 completed，也不重新下载已经删除的文件。部分删除不支持 download retry，用户可新建下载任务。
- 文件删除不能回滚为完整旧文件。开始前持久化删除意图，逐项记录结果；元数据写入失败抛 storageUnavailable，
  保留恢复依据，重启核实实际文件后再修复记录，不谎称磁盘回滚。删除期间的旧回调不得复活旧记录/去重证据。
- 取消删除在文件间安全点确认；尚未尝试项以 cancelled 记入 DeleteResult.failed，完成结果记录后返回部分结果。
  尚未开始删除时可直接抛 cancelled。任何情况下都不能宣称已删除失败项。
- clearHistory 仍只清记录，不删文件。为清空后还能用已知 DownloadID 删除遗留输出，仅保留最小文件归属清单
  （ID、沙盒相对文件引用、必要的删除恢复信息），不保留来源链接、标题、站点内容身份或去重证据，
  不通过 history/updates 重新展示旧任务。deleteFiles 对已清空历史的任务仅操作此清单，不重建历史记录；
  UI 可在清空前组合调用删除接口。不新增“清空全部下载文件”接口。

## 7. 媒体专用传输、限额与 P1b 续传预留

以下是**模块内部依赖契约**，不作为 App 公共 API；P1 用可注入假传输/假时钟/仓储做离线测试。

| 内部边界 | 职责及错误/取消 |
|---|---|
| MediaHTTPClient | 有界 HTML/JSON/短链元数据请求，和下载共用网络策略；取消确认后返回 cancelled，响应超限为 resourceLimitExceeded |
| MediaDownloadTransport | URLSession 下载任务流式写入授权 staging 文件，报告安全计数；不把整段视频收进 Data；取消返回前确认 I/O 已终止 |
| MediaFileStore | 只管理沙盒路径、staging、校验、无覆盖发布、清理；storageFull 与 storageUnavailable 分开；清理失败不能吞掉 |
| DownloadRepository | 队列/历史、schema/revision、提交日志和恢复；原子更新失败保留旧可读快照；无原始签名请求 |
| MediaClock | 可替换单调时钟/退避等待，取消中断 sleep；测试不真实等待或联网 |
| MediaAssembler | P3 Apple 后处理入口，仅本地输入；无实现/不支持则明确失败，不能让 AVFoundation 在队列外自动拉远端文件 |

DownloadPolicy 是 Sendable 不可变配置，建议初值：单活动槽 1（不可提升）、每来源最小间隔 2 秒、
单请求/无数据超时 30 秒、单运行任务总时限 30 分钟、重定向最多 5 跳、最多自动重试 2 次（合计 3 次尝试）、
元数据最多 4 MiB、单任务最多 64 个输出。文件字节/磁盘及解包上限必须有限并显式配置；这些不是已真机验证的性能值。
单任务字节上限（maxTaskBytes）在重试时把已保存部分的文件字节计入（2026-12-05 起）；未保留的 Ugoira 原始压缩包字节在重试时不再计入。

- 仅对明确瞬态网络错误、超时及允许的暂时性 HTTP 状态有限重试；建议状态为 429/503/504。
  退避 1、2 秒起并有封顶；Retry-After 与来源间隔取更保守值，超过总时限则停止并报告，不绕过限流。
  2026-11-14 起：Retry-After 按来源记录（站点，直链按主机），不再挡住其他站点；等待会超过总时限时以 `rateLimited` 结束而不是 `timeout`。
  HTTP 412（B站风控）按 `rateLimited`，500/502 按 `network`（可重试）；错误响应体超过 16 KB 时仍按状态码分类。
  大小未知的图片 / Ugoira 归档下载前要求 64 MiB + 最低剩余空间（此前按 1 GiB 文件上限要求），iOS 用可清理空间计算。
  DNS 预检放行 198.18.0.0/15（代理 fake-IP）和内嵌公网 IPv4 的 NAT64 地址。下载输出目录不进入设备备份。
- 权限/登录/地区/会员/DRM、解析失效、格式不支持、完整性错误、磁盘不足和用户取消不自动重试。
  手动 retry 也不承诺能解决这些限制。按来源计请求预算；直链按目标主机，CDN 跳转不重置原站点预算。
- 重定向每跳重新验证 HTTPS、目标和跳数，禁止循环/降级；跨 origin 丢弃授权头、Cookie 等敏感字段。
  生产不自动读系统 Cookie/凭据库；普通 User-Agent，不模拟用户身份。
- 对显式私网/本机地址和解析结果做有限目标检查；不能把字符串域名检查宣称为完整 DNS 重绑定防护。
  若 URLSession 无法满足所选目标约束，P1 须先报告限制，不跳过检查假装安全。
**P1 不实现以下续传路径：** 网络中断视为当前尝试失败，只在有限自动重试规则允许时从零开始；
不发 Range / If-Range、不追加旧 .part、不解码系统 resumeData，capabilities.supportsDownloadResume=false。
同次运行续接和跨重启续接均属于 **P1b，P1 之后单独审核**。以下仅保留后续设计约束：

- P1b 续传仅在服务端支持且资源身份/强校验器一致时发 Range + If-Range：206 必须起止范围吻合；200 表示从头开始，
  禁止追加；416 不能直接标完成，须核验本地长度/身份，不能确认则重新开始。没有可信校验器不跨尝试拼接字节。
- 新地址和新资源不是同一概念；签名地址过期时先受控重新解析，再验证资源身份。不能仅凭文件名或相同长度续传。

## 8. 统一错误分类

```swift
public enum MediaError: Error, Codable, Sendable, Equatable {
    public enum Restriction: String, Codable, Sendable {
        case membership, payment, region, drm, permission
    }
    case invalidInput, invalidURL, unsupportedSource, invalidSelection, invalidState
    case notFound, outputMissing, requiresLogin, notConfigured
    case accessRestricted(Restriction)
    case rateLimited(retryAfter: TimeInterval?)
    case network, timeout, storageFull, storageUnavailable
    case parsingChanged, unsupportedFormat, unsupportedPlatform
    case resourceLimitExceeded, integrityMismatch, cleanupFailed, cancelled
}
```

所有错误为安全枚举，不持有任意 Error/URL/响应体。retryAfter 须验证非负有限。
UI 据分类翻译文案：requiresLogin 提示需要登录，rateLimited 提示等待，parsingChanged 提示解析规则失效，
storageFull 提示存储不足。不能将 403 一律当登录需求，也不能把原始错误文本直接展示。
取消不进入自动重试；网络超时与用户取消必须可区分。文件存在性、输入参数与状态错误不能伪装为“网络失败”。

## 9. P2 Apple 本地工具契约

```swift
public enum StitchLayout: Sendable { case vertical, horizontal, grid(columns: Int) }
public enum FingerprintMethod: Sendable { case reencode, stripMetadata, subtlePixelNoise }

public func stitchImages(_ images: [Data], options: StitchOptions)
    async throws(MediaError) -> ImageResult
public func makeGIF(fromVideo url: URL, options: GIFOptions)
    async throws(MediaError) -> DownloadedFile
public func rewriteFingerprint(_ image: Data, options: FingerprintOptions)
    async throws(MediaError) -> FingerprintResult
```

| 公共类型 | 含义、隔离、错误和取消 |
|---|---|
| StitchLayout | 保留输入顺序：vertical 自上到下、horizontal 从左到右、grid 按行从左到右；columns 必须大于 0 |
| StitchOptions | layout、非负像素 spacing、显式背景 RGBA、输出格式、MediaProcessingLimits；默认保留原像素尺寸，纵向/横向居中，网格单元按最大宽高排列 |
| GIFOptions | start/duration（秒，有限、start≥0/duration>0）、fps/maxWidth（正值）、循环次数及 limits；片段不能越过视频有效区间 |
| FingerprintMethod | 三种原拟方法保留；不承诺感知哈希或任何站点去重判定一定改变 |
| FingerprintOptions | method、输出格式/编码参数、allowPixelChanges（默认 false）、limits；噪声方法必须显式允许改变像素 |
| ImageResult | 新 Data、实际格式、宽高；不覆盖或修改传入 Data，输出非空且在限额内 |
| FingerprintResult | 新 Data、实际格式、bytesChanged、metadataRemoved；无变化要如实返回，不能制造“指纹已改”成功提示 |
| MediaProcessingLimits | 有限输入字节、图像数量、解码像素、输出字节、GIF 帧数/时长；必须在分配大内存前检查，默认值在 P2 基于测试审核 |

- Apple target 在非 MainActor worker 执行，输入 URL 必须由 UI 先复制到授权沙盒；函数不自行请求相册权限或保存到相册。
  GIF 返回新沙盒文件，不能覆盖输入视频。本地工具均可通过 Task.cancel 取消，取消后清理新临时文件，不返回成功结果。
- stitch 先应用图像方向，再计算像素尺寸/间距；输出默认 PNG。无输入、非法列数/间距或超出像素限额明确失败。
- GIF 帧时间为 start + n/fps 且小于片段结束，保持顺序；按输入方向缩放且不放大小视频，不包含音轨。
  按帧编码，不把全部帧无上限驻留内存。检查实际帧数/总时长，不能只靠文件扩展名宣称 GIF 成功。
- P2 另在 Apple target 内部抽出共用的顺序 GIF 编码器，支持逐帧输入及每帧独立时长，供 P3 Ugoira 组装复用；
  不将 Ugoira 伪装成视频后套用 makeGIF 的固定 fps。原帧顺序/独立时长必须保留并验证每帧及总时长，
  编码器不能准确表达的输入返回 unsupportedFormat，不静默统一间隔或舍弃时序。编码取消须清理临时 GIF。
- stripMetadata 移除 EXIF/GPS/IPTC/XMP/注释等非必要元数据，保留正确显示所需的尺寸/颜色信息并规范方向。
  不能无损满足的格式明确 unsupportedFormat，不偷偷改成有损重编码。reencode 允许显式编码变化，subtlePixelNoise 会改像素。
  输入已规范化而 bytesChanged=false 不是失败，UI 必须能区分；原输入字节始终不变。
- 平台或编码器不支持返回 unsupportedPlatform/unsupportedFormat；任何同步系统编码调用的取消只能在安全检查点确认，
  不能伪称已强制中断。P2 前仍需决定本地工具如何接入统一任务展示，不能擅自增加第二条并发下载队列。

### 9a. P2 实现与契约差异（Claude Code）

- 新 target / product `AIUtilityMediaApple`，依赖 `AIUtilityMedia`；ImageIO / AVFoundation 代码用 `canImport` 隔离，
  其他平台抛 `unsupportedPlatform`。参数校验与布局、GIF 时间轴为平台无关代码，Linux 也有测试。
- `makeGIF` 改为 `makeGIF(fromVideo:outputDirectory:options:) -> GIFResult`：`DownloadedFile` 的初始化器属于下载存储内部，
  本地工具不伪造下载记录。`GIFResult` 的帧数、总时长、宽高均从写出的文件读回，与计划不符即失败。
- GIF 延迟以整厘秒表示：帧取在 `start + n / fps`，每帧延迟取相邻时间戳四舍五入之差，总时长精确到 0.01 s；
  fps 上限 50（GIF 低于 2 cs 的延迟会被播放器拉长）。末帧不足 2 cs 时并入前一帧。
- 共用顺序编码器 `GIFFileEncoder`（内部）：逐帧追加、每帧独立厘秒延迟，低于 2 cs 返回 `unsupportedFormat`，供 P3 Ugoira 复用；
  毫秒级 Ugoira 延迟如何换算为厘秒在 P3 审核时决定，不在编码器内静默改值。
- `stripMetadata` 使用 `CGImageDestinationCopyImageSource` 做容器级无损复制，仅保留显示所需方向；写出后再检查，
  仍有可识别元数据即返回 `unsupportedFormat`。`reencode` / `subtlePixelNoise` 解码时已应用方向，输出不带源元数据。
- 默认限额：输入 200 MB、32 张、单图/画布 8000 万像素、输出 200 MB、GIF 600 帧 / 60 s。
  2026-11-14 起：`MediaProcessingLimits` 新增 `maxVideoBytes`（视频文件，默认 8 GB；视频只按时间点取帧，不整体读入）
  和 `maxGIFTotalPixels`（所有 GIF 帧解码像素之和，ImageIO 在 finalize 前保留每一帧），初始化参数有默认值，
  原调用不变。`maxGIFTotalPixels` 默认 5000 万：诊断运行 43671848044 实测 599 帧 640×360（1.38 亿像素）峰值内存 1.56 GB，
  约每像素 11 字节；超出时视频转 GIF 与 Pixiv 动图都整体等比缩小，不再失败。`stripMetadata` 另外删除 PNG 的
  tEXt / zTXt / tIME 块、非 XMP 的 iTXt 块和 JPEG 的 COM 段（ImageIO 既不报告也不去掉它们；同一次诊断确认 PNG 文本块原样保留）。
  ImageIO 自己写的 eXIf 与 XMP iTXt 保留（方向存在其中，可识别字段由 ImageIO 属性检查）。拼接画布超过 `maxPixels` 时整体等比缩小而不再失败（单张输入超限仍失败）。2026-11-22 起：拼接结果编码后超过 `maxOutputBytes`（相机照片存成 PNG 压缩率低，8000 万像素也可能超过 200 MB）时，把成品画布再整体等比缩小后重新编码，最多 3 次，仍超出才返回 `resourceLimitExceeded`；`ImageResult` 的宽高是实际输出尺寸。`reencode` 对 PNG/JPEG 保持格式，
  其他格式（HEIC 等）默认输出 JPEG；`reencode` / `subtlePixelNoise` 遇到多帧图片返回 `unsupportedFormat`。
- 统一任务展示：本地工具是一次性 async 调用，由 UI 直接持有 Task 并可取消，不进入下载队列，也不新增第二条并发队列。

### 9b. P3 站点解析实现（Claude Code）

- 只匿名读取公开接口：不发送 Cookie、账号、Token 或签名。需要登录、付费、会员、地区限制的内容返回对应 `MediaError`，不绕过。
- 新增内部 `RequestContext`：仅支持 Referer（两站的图片/视频 CDN 会检查）。`MediaComponent` 公开初始化器不变，站点组件内部携带 Referer。
- `NetworkClient.fetchJSON`：元数据请求同样经过 DNS 校验、重定向逐跳检查、请求预算与限流，响应上限 `maxMetadataBytes`，只保留在内存。
- 注册：`DownloadConfiguration(..., sites: [.bilibili, .x, .pixiv])` 显式开启，默认空集合；自定义解析器优先于内置解析器。
- Pixiv：`/ajax/illust/{id}`（多页再读 `/pages`），每页一个 item，原图来自 `i.pximg.net`；`xRestrict>0` 或原图地址缺失 → `requiresLogin`。
  Ugoira 读 `/ugoira_meta`，计划为原始帧归档 + `.ugoiraToGIF` + 帧列表（`MediaTransferPlan.ugoiraFrames`：文件名与毫秒时长）。
  下载管理器先按 ZIP 检查归档，再交给 `DownloadConfiguration(assembler:)` 提供的组装器（App 使用 `AIUtilityMediaApple.UgoiraAssembler`），
  输出 GIF；`keepUgoiraArchive=true` 时另存原始归档。未配置组装器时仍明确失败（`unsupportedPlatform`），不把归档冒充默认结果。
  帧时长（用户选定“兼容优先”）：GIF 只有 10 ms 精度，每帧结束时间按真实累计时间四舍五入到 10 ms，单帧误差 ≤ 5 ms、总时长不变；
  少于 20 ms 的帧取 GIF 最小 20 ms（会略微拉长总时长）。ZIP 读取支持存储与 deflate，校验大小与 CRC-32，不支持加密/ZIP64。
- B站：`/x/web-interface/view` 取分 P，`?p=N` 指定，否则第 1 P；`/x/player/playurl?fnval=1&platform=html5` 取匿名可得的单文件 MP4（通常 ≤720p），
  无需音视频合并。预览/付费 → `accessRestricted(.payment)`，地区 → `.region`，多段 → `unsupportedFormat`，CDN 主机限 `*.bilivideo.com/.cn`、`*.hdslb.com`
  和 B站自己的 Akamai 镜像 `upos-*-mirrorakam.akamaized.net`；主地址不合格时依次尝试 `backup_url`（2026-11-14）。全部分 P 仍不支持。
- 2026-11-14：标题中的控制/格式字符（零宽连接符、零宽空格、BOM、方向标记）被去掉，换行和制表符变成空格，不再整条失败为 `invalidInput`。
  Pixiv 也识别 `/<语言>/artworks/<id>` 和 `member_illust.php?illust_id=<id>`。
- X：网页嵌入使用的 `cdn.syndication.twimg.com/tweet-result` 公开端点（未确认其长期稳定性）。`token` 按 JS `((id/1e15)*π).toString(36)` 去掉 0 和点计算，
  JS 移植版与 V8 在 20 万个随机 ID 上一致。墓碑（受保护、年龄限制、已删除）→ `accessRestricted(.permission)`；图片取 `name=orig`，视频列出渐进式 MP4 码率。
- 测试：`PixivResolverTests`、`BilibiliResolverTests`、`XResolverTests` 均为虚构的离线样例；真实联网测试尚未编写，需要在可访问这些站点的网络里另行验证。

## 10. P4 搜图扩展与凭据边界

拟议公共入口为 `ReverseImageSearchProvider`（Sendable 协议）：
`search(image: Data) async throws(MediaError) -> [ReverseSearchMatch]`。
ReverseSearchMatch 为 Sendable 值，包含服务标识、来源页面、缩略信息与可选相似度；不把不同服务评分当统一概率。

P4 先做 SauceNAO，实际格式/限额/评分字段以届时官方接口核对结果冻结；P0 不编造 endpoint、登录方案或 Bot 酱接口。
用户明确发起搜图时才允许上传指定单张图片；不扫描目录、不自动上传截图翻译素材、不上传视频或原始文件夹。
SauceNAO Key 只通过单独的 Keychain-backed 凭据边界按需取入内存，缺失为 notConfigured；不复用 AI Key，不进历史或日志。
搜图 Bot 酱保留后续适配位置，可行性/授权方式未确定；P4 具体公开请求类型需在实施前提交补充审核。

### 10a. P4 实现（Claude Code）

- `ReverseImageSearchProvider.search(image:) -> [ReverseSearchMatch]`；`SauceNAOProvider(credentials:minimumSimilarity:maxResults:)`。
- Key 来自 `SearchCredentialSource.sauceNAOKey()`（App 用独立的 Keychain 项实现），缺失或格式不合法 → `notConfigured`，此时不发请求。
  格式检查 `SauceNAOProvider.validKey(_:)` 自 2026-11-14 起公开，App 保存前先用它校验。App 上传前把图片转成最长边 2048 的 JPEG（不带 EXIF）。
  Key 按 SauceNAO 要求放在查询参数里，请求只在内存中构建，不记录、不进历史。
- 上传前检查：非空、≤ 15 MB、文件头为 JPEG/PNG/GIF/WebP。临时会话不带 Cookie/缓存/凭据，不跟随重定向，响应上限 1 MB。
- 相似度低于阈值（默认 50）的结果丢弃，按相似度降序；链接只保留 http/https，最多 5 个。`similarity` 是 SauceNAO 的百分比，不当作通用概率。
- 错误：403 → `accessRestricted(.permission)`（Key 被拒），429 或剩余额度为 0 → `rateLimited`，服务端错误 → `network`，未知格式 → `parsingChanged`。
- 搜图 Bot 酱：`SoutubotProvider(strict:perLibrary:maxResults:)`，`ReverseSearchService.soutubot`。接口按用户提供的网页请求抓包实现：
  `POST https://soutubot.moe/api/search`，multipart 字段 `file`、`factor`（1.2，严格模式 1.4）、`metadata_mode=display`、`top_k`；
  无 Cookie、Key 或签名。该接口没有公开文档，任何意外响应为 `parsingChanged`；`similarity` 为站点自身分数（非百分比）。
  结果取每条命中的第一个来源：标题、作者/画师、来源名、最多 5 个 http(s) 链接、https 缩略图。429 → `rateLimited`，413 → `resourceLimitExceeded`。
  2026-11-14 起先按分数排序再截取 `maxResults`（此前先截取再排序，后面的高分结果可能被丢掉）。

## 11. 测试与 Claude 接线要求（P1 修复后 Linux 45 项通过）

- P1 Linux：各来源语法、参数/短链重路由、未知链接、FIFO、任意时刻活动槽≤1、任务内串行网络、
  排队/活动取消、清理失败阻塞、旧 generation、重试上限/退避/限流、重复入队、每 attempt 进度单调、
  重试从零且不发 Range/不追加旧文件、队列与历史原子持久化及清空失败回滚、重启 interrupted/手动从头重试；
  删除成功/原已缺失/部分失败/取消、活动任务拒绝删除、并发删除/retry、去重失效、清空历史后删除、删除日志恢复；
  初始化失败/取消后无遗留工作和锁、旧快照可读且同一命名空间重建成功。
  补充 selection.variant 与 SiteOptions 组合、无关站点/内容选项被忽略、只用生效选项去重、
  生效选项不同形成不同任务、短链按最终来源规范化、入队后设置修改不影响任务、选项 Codable 恢复/缺字段默认值。
  P1 用离线测试依赖验证这些契约，不将测试解析器注册成生产站点能力。
- P1b 单独审核后的测试：同进程/跨重启续接、206/200/416、校验器变化、过期地址重解析及 .part 不匹配；不算 P1 验收项。
- P2 macOS：拼接尺寸/顺序/方向/间距、GIF 帧数/时长、原文件不变、元数据实际去除、限额及取消清理。
  共用 GIF 编码器覆盖不同逐帧时长、顺序与总时长、不可准确表达时序的明确失败。
- P3 每站离线 HTML/JSON 样例单独提交；只公开无争议样例，去掉账号/Cookie/Token/个人主页内容。
  只用官方公开文档化接口或网页公开数据，遇私有接口、登录模拟或受限资源停下报告，不能为了测绿绕过。
  B站覆盖默认首 P/链接指定 P、未支持全部分 P 时明确拒绝；Ugoira 覆盖默认 GIF/可选保留原件、变长帧时序、
  组装全程单活动槽、取消清理、平台/编码器缺失不假成功，以及交付选项参与去重。
  特别验证 allParts=true 且 supportsAllBilibiliParts=false 时返回 unsupportedFormat（含指定变体的组合），
  对 X/直链传入该选项不报错；Ugoira 组装参数来自 pixiv.keepUgoiraArchive，非 Ugoira 不受它影响。
- 普通 CI 传输层禁止向真实站点和付费 API 联网；真实集成测试单独授权、默认关闭，沿用 AIUTILITY_LIVE_TESTS=1。
  P0 未新增测试；最初 P1 的 42 项测试在 42453057517 全通过；Darwin 修复后 45 项在 42463047405 全通过。
  首次 Apple 编译及旧源码 SDK 通过，但 Mac 测试失败；修复后的 Mac/SDK 和真实联网验证没有执行。
- 本轮用户已特别授权 core-linux 增加 Media build/test 并已通过；其他 job 和触发条件未改。
  后续 Apple 工具 macOS 测试和 iOS SDK 编译步骤仍需另行授权，并与 Claude 协调。
  App 只调用 manager，独立订阅快照并回 MainActor；按 EnqueueReceipt/CancelResult 提示，不把取消请求等同已释放。
  多文件完成/重复/中断/提交中需有对应展示；能力通过并获审核前仍标“规划中”。
  初始化提供加载/分类错误/重试入口；区分 clearHistory 和 deleteFiles，对部分删除列出未删除项；
  未支持的续传/全部分 P 选项保持不可用，Ugoira 原件保留选项默认关闭。以上仅为后续接线约定，本轮不改 UI。
  App 将通用 selection（或已选 item/variant）与可保存的 SiteOptions 一同传入对应 enqueue 重载；不得用共享可变设置影响在途任务。

## 12. 已审核要点与 P1 验收门槛

以下为已审核的接口选择；源码是否满足这些契约仍需真实编译、测试与运行验证：

1. 取消逻辑立即生效，但实际下一任务等释放确认；清理失败全队列阻塞，提交阶段取消可能 tooLate。
2. 自动下载范围及默认最高公开兼容变体；同一作品的有界多文件；Ugoira 默认 GIF、原归档+时序可选保留；DASH 显式组装；B站预留全部分 P，未实现须明确拒绝。
3. 进度单调的范围为同 attempt/阶段，完整重传允许显式重置，不伪造百分比。
4. clearHistory 只清记录、不删文件且移除对应去重证据；新增 deleteFiles，部分删除如实报告；初始化失败可安全重建。
   P1 重启中断等待手动从头重试；敏感直链可能需用户重提供；所有断点续传移至单独审核的 P1b。
5. 默认 HTTPS、有限请求/时限/资源策略；P2 本地工具的统一任务接入与 P4 具体搜图字段另行冻结。
6. 按 R6，MediaSelection 仅通用选择；SiteOptions 独立且可 Codable 保存、与选择组合使用。
   B站 allParts / Pixiv keepUgoiraArchive 均默认 false；忽略不相关选项，仅生效选项参与去重和组装。

- [x] 已形成 P0 接口草案，未写实现、未改现有公共 API。
- [x] 按 b44ae48 的审核文件第 3 节完成 R1–R5 文档修订（不是运行验证）。
- [x] 按 e3526f5 的审核文件第 3b 节完成 R6 文档修订（不是运行验证）。
- [x] 用户审核 MEDIA_INTERFACES.md（28c449d）通过。
- [x] 用户明确授权进入 P1；触发 CI 前另行确认。
- [x] P1 Linux 真实 Swift 6.0.3 编译与 42 项离线测试通过（42453057517）。
- [x] Darwin 存储修复后 Linux 45 项通过（42463047405）；保留原测试，新增 3 项路径安全回归。
- [ ] Apple SDK、真实网络传输和 App 接线验证通过。

**已执行一次获授权的 Apple 验证，失败后修复的 Linux 45 项通过；不注册生产 Mock、不进入 P1b/P2–P4。macOS 重验须先问用户。**

- 2026-12-06：在逐文件保存之前保存的多文件任务（清单里没有 parts）：启动时若任务处于失败 / 已取消 / 已中断，或重试这类任务（含已完成但丢了文件的）时，它仍拥有且仍在的文件记入清单的可选字段 `legacyFiles`，并出现在 `DownloadParts.files` 里，界面仍可「导出已完成」；任务完成或删除文件时清空。重试本身仍会全部重新下载（与旧行为相同）。

## 13. 搜图结果完整性与本地处理（2026-12-10，Astra 复核 Media P2-14～P2-18、P3-10～P3-15、App P3-04/05）

尚未编译。搜图接口 `ReverseImageSearchProvider.search(image:)` 现在返回 `ReverseSearchResult`（`matches` + `isComplete`）。服务返回成功状态却缺少结果字段时视为格式变化（`.parsingChanged`），不再当作「没有匹配」；部分索引或来源失败时保留已有结果并标记 `isComplete == false`；搜图 Bot 酱所有来源都失败且没有结果时返回 `.network`；`partial`、`api_results` 两个提示字段宽松读取，形状不同也不会让整个响应失败。SauceNAO 只接受 0–100 之间的有限相似度，结果一律先排序再截取。搜图 Bot 酱合并同一结果全部 `path_segments` 的链接（去重，最多 8 条）。搜图响应边接收边计数，超过 1 MiB（SauceNAO）或 4 MiB（搜图 Bot 酱）立即取消。`FingerprintResult` 新增 `metadata: MetadataCheck`（`removed` / `noneFound` / `stillPresent` / `unverified`），只描述新文件经完整检查后的结论；`metadataRemoved` 保留为兼容属性（等价于 `metadata == .removed`）。元数据检查覆盖文件级属性和每一帧，完整走查 PNG 和 JPEG（含全部扫描段）；无法完整检查（例如 EOI 之后还有数据）时报告 `unverified`。无损去除后仍检出元数据或帧数改变，返回 `.unsupportedFormat`。Ugoira 转 GIF 保持原始总时长（误差 5 ms 以内）：时间线偏差不超过 30 ms 时保留全部帧，否则合并不足 2 cs 的连续帧；总长不足 2 cs 时返回 `.unsupportedFormat`。Ugoira ZIP 完整校验中央目录、EOCD 和本地头的一致性。`makeGIF` 和 `UgoiraAssembler` 在写盘前最后检查一次取消。GIF 参数校验先限定帧数，再生成并复用帧计划。拼接逐张累计输入大小并提前停止，按画布实际尺寸解码；Ugoira 按 GIF 预算尺寸解码，ZIP 以内存映射读取；解码、画布和编码器同时占用的整体内存估算没有做，实际峰值需要真机验证。App：处理期间锁定参数，参数改动后旧结果标为过期；`temporaryExport` 改为 `throws(MediaError)`，写入失败在界面说明原因。

## 14. 下载队列与站点跟进（2026-12-10，Astra 复核 Media P2-08～P2-13、P3-01～P3-09、P3-16、P3-17、App P3-03）

尚未编译。短链接（b23.tv、t.co）在解析出真实站点前保留全部选项，同一短链接换「保留原始帧压缩包」设置是新任务。B 站 `?p=` 写了但无效（空、0、负数、非数字、超过 1000）时返回 `invalidInput`，不再静默下载第 1 集。站点媒体域名规则随下载计划传入网络层，每一跳重定向都重新检查，跳出时报 `parsingChanged`（X 媒体只允许同一主机，未经实站验证）；没有站点规则时跨主机不带 Referer。下载完成前除文件头外还检查容器结构（JPEG 结束标记、PNG IEND、GIF 结尾符、RIFF 声明大小、MP4/MOV 顶层 box 铺满文件且含 moov、ZIP 结束记录与中央目录；WebM / MP3 / Ogg 仍只查文件头），截断文件报 `integrityMismatch`。B 站播放接口给出的 `durl.size` 只有在 HTTP 响应自己声明的总长度（Content-Length 或 Content-Range total）与它相同时才强制核对，单独不会导致失败。412 / 429 一律记录等待期，没有 Retry-After 时默认 10 秒，503 / 504 带 Retry-After 时也记录；等待期按站点和主机同时记录，同一站点的 API 与 CDN 共用，不影响其他站点。DNS 预检有独立时限，任务取消时立即返回。B 站备用 CDN 地址最多 2 个，同一次尝试内依次切换。`capabilities().assemblies` 按是否注入组装器报告 `ugoiraToGIF`。任务状态或分项变化时统一更新 `updatedAt`。重复、已删除、已清空的行释放内存中的链接和标题。成功后暂存目录清理失败会在之后调度时重试，启动时清除所有遗留暂存目录。元数据临时文件放在 `<Caches>/AIUtilityMedia/metadata`，启动时清理。`DownloadPolicy.minimumFreeBytes` 上限 1 TiB。删除文件后清理空的分项目录和任务目录。标题按 UTF-8 字节截断。直链 ZIP 报 `unsupportedFormat`。`queued(position:)` 只给等待中的任务从 1 编号，已被队列选中但未开始的任务为 0，界面显示「即将开始」。App：只有输入框内容仍是提交时那段文字才清空。测试：`ReviewFollowUpTests`；`BilibiliResolverTests.videoIDParsing` 的 `p=0` 预期由回退第 1 集改为报错；ZIP 测试夹具改为结构完整的 `fixtureZip`。
