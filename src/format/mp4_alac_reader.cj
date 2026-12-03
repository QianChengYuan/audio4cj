package audio4cj.format

import audio4cj.core.*
import audio4cj.meta.Tag
import audio4cj.meta.parseMp4Tags

/* ============================================================================
 * MP4（.m4a）ALAC 读取器 —— v0.3.4
 *
 * 与其它读取器的分工一致：
 *   - 本类负责"包 → f32 交错 PCM"的推进（ALAC 帧解码在本类内完成，
 *     与 FLAC 的"内核在读取器里"同构）；
 *   - `codec/AlacPcmDecoder` 只做字节视角转换，不含算法。
 *
 * 时间戳口径：
 *   以"已交付帧数"换算毫秒，与 WAV / FLAC 读取器一致；ALAC 每帧固定
 *   frameLength 个采样（末帧可短），因此 seekTo 为帧对齐的线性定位。
 * ========================================================================== */

/// MP4 容器内的 ALAC 音频读取器。
protected class Mp4AlacFormatReader <: FormatReader {
    private let _path: String
    private let _src: SeekableByteSource
    private let _track: Mp4AudioTrack
    private let _config: AlacConfig
    private let _decoder: AlacFrameDecoder
    private let _totalFrames: Int64
    private var _cursor: Int64 = 0
    private var _deliveredFrames: Int64 = 0
    /// seekTo 落在帧内部时，下一包要丢掉的帧内偏移（ALAC 帧彼此独立，可以精确到样本）。
    private var _skipInFirstFrame: Int64 = 0
    /// ALAC 的声道在码流里按「布局顺序」排列（如 5.1 为 C/L/R/Ls/Rs/LFE），
    /// 而 WAV 约定是 FL/FR/FC/LFE/BL/BR；这里按 FFmpeg alac_data.c 的
    /// `alac_channel_layout_offsets` 表把元素声道重排到输出声道。
    private let _channelRemap: Array<Int64>
    private var _closed: Bool = false

    /// 打开并校验 MP4/ALAC 轨道；失败时关闭底层文件句柄再上抛。
    public init(path: String) {
        this(FileByteSource(path), path)
    }

    /// 从任意可定位数据源打开 MP4/ALAC（`openBytes` 的内存源走这里）。
    protected init(src: SeekableByteSource, path: String) {
        try {
            let track = mp4ReadAudioTrack(src, path)
            if (track.codec != "alac") {
                throw FormatNotSupportedException(
                    "MP4 内音频编码为 ${track.codec}，本库目前仅支持 ALAC " +
                        "（AAC/MP3-in-MP4 尚未实现）：${path}")
            }
            let config = AlacConfig(
                track.frameLength,
                track.bitDepth,
                track.channels,
                track.sampleRate,
                track.riceHistoryMult,
                track.riceInitialHistory,
                track.riceLimit
            )
            config.validate(path)
            if (track.sampleOffsets.size == 0) {
                throw CorruptedFileException("MP4 ALAC 轨道没有采样：${path}")
            }
            let decoder = AlacFrameDecoder(config)
            // 末帧的采样数可能小于 frameLength：解一次末帧拿到精确总帧数，
            // 否则时长/进度会多算不足一帧（seekTo 的"落点"也会漂）。
            let lastIndex = track.sampleOffsets.size - 1
            src.seekTo(track.sampleOffsets[lastIndex])
            let lastBytes = src.readExact(track.sampleSizes[lastIndex])
            let (_, lastFrames) = decoder.decodeFrame(lastBytes, path)
            let declared = track.declaredFrames()
            let totalFrames = if (declared > 0) {
                declared
            } else {
                lastIndex * config.frameLength + lastFrames
            }
            this._path = path
            this._channelRemap = Mp4AlacFormatReader.channelRemap(track.channels)
            this._src = src
            this._track = track
            this._config = config
            this._decoder = decoder
            this._totalFrames = totalFrames
        } catch (e: Exception) {
            src.close()
            throw e
        }
    }

    /// 元素声道 → 输出声道（WAV 序）的偏移表，取自 FFmpeg `libavcodec/alac_data.c`。
    private static func channelRemap(channels: Int64): Array<Int64> {
        let table = [
            [0],
            [0, 1],
            [2, 0, 1],
            [2, 0, 1, 3],
            [2, 0, 1, 3, 4],
            [2, 0, 1, 4, 5, 3],
            [2, 0, 1, 4, 5, 6, 3],
            [2, 6, 7, 0, 1, 4, 5, 3]
        ]
        if (channels >= 1 && channels <= 8) {
            return table[channels - 1]
        }
        let identity = Array<Int64>(channels, repeat: 0)
        var i = 0
        while (i < channels) {
            identity[i] = i
            i += 1
        }
        identity
    }

