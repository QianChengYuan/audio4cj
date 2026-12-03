package audio4cj.format

import std.fs.*
import audio4cj.core.*
import audio4cj.meta.Tag
import audio4cj.meta.matchAsciiAt

/* ============================================================================
 * AIFF / AIFC demuxer —— 纯仓颉实现
 *
 * 结构（大端）：
 *   "FORM" <size:4BE> "AIFF"|"AIFC"
 *     "COMM" <size:4BE> <channels:2> <numSampleFrames:4> <sampleSize:2>
 *                        <sampleRate:80-bit extended>
 *                        [AIFC 追加：<compressionType:4> <pascal 压缩名>]
 *     "SSND" <size:4BE> <offset:4> <blockSize:4> <PCM bytes…>
 *     [其他 chunk：FVER / MARK / INST / NAME / AUTH / ID3 …；奇数长度后有 1 字节填充]
 *
 * 解码策略：本库的 PCM 归一化入口（`pcmToF32`）按 **小端 + 8 位无符号** 约定工作，
 * 因此这里把 AIFF 的载荷就地规范化为该约定（整型/浮点分别反序、8 位有符号 +128），
 * 再复用 `WavPcmDecoder`。这样位深/浮点转换只有一份实现。
 * ========================================================================== */

/// FORM 子块遍历的迭代上限（防畸形文件长循环）。
private let AIFF_MAX_CHUNKS: Int64 = 4096

/// 每包读取上限（与 WAV 一致，64 KiB）。
private let AIFF_PACKET_BYTES: Int64 = 65536

/// AIFF / AIFC 容器的 FormatReader 实现。
protected class AiffFormatReader <: FormatReader {
    private let _path: String
    private var _src: SeekableByteSource

    private var _aifc: Bool = false
    private var _channels: Int64 = 0
    private var _sampleRate: Int64 = 0
    private var _bitsPerSample: Int64 = 0
    private var _compression: String = "NONE"

    /// 载荷是否为 32 位浮点（AIFC `fl32` / `FL32`）
    private var _isFloat: Bool = false

    /// 载荷是否为小端（AIFC `sowt`）
    private var _littleEndian: Bool = false

    /// 8 位载荷是否为无符号（AIFC `raw `）。AIFF 默认 8 位是**有符号**。
    private var _unsigned8: Bool = false

    private var _declaredFrames: Int64 = 0
    private var _dataOffset: Int64 = 0
    private var _dataSize: Int64 = 0
    private var _bytesConsumed: Int64 = 0

    private var _closed: Bool = false

    /// 打开并解析 AIFF 头。结构非法时抛异常（并关闭源）。
    public init(path: String) {
        this(FileByteSource(path), path)
    }

    /// 从现成字节源打开（`openBytes` / `openSource` 走这里）。
    public init(source: SeekableByteSource, path: String) {
        this._path = path
        this._src = source
        try {
            parseHeader()
        } catch (e: Exception) {
            try {
                source.close()
            } catch (e2: Exception) {
                ()
            }
            throw e
        }
    }

    // ------------------------------------------------------------------
    // 基本信息（供门面装配 WavPcmDecoder）
    // ------------------------------------------------------------------

    public func channels(): Int64 {
        _channels
    }

    public func sampleRate(): Int64 {
        _sampleRate
    }

    public func bitsPerSample(): Int64 {
        _bitsPerSample
    }

    public func isFloatFormat(): Bool {
        _isFloat
    }

    // ------------------------------------------------------------------
    // FormatReader 实现
    // ------------------------------------------------------------------

    public func tracks(): Array<Track> {
        [Track(0, "pcm", _sampleRate, _channels)]
    }

