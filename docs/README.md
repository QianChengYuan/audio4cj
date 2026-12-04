# audio4cj 文档

> 仓颉生态的统一音频解析库：探测容器格式，解码为统一的 f32 交错 PCM，并提取统一的标签模型。

## 一、项目定位

audio4cj 解决的是仓颉生态中「音频格式各自为政」的问题：把不同容器与编码的差异，收敛到三个统一出口。

| 统一出口 | 类型 | 说明 |
|---|---|---|
| 统一的音频信息 | `AudioInfo` | 采样率、声道数、位深、时长、总帧数 |
| 统一的 PCM 表示 | `AudioBuffer` | **f32 交错**，取值范围 `[-1.0, 1.0]` |
| 统一的标签模型 | `Tag` | 把 ID3 / Vorbis comment / WAV INFO / MP4 `ilst` 等体系收敛为一个类型 |

> **`bitDepth` 的语义提示**：`AudioInfo.bitDepth` 报告**源位深**（16 / 24 / 32；32 位浮点 WAV 同样报告 32）。
> 但对于有损格式（如 MP3）不存在源位深，此时恒为 `32`，含义是「解码输出为 float32」
> ——**不是** 32 位整数 PCM。
>
> **32 位整型 PCM 的精度提示**：24-bit 整型 PCM 可被 f32 **精确表示**（无损）；
> 但 **32-bit 整型 PCM 有 31 位有效数字**，转换为 f32（24 位尾数）**必有不可逆的精度损失**。
> 该路径是有损转换，音频工程场景请勿当作无损链路使用（详见 [api/pcm.md](api/pcm.md) 的往返精度表）。
>
> **当前可解码格式：WAV / AIFF / AIFC / FLAC / MP3 / Ogg 封装的 FLAC / Ogg Vorbis，以及 MP4/M4A 封装的 ALAC 与 MP3** —— 五者**都是纯仓颉实现**
> （WAV 是未压缩容器，其「解码」本质是位深转换；FLAC 含帧解码、CRC-8/CRC-16 校验与
> SEEKTABLE 定位；**MP3 含帧同步、Huffman 解码、反量化、IMDCT 与多相合成滤波器组**；
> Ogg-FLAC 另含页级重组与页 CRC-32 校验；**Vorbis 含码本/Huffman、floor1、residue、
> 反耦合、IMDCT 与重叠相加**，并按 packet 边界重组 Ogg 页）。
> **MP3 曾是最后一个依赖 C 库的格式**（当初被移出过一版），现由本库自己的解码内核
> （`src/format/mp3_*.cj`）承担，与其余格式一样**不引入任何 C 依赖**。Vorbis 解码算法
> 参考公共领域 / MIT 的 stb_vorbis，代码为纯仓颉重写，来源见 [LICENSES.md](../LICENSES.md)。
>
> **标签读取覆盖更广**：WAV / FLAC / MP3（ID3v1/v2 + APEv2 尾标签）/ **OGG**（Vorbis、Opus、FLAC-in-Ogg）/ **MP4**（`ilst`）。

标签读取有两个入口：`AudioFile.metadata()`（打开文件后读取，要求容器可解码）与 **`AudioFile.readTags(path)`**（**不要求解码能力** —— Ogg/Opus、MP4 等尚不能解码的容器同样能读出标签）。