    public func tracks(): Array<Track> {
        [Track(0, "alac", this._config.sampleRate, this._config.channels)]
    }

    /// 读取下一个 ALAC 帧并解码为 f32 交错 PCM 字节。
    public func nextPacket(): ?Packet {
        this.checkOpen()
        if (this._cursor >= this._track.sampleOffsets.size) {
            return None
        }
        this._src.seekTo(this._track.sampleOffsets[this._cursor])
        let data = this._src.readExact(this._track.sampleSizes[this._cursor])
        let (perChannel, fullNb) = this._decoder.decodeFrame(data, this._path)
        let channels = this._config.channels
        var start = this._skipInFirstFrame
        if (start > fullNb) {
            start = fullNb
        }
        this._skipInFirstFrame = 0
        let nb = fullNb - start
        if (nb <= 0) {
            // 落点恰在本帧末尾（seek 到结束）：本帧没有可交付样本
            this._cursor += 1
            return this.nextPacket()
        }
        let pcm = Array<Float32>(nb * channels, repeat: 0.0)
        let scale = this.pcmScale()
        let remap = this._channelRemap
        var i = start
        while (i < fullNb) {
            var ch = 0
            while (ch < channels) {
                pcm[(i - start) * channels + remap[ch]] = Float32(Float64(perChannel[ch][i]) / scale)
                ch += 1
            }
            i += 1
        }
        let timestampMs = this._deliveredFrames * 1000 / this._config.sampleRate
        let durationMs = nb * 1000 / this._config.sampleRate
        this._deliveredFrames += nb
        this._cursor += 1
        Packet(0, floatBytesOf(pcm), timestampMs, durationMs)
    }

    /// 按时间戳定位（样本级精确：帧可独立解码，帧内偏移在下一次 nextPacket 时裁掉）。
    /// 返回实际落点毫秒。
    public func seekTo(timestampMs: Int64): Int64 {
        this.checkOpen()
        let targetMs = if (timestampMs < 0) {
            0
        } else {
            timestampMs
        }
        var targetFrame = targetMs * this._config.sampleRate / 1000
        if (this._totalFrames > 0 && targetFrame > this._totalFrames) {
            targetFrame = this._totalFrames
        }
        let sampleCount = this._track.sampleOffsets.size
        var index = targetFrame / this._config.frameLength
        if (index < 0) {
            index = 0
        }
        if (index > sampleCount) {
            index = sampleCount
        }
        this._cursor = index
        this._deliveredFrames = targetFrame
        this._skipInFirstFrame = if (index < sampleCount) {
            targetFrame - index * this._config.frameLength
        } else {
            0
        }
        targetFrame * 1000 / this._config.sampleRate
    }

    public func metadata(): Tag {
        this.checkOpen()
        this._src.seekTo(this._track.moovOffset)
        let moov = this._src.readExact(this._track.moovSize)
        parseMp4Tags(moov, 0)
    }

    public func info(): AudioInfo {
        this.checkOpen()
        let total = if (this._totalFrames > 0) {
            this._totalFrames
        } else {
            -1
        }
        let durationMs = if (total > 0) {
            total * 1000 / this._config.sampleRate
        } else {
            0
        }
        AudioInfo(
            this._config.sampleRate,
            this._config.channels,
            this._config.bitDepth,
            durationMs,
            total
        )
    }

    public func close(): Unit {
        if (!this._closed) {
            this._closed = true
            this._src.close()
        }
    }

    public func isClosed(): Bool {
        this._closed
    }

    /// Int32 采样 → f32 的缩放系数（2^(bitDepth-1)）。
    private func pcmScale(): Float64 {
        match (this._config.bitDepth) {
            case 16 => 32768.0
            case 20 => 524288.0
            case 24 => 8388608.0
            case _ => 2147483648.0
        }
    }

    private func checkOpen(): Unit {
        if (this._closed) {
            throw ClosedResourceException("对已关闭的 MP4 ALAC 读取器执行操作：${this._path}")
        }
    }
}

/// f32 数组 → 小端字节（读取器侧只此一处需要）。
protected func floatBytesOf(samples: Array<Float32>): Array<UInt8> {
    let out = Array<UInt8>(samples.size * 4, repeat: 0)
    var i = 0
    while (i < samples.size) {
        let bits = UInt32(samples[i].toBits())
        out[i * 4] = UInt8(bits & 0xFF)
        out[i * 4 + 1] = UInt8((bits >> 8) & 0xFF)
        out[i * 4 + 2] = UInt8((bits >> 16) & 0xFF)
        out[i * 4 + 3] = UInt8((bits >> 24) & 0xFF)
        i += 1
    }
    out
}
