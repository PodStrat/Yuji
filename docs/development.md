# 开发与构建

- AppKit 全局快捷键与不抢焦点的录音条；SwiftUI 词典与系统权限窗口。
- Core Audio Audio Queue 采集 16 kHz 单声道。WebRTC VAD 每 20 毫秒检测人声。每段累积至少 4 秒人声后，连续约 400 毫秒无语音就切段。再次按键时只送出仍有语音的尾段。合并整次口述后，Fn 使用一次文字模型整理。成稿后，语记获取当前输入框，把文字写入此时的光标或选区。当前台窗口无法提供光标位置时也会发送一次 ⌘V。无法发送时复制成稿，可读输入框会回读确认写入。
- Fn + 空格在录音前确认文件或文字选区。选中文字时，模型分别接收口述要求与选区原文。没有选区时，先判断本次口述是否包含写作任务和必要素材，再生成文字。录音开始后若用户复制了新内容，保留新剪贴板，成稿仍可从历史查看。
- 普通听写使用完整转写和个人提示生成正文。拼写提示最多 12 条，优先实际提到的词，再根据应用和上下文补充手动词条。提示随本次输入传递。普通听写将文字模型的回复直接写入，沿用共用生成入口的首尾空白清理和空回复报错，不再二次处理数字、列表或改口，也不再因保真规则退回原转写。旧版处理规则保留在 Verification/LegacyDictation，仅供离线对照。旧版直出分类器只供离线复测，不随应用打包。
- 可编辑选区在写入前重新核对，只读选区或目标变化时通过剪贴板交付。
- MLX 原生运行 0.6B/1.7B Qwen3-ASR；mlx-swift-lm 3.33.0 用于本地 Writer（默认 Qwen3-4B-Instruct-2507 4-bit，进阶 Qwen3.5-9B 4-bit）。保留已安装、已选用和自行添加的模型；未安装的旧预设不再展示。自定义 Writer 仍须通过文本架构、分词器、对话模板和实际推理检查。成稿和翻译的提示词要求采用说话人最终确认的内容，保留星期与时间精度。
- 个人词典写入当前 macOS 用户的 Application Support/Yuji/Vocabulary.sqlite。拼写修正需要发生在刚写入的片段内。对近期修正的疑似同音词结合应用和文本上下文提示模型。百分比格式、礼貌程度、分段和精简偏好按应用积累证据。菜单可清除风格学习，词条支持删除。
- 自动回退交付的文本保留在系统剪贴板，发送 ⌘V 后，确认正文或等待一秒即恢复原剪贴板；期间用户新复制的内容优先保留。

## 框架支持与语记预设

