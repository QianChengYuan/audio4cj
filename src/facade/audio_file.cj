package audio4cj.facade

import audio4cj.core.*
import audio4cj.meta.*
import audio4cj.pcm.{AudioBuffer, WavStreamWriter}
import audio4cj.stream.FrameStream
import audio4cj.probe.*
import audio4cj.format.*
import audio4cj.codec.*
import std.collection.*
import std.env.*
import std.fs.*
import std.sync.*
import std.time.*

/* ============================================================================
 * AudioFile —— 开发文档 §4.4
 *
 * 对外唯一入口。实现 Resource 接口以支持 try-with-resources 自动释放：
 *
 *     try (f = AudioFile.open("song.wav")) {
 *         let info = f.info()
 *         let s = f.stream()
 *         while (let Some(chunk) <- s.next()) { ... }
 *     }
 *
 * 禁止依赖终结器（~init）兜底释放：
 *   终结器触发时机不确定、可能在任意线程运行、抛异常属未定义行为、
 *   带终结器的类不能是 open，且构造失败的对象的终结器不会执行。
 *
 * 并发约定：本类**非线程安全**（reader 持有可变游标）。
 *   多文件并行处理请为每个文件创建独立实例（§4.7）。
 *
 * 当前可解码范围（与 probe 层的 supported 字段保持一致）：
 *   WAV、**FLAC**、**Ogg 封装的 FLAC**、**MP3**、**Ogg Vorbis** ——
 *   五者均为**纯仓颉实现**。
 *
 * 【MP3 已回到解码范围（纯仓颉内核）】它曾是唯一依赖 C 库的格式，因而被移出
 *   过一版；如今由本库自己的解码内核（format/mp3_decode.cj）承担，
 *   与 WAV / FLAC 一样**不引入任何 C 依赖**。其标签读取一直可用（见 readTags）。
 * ========================================================================== */
public class AudioFile <: Resource {
    private var _closed: Bool = false

    private let _path: String
    private let _reader: ?FormatReader
    private let _decoder: ?Decoder

    /// 探测结果固化下来的格式描述（见 `format()`）。
    private let _format: FormatInfo

    /// 轨道信息**快照**（见 `tracks()`）。
    private let _tracks: Array<Track>

    /// 无后端构造：M1 契约测试使用（数据方法会抛"未绑定解码后端"）。
    protected init(path: String) {
        this._path = path
        this._reader = None
        this._decoder = None
        this._format = FormatInfo("unknown", "", "unknown", "application/octet-stream")
        this._tracks = Array<Track>(0, repeat: Track(0, "", 0, 0))
    }

    /// 绑定后端的构造，由 open() 在探测成功后调用。
    ///
    /// `formatInfo` 由探测结果固化成值类型；`tracks` 在此**快照**一份 ——
    /// reader 一旦关闭就无法再查询，而格式信息在文件关闭后仍应可读。
    protected init(path: String, reader: FormatReader, decoder: Decoder, formatInfo: FormatInfo) {
        this._path = path
        this._reader = reader
        this._decoder = decoder
        this._format = formatInfo
        this._tracks = reader.tracks()
    }

