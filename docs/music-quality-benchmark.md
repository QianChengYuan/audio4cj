# 真实音乐素材解码素质基准（musics 基准）

> **文档性质**：仓库内部工程文档，**不随包分发**（与 `docs/release.md`、
> `docs/decode-deviation-localization-evaluation.md` 同类，已在 `cjpm.toml` 的
> `exclude` 与 `scripts/release_bundle.py` 的 `FORBIDDEN` 登记互为验证）。
>
> **创建**：2026-11-04。**脚本实现**：`scripts/diag/music_eval.py`（本文第六章是它的规格，
> 二者不一致时**以本文为准**，改脚本而不是改口径）。
>
> **回答的问题**：用 `musics/` 下的真实音乐素材（而非合成参考信号），把本库的解码素质
> 与成熟解码库系统性地比一遍 —— 精度、保真、兼容、速度、鲁棒、资源六个维度各用什么
> 指标、什么素材、什么方法、什么判据。

---

## 一、目的与范围

`testdata/` 的合成参考信号解决了"对不对"，`musics/` 的真实素材要回答"好不好"：
真实编码器输出（各年份 LAME、不同码率与封装工具的 FLAC）覆盖的是合成矩阵覆盖不到的
编码器谱系。范围：**解码链路的输出素质**（PCM + 元信息），不含标签解析素质与编码器
（`flacBytes`）素质 —— 后两者已有各自的测试面。

## 二、对比基准库与仲裁规则

| 参照 | 实现 | 覆盖格式 | 角色 |
|---|---|---|---|
| `fffloat` | ffmpeg `mp3float`（浮点链） | mp3 | **MP3 的主参照**（golden 的同源来源） |
| `ff` | ffmpeg 默认解码器（flac / wav） | flac / wav | **非 MP3 格式的主参照**（同为 golden 同源；标签不同是因为 ffmpeg 侧没有跨格式统一命名） |
| `fffixed` | ffmpeg `mp3`（定点链） | mp3 | 浮点交叉验证 |
| `sndfile` | libsndfile → libmpg123 / libFLAC | mp3 / flac | **异血统**独立参照（最有价值的一条） |
| `ours` | 本库纯仓颉内核 | 同上 | 被测对象 |

**仲裁规则（沿用偏差定位评估已验证的结论）**：噪声底取**参照之间互比**（`fffloat`×
`fffixed`×`sndfile` 两两残差），不做"本库 vs 单一参照"的绝对判断 —— 没有噪声底，
一个残差数字无法回答"这个差是正常编码器差异还是我们的错"。

> Vorbis：`musics/` 目前无 `.ogg` 素材。素材补齐前，Vorbis 维度**不进本基准**
> （待办：用入库的 FLAC 曲目经 ffmpeg 转码生成 Vorbis 素材，产物同样留在 `eval_work/`）。

## 三、素材与工作区

| 项 | 约定 |
|---|---|
| 素材清单 | **以 `musics/` 目录实测为准**（MP3 与 FLAC 两类音频文件；条目数与清单由 `music_eval.py scan` 写入 `eval_work/music/manifest.json`，本文不复述）。`.lrc` 歌词与 `.lxmc` 列表文件不参与 |
| 版权纪律 | 素材是第三方版权物，**只留在本地**；一切衍生产物（解码 PCM、参照 PCM、变体、报告）落 `eval_work/music/`（已 gitignore），一律不入库 |
| 本库导出 | 复用 `src/test/diag_dump_test.cj` 的清单机制：`music_eval.py scan` 生成 `testdata/diag/dump.list`（已 gitignore），再跑 `cjpm test --filter DiagDumpTest.dumpDecodedPcmForDiagnosis --show-all-output` 导出 `eval_work/music/ours/*.f32le`。⚠ `--filter` **必须带类名**（2026-11-04 实测：只写方法名的写法会全量 SKIPPED）。**不为评估新增仓颉侧代码** |
| PCM 口径 | 与 `testdata/golden/` 同口径：无头 f32le 交错，`numpy.fromfile(dtype='<f4')` |

## 四、指标与判据（六维度）

### D1 解码精度（客观残差口径）