    /// None **严格且仅表示**数据流正常结束。
    public func nextPacket(): ?Packet {
        checkOpen()

        if (_bytesConsumed >= _dataSize) {
            return None
        }

        let frameSize = frameSizeBytes()
        if (frameSize <= 0) {
            throw CorruptedFileException("AIFF 帧长非法（channels=${_channels}, bits=${_bitsPerSample}）")
        }

        let wanted = min(_dataSize - _bytesConsumed, AIFF_PACKET_BYTES)
        let aligned = (wanted / frameSize) * frameSize
        if (aligned <= 0) {
            // 不足一帧的尾巴（声明帧数大于实际数据）按流结束处理
            return None
        }

        let buf = Array<UInt8>(aligned, repeat: 0)
        _src.seekTo(_dataOffset + _bytesConsumed)
        let got = _src.readSome(buf)
        if (got <= 0) {
            return None
        }

        // 与 WAV 一致：短读只交付完整帧，半帧丢弃并结束
        let frames = got / frameSize
        let used = frames * frameSize
        if (used <= 0) {
            return None
        }

        normalizePayload(buf, used)

        let startFrame = _bytesConsumed / frameSize
        _bytesConsumed += used
        let timestampMs = startFrame * 1000 / _sampleRate
        let durationMs = frames * 1000 / _sampleRate
        Packet(0, buf.slice(0, used), timestampMs, durationMs)
    }

    /// 线性容器：直接定位。返回实际落点毫秒。
    public func seekTo(timestampMs: Int64): Int64 {
        checkOpen()
        let frameSize = frameSizeBytes()
        if (frameSize <= 0) {
            throw CorruptedFileException("AIFF 帧长非法，无法寻址")
        }

        let totalFrames = _dataSize / frameSize
        let target = if (timestampMs <= 0) {
            0
        } else if (timestampMs > Int64.Max / _sampleRate) {
            totalFrames
        } else {
            timestampMs * _sampleRate / 1000
        }
        let frame = if (target > totalFrames) { totalFrames } else { target }
        _bytesConsumed = frame * frameSize
        frame * 1000 / _sampleRate
    }

    public func metadata(): Tag {
        Tag()
    }

    public func info(): AudioInfo {
        let frameSize = frameSizeBytes()
        let totalFrames = if (frameSize > 0) { _dataSize / frameSize } else { 0 }
        let durationMs = if (_sampleRate > 0) { totalFrames * 1000 / _sampleRate } else { 0 }
        AudioInfo(_sampleRate, _channels, _bitsPerSample, durationMs, totalFrames)
    }

    // ------------------------------------------------------------------
    // Resource
    // ------------------------------------------------------------------

    public func isClosed(): Bool {
        _closed
    }

    public func close(): Unit {
        if (!_closed) {
            _closed = true
            _src.close()
        }
    }

    // ------------------------------------------------------------------
    // 解析
    // ------------------------------------------------------------------

    private func checkOpen(): Unit {
        if (_closed) {
            throw ClosedResourceException("AIFF 读取器已关闭：${_path}")
        }
    }

    private func frameSizeBytes(): Int64 {
        if (_channels <= 0) {
            return 0
        }
        let bytesPerSample = if (_bitsPerSample > 0) { (_bitsPerSample + 7) / 8 } else { 0 }
        _channels * bytesPerSample
    }

    /// 读指定长度；文件尾不足即抛 CorruptedFileException（头部解析依赖精确长度）。
    private func readAt(offset: Int64, n: Int64): Array<UInt8> {
        _src.seekTo(offset)
        return _src.readExact(n)
    }