    /// 打开音频文件：魔数探测 → 选择实现 → 绑定后端。
    ///
    /// 错误语义（§4.1）：
    ///   文件不存在 / 无权限 -> std.fs 的 FSException（IOException 子类）
    ///   格式不支持          -> FormatNotSupportedException
    ///   结构损坏            -> CorruptedFileException
    public static func open(path: String): AudioFile {
        let probe = detectFile(path)

        // MP4 的解码支持由轨道内的编码决定（ALAC 可解、AAC 不可解），探测层不拦。
        if (!probe.supported && probe.container != "mp4") {
            // 尚不能解码，但**标签是可读的**（见 readTags）。只回一句"不支持"
            // 会让使用者以为整个文件都用不了。
            throw FormatNotSupportedException(
                "不支持的音频格式：${formatLabel(probe)}（${probe.mimeType}）。" +
                    "当前可解码 WAV / AIFF / AIFC / FLAC / MP3，Ogg 封装的 FLAC / Vorbis，以及 MP4 内的 ALAC / MP3（按轨道编码判定）；" +
                    "其余容器可能仍可用 AudioFile.readTags 读取标签。")
        }

        // 把探测结果固化成值类型，随 AudioFile 一起保留 ——
        // 否则这份判定只用来选实现，使用者永远看不到它。
        let formatInfo = formatInfoOf(probe)

        // MP4 的解码支持取决于**轨道内的编码**（ALAC 可解、AAC 不可解），
        // 探测层只看容器无法判断，因此这里先交给 MP4 装配函数，由它按
        // 采样条目的实际编码决定是解码还是抛出"编码级"的不支持错误。
        if (probe.container == "mp4") {
            return openMp4(path)
        }

        match (probe.container) {
            case "wav" => assembleWav(WavFormatReader(path), path, formatInfo)
            case "aiff" =>
                assembleAiff(AiffFormatReader(path), path, FormatInfo("aiff", "pcm", "aiff/pcm", "audio/aiff"))
            case "aifc" =>
                assembleAiff(AiffFormatReader(path), path, FormatInfo("aifc", "pcm", "aifc/pcm", "audio/aiff"))
            case "flac" => openFlac(path, formatInfo, false)
            case "mp3" => openMp3(path, formatInfo)
            case "ogg" =>
                // 容器级与编码级两道关卡分开：supported 只说明整体可解，
                // 这里再按子编码选实现，避免将来 supported 判定被改动后
                // 静默把 Vorbis 喂给 FLAC 读取器（或反之）。
                if (probe.codec == "flac") {
                    openFlac(path, formatInfo, true)
                } else if (probe.codec == "vorbis") {
                    assembleVorbis(VorbisFormatReader(path), path, formatInfo)
                } else {
                    throw FormatNotSupportedException("Ogg 容器内的 ${probe.codec} 编码尚无解码实现（${path}）")
                }
            case _ => throw FormatNotSupportedException("容器 ${formatLabel(probe)} 尚无对应实现（${path}）")
        }
    }

    /// 从内存字节打开音频（v0.1.6；v0.2.0 起全部容器免落盘直通）。
    ///
    /// 实现（ByteSource 泛化，审查改进方向 3.1）：探测头部后构造
    /// `MemoryByteSource` 直接喂给读取器，**全程不触碰文件系统**：
    ///   - MP3 / WAV：内存源 + 内存直装（v0.2.0 上半程落地）；
    ///   - FLAC：内核在元数据扫描时顺带缓存标签块，`metadata()` 零 I/O，
    ///     标签读取不再依赖文件路径；
    ///   - Ogg-FLAC：页重组对源的要求本就只有顺序读 + reopen，换成内存源即可。
    ///
    /// 内存源**持有调用方数组不拷贝**（MemoryByteSource 的契约），故 openBytes
    /// 的内存占用 ≈ 传入数组 + 解码窗口（有界、与时长无关），无隐藏的翻倍。
    public static func openBytes(bytes: Array<UInt8>): AudioFile {
        let headLen = if (bytes.size < PROBE_HEAD_SIZE) {
            bytes.size
        } else {
            PROBE_HEAD_SIZE
        }
        let probe = detectBytes(bytes[0..headLen])
        if (!probe.supported && probe.container != "mp4") {
            throw FormatNotSupportedException(
                "不支持的音频格式：${formatLabel(probe)}（${probe.mimeType}）。" +
                    "当前可解码 WAV / AIFF / AIFC / FLAC / MP3、Ogg 封装的 FLAC / Vorbis，以及 MP4 内的 ALAC / MP3（按轨道编码判定）；" +
                    "其余容器可能仍可用 AudioFile.readTags 读取标签。")
        }

        match (probe.container) {
            case "mp3" =>
                // 免落盘直通：内存源装配（错误信息用标识性路径名）
                assembleMp3(Mp3FormatReader(MemoryByteSource(bytes), "<memory:mp3>"), "<memory:mp3>",
                formatInfoOf(probe))
            case "wav" => assembleWav(WavFormatReader(MemoryByteSource(bytes), "<memory:wav>"), "<memory:wav>",
                formatInfoOf(probe))
            case "aiff" =>
                assembleAiff(AiffFormatReader(MemoryByteSource(bytes), "<memory:aiff>"), "<memory:aiff>",
                    FormatInfo("aiff", "pcm", "aiff/pcm", "audio/aiff"))
            case "aifc" =>
                assembleAiff(AiffFormatReader(MemoryByteSource(bytes), "<memory:aifc>"), "<memory:aifc>",
                    FormatInfo("aifc", "pcm", "aifc/pcm", "audio/aiff"))
            case "flac" => openFlac(MemoryByteSource(bytes), "<memory:flac>", formatInfoOf(probe))
            case "mp4" =>
                // MP4 的可解性取决于轨道编码：ALAC 与 MP3 有实现，AAC/其他报编码名。
                let mp4Codec = mp4TrackCodecOfBytes(bytes)
                if (mp4Codec == "alac") {
                    assembleMp4(
                        Mp4AlacFormatReader(MemoryByteSource(bytes), "<memory:mp4>"),
                        "<memory:mp4>",
                        FormatInfo("mp4", "alac", "mp4/alac", "audio/mp4")
                    )
                } else if (mp4Codec == "mp3") {
                    openMp4Mp3(
                        Mp4Mp3FormatReader(MemoryByteSource(bytes), "<memory:mp4>"),
                        "<memory:mp4>",
                        FormatInfo("mp4", "mp3", "mp4/mp3", "audio/mp4")
                    )
                } else {
                    throw FormatNotSupportedException(
                        "MP4 内音频编码为 ${mp4Codec}，本库目前可解 ALAC 与 MP3" +
                            "（AAC/其他编码尚未实现）：<memory:mp4>")
                }
            case "ogg" =>
                // 与 open() 同理：容器级与编码级两道关卡分开（见 open 的注释）。
                // FLAC 需要 OggFlacByteSource 把页体接成连续字节流；Vorbis 则由
                // 自己的 reader 按 packet 重组，直接拿内存源即可。
                if (probe.codec == "flac") {
                    openFlac(OggFlacByteSource(MemoryByteSource(bytes), "<memory:ogg>"), "<memory:ogg>",
                        formatInfoOf(probe))
                } else if (probe.codec == "vorbis") {
                    assembleVorbis(VorbisFormatReader(MemoryByteSource(bytes), "<memory:ogg/vorbis>"),
                        "<memory:ogg/vorbis>", formatInfoOf(probe))
                } else {
                    throw FormatNotSupportedException("Ogg 容器内的 ${probe.codec} 编码尚无解码实现（<memory:ogg>）")
                }
            case _ => throw FormatNotSupportedException("容器 ${formatLabel(probe)} 尚无对应实现（<memory>）")
        }
    }