有损解码**不存在**"逐样本相等"这一更高标准（`src/test/golden_test.cj` 已明确拒绝该判据），
精度必须拆成下表。所有逐样本比较**必须先对齐**（编码器延迟/填充帧导致的合法位移，
见 `scripts/diag/diag_common.py` 的说明）：

| 指标 | 定义 | 判据 |
|---|---|---|
| `lag` | 本库相对主参照的整样本位移 | 无损素材必须 `lag == 0`（无损链路无位移；非 0 即对齐异常，整条结果判 FAIL）。对齐用全曲中段窗口估计（解码器无时钟漂移，位移全曲恒定） |
| 长度差 | 交错样本数差 | 无损：`0`。MP3：≤ **9216** 交错样本（引用 `golden_test.cj` 的编码器延迟+填充帧上限，常量以该文件为准） |
| `maxAbsDiff` | 对齐后逐样本最大绝对差 | 无损：≤ **`GT_TOLERANCE`**（引用 `golden_test.cj`，实测本库与 ffmpeg 逐位相同，容差只为吸收 1 ULP）。MP3：只报告不判定（改用下一口径） |
| 对齐后残差能量比 | 基准能量 / 对齐后差值能量（线性比值） | 仓库侧 MP3 判据：≥ **`GT_ENVELOPE_MIN_SNR_RATIO`**（= 90 dB，常量与实测依据见 `golden_test.cj`）。**作用域**：对齐用全曲**单一**位移（上界 9216 交错样本），故对「分段位移 / 丢帧 / 局部错位」有效，对「单一全局位移」（会被对齐器吸收）与「曲内漂移 slip」仍盲（M2 对 slip 仅 11%，须分段对齐）——详见 `golden_test.cj` 该常量注释。musics 全量评估仍按噪声底口径定性（见下行） |
| `residualRmsDb` | 对齐后残差 RMS / 信号 RMS，报 dB | MP3：报告值与噪声底（参照互比的最大值）并列呈现；残差 ≤ 噪声底 + 6 dB 视为 `within-noise`，否则 `OUTLIER`（只在报告里定性，不作为构建门禁） |
| 滑窗疑点 | 残差滑窗 RMS（M2 方法），中位数 + k×1.4826·MAD 阈值 | 报告最大窗 RMS、位置（ms）与超阈窗数；用于**定位**而非判定 |

### D2 音质保真（听感指标的客观化）

| 指标 | 方法 | 判据 |
|---|---|---|
| 频响（分频带能量比） | 全曲中段取 8 秒窗，各声道 rFFT 能量按频带求和，报 `ours − ref` 的 dB：`0–2k / 2–4k / 4–8k / 8–11k / 11–16k / 16k+`。**8–16k 三个带是重点**（历史偏差集中区；2026-11-25 修复后无已知偏差） | 与残差口径同规则：落在噪声底附近只报告；无损格式任何带显著偏离即异常 |
| 动态范围 | 滑窗峰值（|·|）对比，重点大动态 Live 曲目 | 峰值差 ≤ 1 LSB（无损）；MP3 报告 |
| 立体声一致性 | L/R 声道分别做残差统计 | 两声道残差量级应一致；单侧显著更差提示声道处理缺陷 |
| THD | 仅合成纯音参考信号（`testdata/ref_*.wav`）适用，真实音乐无真值 | **不在本基准内**（纯音素材的对齐不可辨识问题见偏差定位评估文档） |

### D3 格式与元数据兼容

| 指标 | 方法 | 判据 |
|---|---|---|
| 打开成功率 | `AudioFile.open` + 完整 `stream()` | 100%；失败记 FAIL 并附异常类型。**脚本侧现状**：导出文件存在 = 打开+完整流式成功；失败只表现为导出缺失 → PENDING（异常类型在导出用例日志里） |
| `AudioInfo` 正确性 | 采样率/声道 与 ffprobe 逐字段比对 | 完全一致。**脚本侧现状 notMeasured**：本库 `AudioInfo` 只在导出用例日志打印、未落盘，脚本侧比对待导出用例落盘后启用；报告相应字段为 `null`，不写假 True。旁证校验：本库样本数必须能被 ffprobe 声道数整除，否则 FAIL |
| 时长/长度 | **判据 = 长度差**：本库帧数 − 裁剪后参照帧数，≤ **9216 交错样本**（编码器延迟+填充帧上限，同 `golden_test.cj`）。⚠ ffprobe 的 duration 是按 gapless 信息**裁剪后**的值，而本库输出完整帧序列，`durationErrorMs` 系统性偏长属**合法差异** —— 只报告、不判定（2026-11-04 实测：musics 的 MP3 该值 30–65 ms 全部由 gapless 裁剪差异构成，按"≤1 帧"判会全数误杀） |

