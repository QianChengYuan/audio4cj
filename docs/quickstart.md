# 快速上手

## 一、环境要求

| 项 | 要求 |
|---|---|
| 仓颉 SDK | **1.1.0 或更高**。`cjpm.toml` 的 `cjc-version = "1.1.0"` 是**最低支持版本**；CI 与本仓库测试即按该**最低版本**验证（1.2.0 亦可，实测性能更好） |
| 构建工具 | `cjpm`（随 SDK 提供） |
| 平台 | 任意（纯仓颉实现，没有平台相关的 C 产物需要预置） |

> **没有任何 C 依赖，也没有构建顺序要求**
>
> - **WAV、FLAC、MP3、Ogg 封装的 FLAC 与 Ogg Vorbis** 都是纯仓颉实现，**不需要** C 库；
> - **MP3 曾是最后一个依赖 C 库的格式**（一度被移出过解码范围），现在由本库自己的
>   解码内核（`src/format/mp3_*.cj`）承担 —— 解码侧现在**零 C 依赖**；
> - 因此 `cjpm build` / `cjpm check` / `cjpm test` 都不需要 C 编译器，
>   且 **`check` 与 `build` 的先后随意**。
>
> （此前版本要求"先 `cjpm build` 再 `cjpm check`"：`[ffi.c]` 会在配置解析阶段校验
> 静态库是否存在，而它不触发构建脚本，否则报 `can not find the library '第三方库'`。
> C 依赖整体移除后该机制连同这条约束一起消失。）

## 二、引入本项目

audio4cj 是一个 `static` 类型的 cjpm 库工程。**三种引入方式**，按可用性排序：