    /// 从自定义数据源打开音频（0.3.4）。
    ///
    /// 【典型用法】网络流、数据库大字段、加密文件、自定义容器：实现
    /// `audio4cj.format.AudioSource` 后交给本函数，既**不需要整体读进内存**，
    /// 也不需要先落盘。
    ///
    /// 【所有权】成功后由 `AudioFile` 接管该源（`close()` 或 `readAll()` 读完
    /// 会调用 `source.close()`）；**打开失败时本函数会先关闭源再抛出**。
    ///
    /// 【来源标识】异常信息里的来源名固定为 `<source>`（与 `openBytes` 的
    /// `<memory>` 同口径），便于识别"不是磁盘文件"。
    public static func openSource(source: AudioSource): AudioFile {
        let totalLen = source.length()
        source.seek(0, 0)
        let headLen = if (totalLen < PROBE_HEAD_SIZE) {
            totalLen
        } else {
            PROBE_HEAD_SIZE
        }
        let head = Array<UInt8>(headLen, repeat: 0)
        var got: Int64 = 0
        while (got < headLen) {
            let r = source.read(head, got, headLen - got)
            if (r <= 0) {
                break
            }
            got += r
        }
        let probe = detectBytes(head[0..got])
        if (!probe.supported) {
            source.close()
            throw FormatNotSupportedException(
                "不支持的音频格式：${formatLabel(probe)}（${probe.mimeType}）。" +
                    "当前可解码 WAV / AIFF / AIFC / FLAC / MP3，Ogg 封装的 FLAC / Vorbis，以及 MP4 内的 ALAC / MP3（按轨道编码判定）；" +
                    "其余容器可能仍可用 AudioFile.readTags 读取标签。")
        }

        let label = "<source>"
        try {
            match (probe.container) {
                case "mp3" => assembleMp3(Mp3FormatReader(ExternalByteSource(source, label), label), label,
                    formatInfoOf(probe))
                case "wav" => assembleWav(WavFormatReader(ExternalByteSource(source, label), label), label,
                    formatInfoOf(probe))
                case "aiff" =>
                    assembleAiff(AiffFormatReader(ExternalByteSource(source, label), label), label,
                        FormatInfo("aiff", "pcm", "aiff/pcm", "audio/aiff"))
                case "aifc" =>
                    assembleAiff(AiffFormatReader(ExternalByteSource(source, label), label), label,
                        FormatInfo("aifc", "pcm", "aifc/pcm", "audio/aiff"))
                case "flac" => openFlac(ExternalByteSource(source, label), label, formatInfoOf(probe))
                case "ogg" =>
                    if (probe.codec == "flac") {
                        openFlac(OggFlacByteSource(ExternalByteSource(source, label), label), label,
                            formatInfoOf(probe))
                    } else if (probe.codec == "vorbis") {
                        assembleVorbis(VorbisFormatReader(ExternalByteSource(source, label), label), label,
                            formatInfoOf(probe))
                    } else {
                        throw FormatNotSupportedException("Ogg 容器内的 ${probe.codec} 编码尚无解码实现（${label}）")
                    }
                case _ => throw FormatNotSupportedException("容器 ${formatLabel(probe)} 尚无对应实现（${label}）")
            }
        } catch (e: Exception) {
            // 装配失败时 reader 可能还没接管源：由本函数兜底关闭，避免泄漏。
            try {
                source.close()
            } catch (e2: Exception) {
                ()
            }
            throw e
        }
    }