**标签写入（v0.2.0，安全子集）**：**`AudioFile.writeTags(path, tag)`** 支持 MP3（ID3v2.3）、FLAC、Ogg Vorbis（Vorbis comment）、WAV（LIST/INFO）、MP4（ilst）与 AIFF/AIFC（`ID3 ` 块，0.3.4 起）—— 音频数据逐位不动（标签替换、既有块保留），只写标准字段，原子落盘。详见 [api/facade.md](api/facade.md#3121-writetags静态v020-新增安全子集)。

设计上有六条贯穿全局的契约，使用前请务必先读 [核心契约](#四六条核心契约)。

## 二、当前进度

| 里程碑 | 内容 | 状态 |
|---|---|---|
| **M0** | FFI 链路可行性验证（第三方 C 库的编译、绑定、跨语言调用） | ✅ 已完成 |
| **M1** | 契约与骨架（异常体系、`Tag` 模型、接口与注册表、`AudioFile` 门面） | ✅ 已完成 |
| **M2** | 探测层 + WAV 最短闭环（魔数探测、RIFF 解析、流式读取） | ✅ 已完成 |
| **M3** | 元数据层（ID3v1 / ID3v2、Vorbis comment、WAV LIST/INFO） | ✅ 已完成 |
| **M4** | FLAC + MP3 解码（当时经第三方 C 库 FFI）。⚠ MP3 解码一度被移出范围，**现以纯仓颉内核回归**（见 M7） | ✅ 已完成 |
| **M7** | **纯仓颉化收官**：FLAC / Ogg-FLAC / **MP3** 全部改为纯仓颉实现，C 依赖整体移除（MP3 是最后一块） | ✅ 已完成 |
| **M5** | 流式与健壮性（有界队列背压 `AsyncFrameStream`、随机与异常输入回归、长时运行与并发测试） | ✅ 已完成 |
| **M6 前置** | 容器与质量基线扩展（OGG 页重组与 MP4 `ilst` 标签读取、**Ogg 封装 FLAC 解码**、探测层 Ogg 子编码区分、golden PCM 三方比对基线） | ✅ 已完成 |
| **M6** | 发布（多平台 CI、`LICENSES.md` 台账、发布配置） | ✅ 已完成（0.1.8 起上架；0.2.0 / 0.3.0 / 0.3.1 / 0.3.2 / 0.3.3 已上架） |
| **M7+** | 各格式陆续改为纯仓颉实现，**C 依赖整体移除**（制品包内不再有任何 C 代码） | ✅ 已完成 |
| **M8（0.1.5）** | **FLAC 编码**（新包 `audio4cj.encode`：`flacBytes`，16 位；roundtrip 逐样本零误差 + ffmpeg 交叉解码 MD5 一致） | ✅ 已完成 |
| **M8.5（0.2.0）** | **FLAC 编码 24 位**（`flacBytes` 的 `bitsPerSample!: 24`，s24 口径与 `wavBytes` 一致；顺带修复短素材尾块崩溃与 openBytes+readAll 临时文件泄漏）+ **FLAC 标签写入**（Vorbis comment，安全子集）+ **openBytes 全容器免落盘直通**（ByteSource 泛化：FLAC 内核缓存标签块、Ogg 页重组吃内存源） | ✅ 已完成 |
| **M9** | **Ogg Vorbis 纯仓颉解码**（码本/Huffman、floor1、residue、反耦合、IMDCT、重叠相加；Ogg 页 CRC 与 packet 重组、末页 granule 裁剪、seek 重开丢弃） | ✅ 已完成（0.3.0 已上架） |

## 三、文档索引

- **[快速上手](quickstart.md)** —— 环境要求、构建命令、可运行示例、异常处理范式
- **[更新记录](../CHANGELOG.md)** —— 各版本面向使用者的变更（含 MP3 纯仓颉解码内核、Ogg Vorbis 解码）
- **API 参考**
  - [`audio4cj.core`](api/core.md) —— 异常体系、`AudioInfo` / `Track` / `CodecParameters`、`Registry<T>`
  - [`audio4cj.pcm`](api/pcm.md) —— `AudioBuffer`、位深转换与字节解析工具
  - [`audio4cj.meta`](api/meta.md) —— 统一标签模型 `Tag` 与各体系解析器
  - [`audio4cj.stream`](api/stream.md) —— `FrameStream` 同步读取、`AsyncFrameStream` 异步背压 + 多消费者广播 + 暂停/恢复（见该页第六节）
  - [`audio4cj.facade`](api/facade.md) —— `AudioFile` 门面（主入口）
  - [`audio4cj.encode`](api/encode.md) —— `flacBytes`：把 `AudioBuffer` 编码为完整 FLAC 文件映像（16 / 24 位）
- **命令行工具**（仓库 `cli/` 模块） —— `info` / `tags` / `decode` / `bench` 四个命令、构建方式与两个平台坑
- **[AAC / Opus 解码决策](aac-opus-decode-decision.md)** —— 为什么不做、纯仓颉 Opus 的工程量分解与触发条件
- **[依赖许可证台账](../LICENSES.md)** —— 第三方依赖的来源、许可证与审计流程

## 四、六条核心契约

这六条是库的设计红线，也是使用者最容易踩坑的地方。

### 1. `None` 只表示「该字段不存在」，绝不表示错误

`Tag` 的字段与 `FrameStream.next()` 的返回值都是 `Option`。**`None` 永远不代表失败**：

- `metadata()` 在文件无标签时返回**各字段为 `None` 的空 `Tag`**，而不是 `None`；
- `readTags()` 在容器可识别但无标签（或该容器的标签机制尚未覆盖）时，同样返回**空 `Tag`**；
- `FrameStream.next()` 返回 `None` 表示**流正常结束**；
- 真正的错误一律通过**异常**表达（见契约 6）。

### 2. `AudioFile` 不跨线程共享

单个 `AudioFile` 实例持有文件游标，**只允许在单一线程内使用**。多文件并行处理请创建**独立实例**，不要共用一个。

> `AsyncFrameStream` 内部会用一个后台线程持有源流，因此**不要在交给它之后再使用原 `AudioFile` 的数据方法**（详见 [stream.md](api/stream.md)）。

### 3. `stream()` 是主 API，`readAll()` 是便捷 API

`readAll()` 会把整段音频载入内存。以 f32 交错格式计算，**44.1 kHz 立体声 1 小时约 1.27 GB**：

$$
4\ \text{字节} \times 44100 \times 2 \times 3600 \approx 1.27\ \text{GB}
$$

因此 `readAll()` 带有 `maxFrames` 上限（默认 1000 万帧）。处理长音频请用 `stream()` 分块消费。

### 4. `seekTo()` 返回实际落点

签名是 `seekTo(timestampMs: Int64): Int64`，返回的是**实际到达的位置**而非请求位置。对于按帧定位的格式（如 WAV、FLAC、Ogg-FLAC）二者一致。

### 5. 库不统一采样率，只统一位深与声道布局

所有解码输出统一为 **f32 交错**，但**采样率保持源文件原值**。不同采样率的音频不能直接混音或拼接；需要统一时用 `audio4cj.pcm.resample` 显式转换（v0.3.4 起提供，库本身仍不做隐式重采样）。

### 6. 资源用 `try-with-resources` 释放，错误用异常表达

`AudioFile` 与 `AsyncFrameStream` 实现了 `Resource` 接口：

```cangjie
try (f = AudioFile.open(path)) {
    // 离开作用域自动 close()
}
```

> **注意**：`FrameStream` **未实现 `Resource`**，因此不能写成 `try (s = f.stream()) { ... }`。
> 用 try-with-resources 管理 `AudioFile` 即可（它会连带关闭流）；需要提前停止时手动调用 `s.close()`。

全部库内异常都继承自 `Audio4CjException`，可用单条 `catch` 兜住。

## 五、质量防线

库对**不可信输入**（用户上传、网络下载的音频文件）做了专门的健壮性建设：

| 防线 | 内容 |
|---|---|
| 单元与契约测试 | 异常体系、`AudioBuffer`、`Tag`、`FrameStream`、`Registry` 等契约的独立验证 |
| 端到端测试 | 在内存中构造音频字节流，走完整的 `open → info → stream/readAll` 链路并逐样本比对，不依赖外部素材 |
| **素材识别矩阵** | 对 `testdata/` 全部素材硬断言探测结果（容器 + 子编码 + 可解码性），与**独立实现**的基准交叉检查 |
| **golden PCM 比对** | 与 **独立第三方解码器**的解码输出逐样本比对（实测最大差 **0**）；另有无损互证：同一段 PCM 的 WAV 与 FLAC 封装解码结果必须**逐位相同** |
| **随机输入健壮性** | 固定种子的随机字节与变异输入打到探测层、全部标签解析器与打开链路，断言「正常返回或只抛库内异常，不越界读取、不挂起」 |
| **异常输入回归** | 针对「声明长度远超实际数据」「块链永不结束」等极端声明构造容器样本，断言「正常返回或只抛库内异常」。样本由用例现场构造、针对**本库自己的解析器**，不含任何外部样本。详见测试文件注释 |
| **长时运行与并发** | 完整解码长素材验证帧数守恒；反复开关文件验证无句柄泄漏；多线程并行解码与串行结果逐位一致 |
| **Vorbis `sequence_p` 专项** | 现网编码器**不产出该配置**：libvorbis（q0–q10、mono/立体声/3–6 声道、8k–48k）与 ffmpeg 原生 Vorbis 编码器各编码 18 个素材、再加仓库 6 个 Vorbis 素材与 3 个 Wikimedia Commons 真实文件（短语音 / 长篇圣咏 / 示例音），扫描 `sequence_p=1` 命中 **0**。为锁死该分支，仓库内保留**合成样本** `testdata/ogg/vorbis_seqp1_constructed.ogg`（libvorbis q5 编码后把 codebook 28 的 `sequence_p` 位翻成 1 并重算该页 CRC，ffmpeg 仍能解码，说明 setup 合法），与 **libsndfile 1.2.2（内含 libvorbis）** 解码逐样本比对：最大差 **1.49e-7**（≈128.7 dB），ffmpeg 原生解码器给出同一结论 |

> **诚实标注 1**：开发文档 M5 条目中的「峰值内存恒定」目前只做到**结构性与正确性证据**
> （分块大小恒定有界、长素材完整解码、反复开关无句柄泄漏），**未做进程 RSS 的量化测量**
> ——仓颉 std 是否提供内存统计 API 尚未核实。未测项不写成已测项。
>
> **诚实标注 2**：测试套件**不依赖任何外部工具**（golden 基准已随仓库入库，无损互证本身不需要外部工具），
> 因此**在源码仓库内**可完整运行（2026-12-04 实测 **421 / 421**，`SKIPPED = 0`，SDK 1.2.0；
> CI 另按最低支持版本 1.1.0 验证同一套用例）。
> ⚠ 制品包交付**产品代码、公开文档、许可证，以及一组纯内存用例**：包内含 **18 个纯内存测试文件**
> （不读 `testdata/` 语料、不写任何文件；当前清单见 `cjpm.toml` 的 `include` 白名单），
> 解包后 `cjpm test` 即可跑通、**不要求工作目录可写**；包内用例数以包内 `cjpm test` 实测为准。
> **`testdata/` 语料不随包**（二进制，`cjpm bundle` 本就不打包），依赖语料与会写盘的用例
> 都留在源码仓库。要跑含语料与外部基准比对的**全量用例**，请从源码仓库获取。

## 六、尚未实现

以下能力**当前不可用**，请勿按可用状态编写代码：

| 能力 | 现状 |
|---|---|
| **Ogg/Opus、Ogg/Speex 的解码**（Opus 的立项决策见 [aac-opus-decode-decision.md](aac-opus-decode-decision.md)） | 探测层能**精确识别到子编码**（错误信息会写明 `ogg/opus` 等），但 `supported` 为 `false`，`open()` 抛出精确的不支持异常。当前可解码 **WAV / AIFF / AIFC / FLAC / MP3 / Ogg 封装的 FLAC / Ogg Vorbis / MP4-M4A 封装的 ALAC 与 MP3** |
| **MP3 Layer I/II** | 只支持 **Layer III**。Layer I/II 的入口校验在 `AudioFile.open()` 即抛 `FormatNotSupportedException`，**不保留半成品解码路径**（历史上那段 `iacc` 从不累加、反量化又用错误返回值，一旦入口放宽会静默解出全零 PCM；补全要重新移植整层子带分配与合成，收益与风险不成比例） |
| **Vorbis floor 0** | 当前只实现 floor 1（Vorbis I 主流编码器的默认选择）。遇到 floor 0 的流会抛 `FormatNotSupportedException`，不会静默输出错误音频 |
| **AAC 解码**（ADTS 与 MP4 封装，决策与专利依据见 [aac-opus-decode-decision.md](aac-opus-decode-decision.md)） | 识别为 `aac` / `mp4` 但不支持解码（MP4 内的 **ALAC/MP3** 已可解码，AAC 的采样表与 ADTS 裸流走 `FormatNotSupportedException`）。结论：在只接受宽许可依赖的前提下**无许可干净的候选库**（候选库的许可证均不合准入线：一个属传染性许可、一个是专有许可） |
| **隐式重采样** | 无。解码/编码都不改变采样率与声道数；需要转换时显式调用 `audio4cj.pcm.resample`（Kaiser sinc，三档质量）与 `remixChannels` / `remixFromVorbisOrder`（v0.3.4） |
| **Speex 的注释头** | 未覆盖。Speex 的注释机制与 Vorbis comment 的两种 magic（`\x03vorbis` / `OpusTags`）都不同，`readTags` 对其返回**空 `Tag`**（不报错） |
| **MP4 的 `moov` 位于文件中部** | 未覆盖。标签读取覆盖 `moov` 在**文件头**（faststart）与**文件尾**（主流封装工具的默认行为）两种布局；理论上 `moov` 只会在这两端，但若遇到中间布局的文件则读不到标签 |
| **链式 Ogg 的参数一致性** | 一条 Ogg 物理文件里首尾拼接多条逻辑流时，本库按顺序续解；但**只续接采样率与声道数完全一致**的段，参数不同抛 `FormatNotSupportedException`（不同格式拼在一起本就无法落在同一时间轴上）。链式流的 `totalFrames` 是各段 granule 之和 |
| **独立 APE / WavPack 容器的标签** | 未排期。`readTags` 对这些容器抛 `FormatNotSupportedException`。**注意**：MP3 文件尾的 APEv2 标签已支持读取（作为 ID3v2 / ID3v1 的补充），这里指的是独立的 APE 容器 |
| **实时流传输（RTP / RTSP / WebRTC 等）** | 无任何规划，整个实时协议栈均缺失 |
| **WAV 4 GiB 上限 / RF64** | 普通 RIFF 仍受 32 位长度限制；`WavStreamWriter` 传 `rf64: true` 可写超过 4 GiB（`ds64` 64 位长度），读取器同样支持 `RF64` 文件（v0.3.4） |

## 七、包与导入

库按职责分为多层，**根包不做聚合导出**，因此必须显式 `import` 具体类型：

```cangjie
import audio4cj.facade.AudioFile          // 主入口
import audio4cj.core.AudioInfo            // 音频信息
import audio4cj.pcm.AudioBuffer           // PCM 缓冲
import audio4cj.meta.Tag                  // 标签模型
import audio4cj.stream.FrameStream        // 流式读取（同步拉取）
import audio4cj.stream.AsyncFrameStream   // 流式读取（异步 + 背压）
import audio4cj.core.Audio4CjException    // 异常根类型
```

| 包 | 可见性 | 说明 |
|---|---|---|
| `audio4cj` | public | 仅 `AUDIO4CJ_VERSION` |
| `audio4cj.core` | public | 异常体系、基础类型、注册表 |
| `audio4cj.pcm` | public | PCM 缓冲与转换工具 |
| `audio4cj.meta` | public | 标签模型与各体系解析器（ID3 / Vorbis comment / WAV INFO / Ogg 页 / MP4 原子） |
| `audio4cj.stream` | public | 流式读取器（`FrameStream` 同步拉取 / `AsyncFrameStream` 异步背压） |
| `audio4cj.facade` | public | 门面 |
| `audio4cj.probe` / `audio4cj.format` / `audio4cj.codec` | 模块内可见 | 内部实现层，不对外暴露 |
