# 语记性能优化与功能零回归验收标准（Milestone 0 锁定基准）

- **基准 Commit**：`6d9eebb`（未应用 M1/M2 优化前基线）
- **实测环境**：Apple M5 / 24 GiB 统一内存 / macOS 27.2.1
- **活动模型**：`Qwen3-ASR-1.7B-4bit`（语音识别） + `Qwen3.5-9B-4bit`（文本写作/路由）
- **核心原则**：所有性能优化（M1 主线程零卡顿、M2 原生 MLX 推理极速化）必须**不降低功能能力、不缩短可处理音频/文本上限、不破坏选中/粘贴语义、不改变 UI 动态效果**。所有延迟指标均按排序后样本统计 **P50 / P95 / P99 / Max**，严禁使用平均值掩盖偶发卡顿。

---

## 一、五大验收维度与零回归门禁

### 1. 语音识别与纠错/润色保真度
- **覆盖套件**：
  - `./script/check_regressions.sh`（8 个核心 Swift 单元测试套件 + `Fidelity/run.py verify` + `check_clipboard.sh` + `ShortcutChecks`）
  - `--check-voice-tasks Verification/RewriteModelCases.json`（20 条改写用例）
  - `Verification/DictationFlowChecks.py`（43 条端到端听写/改写/创作/自纠/长文用例，含「五点改成四点」类句内自纠与「选中优先」用例）
  - `Verification/DictationLiteralChecks.py`（24 条原样输出命令/问题用例）
  - `benchmark/ASR100`（全量 100 条音频测试，`--full` 模式运行）
- **门禁要求**：
  - 所有单元测试 100% 通过。
  - `stop_to_draft.json` 中基线非空样本不得出现空转写或长度截断。
  - 若运行全量 ASR100，准确率不得低于基线 `-0.05%`。
  - 实时模型评测集（`RewriteModelCases`、`DictationFlowChecks`、`DictationLiteralChecks`）通过数不得低于基线（`>= baseline.passed`）。

### 2. 文件自动化与 Python 任务处理
- **覆盖套件**：
  - `./script/check_python_tasks.sh "$APP_DIR"`（8 个离线 Python/文件任务测试套）
  - `--check-python-runtime`（打包后 `YujiPython.app` 沙盒运行时验证）
  - `--check-voice-tasks Verification/FileTaskRouting.json`（14 条文件任务路由）
  - `--check-voice-tasks Verification/FileTaskOutputs.json`（3 条文件任务实操输出）
  - `--check-voice-tasks Verification/ImageTask.json`（3 条图片/文本任务）
  - `--check-voice-tasks Verification/SpokenFileTasks.json`（6 条长图合并/多文件处理口述任务）
- **门禁要求**：全部通过数不得低于基线，所有生成脚本在沙盒中正常产出预期文件与审计摘要。

### 3. UI 动态效果与交互流畅度
- **覆盖套件**：
  - `Verification/VoiceFileHandoffChecks.swift` 与 `Verification/FileTaskPanelChecks.swift`
  - `--overlay-replay`（在真实 60fps 定时器与金属波纹帧回调下回放 12 个悬浮窗状态，校验 12 张非空状态快照 PNG 及帧间隔分布）
- **门禁要求**：
  - 12 种 UI 状态（`idle`, `speaking`, `processing`, `translate`, `translating`, `rewrite`, `rewriting`, `compose`, `composing`, `notice`, `file-listening`, `file-recognizing`）快照完整非空，交互状态切换零异常。
  - **不引入流式预览文字浮层**（保持现有紧凑进度环形态）。

### 4. 系统完整性与超长容量上限
- **覆盖套件**：
  - `--check-pipeline`、`--check-learning`（16 项个性化词库与上下文学习测试）
  - `./script/check_input_fields.sh` 与 `Verification/FinderSelectionChecks.swift`（需终端拥有 Accessibility 辅助功能权限）
  - `--bench-long-capacity`（32 秒连续音频 + >8,000 字文本选中改写容量压力测试）
