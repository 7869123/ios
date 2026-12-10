# GitHub Actions 验证与历史接入指南

当前远程是 `https://github.com/7869123/ios.git`，仓库已 **Public**，无需重新建库或配置 origin。下文第 1–2 节保留历史接入说明；当前工程审查结果见 [ENGINEERING_REVIEW.md](ENGINEERING_REVIEW.md)。旧的 `scripts/github_actions.py` 仍要求 private，暂不适用于当前公开仓库；可用 Actions 页面或已授权 GitHub API，勿为此提供 Token 到聊天或 Git。

本机不再安装或尝试配置 Windows Swift 工具链。保留现有 main 和全部提交，优先在 GitHub Actions 的 Linux 官方 Swift 6.0.3 容器运行真实编译和离线测试。

## 1. 创建空的私有仓库

在 GitHub 登录自己的账户，打开 [创建仓库](https://github.com/new)，例如命名为 AIUtility，明确选择 **Private**。不要添加 README、License 或 .gitignore，避免产生与现有历史无关的初始提交。此项目已经有 Git 仓库，无需 git init。

创建后复制 HTTPS 地址，例如 `https://github.com/YOUR_NAME/AIUtility.git`。只需要提供仓库地址，不需要向聊天发送密码、Personal Access Token 或任何 AI API Key。

## 2. 在本项目目录推送

以下是尚未配置 origin 时的历史步骤。当前已配置，不要重复执行 `remote add`，不要重建项目：

```powershell
git status --short --branch
git remote add origin https://github.com/YOUR_NAME/AIUtility.git
git push -u origin main
```

如果 origin 已经配置，先用 `git remote -v` 核对，使用已有正确 origin 即可；不要反复添加，也不要覆盖指向其他项目的 remote。推送遇到非快进错误时保留双方提交，由后续排查处理，不使用强制推送。

本机已有 Git Credential Manager，首次 HTTPS 推送可能需要在浏览器登录 GitHub。浏览器授权不需要把凭据发送到聊天。无需 gh CLI，也无需为此安装 Swift。

推送成功后可运行以下命令查看本地提交与上游同步状态：

```powershell
git status --short --branch
git log -1 --oneline
```

GitHub 官方流程见 [推送本地仓库](https://docs.github.com/en/migrations/importing-source-code/using-the-command-line-to-import-source-code/adding-locally-hosted-code-to-github)。

## 3. 找到真实 Actions 结果

源码 push 会触发 **Swift validation → core-linux**，依次执行：

```sh
swift --version
swift build --package-path Packages/AIUtilityCore
swift test --package-path Packages/AIUtilityCore
swift test --package-path PoCs/iOS27Capture
swift build --package-path Packages/AIUtilityMedia
swift test --package-path Packages/AIUtilityMedia
```

无需配置任何仓库 API Secret。付费 API 与 Keychain 集成测试均关闭。

### 触发策略（2026-11-07 起）

仓库已公开，标准 hosted runner 可用于验证；继续避免重复构建。此前 PR 分支 push 与 pull_request 会重复运行 macOS，现调整为：

| 事件 | 运行的 job | 说明 |
|---|---|---|
| pull_request（每次 PR 更新） | core-linux | 仅 Linux，快速检查 |
| push | 只在 main 上触发：core-linux → apple → app | 合并后的完整验证（PR 分支上的 push 不再重复触发） |
| 手动 workflow_dispatch，`build_apple` | core-linux → apple → app（编译、Archive、未签名 IPA；不截图） | **合并 PR 前必须跑一次并通过** |
| 手动，`build_poc` | core-linux → poc-sdk（xcode-27） | 仅在 PoC 源码或其 CI 变更时需要 |
| 手动，`publish_previews`（配合 `build_apple`） | app 末尾截图并提交缩小的图到 `validation/ui-preview/`；`screenshot_set=all` 替换全部预览（包括最新页面），`new` 只替换最新几页、保留其余 | app job 只读，截图通过核对后上传 artifact；只有独立的 `publish-previews` job（ubuntu）拥有 `contents: write` 并负责提交（2026-12-10 起）；按设备 × 页面清单逐项核对，**缺任何一张或尺寸不对就让 job 失败、一张都不提交、不删旧预览**（见下文「截图清单与预览提交」） |
| 手动，`diagnostics` | diagnostics（macOS，`scripts/ci_diagnostics.sh`） | 真机前诊断：Vision 语言组合、超高图、带方向图片的框选、PNG 文本块、HEIC、GIF 内存、Keychain。每项单独进程、限时，卡住时附 `sample` 调用栈；只输出 DIAG 结论，不因结论失败 |
| 手动，`live_checks` | live-checks（macOS） | 只读访问真实公开站点（元数据和 HEAD，不下载、不用 Key）；另跑 `AIUtilityNetwork` 的 `LiveNetworkChecks`（Cloudflare trace / 1 MB 下载 / 100 KB 上传、ip.sb、IPIP、两个 STUN、三条 Akamai DNS TXT、信通院控制面的出口定位与节点列表（不申请会话、不测速），报告不写地址）；站点拒绝本机房地址或 UDP 被拦记为 unavailable，不算通过 |
| 每次 core-linux 与 apple | 也编译并测试 `Packages/AIUtilityNetwork`（apple 另做模拟器 / 真机 SDK 编译） | 2026-11-21 起 |

并发组按「引用 + 事件 + 各手动开关」划分（2026-12-10 起）：同类运行中较新的会取消较旧的；只跑 diagnostics 或只跑 live checks 的运行不会取消正在进行的完整构建，反之亦然。预览发布另有自己的分支级串行组，不取消。仅 Markdown 或 validation 证据变更不触发构建。

开发节奏：批量本地开发，推送前运行 `scripts/prepush_check.sh`（语法、资源、diff 与敏感信息扫描），一批相关改动完成后再手动跑一次 `build_apple` 完整验证；失败时根据真实日志集中修复后再触发。默认跳过的运行时测试和 PoC 不能标成通过。

打开仓库 **Actions → Swift validation**，核对目标分支和源 SHA。工程审查在 `codex/poc-engineering-audit` 同时勾选 build_apple/build_poc，保持 publish_previews=false，避免向 Claude 分支写入截图。不要触发或取消他人的运行。PR 与手动运行使用不同 ref，不能假定它们会互相取消。

### 截图清单与预览提交（2026-12-05 起）

截图步骤时限 45 分钟、app 任务时限 75 分钟（2026-12-05 起；此前 25 / 45 分钟，运行 47495627176 截到 57 / 61 张时超时）。

截图由 `scripts/app_screenshots.sh` 在 app job 末尾生成：手动 `publish_previews`，以及每次 push 到 main（只截图、不提交预览）。

- **期望清单事先固定**：脚本内的清单按「设备 × 方向 × 页面 × 外观 × 字号」列出每张图，不再由实际跑到的步骤临时追加，所以设备创建失败、字号设置失败或中途退出时，没跑到的图同样算缺失。`bash scripts/app_screenshots.sh --manifest all|new` 打印清单：`all` 共 61 张（iPad mini 39：所有页面竖横两向、深色 3 页两向、超大字号 3 页竖屏；iPhone 22：所有页面竖屏、首页加横屏），`new` 只有最新 4 页共 12 张（iPad 竖横、iPhone 竖屏）。
- **逐项核对**：截图结束后 `--verify` 对清单中每张图检查：`<名称>.png` 存在（只拿到 simctl 原始帧 `-raw.png` 也算缺失）、是完整 PNG（有 IHDR 与结尾 IEND）、宽高不为 0、方向与名称一致（portrait 高 > 宽，landscape 宽 > 高）、短边不少于 300 px、长短边比符合该设备（iPad mini 1.3–1.75，iPhone 1.7–2.4）。结果写入 `verify.txt`，日志列出每张缺失或不合格的图及原因；有任何问题截图步骤即失败（已去掉 `continue-on-error`），app job 随之失败，push 到 main 时同样如此。
- **完整才提交**：提交步骤只在截图步骤成功后运行，并再核对一次清单；先在 `$RUNNER_TEMP/ui-preview` 把整套图转成 JPEG（`sips`，长边 1200、质量 70）并写好 `SOURCE.txt`，全部转换成功后才动 `validation/ui-preview/`：`all` 整体替换文件夹，`new` 只覆盖这 12 张和 `SOURCE.txt`（记录 `previous_run` / `previous_full_run`，其余图片来自更早的运行）。任何一步失败都一张不提交、旧预览原样保留。
- `SOURCE.txt` 每行为 `<名称>=in-app <App 写出的模式与窗口尺寸>`；不再有 `missing` 行。截图 artifact（`app-screenshots-运行ID-尝试次数`）含原图及其 `<名称>.info.txt`、`manifest.txt`、`expected.txt`、`missing.txt`（未等到 App 内截图的名称）、`verify.txt` 和 `screenshots.log`。
- 改页面时同步改脚本里的清单；`scripts/tests/test_app_screenshots.py` 校验清单数量与核对逻辑（不需要模拟器，`scripts/prepush_check.sh` 会运行）。

### 复核 C01–C12 的 CI 与脚本改动（2026-12-10，尚未真实运行）

- **截图完整解码（C01）**：核对时完整解码每张 PNG：每个 chunk 的 CRC、IHDR / IDAT / IEND 的顺序和连续性、IEND 之后不能有多余字节；全部 IDAT 作为一个 zlib 流解开，扫描行字节数必须正好等于声明的宽高（支持隔行），每行滤波类型 0–4。只能说明图片可以解码，不能说明页面内容正确。
- **推送前检查（C02）**：`scripts/prepush_check.sh` 先确认 base 存在，否则 FAIL。个人信息扫描和凭据审计（`prepush_audit.py --base`）对待推提交新增或修改的每个「blob + 路径」、路径本身、提交说明、作者和提交者（姓名与邮箱）执行同样的规则；验证日志不再跳过，图片只扫描元数据。扫描本身失败（git 错误、base 无效）计为失败。允许的作者邮箱仍为所有者 noreply、noreply@anthropic.com、CI bot 和旧占位身份；作者名限 Claude、AIUtility Development、github-actions[bot]。已推送历史里的发现只报告、不阻断。
- **预览发布（C03、C04）**：app job 只读，`scripts/publish_previews.sh stage` 把核对过的截图转成 JPEG 并上传 artifact `ui-preview-staged-运行ID-尝试次数`（保留 1 天）。独立的 `publish-previews` job（ubuntu）下载后执行 `publish`：每次推送前读取目标分支最新提交，截图来源提交之后只改了 `*.md` 或 `validation/**` 时接在最新提交上，有其他改动或分支被改写时停止并列出文件（需要在新 HEAD 上重跑）；不 force push，最多试 3 次。目标分支只能是 `refs/heads/` 下的合法分支名。
- **审查包（C05）**：`scripts/package_review.py` 的 bundle 只含 HEAD；可用 `--base` 指定基准（必须是祖先）；清单的 `verification` 字段说明验证报告记录的提交是否就是本快照。
- **联网检查报告（C06）**：live-checks 在 swift test 之后运行 `scripts/live_check_report.py`，对照固定清单输出「N/总数 项 ok」并写入运行摘要；缺项、无法解析的行、未知结果词或 FORMAT 让 job 失败，unavailable 等只报告。
- **IPA 名称（C07）**：`AIUtility-unsigned-ipa-运行ID-尝试次数`，重跑不重名。
- **输入检查（C08）**：手动运行时，`publish_previews` 没有同时勾选 `build_apple`、或运行在非分支 ref 上，core-linux 第一步直接失败；未勾选 `publish_previews` 却选了 `screenshot_set=new` 只警告。
- **看门狗（C10）**：`ci_apple.sh` 和 `ci_diagnostics.sh` 通过 `scripts/process_tree.sh` 只对本次启动的进程树 sample 和 TERM / KILL，不再按全局进程名终止。
- **诊断状态（C11）**：`ci_diagnostics.sh` 为每个用例给出 RAN / TIMEOUT / CRASHED / NOT_RUN / NO_RESULT，写入 `results.tsv`；诊断结论仍不让步骤失败，但有用例超时、崩溃、没运行或没出结果时，全部跑完后以退出码 2 失败。
- 只能靠真实运行确认：真实截图能否通过新解码、`publish-previews` 能否用 `github.token` 推送、新并发组的实际分组、macOS bash 下 `publish_previews.sh` 与 `process_tree.sh` 的表现、live-checks 报告与真实 Swift 输出的对接。

## 4. 构建失败同样保存证据

Core 步骤显式记录每个真实退出码，构建失败后仍会尝试测试；任一失败最终都让该步骤失败。上传步骤使用 `always()`，在 checkout 成功后即使构建/测试失败也会尝试保存以下七个文件：

- swift-version.log
- core-build.log
- core-tests.log
- poc-lifecycle-tests.log（可移植状态机，不是 Apple 框架运行时测试）
- media-build.log
- media-tests.log
- exit-codes.txt

artifact 名为 `core-linux-evidence-运行ID-尝试次数`，保留 7 天；只上传这些指定日志，不上传目录通配符、.build、DerivedData、.env、整个仓库或下载缓存。没有 actions/cache，也不导出环境变量。Checkout 使用只读 contents 权限且不持久化 Git 凭据。

如果 checkout / 容器拉取本身失败，尚未产生 Swift 日志，应读取对应 Actions 步骤错误；平台故障、强制终止或整台 runner 丢失时不能保证 artifact 上传成功。不能把“上传步骤已配置”当作“日志已在远端保存”。[GitHub artifact 说明](https://docs.github.com/en/actions/tutorials/store-and-share-data)。

## 5. 继续修复的交接内容

提供仓库地址和该次 Actions 运行链接；若已授权本会话访问 GitHub 私有仓库，可直接读取结果并修复。否则从该运行页面下载日志 artifact 提供给后续审阅，不要提供 Token。每次修复提交再 push，检查同一新提交的 core-linux 结果和真实测试统计，直至编译与 Core 测试通过。

目标仓库现已指定为 `https://github.com/7869123/ios.git`，API 确认为私有，用户已通过 Git Credential Manager 浏览器登录。运行记录见 STATUS.md；iOS 真机功能仍需独立验收。

main 已成功推送，首轮测试编译错误已修复。[已通过运行 42335206895](https://github.com/7869123/ios/actions/runs/42335206895)：版本/build/test 退出码全部 0，36 项通过、1 项真实 API 测试跳过。失败 artifact 也已实际下载验证，包含且仅包含四个预期日志。

维护辅助命令：

```sh
python scripts/prepush_audit.py --base origin/<分支>
```

旧工具 `scripts/github_actions.py` 已停用（2026-12-10，复核 C12）：它要求私有仓库、只能在 main 上触发，证据文件清单也已过期，现在运行会直接退出并提示参阅本文档。查看和触发运行请使用 Actions 页面或已授权的 GitHub REST API。

helper 不打印 Token，不将认证头转发给签名下载地址，CI 日志只写到被忽略的 artifacts/。`dispatch` 子命令可在 push 未触发时手动运行 main 的 Core workflow；不启用 Apple 选项。