    private func parseHeader(): Unit {
        let fileLen = _src.length()
        if (fileLen < 12) {
            throw CorruptedFileException("AIFF 文件过短（${fileLen} 字节）：${_path}")
        }

        let head = readAt(0, 12)
        if (!matchAsciiAt(head, 0, "FORM")) {
            throw CorruptedFileException("AIFF 缺少 FORM 标识：${_path}")
        }
        let formType = asciiOf(head, 8, 4)
        if (formType == "AIFC") {
            _aifc = true
        } else if (formType != "AIFF") {
            throw CorruptedFileException("FORM 子类型 ${formType} 不是 AIFF/AIFC：${_path}")
        }

        var sawComm = false
        var sawSsnd = false
        var pos = 12
        var chunks = 0
        while (pos + 8 <= fileLen && chunks < AIFF_MAX_CHUNKS) {
            chunks += 1
            let ch = readAt(pos, 8)
            let id = asciiOf(ch, 0, 4)
            let size = Int64(readU32BE(ch, 4))
            let bodyStart = pos + 8
            if (size < 0 || bodyStart + size > fileLen) {
                // 声明长度越过文件尾：SSND 截断到实际长度，其它块停止遍历
                if (id == "SSND") {
                    parseSsnd(bodyStart, fileLen - bodyStart - 8)
                    sawSsnd = true
                }
                break
            }

            if (id == "COMM") {
                let body = readAt(bodyStart, size)
                parseComm(body)
                sawComm = true
            } else if (id == "SSND") {
                let body = readAt(bodyStart, size)
                parseSsndChunk(bodyStart, body)
                sawSsnd = true
            } else if (id == "ID3 ") {
                // 暂不解析 ID3，交由 metadata() 的空实现（保持契约：读标签不影响 PCM）
                ()
            }

            pos = bodyStart + size + (size % 2)
        }

        if (!sawComm) {
            throw CorruptedFileException("AIFF 缺少 COMM 块：${_path}")
        }
        if (!sawSsnd) {
            throw CorruptedFileException("AIFF 缺少 SSND 块：${_path}")
        }
        if (_channels <= 0 || _channels > 64) {
            throw CorruptedFileException("AIFF 声道数非法（${_channels}）：${_path}")
        }
        if (_sampleRate <= 0) {
            throw CorruptedFileException("AIFF 采样率非法（${_sampleRate}）：${_path}")
        }
        if (_bitsPerSample != 8 && _bitsPerSample != 16 && _bitsPerSample != 24 && _bitsPerSample != 32) {
            throw CorruptedFileException("AIFF 位深 ${_bitsPerSample} 不支持：${_path}")
        }
        if (_isFloat && _bitsPerSample != 32) {
            throw CorruptedFileException("AIFF 浮点载荷位深必须为 32（当前 ${_bitsPerSample}）：${_path}")
        }
    }

    private func parseComm(body: Array<UInt8>): Unit {
        if (body.size < 18) {
            throw CorruptedFileException("AIFF COMM 块过短（${body.size} 字节）：${_path}")
        }
        _channels = Int64(readU16BE(body, 0))
        _declaredFrames = Int64(readU32BE(body, 2))
        _bitsPerSample = Int64(readU16BE(body, 6))
        _sampleRate = extended80ToInt(body, 8)

        if (!_aifc) {
            return
        }
        if (body.size < 22) {
            throw CorruptedFileException("AIFC COMM 块缺少压缩类型（${body.size} 字节）：${_path}")
        }
        let comp = asciiOf(body, 18, 4)
        _compression = comp
        if (comp == "NONE" || comp == "none") {
            ()
        } else if (comp == "sowt") {
            _littleEndian = true
        } else if (comp == "raw ") {
            _unsigned8 = true
        } else if (comp == "fl32" || comp == "FL32") {
            _isFloat = true
        } else if (comp == "ulaw" || comp == "ULAW" || comp == "alaw" || comp == "ALAW") {
            throw FormatNotSupportedException("AIFF 压缩类型 ${comp}（μ-law/A-law）暂不支持：${_path}")
        } else {
            throw FormatNotSupportedException("AIFF 压缩类型 ${comp} 暂不支持：${_path}")
        }
    }

    private func parseSsndChunk(bodyStart: Int64, body: Array<UInt8>): Unit {
        if (body.size < 8) {
            throw CorruptedFileException("AIFF SSND 块过短（${body.size} 字节）：${_path}")
        }
        let offset = Int64(readU32BE(body, 0))
        if (offset > body.size - 8) {
            throw CorruptedFileException("AIFF SSND 偏移越过块尾（offset=${offset}）：${_path}")
        }
        _dataOffset = bodyStart + 8 + offset
        _dataSize = body.size - 8 - offset
        clampToDeclaredFrames()
    }

    /// 声明长度越过文件尾时的兜底：直接把可用字节当作数据区。
    private func parseSsnd(bodyStart: Int64, available: Int64): Unit {
        if (available <= 8) {
            throw CorruptedFileException("AIFF SSND 数据区为空：${_path}")
        }
        let offset = Int64(readU32BE(readAt(bodyStart, 8), 0))
        _dataOffset = bodyStart + 8 + offset
        _dataSize = available - 8 - offset
        if (_dataSize < 0) {
            _dataSize = 0
        }
        clampToDeclaredFrames()
    }