| 方式 | 写法 | 适用场景 |
|---|---|---|
| ① **中心仓（推荐）** | `audio4cj = "0.3.3"` | **已上架**（首版 2026-10-22，0.3.3 于 2026-12-02）；以[制品页](https://pkg.cangjie-lang.cn/)给出的版本号为准，可直接 `cjpm build` |
| ② Git 引用 | `audio4cj = { git = "https://gitcode.com/yuan_1992/audio4cj", branch = "main" }` | 需要**最新源码**或某个**尚未发版**的提交（或中心仓暂不可达）时；也可换成 `commitId = "..."` 固定提交 |
| ③ 本地路径引用 | `audio4cj = { path = "../audio4cj" }` | 本机开发与测试（源码就在本地） |

```toml
# 方式 ①：中心仓（推荐）
# 你的工程 cjpm.toml
[dependencies]
audio4cj = "0.3.3"
```

```toml
# 方式 ②：Git 引用（需要最新源码 / 未发布提交时）
[dependencies]
audio4cj = { git = "https://gitcode.com/yuan_1992/audio4cj", branch = "main" }
```

```toml
# 方式 ③：本地路径引用（本机开发 / 测试）
[dependencies]
audio4cj = { path = "../audio4cj" }
```

> 三种方式**都没有额外前置条件** —— 本库是纯仓颉实现，**不依赖任何 C 库，
> 也没有需要预置的二进制产物**，用 SDK 自带的 `cjpm` 即可直接 `cjpm build`
> （`check` 与 `build` 先后随意）。
>
> 中心仓当前上架 **0.3.3**；**本仓库当前源码版本以 `cjpm.toml` 的 `version` 为准**
> （比中心仓新的修复需走 ② Git 引用）。此处不复述版本号，避免与 `cjpm.toml` 漂移。

随后显式导入所需类型（**根包不做聚合导出**，每个类型都要单独 `import`）：

```cangjie
import audio4cj.facade.AudioFile          // 主入口
import audio4cj.core.AudioInfo
import audio4cj.pcm.AudioBuffer
import audio4cj.meta.Tag
import audio4cj.stream.FrameStream
import audio4cj.core.Audio4CjException
```

## 三、构建与测试

```bash
cjpm build          # 构建
cjpm test           # 运行单元测试（源码仓库内为全量；制品包内为纯内存子集，见下方说明）
cjpm test --filter "Wav*.*"       # 只跑 WAV 相关用例
cjpm test --parallel 4            # 并行执行
cjpm clean          # 清理构建产物
```

**没有任何 C 构建步骤。** 解码全部为纯仓颉实现，`cjpm build` / `cjpm test` 只编译仓颉代码。

> 测试套件**不依赖任何外部工具**，也不需要联网。
> ⚠ 制品包只交付**产品代码、公开文档、许可证，以及一组纯内存用例**（**18 个纯内存测试文件**：
> 不读 `testdata/` 语料、不写任何文件；当前清单见 `cjpm.toml` 的 `include` 白名单）——
> 解包后 `cjpm test` 即可跑通，**不要求工作目录可写**。**`testdata/` 语料不随包**
> （它是二进制，`cjpm bundle` 本就不打包），依赖语料与会写盘的用例都留在源码仓库。
>
> 想跑含真实语料与外部基准比对的**全量用例**，请从**源码仓库**获取（`testdata/` 已入库；
> 2026-12-04 实测 402 / 402 通过，`SKIPPED = 0`，SDK 1.2.0）。
> 依赖清单与审计流程见 [LICENSES.md](../LICENSES.md)。

## 四、快速上手示例

> 以下示例对 **WAV / FLAC / MP3 / Ogg 封装的 FLAC / Ogg Vorbis** 均适用 —— 五者共用同一套 `AudioFile` API。
> 唯一需留意的是 `bitDepth` 的语义差异：**MP3 与 Vorbis 恒为 `32`**（表示输出为 float32，
> 而非 32 位整数 PCM），详见 [`AudioInfo`](api/core.md)。

### 示例 1：读取音频信息

```cangjie
import audio4cj.facade.AudioFile

main() {
    try (f = AudioFile.open("./demo.wav")) {
        let info = f.info()
        println("采样率: ${info.sampleRate} Hz")
        println("声道数: ${info.channels}")
        println("位深  : ${info.bitDepth} bit")
        println("时长  : ${info.durationMs} ms")
        println("总帧数: ${info.totalFrames}")
    }
}
```

`try (f = ...) { }` 是 `try-with-resources`：离开作用域时自动调用 `f.close()`，无需手写释放，异常路径也不会泄漏。

### 示例 2：流式读取（推荐用法）

处理长音频时用 `stream()` 分块消费，内存占用与音频总时长**无关**：

```cangjie
import audio4cj.facade.AudioFile

main() {
    try (f = AudioFile.open("./long.wav")) {
        let stream = f.stream()
        var totalFrames: Int64 = 0

        while (let Some(chunk) <- stream.next()) {
            totalFrames += chunk.frameCount
            // chunk.samples 是本块的 f32 交错样本，可直接消费或写出
        }

        println("共读取 ${totalFrames} 帧")
    }
}
```

`next()` 返回 `None` 表示**正常读完**（不是错误）。若需中途取消，调用 `stream.cancel()`，循环会在下一次检查时退出（协作式取消）。

### 示例 3：全量读取（便捷用法，注意内存）

```cangjie
import audio4cj.facade.AudioFile

main() {
    try (f = AudioFile.open("./short.wav")) {
        // maxFrames 是安全上限，超出会抛异常
        let buf = f.readAll(maxFrames: 1_000_000)

        println("帧数: ${buf.frameCount}，样本数: ${buf.sampleCount}")
        if (buf.sampleCount > 0) {
            println("首个样本: ${buf.samples[0]}")
        }
    }
}
```

> ⚠️ `readAll()` 会把整段音频载入内存。f32 交错下 **44.1 kHz 立体声 1 小时约 1.27 GB**。长音频请改用示例 2。

### 示例 4：按时间寻址

```cangjie
import audio4cj.facade.AudioFile

main() {
    try (f = AudioFile.open("./demo.wav")) {
        // 跳转到 500 ms 处，返回值是「实际落点」而非请求值
        let actualMs = f.seekTo(500)
        println("实际落点: ${actualMs} ms")

        // 从落点开始读取 100 帧
        let buf = f.readFrames(100)
        println("读到 ${buf.frameCount} 帧")
    }
}
```

### 示例 5：读取标签

```cangjie
import audio4cj.facade.AudioFile

main() {
    try (f = AudioFile.open("./demo.wav")) {
        let tag = f.metadata()

        if (tag.hasNoStandardFields()) {
            println("该文件没有标准标签字段")
        } else {
            let title = tag.title ?? "(无)"
            let artist = tag.artist ?? "(无)"
            println("标题: ${title}")
            println("艺术家: ${artist}")
        }
    }
}
```

> `metadata()` **绝不返回 `None`**。文件没有标签时，返回的是一个各字段为 `None` 的**空 `Tag`**，用 `hasNoStandardFields()` 判断即可。

### 示例 6：只读标签（不需要解码能力）

**尚无解码实现**的格式（如 OGG/Opus、MP4），也能用 `readTags` 读出标签：

```cangjie
import audio4cj.facade.AudioFile

main() {
    let tag = AudioFile.readTags("./song.ogg")      // 不需要 open()，也不要求可解码

    let title = tag.title ?? "(无标题)"
    let artist = tag.artist ?? "(无艺术家)"
    println("标题: ${title}")
    println("艺术家: ${artist}")

    // 冷门字段在 extra 中（键为原始帧 ID / 评论键名）
    for ((k, v) in tag.extra) {
        println("  ${k} = ${v}")
    }
}
```

支持 **MP3**（ID3v2 + APEv2 + ID3v1 合并）、**FLAC**（Vorbis comment）、**WAV**（LIST/INFO）、
**OGG**（Vorbis comment，含 Opus 的 `OpusTags` 与 FLAC-in-Ogg）、**MP4**（`ilst` 原子）。
**无法识别**的容器（如 APE / WavPack）会抛 `FormatNotSupportedException`；
容器可识别但无标签（如 Speex 的注释头尚未覆盖）则返回**空 `Tag`**，不抛异常。

### 示例 7：写入标签（v0.2.0 新增）

**MP3 与 FLAC** 支持 `writeTags`（安全子集）：只写标准字段，音频数据逐位保留，原子落盘：

```cangjie
import audio4cj.facade.AudioFile
import audio4cj.meta.Tag

main() {
    let tag = Tag()
    tag.title = "新歌名"
    tag.artist = "新歌手"
    tag.track = 3
    tag.trackTotal = 12

    AudioFile.writeTags("./song.mp3", tag)    // 原生 FLAC 同样支持
}
```

写入后 `readTags(path)` 可读回一致的字段；连续写两次，第二次的值完整替换第一次。
`extra` 兜底字段不回写；WAV / OGG / MP4 的写入暂不支持。

### 示例 8：异步流式读取（解码与消费并行）

`FrameStream` 是同步拉取——**调用 `next()` 时才解码**。如果消费侧较慢（写磁盘、重采样、推送设备），解码与消费就在互相等待。`AsyncFrameStream` 让解码在后台线程进行，用**有界队列**把数据交给消费线程，两侧并行；队列满时后台线程自动停下，这就是**背压**，内存占用由队列容量封顶。

```cangjie
import audio4cj.facade.AudioFile
import audio4cj.stream.AsyncFrameStream

main() {
    try (f = AudioFile.open("./long.flac")) {
        // queueCapacity 是「允许后台超前解码多少块」，也就是内存上限
        try (s = AsyncFrameStream.start(f.stream(), queueCapacity: 4)) {
            while (let Some(chunk) <- s.next()) {
                // 这里的耗时处理与后台解码是并行的
                println("块: ${chunk.frameCount} 帧")
            }
        }
    }
}
```

> 每块最多 16384 帧，立体声下约 128 KiB。因此 `queueCapacity: 4` 的内存上限约 0.5 MB，
> **与音频总时长无关**。`close()` 会等待后台线程真正退出（不汇合会导致解码被静默截断）。

### 示例 9：从 OGG / MP4 读标签（不需要能解码）

`readTags()` **不要求容器可解码**。Ogg/Opus、MP4 这些尚不能解码的容器也能读出标签 —— 因为它们与可解码格式共用同一套解析器（Vorbis comment / `ilst` 原子）。Ogg/Vorbis 现已可解码，但同样可以只读标签。

```cangjie
import audio4cj.facade.AudioFile

main() {
    // Ogg/Opus 当前不能解码，但标签可读
    let ogg = AudioFile.readTags("./song.opus")
    let oggTitle = ogg.title ?? "(无)"
    println("OGG 标题: ${oggTitle}")

    // MP4 / M4A：读 ilst 原子（moov 在文件头或文件尾都能定位）
    let mp4 = AudioFile.readTags("./song.m4a")
    let mp4Title = mp4.title ?? "(无)"
    println("M4A 标题: ${mp4Title}")

    // 封面：所有体系都映射到同一对字段
    //   ID3v2 的 APIC、MP4 的 covr、FLAC 的 PICTURE 块、
    //   Vorbis comment 的 METADATA_BLOCK_PICTURE（base64，原生 FLAC 与 Ogg 均适用）
    if (let Some(art) <- mp4.coverArt) {
        let mime = mp4.coverMime ?? "未知"
        println("封面: ${art.size} 字节（${mime}）")
    }
}
```

> **容器可识别但读不出标签时会怎样？** 返回**空 `Tag`**，不抛异常（契约 1）。
> 只有**无法识别**的容器、或**结构损坏到无法继续**才会抛异常。
> 例如 Speex 的注释机制尚未覆盖，读它得到的就是空 `Tag` 而非报错。

### 示例 10：编码 FLAC / 打包 WAV（v0.2.0 支持 24 位）

```cangjie
import audio4cj.encode.flacBytes
import audio4cj.facade.AudioFile
import audio4cj.pcm.wavBytes
import std.fs.*

main() {
    try (f = AudioFile.open("./in.wav")) {
        let pcm = f.readAll()
        File.writeTo(Path("./out16.flac"), flacBytes(pcm))                       // 16 位
        File.writeTo(Path("./out24.flac"), flacBytes(pcm, bitsPerSample: 24))    // 24 位
        File.writeTo(Path("./out.wav"), wavBytes(pcm))                           // 16 位 WAV
    }
}
```

> `flacBytes` 支持 16 / 24 位，`wavBytes` 支持 8 / 16 / 24 / 32 位；两者都沿用输入
> `AudioBuffer` 的采样率与声道数，**不做重采样**。压缩率与已知边界见 [api/encode.md](api/encode.md)。

### 示例 11：PCM 电平分析与峰值包络（v0.2.0）

```cangjie
import audio4cj.facade.AudioFile
import audio4cj.pcm.{analyzeBuffer, peakEnvelope}

main() {
    try (f = AudioFile.open("./song.flac")) {
        let pcm = f.readAll(maxFrames: 1_000_000)

        let st = analyzeBuffer(pcm)
        println("peak=${st.peak}, RMS=${st.rms}, LUFS=${st.lufs}")

        // 把整段音频压成 100 个峰值点，可直接用于 UI 波形
        let env = peakEnvelope(pcm, 100)
        println("包络点: ${env.size}")
    }
}
```

> LUFS 采用 K 加权瞬时响度的**未加权简化口径**，适合波形概览与窄带测试信号；
> 广播级计量需外接专业库。完整口径见 [api/pcm.md](api/pcm.md)。

## 五、异常处理范式

全部库内异常都继承自 `Audio4CjException`，可以用单条 `catch` 兜住：

```cangjie
import audio4cj.facade.AudioFile
import audio4cj.core.Audio4CjException
import audio4cj.core.FormatNotSupportedException
import audio4cj.core.CorruptedFileException

main() {
    try (f = AudioFile.open("./maybe.flac")) {
        println(f.info().sampleRate)
    } catch (e: FormatNotSupportedException) {
        println("格式不支持: ${e.message}")
    } catch (e: CorruptedFileException) {
        println("文件已损坏: ${e.message}")
    } catch (e: Audio4CjException) {
        println("audio4cj 错误: ${e.message}")
    }
}
```

`catch` 按书写顺序匹配，**子类要写在父类之前**（否则父类会遮蔽子类）。

若同时使用 `try-with-resources`，资源会在 `catch` 执行**之前**关闭。

## 六、限制与注意事项

1. **当前可解码 WAV / FLAC / MP3 / Ogg 封装的 FLAC / Ogg Vorbis**。OGG/Opus、AAC 等虽能被探测层识别，但 `AudioFile.open()` 会抛 `FormatNotSupportedException`。仅需读取标签时请用 `AudioFile.readTags()`（支持 MP3 / FLAC / WAV / OGG / MP4，不要求可解码）。
2. **Vorbis 当前只实现 floor 1**。遇到 floor 0 的流会抛 `FormatNotSupportedException`，不会静默输出错误音频；Opus / Speex 仍不支持解码。
3. **32 位浮点 WAV 支持，64 位浮点不支持**。`isSupportedPcmFormat(32, isFloatFormat: true)` 返回 `true`、`(64, true)` 返回 `false`。浮点载荷按位重解释、**不做 [-1, 1] 钳位**（越界值原样输出）。
4. **`AudioFile` 不跨线程共享**。多文件并行处理请为每个文件创建独立实例。
5. **库不隐式统一采样率**。输出统一为 f32 交错，但采样率沿用源文件；需要混音/拼接不同采样率的音频时显式调用 `audio4cj.pcm.resample`（v0.3.4 起提供）。
6. **`None` 不代表错误**。它只表示「该字段不存在」或「流已结束」；错误一律以异常形式抛出。