    /// 打开一个 WAV 流式写入器（边解码边落盘，不要求整段 PCM 在内存）。
    ///
    /// WAV 的 32 位长度字段把单文件卡在约 4 GiB；需要录制更长内容时传
    /// `rf64: true`，写入器会用 RF64（`ds64`）格式，本库的读取器同样支持。
    /// 未传 `rf64` 而数据超限时 `write` 会抛异常，不会静默写出损坏文件。
    ///
    /// 参数：
    /// - `bitsPerSample`：8 / 16 / 24 / 32 整型；配 `floatFormat: true` 写 32 位浮点。
    /// - `rf64`：`true` 时直接使用 RF64 头。
    public static func openRecorder(
        path: String,
        sampleRate: Int64,
        channels: Int64,
        bitsPerSample!: Int64 = 16,
        floatFormat!: Bool = false,
        rf64!: Bool = false
    ): WavStreamWriter {
        WavStreamWriter(path, sampleRate, channels, bitsPerSample: bitsPerSample,
            floatFormat: floatFormat, rf64: rf64)
    }

    /// 以 FLAC 读取器 + 解码器装配 `AudioFile`。
    ///
    /// 原生 FLAC 与 **Ogg 封装的 FLAC 共用这一条装配路径**，内核也是同一个
    /// （纯仓颉）—— 容器差异在更下层，由**字节源**承担（见 flac.cj 的类头说明）。
    /// `oggWrapped` 就是从这里传下去的：它只决定"字节流是不是 Ogg 重建出来的"。
    /// 本函数的两个调用点各自处在 "flac" 与 "ogg" 分支里，容器是已知事实，
    /// 无需让下层的读取器再识别一次。
    private static func openFlac(path: String, formatInfo: FormatInfo, oggWrapped: Bool): AudioFile {
        let reader = FlacFormatReader(path, oggWrapped)
        flacAudioFile(reader, path, formatInfo)
    }

    /// FLAC 装配的内存直通入口：调用方提供字节源（openBytes 用 MemoryByteSource）。
    /// 容器差异已由字节源本身确定，无需再传 `oggWrapped`。
    private static func openFlac(source: ByteSource, path: String, formatInfo: FormatInfo): AudioFile {
        let reader = FlacFormatReader(source, path)
        flacAudioFile(reader, path, formatInfo)
    }

    /// FLAC 装配的共享主体：读取器 + 解码器 + 格式快照。
    ///
    /// 【失败保护】reader 此处已成功构造（持有底层文件句柄）—— 若后续
    /// 解码器构造或 AudioFile 绑定（含 tracks() 快照）抛异常，必须先关
    /// reader 再上抛，否则句柄无人关闭（历史缺陷：装配链无失败保护）。
    /// 各读取器自身的构造失败路径已自行处理（先 close 再 throw）。
    private static func flacAudioFile(reader: FlacFormatReader, path: String, formatInfo: FormatInfo): AudioFile {
        try {
            let decoder = FlacPcmDecoder(
                reader.sampleRate(),
                reader.channels(),
                reader.bitsPerSample(),
                reader.totalFrames()
            )
            AudioFile(path, reader, decoder, formatInfo)
        } catch (e: Exception) {
            reader.close()
            throw e
        }
    }

    /// 以 MP4 读取器装配 `AudioFile`。
    ///
    /// "MP4 是否可解"取决于轨道内的编码：ALAC 与 MP3 可解，AAC/未知编码不行。
    /// 编码判定在读取器构造里完成（解析 stsd 后按编码决定），这里只按编码
    /// 选择装配路径；不支持的编码会以带具体编码名的 FormatNotSupportedException 抛出。
    private static func openMp4(path: String): AudioFile {
        let codec = mp4TrackCodec(path)
        if (codec == "alac") {
            return assembleMp4(Mp4AlacFormatReader(path), path, FormatInfo("mp4", "alac", "mp4/alac", "audio/mp4"))
        } else if (codec == "mp3") {
            return openMp4Mp3(Mp4Mp3FormatReader(path), path, FormatInfo("mp4", "mp3", "mp4/mp3", "audio/mp4"))
        }
        throw FormatNotSupportedException(
            "MP4 内音频编码为 ${codec}，本库目前可解 ALAC 与 MP3（AAC/其他编码尚未实现）：${path}"
        )
    }