- **不可破坏的不变量（红线）**：
  - 不更改 `DictationDraft` / `Writer` 提示词或两步式 `compose` / `translate` 路由。
  - 不修改 `Target.swift` 选区读取、粘贴校验、1.0s 等待、`PasteLease`、`RewriteSelection`、`FinderSelection` 及 Codex 2000 字符分片逻辑。
  - 不调整 `Session.swift` 中 `mic.end` 与 `stream.chunk(final: true)` 的顺序。
  - 不削减模型 `maxTokens`、`prefillStepSize = 2048`、32s 单段音频上限及剪贴板 24MB/40MB 存储上限。
  - 不修改 `ClipboardStore.computeContentHash` 哈希算法格式。

### 5. 排序分位数性能指标（P50 / P95 / P99 / Max）
- **剪贴板采集处理耗时（`bench_clipboard`）**：区分**主线程耗时 `main_thread_ms`**（不卡界面）与**端到端落盘耗时 `total_ms`（`waitForIdle()`）**；同时显式测试 0.35s 轮询边界：同一轮轮询窗口内连续复制 A→B 时，仅保留最新的 B。
- **模型管理页打开耗时（`--bench-models-ui`）**：记录首次打开与连续 30 次切换打开的 P50/P95 及文件夹遍历次数 `folder_scans`。
- **按听写键到界面就绪耗时（`--bench-hotkey-ui`）**：记录连续 50 次按键触发 `key_to_flush_ms`、`key_turn_total_ms` 与 `folder_scans_per_press`。
- **停录到成稿全链路耗时（`--bench-stop-to-draft`）**：基于 ASR100 前 22 条音频（含 1 条冷启动 + 19 条听写 + 3 条翻译代表用例），拆分 `asr_ms`、`classifier_ms`、`writer_ms` 与端到端 `total_ms`。

---

## 二、已锁定的基准实测数据（Commit `6d9eebb`）

### A. 功能与 UI 基线（`acceptance_status.json`）

| 验收项 | 基线结果 (`6d9eebb`) | 说明 |
| :--- | :--- | :--- |
| Group A (`check_regressions.sh`) | 全部通过 | 8 个 Swift 套件 + Fidelity + Clipboard + Shortcut |
| Group B1 (`check_python_tasks.sh`) | 8/8 通过 | 离线 Python 与文件任务套 |
| Group B2 (`--check-python-runtime`) | 通过 | 打包 `YujiPython.app` 沙盒校验 |
| Group B3 (`FileTaskRouting.json`) | 14/14 通过 | 文件任务路由 |
| Group B4 (`FileTaskOutputs.json`) | 3/3 通过 | 文件任务实操输出 |
| Group B5 (`ImageTask.json`) | 3/3 通过 | 图片压缩与文本去重 |
| Group B6 (`SpokenFileTasks.json`) | 6/6 通过 | 长图合并与多文件处理 |
| Group B7 (`RewriteModelCases.json`) | 19/20 通过 | 基线失败 1 条：`帮我精简一下，保留金额`（模型自身漏留「成本」） |
| Group C1 (`VoiceFileHandoff` / `FileTaskPanel`) | 全部通过 | 动态交接与任务面板状态机 |
| Group C2 (`--overlay-replay`) | 480 帧, 12/12 PNG | `dt_p50 = 16.667 ms`, `dt_p95 = 16.668 ms`, `dt_max = 31.747 ms` |
| Group D1 (`--check-pipeline`) | 通过 | `eagerWarmWriter = true`, `memoryProfileMB = 128`, `writerPresets = 2` |
| Group D2 (`--check-learning`) | 16/16 通过 | 词库导入/学习/持久化 |
| Group D3 (`DictationFlowChecks.py`) | 40/43 通过 | 基线失败 3 条：`meeting`, `emphasis`, `reschedule`（`Qwen3.5-9B-4bit` 基线波动） |
| Group D4 (`DictationLiteralChecks.py`) | 24/24 通过 | 原样指令/问句保持 |
| Group D5 (`check_input_fields.sh` / AX) | `--with-editor` 通过, `--with-readonly-editor` 通过 | `--with-swallowed-rewrite` 在终端抢占焦点场景下基线失败 |
| 超长音频 (`audio_32s`) | 32s / 512,000 samples → 3 段 / 139 字 | `elapsed_ms = 2521.255 ms` |
| 超长文本改写 (`text_8000_chars`) | 8,056 字 → 8,207 字 (`preserved_length = true`) | `replaced_correctly = true`, `elapsed_ms = 256,351.688 ms` (256.35 s) |

