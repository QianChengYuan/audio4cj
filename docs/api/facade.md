# `audio4cj.facade` API 参考

> 门面层。库的唯一对外入口 `AudioFile`。
>
> ```cangjie
> import audio4cj.facade.AudioFile
> ```

## 一、`AudioFile`

```cangjie
public class AudioFile <: Resource {
    public static func open(path: String): AudioFile
    public static func openBytes(bytes: Array<UInt8>): AudioFile
    public static func readTags(path: String): Tag
    public static func writeTags(path: String, tag: Tag): Unit
    public prop path: String
    public func metadata(): Tag
    public func info(): AudioInfo
    public func format(): FormatInfo
    public func tracks(): Array<Track>
    public func stream(): FrameStream
    public func readAll(maxFrames!: Int64 = 10_000_000): AudioBuffer
    public func readFrames(count: Int64): AudioBuffer
    public func seekTo(timestampMs: Int64): Int64
    public func isClosed(): Bool
    public func close(): Unit
}
```

`AudioFile` 实现了 `Resource` 接口，因此支持 `try-with-resources` 自动释放。

## 二、生命周期

```text
open(path)  →  使用（info / metadata / stream / readAll / seekTo）  →  close()
   ↑                                                                     ↑
探测 + 绑定后端                                            try-with-resources 自动调用
```

**推荐用法**：

```cangjie
try (f = AudioFile.open("./demo.wav")) {
    // 使用 f
}   // 离开作用域自动 close()
```

**关于终结器**：本库**明确禁止**依赖终结器（`~init`）兜底释放资源。原因是终结器触发时机不确定、可能在任意线程运行、带终结器的类不能声明为 `open`，且构造失败对象的终结器不会执行。请始终使用 `try-with-resources` 或显式 `close()`。

## 三、API 详解

### 3.1 `open`

```cangjie
public static func open(path: String): AudioFile
```

打开音频文件：**魔数探测 → 选择实现 → 绑定后端**。

| 参数 | 说明 |
|---|---|
| `path` | 文件路径 |

**抛出**：

| 情形 | 异常 |
|---|---|
| 文件不存在 / 无访问权限 | `std.fs` 的 **`FSException`**（`IOException` 子类，**不是** `Audio4CjException`） |
| 该「容器 + 子编码」组合不受支持 | `FormatNotSupportedException`（信息**精确到编码级**，如 `ogg/opus`） |
| 容器结构损坏 | `CorruptedFileException` |

> ⚠️ **注意第一行**：文件不存在抛的是 `std.fs` 的 `FSException`。若只 `catch (e: Audio4CjException)`，**会漏掉这个最常见的失败情形**。

**当前支持的容器**：

| 容器 | 解码实现 | `bitDepth` 语义 |
|---|---|---|
| `wav` | 纯仓颉（未压缩容器，其「解码」本质是位深 / 格式转换） | `fmt` 中的真实位深（整型 8 / 16 / 24 / 32；IEEE 浮点仅支持 32 位） |
| `aiff` / `aifc` | 纯仓颉（大端未压缩容器；AIFC 支持 `NONE`/`sowt`/`raw `/`fl32`，其余压缩类型报编码名） | `COMM` 中的真实位深（整型 8 / 16 / 24 / 32；AIFC `fl32` 为 32 位浮点） |
| `flac` | **纯仓颉**（`PureFlacKernel`，见 `src/format/flac_bitstream.cj`） | `STREAMINFO` 中的真实位深（通常 16 / 24） |
| `mp3` | **纯仓颉**（解码内核见 `src/format/mp3_*.cj`：帧同步 → Huffman → 反量化 → IMDCT → 多相合成滤波） | 恒为 `32`（表示输出为 float32，而非 32 位整数 PCM） |
| `ogg` + `flac` | **纯仓颉**（`PureFlacKernel` + `OggFlacByteSource`）—— Ogg 容器先被重建成一条与原生 FLAC 逐字节等同的流（页体重组 + 页 CRC-32 校验），再交给同一套解码逻辑 | `STREAMINFO` 中的真实位深 |
| `ogg` + `vorbis` | **纯仓颉**（解码内核见 `src/format/vorbis_*.cj`：码本/Huffman → floor1 → residue → IMDCT → 重叠相加） | 恒为 `32`（表示输出为 float32，而非 32 位整数 PCM） |
| `mp4` + `alac` | **纯仓颉**（`src/format/mp4_track.cj` 解析 `stsd`/`stsz`/`stsc`/`stco`，`src/format/alac_decoder.cj` 解帧：rice 残差 → LPC 预测 → 立体声去相关）。`moov` 在文件头或文件尾都可定位；分片 MP4（`moof`）与 MP4 内 AAC 显式拒绝 | 恒为 `32`（输出 float32） |
| `mp4` + `mp3` | **纯仓颉**（`src/format/mp4_mp3_reader.cj` 把 `stsz`/`stsc`/`stco` 采样表映射成连续 MP3 字节流，交给同一套 MP3 解码内核）。`moov` 在文件头或文件尾都可定位；分片 MP4（`moof`）与 MP4 内 AAC 显式拒绝 | 恒为 `32`（输出 float32） |