    /// 当 COMM 声明的帧数小于实际字节数时以声明为准（多余字节不是音频）。
    private func clampToDeclaredFrames(): Unit {
        let frameSize = frameSizeBytes()
        if (frameSize <= 0) {
            return
        }
        if (_declaredFrames > 0) {
            let declaredBytes = _declaredFrames * frameSize
            if (declaredBytes < _dataSize) {
                _dataSize = declaredBytes
            }
        }
        _dataSize = (_dataSize / frameSize) * frameSize
    }

    /// 把大端/有符号 8 位的载荷就地规范化为「小端 + 8 位无符号」。
    private func normalizePayload(buf: Array<UInt8>, used: Int64): Unit {
        if (_littleEndian) {
            if (_unsigned8 && _bitsPerSample == 8) {
                return // sowt + 8 位不常见；按无符号处理，与 pcmToF32 一致
            }
            if (_bitsPerSample == 8) {
                var i = 0
                while (i < used) {
                    buf[i] = UInt8((Int64(buf[i]) + 128) % 256)
                    i += 1
                }
            }
            return
        }

        if (_bitsPerSample == 8) {
            var i = 0
            while (i < used) {
                buf[i] = UInt8((Int64(buf[i]) + 128) % 256)
                i += 1
            }
            return
        }

        let bps = _bitsPerSample / 8
        var i = 0
        while (i + bps <= used) {
            var k = 0
            while (k < bps / 2) {
                let tmp = buf[i + k]
                buf[i + k] = buf[i + bps - 1 - k]
                buf[i + bps - 1 - k] = tmp
                k += 1
            }
            i += bps
        }
    }
}

/// 读大端 u16。
private func readU16BE(b: Array<UInt8>, off: Int64): UInt16 {
    (UInt16(b[off]) << 8) | UInt16(b[off + 1])
}

/// 读大端 u32。
private func readU32BE(b: Array<UInt8>, off: Int64): UInt32 {
    (UInt32(b[off]) << 24) | (UInt32(b[off + 1]) << 16) | (UInt32(b[off + 2]) << 8) | UInt32(b[off + 3])
}

/// 取 ASCII 串（整段必须可打印，否则返回空串让调用方按“未知”处理）。
private func asciiOf(b: Array<UInt8>, off: Int64, n: Int64): String {
    var s = ""
    var i = 0
    while (i < n && off + i < b.size) {
        let v = b[off + i]
        if (v < 0x20 || v > 0x7E) {
            return ""
        }
        s += Rune(v).toString()
        i += 1
    }
    s
}

/// 80 位扩展精度浮点（AIFF 采样率）→ Int64。
///
/// 布局：1 位符号 + 15 位指数（偏置 16383）+ 64 位尾数（显式整数位）。
/// AIFF 只用于正采样率；计算以 Float64 进行后再取整，最后做范围校验。
private func extended80ToInt(b: Array<UInt8>, off: Int64): Int64 {
    if (off + 10 > b.size) {
        return 0
    }
    let sign = if ((b[off] & 0x80) != 0) { -1.0 } else { 1.0 }
    let exp = (Int64(b[off] & 0x7F) << 8) | Int64(b[off + 1])
    // 尾数是 64 位**无符号**数（bit63 是显式整数位），44100 Hz 的尾数
    // 0xAC44000000000000 已超出 Int64 正数范围，必须按 UInt64 拼接。
    var mant: UInt64 = 0
    var i = 0
    while (i < 8) {
        mant = (mant << 8) | UInt64(b[off + 2 + i])
        i += 1
    }
    if (exp == 0 && mant == 0) {
        return 0
    }
    if (exp == 0x7FFF) {
        return 0
    }
    // value = sign * mant * 2^(exp - 16383 - 63)
    var v = sign * Float64(mant)
    var e = exp - 16383 - 63
    while (e > 0) {
        v = v * 2.0
        e -= 1
    }
    while (e < 0) {
        v = v / 2.0
        e += 1
    }
    if (v <= 0.0 || v > Float64(Int64.Max)) {
        return 0
    }
    Int64(v)
}