    /// 以 MP4 内 MP3 读取器 + MP3 解码内核装配 `AudioFile`。
    ///
    /// MP4 的 MP3 轨道在采样表里逐帧存放，`Mp4Mp3FormatReader` 会先把采样表
    /// 接成连续 MPEG 流再复用既有 MP3 解码路径，因此这里的装配与普通 MP3 同构。
    private static func openMp4Mp3(reader: Mp4Mp3FormatReader, path: String, formatInfo: FormatInfo): AudioFile {
        try {
            let decoder = Mp3PcmDecoder(
                reader.sampleRate(),
                reader.channels(),
                reader.totalFrames()
            )
            AudioFile(path, reader, decoder, formatInfo)
        } catch (e: Exception) {
            reader.close()
            throw e
        }
    }

    /// 装配 MP4/ALAC 门面；装配链后半段抛异常时先关 reader。
    private static func assembleMp4(reader: Mp4AlacFormatReader, path: String, formatInfo: FormatInfo): AudioFile {
        try {
            let info = reader.info()
            let decoder = AlacPcmDecoder(
                info.sampleRate,
                info.channels,
                info.bitDepth,
                info.totalFrames
            )
            AudioFile(path, reader, decoder, formatInfo)
        } catch (e: Exception) {
            reader.close()
            throw e
        }
    }

    /// 以 MP3 读取器 + 解码器装配 `AudioFile`。
    ///
    /// 与 FLAC 装配同构：读取器（demuxer）持有纯仓颉解码内核与读取进度，
    /// 解码器只做 f32 字节的视角转换。MP3 的位深恒为 32（表示 float32，
    /// 而非 32 位整数 PCM），由 `Mp3PcmDecoder.codecParams` / `info()` 报告。
    private static func openMp3(path: String, formatInfo: FormatInfo): AudioFile {
        assembleMp3(Mp3FormatReader(path), path, formatInfo)
    }

    /// MP3 装配的共享主体：open 走文件源，openBytes 走内存源（路径仅作标识）。
    private static func assembleMp3(reader: Mp3FormatReader, path: String, formatInfo: FormatInfo): AudioFile {
        // 失败保护同 flacAudioFile（装配链后半段抛异常时先关 reader）。
        try {
            let decoder = Mp3PcmDecoder(
                reader.sampleRate(),
                reader.channels(),
                reader.totalFrames()
            )
            AudioFile(path, reader, decoder, formatInfo)
        } catch (e: Exception) {
            reader.close()
            throw e
        }
    }

    /// WAV 装配的共享主体（分工同 MP3）。
    /// AIFF / AIFC 装配：读取器已把载荷规范化为「小端 + 8 位无符号」，
    /// 因此可直接复用 WavPcmDecoder 的位深/浮点转换。
    private static func assembleAiff(reader: AiffFormatReader, path: String, formatInfo: FormatInfo): AudioFile {
        try {
            let decoder = WavPcmDecoder(
                reader.bitsPerSample(),
                reader.channels(),
                reader.sampleRate(),
                reader.isFloatFormat()
            )
            AudioFile(path, reader, decoder, formatInfo)
        } catch (e: Exception) {
            reader.close()
            throw e
        }
    }

    private static func assembleWav(reader: WavFormatReader, path: String, formatInfo: FormatInfo): AudioFile {
        // 失败保护同 flacAudioFile（装配链后半段抛异常时先关 reader）。
        try {
            let decoder = WavPcmDecoder(
                reader.bitsPerSample(),
                reader.channels(),
                reader.sampleRate(),
                reader.isFloatFormat()
            )
            AudioFile(path, reader, decoder, formatInfo)
        } catch (e: Exception) {
            reader.close()
            throw e
        }
    }

    /// Vorbis 装配的共享主体：open 走文件源，openBytes 走内存源。
    ///
    /// 位深固定为 32（表示 float32 PCM，不是 32 位整数）：Vorbis 解码内核
    /// 直接产出 f32，与 MP3 一致。
    private static func assembleVorbis(reader: VorbisFormatReader, path: String, formatInfo: FormatInfo): AudioFile {
        // 失败保护同 flacAudioFile（装配链后半段抛异常时先关 reader）。
        try {
            let decoder = VorbisPcmDecoder(
                reader.sampleRate(),
                reader.channels(),
                reader.totalFrames()
            )
            AudioFile(path, reader, decoder, formatInfo)
        } catch (e: Exception) {
            reader.close()
            throw e
        }
    }