### B. 排序 P50 / P95 / P99 / Max 性能基线（`6d9eebb`）

| 测试场景 | 样本数 N | P50 (ms) | P95 (ms) | P99 (ms) | Max (ms) | 额外计数 / 备注 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **剪贴板：纯文本 (`plain_text`)** | 50 | 0.359 | 0.485 | 0.576 | 0.576 | 同步阻塞主线程 |
| **剪贴板：~12.6MB PNG 首次 (`image_12_6mb_first`)** | 15 | 59.209 | 68.553 | 68.553 | 68.553 | 同步阻塞主线程；`thumbnail_builds = 15` |
| **剪贴板：~12.6MB PNG 重复 (`image_12_6mb_duplicate`)** | 20 | 46.514 | 46.881 | 46.885 | 46.885 | **痛点**：未先去重仍生成 `thumbnail_builds = 20` |
| **剪贴板轮询边界 (`polling_boundary`)** | — | — | — | — | — | 同一轮内复制 A→B 仅保留 B (`only_latest_retained = true`) |
| **模型管理页：首次打开 (`first_open`)** | 1 | 68.748 | — | — | 68.748 | 4 个本地模型共触发 **12 次**文件夹全量遍历 |
| **模型管理页：重复切换 (`reopen`)** | 30 | 34.505 | 36.029 | 36.937 | 36.937 | 每次打开固定 **12 次**遍历（累计 360 次） |
| **按听写键：`key_to_flush_ms`** | 50 | 1.430 | 4.372 | 5.314 | 5.314 | 每次按键在主线程触发 `folder_scans = 1` + 同步 SQLite + 全文 AX 查询 |
| **按听写键：`key_turn_total_ms`** | 50 | 2.026 | 5.135 | 6.057 | 6.057 | 累计 50 次文件夹遍历 |
| **停录到成稿（冷启动首条 B001）** | 1 | 8333.875 | — | — | 8333.875 | ASR 4340.223 ms + Writer 3993.651 ms |
| **停录到成稿（热态全样本 `all_total_ms`）** | 22 | 1856.403 | 12878.078 | 14037.955 | 14037.955 | 热态 ASR P50 = 374.428 ms (P95 = 3409.639 ms)；Writer P50 = 1524.272 ms (P95 = 9468.438 ms) |
| **停录到成稿（听写 `dictate_total_ms`）** | 19 | 1982.738 | 14037.955 | 14037.955 | 14037.955 | `Classifier P50 = 55.246 ms` (P95 = 400.811 ms) |
| **停录到成稿（翻译 `translate_total_ms`）** | 3 | 1228.023 | 1497.322 | 1497.322 | 1497.322 | — |

---

## 三、标准运行命令

```bash
# 仅运行 P50/P95 性能基准（all | clipboard | models-ui | hotkey-ui | stop-to-draft | capacity | diff）
./script/bench_p50_p95.sh all /tmp/yuji_after_m1

# 完整功能 + 性能回归验证（对比 M0 锁定的 baseline 目录；加 --full 含 100 条 ASR100 全量评测）
./script/acceptance_gate.sh --verify /Users/max/.gemini/antigravity/brain/26e3ecf3-db62-42e5-bcaa-353553c0323e/scratch/baseline_6d9eebb /tmp/yuji_after_m1
```