### D4 解码速度与实时性能

| 项 | 口径 |
|---|---|
| 本库红线 | 沿用既有口径：**绑最低声明 SDK**（`cjpm.toml` 的 `cjc-version`），best-of-N **取最小**，素材用 `src/test/mp3_throughput_test.cj` 的门槛常量（`MP_RED_LINE` / `MP_TARGET`）。本基准**不新增红线**，musics 全曲倍速是**报告项**（目标值只报告不判定，达到后再提升为红线 —— 项目性能规范既定原则） |
| 参照对照 | ffmpeg 报自报 `utime` 与扣掉启动基线的墙钟两口径；libsndfile 进程内墙钟。工具复用 `scripts/diag/bench_decode.py` 的方法，不重复实现 |
| 启动基线 | ffmpeg 启动成本取 **3 次最小值**（耗时噪声单边，只取一次会被冷启动拖大）；扣完不为正时记 `startupDominated: true` 且 `realtimeX = null`，**不写负倍速**。ffmpeg 自报的 `rtime`（其内部口径、已排除自身启动）一并落盘作旁证。2026-11-26 实测：单次采样曾给出 `ffmpeg -491.4×` 这种荒谬值 |
| 公平性约束 | 同机、同一构建档位（`cjpm.toml` 的 `-O2`）、剔除进程启动与首次预热；短素材与含启动的对比不得作为结论（性能规范既定） |
| 本库全曲倍速 | `music_eval.py perf` 自动采集：单条清单 `cjpm test` 墙钟 − 空清单基线（cjpm 启动+框架开销），结果注明 `includesIoWrite: true` —— 写 f32le 的 IO 计入本库耗时（**对本库不利**的口径）；有利的官方门槛口径仍是 `cjpm bench`（唯一可信），本命令只做横向对照。**同进程重复解码**：清单里把同一素材重复 `--repeats` 行，一次 `cjpm test` 内连解 N 次后按份折算（`inProcessRepeats`）—— 净耗时只占墙钟几个百分点，重复可把信号放大 N 倍而墙钟噪声不放大（IO 同样放大 N 倍，按份折算等价）。**数字必须连同 `baselineShare` / `confidence` 一起引用**：基线占墙钟 >50% 记 `low`，净耗时不足 0.05 s/次记 `invalid`（此时 `realtimeX` 为 `null`，不报倍速） |

### D5 鲁棒性（真实素材的极端变体）

变体由脚本从 `musics/` 本地生成（不入库），本库行为经导出清单逐条验证：

| 变体 | 生成方式 | 断言 |
|---|---|---|
| 截断 | 取原文件前 1% / 50% / 去尾 1 KB 的字节副本 | 正常返回（可短）或只抛库内异常，不挂起 |
| 位翻转 | 单字节随机翻转（固定种子，N 个位置） | 同上 |
| 头损坏 | 破坏魔数/头块（ID3、`fLaC`、STREAMINFO） | 明确异常，不得误探测成其他格式 |
| 垃圾尾 | 追加随机字节（模拟尾标签场景） | 解码输出与原文件逐位一致 |

### D6 资源占用（CPU / 内存）