其余 Ogg 子编码（`opus` / `speex`）、裸 `aac`（ADTS）与 MP4 内的 AAC 轨道仍抛 `FormatNotSupportedException`，
但异常信息会写明**具体的子编码**（如 `ogg/opus`），而不是笼统的"不支持"；这些容器的**标签**多数可用
[`readTags`](#312-readtags静态m3-新增) 读取。

> **关于 Ogg-FLAC 的 `totalFrames`**：Ogg 封装 FLAC 的 `STREAMINFO` 常把总样本数写成 0
> （编码器写 Ogg 时未必能预知长度）。此时本库会扫描 Ogg 页、取**末页 granule** 作为总样本数，
> 使 `info().totalFrames` / `durationMs` 可用；只有末页 granule 同样不可得时才返回
> **`-1`「不可知」**（契约 1 的兜底）。该补算不改动解码路径，`readAll()` 交付帧数与之一致。

> **依赖提示**：**本库不依赖任何第三方代码**（`wav`、`flac`、`mp3`、`ogg`+`flac`、`ogg`+`vorbis`
> 都是纯仓颉实现），因此既没有静态链接进来的 C 代码，也不需要 C 工具链。

```cangjie
import audio4cj.facade.AudioFile
import audio4cj.core.Audio4CjException
import std.fs.*
import std.io.*

main() {
    try (f = AudioFile.open("./song.wav")) {
        println(f.info().sampleRate)
    } catch (e: FSException) {
        println("文件无法访问: ${e.message}")
    } catch (e: Audio4CjException) {
        println("音频错误: ${e.message}")
    }
}
```

### 3.2 `openBytes`（静态，v0.1.6 新增；v0.2.0 起全容器免落盘直通）

```cangjie
public static func openBytes(bytes: Array<UInt8>): AudioFile
```

从**内存字节**打开音频，语义与 [`open`](#31-open) 完全一致（探测 → 绑定后端），
区别只在字节来源 —— **全程不触碰文件系统**。

- 异常：`FormatNotSupportedException`、`CorruptedFileException`（**不会**抛
  `FSException` —— 没有文件）；
- 内存占用：传入数组（**持有不拷贝**）+ 有界解码窗口，与音频时长无关；
- 标签照常可读：`metadata()` 在 FLAC 上走解码内核的标签块缓存（零 I/O），
  MP3 / WAV / Ogg-FLAC 同样不依赖文件路径；
- 路径标识：`path` 返回 `<memory:容器>` 形式的可读标识（如 `<memory:flac>`），
  只用于错误信息与日志。

```cangjie
let bytes = readFromNetwork()          // 你的字节来源（HTTP 分片、asset 等）
try (f = AudioFile.openBytes(bytes)) {
    println(f.info().sampleRate)
}
```

### 3.2.1 `openSource`（静态，v0.3.4 新增）

```cangjie
public static func openSource(source: AudioSource): AudioFile
```

从**自定义数据源**打开音频，语义与 [`openBytes`](#32-openbytes静态v016-新增v020-起全容器免落盘直通) 一致
（探测 → 绑定后端、逐样本一致），区别只在字节来源 —— 不需要先落盘，也不需要把整段音频读进内存。

```cangjie
public interface AudioSource {
    func read(buffer: Array<UInt8>, offset: Int64, count: Int64): Int64
    func seek(offset: Int64, whence: Int64): Int64
    func position(): Int64
    func length(): Int64
    func close(): Unit
}
```

实现约束（违反会得到 `CorruptedFileException` 或行为未定义）：

- `read` 把最多 `count` 字节写进 `buffer[offset..]`，返回实际字节数，**0 表示流结束**；
  返回负数或超过 `count` 一律视为损坏源；
- `seek` 必须支持任意定位（`whence`：0 = 起点、1 = 当前位置、2 = 末尾），
  因为读取器会回跳：WAV 的 `INFO` 块、MP3 的 `audioStart`、FLAC 的 seektable、
  以及 `seekTo()` 触发的重开；
- `length` 返回总字节数，`position` 返回当前偏移；关闭后调用 `pos/length` 抛
  `ClosedResourceException`；
- `close` 必须幂等；`AudioFile` 在 `close()`、`readAll()`/`readFrames()` 读完、
  以及**打开失败**时都会调用它 —— 网络连接等资源可以放心挂在 `close` 上。

```cangjie
let source = MyHttpRangeSource(url)     // 你的实现：Range 请求 + 缓存
try (f = AudioFile.openSource(source)) {
    println(f.info().durationMs)
}
```

- 异常：`FormatNotSupportedException`（探测失败，**且已先关闭 `source`**）、
  `CorruptedFileException`、`ClosedResourceException`（源已关闭）；
- 路径标识：`path` 返回 `<source>`，只用于错误信息与日志；
- 与 `openBytes` 的取舍：`openBytes` 面向"已经有完整字节"的场景（持有不拷贝），
  `openSource` 面向"能定位读取、但不想/不能整体载入"的场景；大文件用后者，
  内存占用只与解码窗口有关。

### 3.3 `path`

```cangjie
public prop path: String
```

返回打开该文件时使用的路径（原样保存，不做规范化）。**只读属性**。

### 3.4 `metadata`

```cangjie
public func metadata(): Tag
```

读取标签。

**返回值**：`Tag`。**绝不返回 `None`** —— 文件没有标签时返回各字段为 `None` 的**空 `Tag`**，用 `Tag.hasNoStandardFields()` 判断是否有内容。

**抛出**：`ClosedResourceException`（对象已关闭）。

> M2 阶段该方法是占位实现，对 WAV 返回空 `Tag`；M3 落地后返回真实解析结果。

### 3.5 `info`

```cangjie
public func info(): AudioInfo
```

读取音频基本信息（不可变快照）。

**抛出**：`ClosedResourceException`。

```cangjie
try (f = AudioFile.open("./demo.wav")) {
    let i = f.info()
    println("${i.sampleRate} Hz / ${i.channels} ch / ${i.bitDepth} bit / ${i.durationMs} ms")
}
```

### 3.6 `stream`

```cangjie
public func stream(): FrameStream
```

获取流式读取器（**主 API**）。

**关键语义**：

- **多次调用 `stream()` 会共享同一底层游标** —— 它们不是独立的迭代器。第二次调用会从第一次的位置继续读，而不是从头开始；
- 返回的 `FrameStream` 与 `AudioFile` 共享 reader，**关闭流会使该 `AudioFile` 的数据方法失效**（详见 [stream.md](stream.md#33-️-close-会关闭底层-reader)）。

**抛出**：`ClosedResourceException`。

### 3.7 `readAll`

```cangjie
public func readAll(maxFrames!: Int64 = 10_000_000): AudioBuffer
```

一次性读取全部剩余帧并合并为单个 `AudioBuffer`（**便捷 API，非主推**）。

| 参数 | 类型 | 默认值 | 说明 |
|---|---|---|---|
| `maxFrames` | `Int64`（命名参数） | `10_000_000` | 读取帧数上限（约 40 MB/声道） |

**行为**：

- 达到 `maxFrames` 后**截断**（超出部分不读取），**不抛异常**；
- `maxFrames <= 0` 时返回**空 `AudioBuffer`**；
- 内部逐块读取后合并，因此**它不是零拷贝操作**；
- 若文件声明的总长大于实际数据（**文件被截断**），抛 `CorruptedFileException`，
  **不会**悄悄返回「少一半」的 PCM。这条对 FLAC（含 Ogg-FLAC，用末页 granule
  判定总长）生效；WAV 的 `data` 块声明长度会先被裁剪到实际文件长度。

```cangjie
try (f = AudioFile.open("./short.wav")) {
    let buf = f.readAll(maxFrames: 1_000_000)
    println("${buf.frameCount} 帧 / ${buf.sampleCount} 样本")
}
```

> ⚠️ **内存警告**：f32 交错下 44.1 kHz 立体声 **1 小时约 1.27 GB**。处理长音频请用 `stream()`。

### 3.8 `readFrames`

```cangjie
public func readFrames(count: Int64): AudioBuffer
```

读取至多 `count` 帧。内部走与 `readAll` 相同的路径，只是上限换成 `count`。

| 参数 | 说明 |
|---|---|
| `count` | 期望读取的最大帧数。`<= 0` 时返回空 `AudioBuffer` |

**行为**：若剩余帧数不足 `count`，返回实际读到的帧数（不报错）。

```cangjie
try (f = AudioFile.open("./demo.wav")) {
    let actual = f.seekTo(500)
    let buf = f.readFrames(100)      // 从 500 ms 处读 100 帧
    println("读到 ${buf.frameCount} 帧")
}
```

### 3.9 `readAll` 与 `readFrames` 的副作用

**这是使用本类时最容易踩的坑**：

`readAll()` 与 `readFrames()` 内部会创建一个 `FrameStream`，读完（或截断）后**关闭它** —— 而关闭流会**连带关闭底层 reader**。

因此：

| 操作 | 后果 |
|---|---|
| 调用 `readAll()` / `readFrames()` 之后 | 该 `AudioFile` 的**底层 reader 已被关闭**，后续数据方法（`stream()` / `readAll()` / `readFrames()` / `seekTo()` / `info()` / `metadata()`）会失败（抛 `ClosedResourceException`），`isClosed()` 也自此返回 `true` |
| 调用 `stream()` 并手动 `close()` 流之后 | 同上 |

> 说明：`readAll()` / `readFrames()` 会把 `AudioFile` 的关闭状态一并置位，
> 即它们是**一次性 API**：读完之后该实例等同已关闭（`isClosed() == true`）。
> 这与"底层 reader 已死"的事实保持一致 —— 此前 `isClosed()` 会返回 `false`
> 而其他方法却抛异常，属状态自相矛盾的实现缺陷，已修复。
> 若需要边读边用（例如分段处理）请使用 `stream()`。

**实践建议**：

- **一个 `AudioFile` 实例只做一次完整的数据读取**。需要重新遍历请重新 `AudioFile.open()`；
- 若需「先 seek 再读取」，请**先 `seekTo()` 再 `readFrames()`**（顺序不能颠倒）；
- 优先使用 `stream()` 并在 `try-with-resources` 中管理 `AudioFile`，不要手动关闭流。

### 3.10 `seekTo`

```cangjie
public func seekTo(timestampMs: Int64): Int64
```

按毫秒寻址。

| 参数 | 说明 |
|---|---|
| `timestampMs` | 目标时间戳（毫秒） |

**返回值**：**实际落点毫秒**（不是请求值）。WAV 为按帧线性定位，二者一致；其他格式若只能近似定位，返回值会与请求值不同。MP3 返回的是**交付坐标**（已扣除 LAME 封装延迟 / 尾部填充与解码器预热），并按整帧（1152 或 576 个样本）量化，因此 `seekTo(0)` 精确返回 `0`，而 `seekTo(500)` 可能返回 510 / 512 这类帧边界值。

**抛出**：

| 情形 | 异常 |
|---|---|
| 对象已关闭 | `ClosedResourceException` |
| 该格式不支持寻址 | `SeekNotSupportedException` |

### 3.11 `isClosed` 与 `close`

```cangjie
public func isClosed(): Bool
public func close(): Unit
```

`close()` 释放资源（**幂等**，重复调用无副作用），并**一并关闭底层 reader**。`isClosed()` 查询关闭状态。

> `readAll()` / `readFrames()` 也会把关闭状态置位（它们读完即关闭共享 reader，详见 §3.8），
> 因此调用过这两者之一后 `isClosed()` 返回 `true`。

### 3.12 `readTags`（静态，M3 新增）

```cangjie
public static func readTags(path: String): Tag
```

**只读标签，不要求容器可解码。**

与 `open()` 的关键区别：本方法**不校验容器的解码支持状态**，因此 MP4、Ogg/Opus 等尚无解码实现的容器也能读出标签。这是元数据层的主要入口。

| 参数 | 说明 |
|---|---|
| `path` | 文件路径 |

**支持情况**：

| 容器 | 标签来源 | 合并策略 |
|---|---|---|
| `mp3` | ID3v2（文件头）+ APEv2（文件尾）+ ID3v1（文件尾 128 字节） | ID3v2 优先，空字段依次由 APEv2、ID3v1 回填 |
| `flac` | `VORBIS_COMMENT` 元数据块 | — |
| `wav` | `LIST/INFO` 子块 | — |
| `ogg` | 页重组后取注释头：Vorbis 与 Opus 走 Vorbis comment；FLAC-in-Ogg 复原 FLAC 元数据块链后走块解析 | — |
| `mp4` | `moov / udta / meta / ilst` 原子（`moov` 在**文件头或文件尾**都能定位） | — |

> **OGG 的标签不在固定偏移上**：它散落在最前几个 Ogg 页面里，需要做**页重组**
> （含跨页续传）。这是它无法像 FLAC/MP3 那样"读文件头一段就够"的原因。
>
> **Speex 的注释头未覆盖**：其注释机制与 Vorbis comment 的两种 magic 都不同，
> 因此对 Speex 返回**空 `Tag`**（不是报错）。

**返回值**：`Tag`。无标签、或该容器的标签机制尚未覆盖时，返回**空 `Tag`**，绝不返回 `None`。

**抛出**：

| 情形 | 异常 |
|---|---|
| 文件不存在 / 无权限 | `std.fs` 的 `FSException` |
| **无法识别**的格式（探测结果为 `unknown`） | `FormatNotSupportedException` |
| 已识别但标签读取尚未实现（当前如 APE / WavPack 等） | `FormatNotSupportedException` |
| 文件结构损坏（如 WAV 缺 fmt/data chunk） | `CorruptedFileException` |

```cangjie
import audio4cj.facade.AudioFile
import audio4cj.core.FormatNotSupportedException

main() {
    try {
        let tag = AudioFile.readTags("./song.ogg")      // 不打开解码器直接读标签（Ogg/Opus 等不可解码容器同样适用）
        let title = tag.title ?? "(无标题)"
        let track = tag.track ?? 0
        let total = tag.trackTotal ?? 0
        println("标题: ${title}")
        println("音轨: ${track}/${total}")
    } catch (e: FormatNotSupportedException) {
        println("该格式的标签读取尚未支持: ${e.message}")
    }
}
```

> **与 `metadata()` 的关系**：两者返回同一 `Tag` 模型。`metadata()` 需要先成功 `open()`（因而仅对可解码格式有效），`readTags()` 直连解析器、不依赖解码链路。对 WAV 而言两者结果一致（共用同一 INFO 解析）。

### 3.12.1 `writeTags`（静态，v0.2.0 新增，安全子集）

```cangjie
public static func writeTags(path: String, tag: Tag): Unit
```

**写入标签 —— 支持 MP3（ID3v2.3）、FLAC、Ogg Vorbis（Vorbis comment）、WAV（LIST/INFO）、MP4/M4A（ilst）与 AIFF/AIFC（`ID3 ` 块），属于「安全子集」。**

安全子集的边界（违反这些保证的场景不会发生，但也请勿预期更多能力）：

| 保证 | MP3 | FLAC |
|---|---|---|
| **音频数据逐位不动** | 音频帧、APEv2 / ID3v1 尾部原样保留 | 音频帧原样平移；STREAMINFO / SEEKTABLE / PICTURE / PADDING 等既有块逐位保留（SEEKTABLE 的偏移是相对首帧的，平移安全） |
| 载体与编码 | 只输出 ID3v2.3，文本统一 UTF-16（带 BOM） | VORBIS_COMMENT 块，文本 UTF-8；封面写 `METADATA_BLOCK_PICTURE` 条目（base64） |
| 只写标准字段 | 同左：`title` / `artist` / `album` / `albumArtist` / `year` / `genre` / `track` / `trackTotal` / `disc` / `discTotal` / `lyrics` / `comment` / `composer` / `coverArt` + `coverMime`；**`extra` 兜底字段不写入** | 同左 |
| 原子落盘 | 先写 `<path>.a4cj_tmp.<毫秒时间戳>`（唯一名，避免并发写互相截断）再换名覆盖；任一步失败，临时文件清理、原文件完整保留 | 同左 |

> **Ogg Vorbis（0.3.4 起）**：只重写 id / comment / setup 三个头部包所在的页，
> 其后所有音频页**逐位保留**（头部页数变化时才改写 page_sequence 并重算 CRC，
> 且只改第一条逻辑流的序号空间）；写入前后解码结果逐样本一致。链式 Ogg 只写第一条
> 逻辑流的标签；Ogg-FLAC（标签在 FLAC 块链里）与 Opus（OpusTags）会被显式拒绝，
> 不会写坏文件。
>
> **WAV（0.3.4 起）**：只替换 `LIST/INFO` 块（`INAM` / `IART` / `IPRD` / `ICRD` /
> `IGNR` / `ICMT` / `ITRK` / `IMUS`），新块插在 `data` 之前，其余 RIFF 块与 `data`
> 采样逐位保留，RIFF 长度字段重算；`LIST/adtl` 等非 INFO 的 LIST 块不触碰。
> RIFF 块声明长度越过文件末尾时直接拒绝写入（`Audio4CjException`），原文件不变。
> 
> **MP4/M4A（0.3.4 起）**：只重建 `moov/udta/meta/ilst`，`mdat` 采样逐位保留；新的
> `moov` 被移到文件尾，若原 `moov` 在 `mdat` 之前，则同步修正 `stco`/`co64` 的 chunk
> 偏移（实测 ffmpeg 解码写入前后 PCM 完全一致）。写入 `©nam`/`©ART`/`©alb`/`aART`/
> `©day`/`©gen`/`©cmt`/`©wrt`/`©lyr`/`trkn`/`disk`/`covr`；分片 MP4（含 `moof`）与
> 缺少 `moov` 的文件显式拒绝（`Audio4CjException`），原文件不变。
> 
> **旧标签长度异常**：MP3 写入前会读取旧 ID3v2 头声明的长度；若该长度超过文件实际大小
> （文件被截断或头部损坏），按 `0` 处理，**绝不因此跳过音频数据** —— 修复前该情形会把
> 整个文件内容当成"旧标签"跳过，写完后只剩新标签。

写后 `readTags(path)` 可读回一致的标准字段值。`None` 字段不产生帧/条目（连续写两次，第二次的值完整替换第一次）。

**抛出**：

| 情形 | 异常 |
|---|---|
| MP3 / FLAC 之外的容器（含无法识别的格式） | `FormatNotSupportedException` |
| 标签序列化结果超过上限（MP3 的 ID3v2 为 16 MB；FLAC 的 VORBIS_COMMENT 块受 24 位块长限制同样为 16 MB）/ 块链损坏 | `Audio4CjException` |
| 文件不存在 / 无权限 / 换名失败 | `std.fs` 的 `FSException` |

```cangjie
import audio4cj.facade.AudioFile
import audio4cj.meta.Tag

main() {
    let tag = Tag()
    tag.title = "新歌名"
    tag.artist = "新歌手"
    tag.track = 3
    tag.trackTotal = 12

    AudioFile.writeTags("./song.mp3", tag)   // 音频帧不动，标签前置替换
}
```

> **为什么 `extra` 不写**：它的键格式在各标签体系间有歧义（裸帧 ID、`TXXX:` 前缀、`APE:` 前缀、
> Vorbis 的自由键名……），盲目回写会写出无法可靠归属的字段。安全子集原则：不确定的部分宁可丢弃也不写错。
> WAV、Ogg Vorbis、MP4/M4A 与 AIFF/AIFC 的写入均已实现（0.3.4）：WAV 写 `LIST/INFO`、Ogg 写 Vorbis comment、AIFF 写 `ID3 ` 块（`SSND` 逐字节保留）、
> MP4 写 `ilst`；Ogg-FLAC、Ogg/Opus 与分片 MP4 仍显式拒绝。

### 3.13 `format` 与 `tracks`（M6 新增）

```cangjie
public func format(): FormatInfo
public func tracks(): Array<Track>
```

暴露 `open()` 时探测出的容器与编码。**在这组接口出现之前，那份判定只用于分支选实现、
随后即被丢弃** —— 使用者拿不到"这是什么格式"，只能靠 `open()` 失败时的异常信息间接得知。

| 返回值 | 说明 |
|---|---|
| `format().container` | 容器标识（小写）：`wav` / `flac` / `mp3` / `ogg` / … |
| `format().codec` | 容器内的**子编码**；只有 Ogg 族有（`flac` / `vorbis` / `opus` / `speex`），其余为空串 |
| `format().codecId` | 归一化标识，便于打印：`flac`、`ogg/flac`、`ogg/vorbis`、`ogg/opus` |
| `format().mimeType` | MIME 类型，如 `audio/flac` |
| `tracks()` | 轨道信息（当前所有受支持容器均为单轨） |

> **做程序化判断请用 `container` / `codec` 两个字段，不要去切 `codecId` 字符串。**
> `codecId` 只服务于打印与日志 —— 它和异常信息用的是同一套渲染规则。

```cangjie
try (f = AudioFile.open("./song.oga")) {
    let fmt = f.format()
    if (fmt.container == "ogg" && fmt.codec == "flac") {
        // Ogg 封装的 FLAC
    }
    println("格式：${fmt.codecId}（${fmt.mimeType}）")
}
```

**这两个方法在 `close()` 之后仍可读。** 探测结果在 `open()` 时已固化成值类型，
轨道信息也在那时快照了一份。这是有意为之：媒体库扫盘这类场景通常是"先看是什么格式、
再决定要不要解码"，不该为了问一句格式而让文件保持打开。

> 与之对照：**数据方法**（`info` / `metadata` / `stream` / `readAll` / `seekFrames` / `seekTo`）
> 在关闭后一律抛 `ClosedResourceException`。

### 3.14 `openRecorder`（静态，v0.3.4 新增）

```cangjie
public static func openRecorder(
    path: String,
    sampleRate: Int64,
    channels: Int64,
    bitsPerSample!: Int64 = 16,
    floatFormat!: Bool = false,
    rf64!: Bool = false
): WavStreamWriter
```

打开一个 **WAV 流式写入器**（边解码边落盘，不要求整段 PCM 在内存），是
`audio4cj.pcm.WavStreamWriter` 的门面入口。`rf64: true` 时用 RF64（`ds64` 64 位长度）
承载超过 4 GiB 的数据；不传而数据超限时 `write` 会抛 `Audio4CjException` 并提示改用
RF64，不静默写出损坏文件。写入器由调用方负责 `finalize()` 或 `abort()`，
详见 [pcm.md 第八节](pcm.md#八流式写出wavstreamwatcherv034-新增)。

## 四、异常对照表

| 调用 | 可能抛出的异常 |
|---|---|
| `AudioFile.open(path)` | `FSException`（std.fs）、`FormatNotSupportedException`、`CorruptedFileException` |
| `AudioFile.readTags(path)` | `FSException`（std.fs）、`FormatNotSupportedException`、`CorruptedFileException` |
| `info()` | `ClosedResourceException` |
| `metadata()` | `ClosedResourceException` |
| `stream()` | `ClosedResourceException` |
| `readAll()` / `readFrames()` | `ClosedResourceException`、`DecodeException`（解码失败） |
| `seekTo()` | `ClosedResourceException`、`SeekNotSupportedException` |
| `close()` | 无（幂等） |

## 五、并发契约

`AudioFile` **非线程安全** —— 其持有的 reader 内部有可变游标（文件偏移、已读字节数）。

**规则**：

1. **单实例单线程**：一个 `AudioFile` 实例只在一个线程内使用；
2. **并行请用独立实例**：处理 N 个文件就创建 N 个 `AudioFile`；
3. **必须汇合**：使用 `spawn` 创建的解码任务必须显式等待（`SyncCounter.waitUntilZero()` 或 `Future.get()`），因为**主线程退出会杀死未完成的子线程**。

```cangjie
import audio4cj.facade.AudioFile
import std.sync.SyncCounter

main() {
    let paths = ["./a.wav", "./b.wav", "./c.wav"]
    let counter = SyncCounter(paths.size)

    for (p in paths) {
        spawn {
            try (f = AudioFile.open(p)) {
                let s = f.stream()
                var n: Int64 = 0
                while (let Some(c) <- s.next()) {
                    n += c.frameCount
                }
                println("${p}: ${n} 帧")
            }
            counter.dec()
        }
    }

    counter.waitUntilZero()   // 不可省略
}
```

## 六、完整示例

```cangjie
import audio4cj.facade.AudioFile
import audio4cj.core.Audio4CjException
import std.fs.*
import std.io.*

main() {
    let path = "./demo.wav"

    try (f = AudioFile.open(path)) {
        // 1. 基本信息
        let info = f.info()
        println("采样率: ${info.sampleRate} Hz")
        println("声道数: ${info.channels}")
        println("位深  : ${info.bitDepth} bit")
        println("时长  : ${info.durationMs} ms")

        // 2. 标签
        let tag = f.metadata()
        if (!tag.hasNoStandardFields()) {
            let title = tag.title ?? "(无)"
            let artist = tag.artist ?? "(无)"
            println("标题: ${title}")
            println("艺术家: ${artist}")
        }

        // 3. 流式消费（读完全部帧）
        let s = f.stream()
        var frames: Int64 = 0
        var peak: Float32 = 0.0

        while (let Some(chunk) <- s.next()) {
            frames += chunk.frameCount
            for (v in chunk.samples) {
                let a = if (v < 0.0) { -v } else { v }
                if (a > peak) {
                    peak = a
                }
            }
        }

        println("共 ${frames} 帧，峰值幅度 ${peak}")
    } catch (e: FSException) {
        println("文件无法访问: ${e.message}")
    } catch (e: Audio4CjException) {
        println("音频处理失败: ${e.message}")
    }
}
```