[mlx-swift-lm 3.33.0 的 MLXLLM 注册表](https://github.com/ml-explore/mlx-swift-lm/blob/3.33.0/Libraries/MLXLLM/LLMModelFactory.swift)包含 Qwen2/3/3-Next/3.5/3.8、Llama/Mistral/Mixtral、Gemma、Phi、DeepSeek-V2/V3、GLM4、GPT-OSS、LFM2/3、Nemotron 等架构。注册表不是模型验收清单。同名仓库还可能因为权重格式、分词器、对话模板或可用内存而无法运行。自定义模型须在独立进程通过推理后才安装。

语记只连接框架的文字推理，不开放视觉、嵌入或重排功能。Qwen3.5 预设只用文本部分，不读取图片。语音仍走 Yuji 自有的 Qwen3-ASR 引擎；升级 Writer 框架不会新增 ASR 模型。Qwen4-35B-A3B 的 `qwen4_moe` 不在此固定版本的注册表，暂不加入可下载预设。

升级框架后，用构建产物中的 Yuji 可执行文件运行 `--check-pipeline` 检查目录和选择迁移，并对每个已知模型目录运行 `--probe-model Writer <目录>` 或 `--probe-model Speech <目录>`。试运行不切换模型、不改写现有模型文件；短推理通过不等于完整听写或输出质量验收。

## 从源码构建

开发机需要带 Swift 6.3 或更新版的 Xcode、对应的 Metal Toolchain 与 XcodeGen。应用部署目标仍为 macOS 15。首次使用可联网下载模型或导入已有模型。

在仓库根目录运行：

~~~bash
./script/build_and_run.sh --package
./script/make_dmg.sh dist/语记.app dist/assets
~~~

App 只打包模型目录、旧版更新清单和语音分词器模板。默认候选在 Support/ModelCatalog.json。首次打开模型管理时会把目录复制到用户的 models.json，此后的应用更新保留用户编辑。远程条目使用 name、role（Speech 或 Writer）、repository 和 revision；本地条目用 folder 的绝对路径替代 repository 与 revision。用户导入的文件会复制到应用支持目录。修改本地权重后，使用新目录导入新版本。

默认文件按发布时的清单校验，自定义仓库在固定提交上读取 Hugging Face 的文件元数据，验证 LFS SHA-256 或 Git blob ID。从仓库根目录读取配置，检查模型架构，再准备权重。缺少 tokenizer.json 的 Qwen3-ASR 可以使用 vocab.json、merges.txt 和 tokenizer_config.json 生成。模型在独立进程完成一次实际推理后才进入已安装目录。

本地构建默认调用 XcodeGen。使用已提交的 Xcode 工程时设 YUJI_USE_CHECKED_PROJECT=1。直接运行 ./script/build_and_run.sh 会在构建后打开应用，--package 只打包，--verify 会检查进程。源码依赖版本见 Package.resolved。

临时签名在每次构建后都会变化。若系统设置显示了旧备份名称，移除那条旧记录，再添加实际启动的「语记.app」。公开版本要沿用 macOS 授权，应保持同一 Bundle ID 和同一团队的 Developer ID 签名。自动发布读取仓库变量 YUJI_DEVELOPER_ID_TEAM_ID，以及 macos-release 发布环境的 YUJI_DEVELOPER_ID_P12（Base64 编码）、YUJI_DEVELOPER_ID_P12_PASSWORD、YUJI_NOTARY_KEY（Apple 团队私钥原文）、YUJI_NOTARY_KEY_ID 和 YUJI_NOTARY_ISSUER_ID。Sparkle 使用现有 YUJI_UPDATE_SIGNING_KEY。

## 可复测入口

对已构建 App 的 Contents/MacOS/Yuji 可执行文件传入以下参数。--evaluate 的 JSON 清单为对象数组，每项包括 file（本地音频绝对路径）和 mode（dictate、translate 或 rewrite）。改写项还需提供 source（选区原文），音频内容为改写指令。可选字段有 terms（词条数组）、rawOnly、tag。每行输出一项结果，raw 是分段合并的原始识别，text 是最终写入的文字。普通听写在合并整次转写后调用一次文字模型。翻译和选区改写由文字模型生成。rawOnly 模式下两者相同。

| 参数 | 用途 |
|---|---|
| --evaluate 清单.json | 本地音频转写、整理、翻译或改写，记录识别时间和模型总时间 |
| --evaluate-drafts 清单.json | 每项含 tag、raw、lang。默认 mode 为 dictate，仅读取可选 hints。mode 为 rewrite 时模拟 Fn + 空格，可提供 selection，忽略 hints。dictation_route 记录 writer、rewrite、compose 或 needs_input。 |
| --check-pipeline | 验证完整转写和词典输入、音频切段和模型推荐档位 |
| --install-model 查询词 | 按名称关键字下载、SHA-256 与加载探针校验并选中对应模型 |
| --check-voice-tasks Verification/SpokenFileTasks.json | 用本地模型核对文件操作判断、脚本生成和实际输出。清单可用 file 指定本地音频。 |
| --check-learning 临时目录 | 在独立的临时 SQLite 库验证词典、上下文、按应用学习和删除 |
| --overlay-replay 音频文件 输出目录 | 只用文件驱动录音条，保存状态截图和动画回调时间 |
| --measure-microphone 输出.json 次数 | 已授权时测量开始操作到第一帧有效音频。只输出时间 |
| --check-placement 清单.json 输出.json | 在 bundle ID 为 local.yuji.acceptance 的临时外部编辑器中测实际写回 |
| --check-codex-placement 清单.json 输出.json | 对当前空白 Codex 消息框进行单条音频验收。验证完整文字出现后只删除本次测试内容，记录草稿恢复结果，全程不发送。 |
| --launch-check 输出.json | 记录菜单栏、热键及权限状态后退出，用于启动计时 |

Benchmark 执行规范与跨版本参数对比总账见 [Benchmark Agent 执行指引](../benchmark/AGENT-GUIDE.md) 与 [版本参数与效果对比总账](../benchmark/COMPARISON.md)。

开源代码与模型的来源、修改和许可证在仓库的 Support/Notices 及 App 内 Licenses 目录中。


### 输入框兼容性验收

按输入框能提供的信息选样。每类先测一个代表，再用出现过问题的真实应用复测。

| 代表 | 操作 | 通过条件 |
|---|---|---|
| AppKit 原生文本框 | 在同一光标连续写两次 | 两段各出现一次，交付后原剪贴板内容完整恢复 |
| Chrome 网页文本框 | 在已有文字中间插入含中文、emoji 和换行的文字，然后切换输入框 | 前后文字完整，针对旧选区的操作只复制成稿 |
| Codex 消息框 | 运行 Verification/CodexComposerScenarios.swift 的空框、选区和长稿场景 | 正文与预期相同，长稿保持内联 |
| 缺少光标信息的文本框 | 在 Verification/PasteOnlyHost.swift 的窗口运行 ClipboardFallback 的 --with-paste-only-editor 检查 | 无粘贴菜单时仍按顺序收到两次 ⌘V，多项剪贴板恢复，用户的新复制保留 |
| 微信聊天框 | 点进「文件传输助手」空白草稿，交付两行文字，全选拷贝核对后清除 | 微信返回的文字逐字一致，草稿恢复为空，全程不发送 |

自动检查可运行 `./script/check_input_fields.sh`，需要终端具备辅助功能权限。它用独立测试窗口覆盖可读、只读和无光标编辑器，并验证跨应用焦点变化、图片及多项剪贴板恢复。无焦点子控件时按前台进程和窗口核对目标。已发送但未确认的成稿可在识别历史查看。

## 发布新版本

在 `docs/releases/X.Y.Z.md` 写下该版本面向用户的中文更新记录。打包时也可通过 `YUJI_RELEASE_SUMMARY` 提供这段 Markdown。更新窗口与 GitHub Release 共用签名更新源中的同一份记录。

将修改合并到 main 后，给对应提交创建并推送 vX.Y.Z 标签。发布工作流在本地 Apple Silicon `self-hosted` 运行器（`[self-hosted, macOS, ARM64]`）上构建，先用临时钥匙串加载 Developer ID 证书并签名语记 App（保留本机原有钥匙串列表并在任务结束后清理临时钥匙串），提交 Apple 公证并附上票据。安装镜像和应用内更新包使用同一个已公证的 App。

发布时，`make_dmg.sh` 通过 `YUJI_RELEASE_DMG=1` 为 DMG 单独签名、公证并附上票据。流程检查镜像的签名身份、系统评估结果和完整性，再挂载镜像核对 Applications 链接、应用签名、公证票据、架构、内置运行环境和模型清单。镜像不含模型权重。所有校验通过后才计算最终 SHA-256，并在上传前再次检查票据和系统评估结果。本地开发可以不带发布参数制作未签名的测试镜像。

工作流上传六个附件，核对 GitHub 返回的 SHA-256 后保留发布草稿。工作流也可从 main 手动运行，默认只验收。关闭 `verify_only` 后须提供尚未公开的现有版本标签。已公开版本使用新版本号更新。

### 在本机打包并提交镜像公证

本机用 Developer ID 构建并通过 Xcode 公证 App 后，可以用 `YUJI_REQUIRE_STAPLED_APP=1` 调用 `make_dmg.sh`。校验内部 App 后，在本机用同一团队的 Developer ID 为镜像签名并加时间戳，标识符为 `local.yuji.voice.dmg`。将已签名的 `Yuji-arm64.dmg` 上传到对应标签的发布草稿，并核对本机 SHA-256。

若公证密钥仅存于 GitHub 发布环境，从 main 手动运行 `notarize-local-dmg.yml`，输入标签和附票前的 SHA-256。工作流只校验草稿镜像并提交 Apple 公证，不会构建、替换附件或发布。Apple 接受后，本机对原镜像执行 `xcrun stapler staple`、`xcrun stapler validate` 和 `spctl --assess --type open --context context:primary-signature`，重新挂载验证。生成 Sparkle 更新和最终校验清单后，用已附票镜像替换草稿内的临时附件，复核全部文件再公开。

## 应用内更新发布

DMG 和程序更新 ZIP 均不包含模型权重。语记从 1.0.14 起直接检查签名的 Sparkle appcast，使用其中的版本号、系统要求和更新记录。为兼容旧客户端，CI 仍生成签名的 Yuji-update.json、与旧版一致的 YujiModels.json 清单内容和语音分词器附件。旧客户端升级前准备到 ModelSets 目录的默认模型可继续使用。

用户选择的模型全部保存在 ~/Library/Application Support/Yuji/Models（以及旧版升级遗留的 ModelSets），不会写入外部缓存目录。下载期间未完成的文件以 `<校验值>.part` 保存在 Models/.downloads；网络中断、取消或意外退出后，重试会从已收到的字节继续（服务器支持 Range 时），不支持 Range 时改为完整重下。下载任务在断网或系统休眠后会等待网络恢复并自动继续，期间可在「设置 → 模型管理」取消；服务器临时错误同样会重试。文件完成后按 SHA-256 或 Git blob ID 校验并通过试运行后原子提交到 Models/<模型ID>，同时解除 Models/.downloads 中的多余硬链接。「设置 → 模型管理」支持彻底删除任意单个模型（含旧版 ModelSets 目录与遗留硬链接缓存）、清理未使用的下载缓存与中断残留，以及一键清除所有已下载模型。

Sparkle 固定版本及依赖见 Package.resolved。代码中只保留更新公钥 SUPublicEDKey。发布私钥由仓库的 YUJI_UPDATE_SIGNING_KEY Actions Secret 提供，本机备份保存在登录钥匙串的 Paikchu.Yuji.update-signing 条目。更新密钥与 Apple Developer ID 是两种不同的签名。维护同一更新渠道时应持续使用相同的私钥。仓库里不保存密钥导出或临时签名文件。

旧客户端兼容性检查覆盖清单签名、版本比较、模型迁移、取消、下载中断与无效清单。可在本地编译并运行。

```bash
swiftc -O -parse-as-library Sources/ModelInventory.swift Verification/LegacyUpdater.swift \
  Verification/UpdateChecks.swift -o /tmp/YujiUpdateChecks && /tmp/YujiUpdateChecks
```

正式应用还应验证 Sparkle 升级流程。

模型下载续传可用 swiftc -parse-as-library Sources/ModelDownload.swift Sources/NetworkRecovery.swift Verification/ModelDownloadChecks.swift -o /tmp/YujiDownloadChecks 编译并执行。检查覆盖中断字节保留、Range 续传、不支持 Range 的服务器、完整部分文件复用、进度上报、校验失败丢弃、网络错误分类、服务端临时错误恢复和等待取消。

### 发布前回归

普通 Fn 听写默认使用 Qwen3-4B-Instruct-2507-4bit。`DictationDraft.message` 在 JSON 外说明口述来源和校对任务，使问题、翻译要求和命令保留为口述正文。自选文字模型仍然生效。

本机已安装文字模型时，运行 `python3 Verification/DictationFlowChecks.py` 复测 Fn 的听写和词典提示，以及 Fn + 空格的口述写作和选区改写。运行 `python3 Verification/DictationLiteralChecks.py` 复测另 24 条提问和命令能否逐字保留。两组测试只用合成输入，不读实际的选区和听写历史。

运行 `./script/check_regressions.sh`。它与 Release CI 共用，覆盖听写、数字、分流、文件历史、模型下载、旧版模型更新、剪贴板和快捷键。它不启动正式语记，不代表真机通过。

复测设置侧栏时，打开「使用与权限」，依次点击「模型管理」「快捷键」「使用与权限」，重复两轮。核对侧栏选中项与右侧内容一致，再从权限页点击「更改剪贴板历史快捷键」验证页面跳转。用以下命令查询本次进程的 SwiftUI 警告，结果应为零条。仅运行 `--bench-models-ui` 会绕过侧栏点击。

```bash
/usr/bin/log show --last 5m --style compact --predicate "processID == $(pgrep -x Yuji) AND eventMessage CONTAINS 'Publishing changes from within view updates'"
```

签名和公证通过后，tag 工作流只创建 GitHub Release 草稿，不更新线上 Sparkle feed。用草稿里的 DMG 和更新 ZIP 在指定的物理 MacBook Air 验证菜单栏、设置跳转、Fn 快捷键、跨应用粘贴与旧版升级。记录候选提交、macOS 版本、安装包与更新 ZIP 的 SHA-256 及每项结果。没有机器、权限或验证证据时，记为未运行，不以 Pro、虚拟机或 CI 代替。

全通过后，先重新核对草稿附件摘要与 Air 验收记录一致，再发布同一个草稿；不要重新构建、覆盖附件或移动 tag。检查公开版和 latest appcast 是否指向该版本。


### Python 文件任务

执行 `./script/build_and_run.sh --package` 会将 arm64 CPython 3.13.17 和 Pillow 13.0.0 打进 `Contents/Helpers/YujiPython.app`。首次构建从 Astral 和 PyPI 下载固定版本，校验 SHA-256 后缓存在构建目录的 runtime-source 下。只有构建机需要 Xcode 自带的 Python 和命令行工具。用户无需安装 Python、uv 或 Pillow。只用 Xcode 构建的中间产物还没有内置环境。

`script/bundle_python.py` 把纯 Python 模块打入只读 ZIP，省去 pip、测试、虚拟环境和 Tk 图形组件。原生扩展与依赖库放在助手的 Frameworks 中，许可证随组件放在 Resources 中。更新版本时一起核对归档摘要、依赖路径、许可证、脚本自检中的版本和两套签名流程。先签原生库，再签助手和主应用。磁盘映像与 Sparkle 更新包携带同一份运行环境。

模型根据每次口述生成临时 Python 脚本。第一行注释声明输出扩展名。入口 process(data) 接收 bytes，返回 bytes 或 UTF-8 字符串。每次任务独立生成，历史记录中的脚本不会执行。

脚本由独立子进程执行。macOS sandbox-exec 使用默认拒绝的权限配置，仅读取运行所需的系统路径和专用运行环境。父进程通过匿名临时文件描述符传入脚本、文件副本并收回结果，不传入原始路径或父进程环境变量。脚本没有用户目录写权限，不允许联网或派生子进程。执行限时 15 秒，CPU 上限 10 秒。父进程轮询内存用量，超过 768 MB 时终止进程，这并非硬性内存上限。输出由父进程另存，禁止覆盖已有名称。

sandbox-exec 已被 Apple 标记为弃用。沙盒或内置运行环境不可用时停止，不回退到系统 Python 或先前单独安装的测试环境。分发前仍需验证 Developer ID 签名、公证和受支持 macOS 版本上的隔离策略。

打包后运行 `./script/check_python_tasks.sh`，检查越权访问、输出校验、重名、取消和原件保护。构建与挂载 DMG 时会自动执行 `--check-python-runtime`，不加载模型，直接在沙盒中验证内置解释器、模块来源和 PNG 转 JPG。用打包后的 Yuji 执行 `--check-voice-tasks Verification/ImageTask.json`，可让实际本地模型根据指令编写脚本并在沙盒里测试。

录音条和文件进度窗共用屏幕底部中央的位置，显示在 Dock 上方。文件浮窗显示任务名和文件名。可用 Verification/FileTaskPanelChecks.swift 文件头的命令在桌面会话中检查定位、取消按钮和焦点。

### 内置办公包与自动补齐

`Support/OfficePackages.json` 列出随应用预装的包、版本、模块名、固定 wheel 地址和 SHA-256。打包时先检查缓存，缺少的文件才下载。纯 Python 模块和 Office 模板随签名助手一起放在 `Resources/lib/office`，许可证随包保留。lxml 的原生扩展单独放入 Frameworks 并参与签名和架构检查。openpyxl 和 XlsxWriter 使用内存写入。每次打包时，`--check-python-runtime` 会从离线沙盒逐一检查清单中模块的来源和版本。

所有当前可按需下载的包也已内置。只有当某个包未随运行环境提供且本地缓存未通过校验时，才需要补齐。只接受 `ScriptPackage` 中指定的 pypdf、qrcode 和 charset-normalizer 固定版本，脚本不能提交地址、版本、下载参数或运行安装程序。脚本内的普通字符串和注释不会触发下载。并发请求合并为一次传输，最后一个等待任务取消时中止下载。

下载使用独立的 macOS 沙盒进程。主程序仅解析指定的 PyPI 文件站域名，沙盒内的系统 curl 只向固定 HTTPS 地址发出请求，禁用配置文件、代理和重定向。请求不带脚本、用户文件、环境变量或凭据。主程序验证 HTTP 状态、大小和 SHA-256，试运行后再原子写入本机缓存。下载过程中，底部浮窗临时显示包名和进度，结束后恢复任务，不打开设置或等待审批。

处理文件的 Python 子进程继续禁止网络连接。动态扩展每次加载前重新校验，经匿名文件描述符传递给 `Support/yuji_packages.py` 的内存加载器。Office 输出会在独立的离线进程检查压缩包结构、宏和外部关系，并重新打开验证。旧版 XLS 可读取，导出使用 XLSX。

`./script/check_python_tasks.sh` 默认离线运行包目录、Office 文件和脚本回归。需要真实下载测试时，可在临时目录运行 `Verification/ScriptPackageChecks.swift` 和 `Verification/ScriptPackageRuntimeChecks.swift` 的测试程序并传入 `--online`，模拟内置包缺失。用打包应用运行 `--check-voice-tasks Verification/OfficeTasks.json` 可验证本地模型编写和验证 Word、Excel 和 PowerPoint 脚本。

### Finder 批处理和临时脚本

Fn + 空格在录音前确定输入类型。Finder 选中的文件进入文件处理流程，搜索框和重命名编辑框仍按文字处理。文件指令识别期间保留原浮条和取消按钮，确定任务后才展开文件面板。

选区解析期间如果焦点或选区改变就停止。录音前锁定文件路径和身份，之后即使切走也不会改为处理新的选区。明确要求处理文件时才生成临时脚本。取消、转述和无关内容应停止处理。

逐个处理复用同一个程序，按 Finder 的选区顺序逐个复制、验证和另存，单个文件失败会记录错误并继续。明确要求跨文件合并时使用 `process_many(files)`，参数是有序的字节串列表，输入按长度前缀打包，限制为 100 MB。多文件合并只生成一份结果，保存到首个输入所在目录。合并会重新检查各输入身份。两种方式都不把文件路径、文件名或正文传给模型。

临时脚本由 `FileScriptLoop` 生成。最多生成 5 轮，包括首次生成和最多 4 次修正。整个循环共用 250 秒，单轮没有固定时间配额。每轮检查函数入口、进度库、语法、导入、可用样例和返回格式。通过就结束。相同的失败代码再次出现、模型返回 UNSUPPORTED、超时、取消或触发沙盒资源限制时提前停止。单次 Python 执行的资源上限不变。已另存的文件不回滚。

#### 脚本自动修正

新脚本先由内置的 `yuji_repair.py` 在独立沙盒里分析语法树。这个阶段没有文件数据，也不执行模型代码。仅补齐少数未绑定的标准库、Pillow 和进度模块导入，去掉进度函数不支持的常量选项。没有进度调用且入口以返回表达式结尾时，在表达式求值后报告完成。修正后的源码要重新解析、检查导入和试运行，通过后才可用于真实任务。

运行出错时，子进程只返回预定义的状态码与行号。主程序校验范围，从这次生成的源码中定位对应语句，结合验证阶段和修正提示反馈给模型。不会转发标准错误、异常原文、输入文件路径或文件内容。修正草稿不额外增加模型轮次。系统读写异常和资源限制不会触发脚本重写。

#### 结果审计

脚本返回结果后，主程序在另存之前核对实际输入和输出。审计只返回检查项目或错误原因，脚本不能自行宣告通过。单文件和合并任务的临时脚本在上述预算内可以根据错误重新生成，保存时直接使用通过检查的那份结果。逐个处理的批次固定使用一份脚本，每份结果单独检查，普通错误跳过该份并继续。

- 所有输出都检查格式与可读性，以及能从指令中识别的大小上限和图片尺寸。CSV 在独立的离线进程重新检查引号和列数。普通 PDF 合并比对总页数，未核实每页具体内容。
- 简单的图片压缩、转换和缩放会比对方向校正后的缩略图，检查明显换图或丢失画面，按要求检查比例和体积。比对不能保证视觉质量，裁剪等主动修改画面的指令跳过此项。
- 对明确的普通长图拼接，先用三张不同宽高、颜色的样图试跑。正式输出按最大宽度、总高度检查尺寸，按预期位置比对每一段的缩略图并检查窄图留白。单边最多 16384 像素，合计最多 6400 万像素。自定义裁剪、缩放和复杂布局不套用这一规则。
- 明确的 TXT 或 Markdown 全文大小写转换和顺序合并会核对原文，每份输入限 32 MB。按行去重和清除空行限 8 MB、10 万行。无法确定操作、编码不支持或超出预算时只记录已完成的检查。
- Office 输出在新沙盒中重新打开，检查正文、表格或图形等内容，明确要求空白模板时允许空白。简单 CSV 转 Excel 对单工作表核对非空行的字段与顺序，限支持的 UTF-8 逗号分隔输入、8 MB 和 25 万个单元格。

每批在本地识别历史写入一条记录，包含请求、统计、实际检查项与失败明细，不包含脚本或文件正文。旧记录仍可查看。运行 `./script/check_python_tasks.sh` 可验证审计、自动修复、超时、取消和批处理。运行打包应用的 `--check-voice-tasks Verification/SpokenFileTasks.json` 可使用真实本地模型验证按需生成、执行与结果。

### 文件脚本进度

打包脚本把 `Support/yuji_progress.py` 放入内置解释器的只读 ZIP。新脚本在顶层从 `yuji_progress` 导入并调用 `progress(done, total)` 或 `track(items)`。前者接收已完成数量和总量两个正整数，后者在每次迭代结束时自动计入一个元素，包括被过滤掉的行。对有上限的图片压缩，按已尝试的编码次数和最大尝试次数上报，满足条件时可以提前结束。进度表示工作量，不能用来推算剩余时间。

生成时检查导入和调用。可试跑的非空输出还要收到有效进度。未上报时显示转动的圆环。子进程只覆盖匿名响应文件开头的 4 个字节，以大端整数记录千分比。后面依次是原有的 4 字节结果长度和结果数据。主应用每 25 毫秒读取一次最新值，进程退出后再读取一次，忽略无效值和回退。进度不参与文件校验或发布决策。圆环在确认另存成功前最多显示 99%。


### 文件任务的异常回归

- FileRequirements 从用户指令提取常见的格式、大小和像素约束。检测范围不涵盖自然语言的全部含义。多处输出上限冲突时请重写要求。未声明大小或尺寸时，只有运行时资源和格式校验。文本内容准确性、摘要是否完整、CSV 各列的业务含义都需要用户核对。
- 执行前验证函数签名和依赖，按推断的输入类型用合成样本试跑。CSV/JSON 中的自定义列名或键在合成样本中可能缺失，此类异常留到真实副本执行时检查。空文本匹配有单独的提示。输出大小限制、图片尺寸和文件格式在真实导出时再次检查。内置环境无权直接访问原始文件路径。
- 运行时只读复制文件，保存前复核原文件身份。通过排他重命名发布结果，此后取消不再把成功显示为取消。菜单栏仅在当前进程内记住最近成功保存的路径。网络卷、iCloud 下载和物理多屏需在有相应设备时单独验收。

在已安装测试模型的开发机上，将 APP 设为打包后的可执行文件。下列测试使用测试指令与合成材料。

~~~bash
APP="dist/语记.app/Contents/MacOS/Yuji"
./script/check_regressions.sh
./script/check_python_tasks.sh dist/语记.app
"$APP" --check-voice-tasks Verification/FileTaskRouting.json
"$APP" --check-voice-tasks Verification/ImageTask.json
"$APP" --check-voice-tasks Verification/FileTaskOutputs.json
python3 -B Verification/DictationFlowChecks.py "$APP"
~~~