| 项 | 方法 | 现状 |
|---|---|---|
| CPU 时间 | 参照侧：ffmpeg 自报 `utime` / 进程内墙钟；本库侧：D4 的墙钟口径 + `cjpm bench`（唯一可信门槛口径） | 设施已有 |
| 播放场景 CPU 占用率 | `scripts/diag/resource_probe.py` 的 `pace` 模式：按 1× 节奏消费，外部采 `TotalProcessorTime`，占用率 = CPU 时间 / 墙钟（单核百分比，扣 `noop` 基线） | 已落地；数字落 `eval_work/reports/`，随机器与素材变化，不在此固化 |
| 峰值内存 | 同上工具的 `stream` / `readall` 两条路径：外部轮询 `PeakWorkingSet64`（`scripts/diag/resource_sampler.ps1`） | 已落地（此前"无进程内采集手段"的结论作废 —— 改为操作系统侧计数） |
| 流式内存恒定性 | `stream()` 与 `readAll()` 的峰值对照：前者应与文件长度无关，后者随文件增长属预期 | 已由上面的两条路径覆盖 |

## 五、判定规则与报告产物

**报告产物**（均落 `eval_work/music/reports/`）：

- `music_eval.json` —— 机器可读全量结果。顶层含：
  - `meta`：日期、**工具链双轨记账**（`declaredMinSdk` = `cjpm.toml` 的
    `cjc-version`，供判定；`actualToolchain` = `cjc --version` 原文 +
    `actualToolchainPath`，供复现；`declaredBuildProfile` = `compile-option` 原文。
    **两者不可混读**：前者是门槛声明下限，后者才是本次实测的编译器。档位是否真的
    生效只能看构建日志，本报告只记声明）、ffmpeg/sndfile/numpy/python/platform 版本、
    PCM 口径（`f32le-interleaved`）、**生效常量快照**（`constants`，可复现性）、
    **维度覆盖**（`coverage`，按**实际采集状态**生成，不是写死的占位：
    `speed` 要求"覆盖全量 **且** 每条都没有 `confidence` 标记"才算 `measured`，
    只跑 `--only` 子集、或有任一低置信/无效条目都记 `partial`；
    `resource` 看独立设施产物，有产物即 `partial` 并把出处写进 `meta.resourceProbe`
    （数字不复制）；`robustness` 仍是 `notImplemented`；
    summary 全 PASS **不代表**六维度全绿）；
  - `summary`：`byVerdict`（verdict 计数）+ `byFormat`（按格式细分）；
  - `tracks[]`：每曲目的元数据交叉、各参照残差（`None` + `bitExact: true` 表示逐位
    相同，哨兵值**不参与**算术比较）、噪声底（含互比对数与样本量标注）、频带表、
    滑窗疑点、陈旧导出/参照失效标记、verdict。
- `music_eval.md` —— 人读摘要表：曲目 × (格式、时长、lag、长度差、`residualRmsDb`、
  噪声底 dB、最差频带、verdict、备注)。
- **子集隔离**：`analyze --only` 写 `music_eval.partial.json/.md` 并在 `meta` 里记
  `partial/total/evaluated`，不覆盖全量报告。

**verdict 取值**（D1+D3 合成，逐曲目）：

| 值 | 含义 |
|---|---|
| `PASS` | 无损：`lag=0`、长度差 0、`maxAbsDiff ≤ GT_TOLERANCE`、频带无异常 |
| `within-noise` | 有损：结构判据全过，且残差落在参照噪声底 + 6 dB 内（或与主参照逐位相同） |
| `OUTLIER` | 结构判据全过，但残差显著高于噪声底（附最差频带；需按滑窗/频带定位，不自动判"错"） |
| `FAIL` | 打不开、长度差超限、无损但残差超容差、声道数不匹配、对齐异常（无损 `lag≠0`）、无损频带异常 |
| `PENDING` | 本库导出或参照缺失；或噪声底不可测（参照互比全部逐位相同）需人工复核 |

## 六、执行流程（`scripts/diag/music_eval.py` 规格）

```
python scripts/diag/music_eval.py scan              # 扫描 musics/ → manifest + dump.list
cjpm test --filter DiagDumpTest.dumpDecodedPcmForDiagnosis --show-all-output   # 本库导出（手工，见三）
python scripts/diag/music_eval.py refs   [--only 关键字]          # ffprobe + 参照解码
python scripts/diag/music_eval.py perf   [--only 关键字] [--repeats N]  # 解码性能对比（D4）
python scripts/diag/music_eval.py analyze [--only 关键字]         # 对齐 + 指标 + verdict
python scripts/diag/music_eval.py all    [--only 关键字]          # scan→refs→analyze 串联（导出仍需手工插入）
```