    /// 把探测结果固化成公开的值类型。
    ///
    /// `codecId` 复用 `formatLabel()` —— 异常信息里用的就是它，
    /// 两处共用同一渲染规则，不会出现"日志里写 ogg/flac、字段里写 flac"这种分叉。
    private static func formatInfoOf(probe: ProbeResult): FormatInfo {
        FormatInfo(probe.container, probe.codec, formatLabel(probe), probe.mimeType)
    }

    /// 把探测结果渲染成便于阅读的格式标签，如 "wav"、"ogg/vorbis"。
    ///
    /// 子编码已知时一并带上，这样「不支持」的信息能精确到编码级 ——
    /// 例如 Ogg 里装的是 Vorbis 还是 Opus，用户的处置完全不同。
    private static func formatLabel(probe: ProbeResult): String {
        if (probe.codec.isEmpty()) {
            probe.container
        } else {
            "${probe.container}/${probe.codec}"
        }
    }

    /// 读取标签，**不要求容器可解码**（M3 新增）。
    ///
    /// 与 `open()` 的关键区别：本方法**不校验容器的解码支持状态**，
    /// 因此 MP3、FLAC 等尚无解码实现的格式也能读出标签。
    ///
    /// 支持情况（M3）：
    ///
    ///   | 容器 | 标签来源 |
    ///   |------|----------|
    ///   | mp3  | ID3v2（文件头，优先）+ ID3v1（文件尾 128 字节），逐字段合并 |
    ///   | flac | `VORBIS_COMMENT` 元数据块 |
    ///   | wav  | `LIST/INFO` 子块 |
    ///   | ogg  | 页重组后取注释头：Vorbis / Opus 走 Vorbis comment，FLAC-in-Ogg 走元数据块链 |
    ///   | mp4  | `moov/udta/meta/ilst` 原子（`moov` 在文件头或文件尾都能定位） |
    ///
    /// 无标签时返回**空 Tag**（各字段为 None），**绝不返回 None**（§4.1 铁律 1）。
    ///
    /// 抛出：
    ///   - 文件不存在 / 无权限 → `std.fs` 的 `FSException`
    ///   - 无法识别的格式，或该容器的标签读取尚未实现 → `FormatNotSupportedException`
    ///   - 文件结构损坏（如 WAV 缺少 fmt/data chunk）→ `CorruptedFileException`
    public static func readTags(path: String): Tag {
        let probe = detectFile(path)

        match (probe.container) {
            case "mp3" => readMp3TagsFromFile(path)
            case "flac" => readFlacTagsFromFile(path)
            case "wav" => readWavTags(path)
            case "ogg" => readOggTagsFromFile(path)
            case "mp4" => readMp4TagsFromFile(path)
            case "aiff" => readAiffTagsFromFile(path)
            case "aifc" => readAiffTagsFromFile(path)
            case "unknown" => throw FormatNotSupportedException("无法识别的文件格式，无法读取标签：${path}")
            case other => throw FormatNotSupportedException("容器 ${other} 的标签读取尚未实现：${path}")
        }
    }