> ⚠ `--filter` **必须带类名**（与第三章同一条实测结论）：只写方法名会全量 SKIPPED，
> 导出目录为空，analyze 全变 PENDING。`all --only` 会把 dump.list 同步收缩到子集；
> `analyze --only` 的结果写 `music_eval.partial.json/.md`，**不覆盖**全量报告。

依赖：`numpy`（必需，与 `scripts/diag/` 既有脚本一致）、`soundfile`（可选，缺则跳过
`sndfile` 参照并明示）、ffmpeg/ffprobe（本机已具备，仅仓库侧使用）。公共设施
（路径、f32le 读写、参照解码、对齐、滑窗统计）一律从 `diag_common.py` 导入，不复制实现。

## 七、口径纪律与当前状态（诚实标注）

1. **实测状态（2026-11-25 全量复测，30 条，报告见 `eval_work/music/reports/`，数字以 JSON 为准）**：
   - **精度/保真（accuracy / fidelity = measured）**：FLAC 13 条全部 `PASS`（与 ffmpeg、
     libsndfile 双参照**逐位相同**）；**MP3 17 条全部 `within-noise`**，与主参照
     （`fffloat`）的残差 **−121.3 ~ −123.3 dB**，lag 仍为 2257、长度差 1332~2833 帧
     （在 `MP3_MAX_LEN_DIFF` 内）。该次修复内容见 `CHANGELOG.md` 的未发布段
     （MP3 标度因子增益被重复施加）。
     - **频带级证据（补"残差是全局标量"的缺口）**：同一份报告（`generatedAt`
       `2026-11-27T21:54:30`）对每条素材给出 `tracks[].bandDb` —— 对齐后**中段 8 s**
       窗口、Hann 窗、6 个频带的能量比（常量见 `scripts/diag/music_eval.py` 的
       `BAND_WINDOW_SECONDS` / `BAND_EDGES_HZ`）。17 条 MP3 × 6 带的最大偏差
       **2.6e-05 dB**（8–11k 4.0e-06、11–16k 3.7e-06），即机器零；修复前只留有
       `baihu_105s` 单片段 t=5.23 s 的 8.1 dB（10.2 kHz）—— **素材/窗口/度量都不同，
       不可相减**。局限：`bandDb` 只取中段 8 s，不覆盖全曲每一时刻；全曲保证来自
       逐样本残差（残差是各带误差能量的上界，但**不能**据此归因到某个频带，频带归因
       仍以 M4 为准）。
     - **这份报告跑在什么工具链上（2026-11-27 起记账）**：`meta.declaredMinSdk`
       （= `1.1.0`，**门槛判定的声明下限**）、`meta.actualToolchain`（实测 = **1.2.0**，
       `C:\CodeTools\cangjie\cangjie_1.2.0\bin\cjc.EXE`）、`meta.declaredBuildProfile`
       （`-O2 -Woff unused`）。同代码在 1.2.0 上复跑，17 条 verdict 与残差
       **逐位复现（drift 0.0）** ⇒ **正确性结论与工具链档位无关**；倍速类结论不在此列
       （同代码跨 SDK 可差约 1.6 倍，须在 1.1.0 上另跑一轮）。
   - **历史沿革（当时的口径，不得与现状并列引用）**：2026-11-04 首测 MP3 全部 `OUTLIER`
     （−29 ~ −41 dB）；2026-11-24 复测仍全部 `OUTLIER`（−28.6 ~ −41.1 dB，最差频带
     8–11k 为主、11–16k 次之，另有 3 条落在 2–4k）—— 当时修掉的 count1 掩码回绕 /
     频带游标两处缺陷只解释了合成素材（`mono_64`）的谱线覆盖缺口。
   - **兼容（compatibility = partial）**：打开/流式全量成功、长度差全部在 9216 上限内、
     FLAC 元数据零误差；`AudioInfo` 字段比对未落地（notMeasured）。
   - **速度（speed：覆盖全量**且**无低置信条目才算 `measured`，否则 `partial`）**：
     `perf` 采集，本库口径含写 f32le 的 IO（`includesIoWrite: true`，对本库不利）；且本机
     cjpm 空清单基线约 30 s，占单条墙钟 90%+。为此加了**同进程重复解码**
     （`inProcessRepeats`，清单重复 N 行 → 一次运行连解 N 次后按份折算），把净耗时信号
     放大 N 倍；即便这样，逐条结果仍带 `baselineShare` 与 `confidence`（`low` / `invalid`），
     **倍速只作量级参考，不可引用为结论** —— 可信门槛口径仍是 `cjpm bench`。
     逐条数字见报告 JSON 的 `tracks[].perf`，本文不复述。
     **2026-11-26 全量实测（30 条）**：本库条目**无一例外**都是 `low`（基线占墙钟 70–95%），
     同批内净耗时摆动约 7×，故 `coverage.speed` 只能记 `partial`；参照侧（ffmpeg）
     数字稳定、可作量级对照。
   - **鲁棒（robustness = notImplemented）**：D5 的真实素材变体（截断/位翻转/头损坏/
     垃圾尾）未实现；仓库侧现有的随机输入与畸形输入用例（`fuzz_test.cj`、
     `malformed_input_test.cj`）覆盖的是**构造字节流**，不能替代 D5 的结论。
   - **资源（resource = partial）**：独立采集设施 `scripts/diag/resource_probe.py`（负载由
     `src/test/diag_resource_probe_test.cj` 提供）现场采样 CPU 占用与峰值内存，数字落
     `eval_work/reports/resource_probe.{json,md}`；本报告只反映"**量过没有**"——
     `coverage.resource` 由该产物是否存在决定，出处（日期/模式/是否低分辨率）写进
     `meta.resourceProbe`，**不复制数字**（唯一真相来源仍在那边）。
     现状标 `partial`：现有采样素材偏短（Windows 进程 CPU 时间粒度约 15.6 ms，短素材
     一律被标 `lowResolution`），要拿可比的播放占用率需 ≥60 秒素材重跑。
   - **踩坑记录（对齐）**：MP3 两路帧数不同，对齐窗口必须**同起点**截取；各自以中点
     取窗会把长度差的一半混进 lag，残差假高到 +3 dB（看似"解码全错"，实为对齐 bug）。
     详见 `music_eval.py` 的 `_mid_window_pair` 注释。
   - **踩坑记录（性能口径，2026-11-26）**：
     ① ffmpeg 启动基线只采一次时，冷启动实测可达 85 ms（稳态 29 ms），对 300 秒素材的
     解码墙钟（约 0.44 s）扣完会变负 —— 曾输出 `ffmpeg -491.4× 实时`。现改为 **3 次取 min**，
     且扣完不为正时记 `startupDominated: true` 并让 `realtimeX = null`（不写负倍速）。
     ② 本库净耗时旧写法 `max(wall − baseline, 1e-6)` 在基线抖动大于信号时会把负差值变成
     1 µs，从而算出天文倍速；现改为"**总差值 ≤ 0 或折算后 ≤ 0.05 s/次即不报倍速**"，
     并记 `confidence`。
     ③ **结论性判断**：这套"墙钟 − 基线"口径**结构上不可信**（基线占墙钟 70–95%）。
     要把 D4 做成可引用结论，方向不是继续调差值，而是改成**进程内计时**——
     复用 `src/test/diag_resource_probe_test.cj` 已有的 `decodeWallUs`（解码循环前后取时，
     不含框架与启动）逐文件采集。是否切换口径需先定：现有 `perf` 保留为"参照对照"即可。
2. **推测与已证实的分界**：`OUTLIER` 判定阈值（噪声底 + 6 dB）是**工程约定**（推测），
   不是听感结论；第一次 musics 实测后应复核该余量。
3. **易腐数字**：素材数、时长、倍速一律引用 manifest / 报告 JSON，不在本文复述；
   本文只保留常量名与判据。
4. 评估产物（含本基准报告）不进 `cjpm test` 与发布链路；本基准的改动不触发
   `release_bundle.py` 的 REQUIRED/FORBIDDEN 之外的门禁。