    /// 写入标签 —— **安全子集**（v0.2.0）：只写 MP3 的 ID3v2.3。
    ///
    /// 安全子集的边界：
    ///   - **音频帧逐位不动**：新标签（或替换旧标签）前置在文件头，
    ///     其余字节（音频帧、APEv2 / ID3v1 尾部）原样保留；
    ///   - 只输出 ID3v2.3 + UTF-16(BOM) 文本编码（兼容性最好的组合）；
    ///   - 只写 `Tag` 的**标准字段**（title/artist/album/albumArtist/year/
    ///     genre/track/trackTotal/disc/discTotal/lyrics/comment/composer/
    ///     coverArt/coverMime）；`extra` 兜底字段**不写入**（键格式在
    ///     各体系间有歧义，宁可丢弃也不写错）；
    ///   - 原子落盘：先写 `<path>.a4cj_tmp` 再换名覆盖，失败路径原文件完整。
    ///
    /// 写后 `readTags(path)` 可读回一致的字段（多值/编码细节除外）。
    ///
    /// 支持的容器与载体：
    ///   - MP3 → ID3v2.3（v0.2.0 起）
    ///   - FLAC → Vorbis comment（v0.2.0 起）
    ///   - Ogg Vorbis → Vorbis comment（0.3.4 起；只重写头部页，音频页逐位保留）
    ///   - AIFF/AIFC → `ID3 ` 块（0.3.4 起；`SSND` 音频块逐位保留）
    ///
    /// 抛出：
    ///   - 文件不存在 / 无权限 → `std.fs` 的 `FSException`
    ///   - 其余容器（含无法识别的格式）→ `FormatNotSupportedException`
    ///   - 标签序列化结果超上限 / 块链损坏 → `Audio4CjException`
    public static func writeTags(path: String, tag: Tag): Unit {
        let probe = detectFile(path)
        if (probe.container == "mp3") {
            writeMp3TagsToFile(path, tag)
        } else if (probe.container == "flac") {
            writeFlacTagsToFile(path, tag)
        } else if (probe.container == "ogg" && probe.codec == "vorbis") {
            writeOggVorbisTagsToFile(path, tag)
        } else if (probe.container == "wav") {
            writeWavInfoTagsToFile(path, tag)
        } else if (probe.container == "mp4") {
            writeMp4TagsToFile(path, tag)
        } else if (probe.container == "aiff" || probe.container == "aifc") {
            writeAiffTagsToFile(path, tag)
        } else {
            throw FormatNotSupportedException(
                "标签写入目前仅支持 MP3（ID3v2.3）、FLAC、Ogg Vorbis、WAV（LIST/INFO）、MP4（ilst）与 AIFF/AIFC（ID3 块）安全子集：${formatLabel(probe)}（${path}）")
        }
    }

    /// 文件路径。
    public prop path: String {
        get() {
            _path
        }
    }

    /// 读取标签。无标签时返回各字段为 None 的**空 Tag**，绝不返回 None。
    public func metadata(): Tag {
        checkOpen()
        reader().metadata()
    }

    /// 读取音频基本信息。
    public func info(): AudioInfo {
        checkOpen()
        reader().info()
    }

    /// 容器与编码描述（探测结果）。
    ///
    /// **不要求后端仍打开**：探测结果在 `open()` 时已固化成值类型，因此文件
    /// 关闭后依然可读。这是有意的 —— 媒体库扫盘这类场景通常是"先看是什么格式，
    /// 再决定要不要解码"，不该为了问一句格式而保持文件打开。
    public func format(): FormatInfo {
        _format
    }

    /// 轨道信息（`open()` 时**快照**，同样在关闭后仍可读）。
    ///
    /// 当前所有受支持的容器都是单轨，故数组长度为 1；保留数组形态是为了
    /// 将来接入多轨容器时不必改动签名。
    public func tracks(): Array<Track> {
        _tracks
    }

    /// 获取流式读取器（主 API）。多次调用共享同一底层游标。
    public func stream(): FrameStream {
        checkOpen()
        FrameStream(reader(), decoder())
    }

    /// 全量解码（便捷 API，非主推）。
    /// 注意内存：f32 交错下 44.1kHz 立体声 1 小时约 1.27 GB，
    /// maxFrames 为安全上限，避免大文件把内存吃满。**优先使用 stream()**。
    public func readAll(maxFrames!: Int64 = 10_000_000): AudioBuffer {
        checkOpen()
        drain(maxFrames)
    }

    /// 读取指定帧数（最多 count 帧）。
    public func readFrames(count: Int64): AudioBuffer {
        checkOpen()
        drain(count)
    }

    /// 按毫秒寻址，返回**实际落点毫秒**。
    public func seekTo(timestampMs: Int64): Int64 {
        checkOpen()
        reader().seekTo(timestampMs)
    }

    // ------------------------------------------------------------------
    // Resource
    // ------------------------------------------------------------------

    public func isClosed(): Bool {
        _closed
    }

    /// 释放资源（幂等）。会一并关闭底层 reader。
    ///
    /// 【历史说明】v0.1.6～v0.1.9 的 openBytes 用临时文件桥接 FLAC/Ogg，
    /// 这里负责清理；v0.2.0 全容器内存直通后不再有临时文件，该方法退役。
    public func close(): Unit {
        if (!_closed) {
            _closed = true
            match (_reader) {
                case Some(r) => r.close()
                case None => ()
            }
        }
    }

    // ------------------------------------------------------------------
    // 标签读取（readTags 的内部分派）
    //
    // MP3 与 FLAC 的**文件级**读取已下沉到 meta 层的 file_tags.cj，
    // 避免同一套「读文件中的标签」逻辑在多处分叉。
    // （MP3 侧不再被 Mp3FormatReader 复用 —— 该读取器已随解码能力一并移除；
    //   但这条下沉路径仍由本层的 readMp3TagsFromFile 使用。）
    //
    // WAV 的标签读取需要复用 WavFormatReader 的 RIFF 扫描结果，故留在本层。
    // ------------------------------------------------------------------

    /// WAV：复用 `WavFormatReader` 的 RIFF 扫描结果（其中已收集 `LIST/INFO`）。
    private static func readWavTags(path: String): Tag {
        var result = Tag()
        try (r = WavFormatReader(path)) {
            result = r.metadata()
        }
        result
    }

    // ------------------------------------------------------------------
    // 内部
    // ------------------------------------------------------------------

    private func checkOpen(): Unit {
        if (_closed) {
            throw ClosedResourceException("对已关闭的 AudioFile 执行操作（${_path}）")
        }
    }

    private func reader(): FormatReader {
        match (_reader) {
            case Some(r) => r
            case None => throw Audio4CjException("该 AudioFile 未绑定解码后端（${_path}）")
        }
    }

    private func decoder(): Decoder {
        match (_decoder) {
            case Some(d) => d
            case None => throw Audio4CjException("该 AudioFile 未绑定解码后端（${_path}）")
        }
    }

    /// 从流中累积至多 limitFrames 帧并合并为单个 AudioBuffer。
    private func drain(limitFrames: Int64): AudioBuffer {
        if (limitFrames <= 0) {
            return AudioBuffer(0, 0, Array<Float32>())
        }

        let s = stream()
        let chunks = ArrayList<AudioBuffer>()
        var totalFrames: Int64 = 0
        var sampleRate: Int64 = 0
        var channels: Int64 = 0

        // 关流与置位必须对异常路径也成立（历史缺陷：s.next() 抛异常时
        // s.close() 不执行，reader 在 readAll/readFrames 的便捷语义下保持打开）。
        try {
            while (totalFrames < limitFrames) {
                match (s.next()) {
                    case Some(buf) =>
                        if (sampleRate == 0) {
                            sampleRate = buf.sampleRate
                            channels = buf.channels
                        }
                        chunks.add(buf)
                        totalFrames += buf.frameCount
                    case None => break
                }
            }
        } finally {
            s.close()
            // stream() 返回的流与 AudioFile 共享底层 reader，s.close() 已经把关掉的
            // reader 释放了：此后 info()/metadata()/stream() 都会抛
            // ClosedResourceException。故这里必须同步置位关闭状态，否则
            // isClosed() 返回 false 而几乎每个成员方法都抛异常，同一对象的状态
            // 自相矛盾（历史缺陷）。readAll/readFrames 是一次性便捷 API，
            // 消费完即视为资源已释放；需要继续分块读取请自行持有 stream()。
            _closed = true
        }

        mergeChunks(chunks, sampleRate, channels, limitFrames)
    }

    /// 合并分块并按 limitFrames 截断。
    private func mergeChunks(
        chunks: ArrayList<AudioBuffer>,
        sampleRate: Int64,
        channels: Int64,
        limitFrames: Int64
    ): AudioBuffer {
        if (chunks.size == 0) {
            return AudioBuffer(sampleRate, channels, Array<Float32>())
        }

        var total: Int64 = 0
        for (c in chunks) {
            total += c.sampleCount
        }

        let maxSamples = if (channels > 0) {
            // limitFrames * channels 在 readFrames(Int64.Max) 时会溢出并抛
            // 标准库 OverflowException；先夹到 Int64 可表示范围（更远的帧数
            // 反正也不可能真的读出来）。
            if (limitFrames > Int64.Max / channels) {
                Int64.Max
            } else {
                limitFrames * channels
            }
        } else {
            0
        }
        var take = total
        if (maxSamples > 0 && take > maxSamples) {
            take = maxSamples
        }

        let out = Array<Float32>(take, repeat: 0.0)
        var written: Int64 = 0
        for (c in chunks) {
            if (written >= take) {
                break
            }
            let n = c.sampleCount
            if (written + n <= take) {
                // 整块搬入：走 copyInto，避免 `samples` 再整块复制一次
                // （AudioBuffer.samples 现在返回副本，属于热路径开销）
                written += c.copyInto(out, written)
            } else {
                // 最后一块只需一部分：逐样本拷以保留「按 limitFrames 截断」语义
                let src = c.samples
                var i: Int64 = 0
                while (i < src.size && written < take) {
                    out[written] = src[i]
                    written += 1
                    i += 1
                }
            }
        }

        AudioBuffer(sampleRate, channels, out)
    }
}
