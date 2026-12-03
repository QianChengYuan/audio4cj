/**
 * WAV 流式写出器（含 RF64 大文件格式）。
 *
 * 背景：`wavBytes` 必须把整段 PCM 一次性放在内存里再拼头，整轨录音或长时
 * 转码时内存直接顶满；WAV 的 32 位长度字段又把单文件卡在约 4 GiB。这里提供
 * 「边写边落盘」的写入器，并在需要时用 RF64（`ds64` 块，8 字节长度）承载
 * 超过 4 GiB 的数据。
 *
 * 用法：
 * ```
 * let w = WavStreamWriter("out.wav", 44100, 2)   // 或将 rf64: true 用于 > 4 GiB
 * for (each block) { w.write(block) }
 * w.finalize()
 * ```
 *
 * RIFF/RF64 文件头在 `open` 时占位写入，`finalize` 时回填真实长度；`abort` 删除半成品。
 * 若未声明 `rf64` 而数据超过 32 位长度上限，`write` 抛 `Audio4CjException`
 * 并提示改用 `rf64: true` —— 不静默写出损坏文件。
 */
package audio4cj.pcm

import std.fs.*
import std.io.*
import audio4cj.core.{Audio4CjException, ClosedResourceException}

/// 常规 RIFF 头长度：RIFF(12) + fmt(24) + data 头(8)。
internal let WAV_STREAM_RIFF_HEADER: Int64 = 44

/// RF64 头长度：RF64(12) + ds64(36) + fmt(24) + data 头(8)。
internal let WAV_STREAM_RF64_HEADER: Int64 = 80

/// 边解码边写 WAV 的流式写入器。
///
/// 与 `wavBytes` 的差异：不要求整段 PCM 同时在内存；但要求所有块的采样率、
/// 声道数、位深与打开时声明的一致（WAV 的 fmt 块只写一次）。
public class WavStreamWriter {
    private let _path: String
    private let _sampleRate: Int64
    private let _channels: Int64
    private let _bitsPerSample: Int64
    private let _floatFormat: Bool
    private let _rf64: Bool
    private let _headerBytes: Int64
    private let _frameSize: Int64
    private var _file: ?File = None
    private var _dataBytes: Int64 = 0
    private var _closed: Bool = false

    /// 打开或新建 `path` 并写好占位头。
    ///
    /// - 参数 `bitsPerSample`：8 / 16 / 24 / 32 整型，或配合 `floatFormat: true`
    ///   写 32 位 IEEE 浮点。
    /// - 参数 `rf64`：为 `true` 时直接使用 RF64 头（可写 > 4 GiB）；为 `false`
    ///   时用 RIFF 头，写超 4 GiB 会抛异常而不是静默损坏。
    public init(
        path: String,
        sampleRate: Int64,
        channels: Int64,
        bitsPerSample!: Int64 = 16,
        floatFormat!: Bool = false,
        rf64!: Bool = false
    ) {
        if (!isSupportedPcmFormat(bitsPerSample, floatFormat)) {
            let kind = if (floatFormat) {
                "浮点"
            } else {
                "整型"
            }
            throw Audio4CjException(
                "WavStreamWriter 不支持的位深：${bitsPerSample}（${kind}，支持 8 / 16 / 24 / 32 整型与 32 位浮点）")
        }
        if (sampleRate <= 0 || sampleRate > 0xFFFFFFFF) {
            throw Audio4CjException("WavStreamWriter: 采样率 ${sampleRate} 超出 WAV 可表示范围（1..4294967295）")
        }
        if (channels <= 0 || channels > 0xFFFF) {
            throw Audio4CjException("WavStreamWriter: 声道数 ${channels} 超出 WAV 可表示范围（1..65535）")
        }
        let frameSize = channels * bytesPerSample(bitsPerSample)
        if (frameSize > 0xFFFF) {
            throw Audio4CjException("WavStreamWriter: 块对齐字节数 ${frameSize} 超出 16 位上限")
        }
        if (sampleRate > 0xFFFFFFFF / frameSize) {
            throw Audio4CjException("WavStreamWriter: 采样率 × 声道 × 字节 / 秒 超出 32 位上限")
        }
        this._path = path
        this._sampleRate = sampleRate
        this._channels = channels
        this._bitsPerSample = bitsPerSample
        this._floatFormat = floatFormat
        this._rf64 = rf64
        this._headerBytes = if (rf64) {
            WAV_STREAM_RF64_HEADER
        } else {
            WAV_STREAM_RIFF_HEADER
        }
        this._frameSize = frameSize

        let file = File(Path(path), Write)
        try {
            file.write(buildHeader(0))
        } catch (e: Exception) {
            // 占位头写失败（磁盘满 / 目标不可写）时不能把半截文件留在磁盘上，
            // 也不能继续持有句柄（Windows 下会锁住文件）。
            try {
                file.close()
            } catch (e2: Exception) {
                ()
            }
            try {
                removeIfExists(Path(path))
            } catch (e3: Exception) {
                ()
            }
            throw Audio4CjException("WavStreamWriter 无法创建音频文件（${path}）：${e}")
        }
        this._file = file
    }

    /// 采样率（Hz）。
    public prop sampleRate: Int64 {
        get() {
            _sampleRate
        }
    }

    /// 声道数。
    public prop channels: Int64 {
        get() {
            _channels
        }
    }

    /// 位深（8 / 16 / 24 / 32）。
    public prop bitsPerSample: Int64 {
        get() {
            _bitsPerSample
        }
    }

    /// 已写出的 PCM 字节数（不含头部与末尾填充）。
    public prop dataBytes: Int64 {
        get() {
            _dataBytes
        }
    }

    /// 已写出的帧数。
    public prop framesWritten: Int64 {
        get() {
            _dataBytes / _frameSize
        }
    }

    /// 追加一块 PCM。返回本次写出的帧数。
    ///
    /// 抛出：`ClosedResourceException`（已关闭）、`Audio4CjException`
    /// （采样率/声道与打开时不一致，或 RIFF 模式下超过 4 GiB）。
    public func write(buffer: AudioBuffer): Int64 {
        checkOpen()
        if (buffer.sampleRate != _sampleRate) {
            throw Audio4CjException(
                "WavStreamWriter: 块采样率 ${buffer.sampleRate} 与打开时的 ${_sampleRate} 不一致" +
                    "（WAV 的 fmt 块只能声明一个采样率）")
        }
        if (buffer.channels != _channels) {
            throw Audio4CjException(
                "WavStreamWriter: 块声道数 ${buffer.channels} 与打开时的 ${_channels} 不一致")
        }
        if (buffer.sampleCount == 0) {
            return 0
        }
        // 半帧（样本数不是声道数的整数倍）写进去会让之后所有帧错位，
        // 这种调用方错误必须显式报错，而不是静默产出跑调的 WAV。
        if (buffer.samples.size % _channels != 0) {
            throw Audio4CjException(
                "WavStreamWriter: 块样本数 ${buffer.samples.size} 不是声道数 ${_channels} 的整数倍")
        }

        let data = if (_floatFormat) {
            f32ToFloatBytes(buffer.samples)
        } else {
            f32ToPcm(buffer.samples, _bitsPerSample)
        }
        let afterPad = _dataBytes + data.size + if ((_dataBytes + data.size) % 2 != 0) {
            1
        } else {
            0
        }
        if (!_rf64 && afterPad > WAV_MAX_DATA_BYTES) {
            throw Audio4CjException(
                "WavStreamWriter: 数据区将超过 WAV 的 32 位长度上限（约 4 GiB）。" +
                    "请在打开时传 rf64: true 以使用 RF64 格式。")
        }

        let file = match (_file) {
            case Some(f) => f
            case None => throw Audio4CjException("WavStreamWriter: 内部文件未打开（${_path}）")
        }
        file.write(data)
        _dataBytes += data.size
        data.size / _frameSize
    }

    /// 回填头部并关闭文件。幂等：重复调用返回 false。
    ///
    /// 返回值：`true` 表示本次完成落盘，`false` 表示此前已经结束过。
    public func finalize(): Bool {
        if (_closed) {
            return false
        }
        let file = match (_file) {
            case Some(f) => f
            case None => throw Audio4CjException("WavStreamWriter: 内部文件未打开（${_path}）")
        }
        // 回填前先把越界检查做完：否则 pad 已写、头部写失败，重试 finalize
        // 会把 pad 写到偏移 0、覆盖 "RIFF"，或让 abort 删掉整段录音。
        let padded = _dataBytes + if (_dataBytes % 2 != 0) {
            1
        } else {
            0
        }
        if (!_rf64 && (_headerBytes - 8 + padded) > 0xFFFFFFFF) {
            throw Audio4CjException(
                "WavStreamWriter: 回填头部时数据区（含填充字节）超过 WAV 的 32 位长度上限；" +
                    "请在打开时传 rf64: true。")
        }
        let header = buildHeader(_dataBytes)
        try {
            // RIFF/RF64 都要求块体为偶数字节：奇数时补一个 0（长度字段不计填充）。
            if (_dataBytes % 2 != 0) {
                file.write([0u8])
            }
            file.seek(SeekPosition.Begin(0))
            file.write(header)
            file.close()
        } catch (e: Exception) {
            // 头已无法回填：关闭句柄避免泄漏，再按库契约上抛。
            try {
                file.close()
            } catch (e2: Exception) {
                ()
            }
            this._file = None
            this._closed = true
            throw Audio4CjException("WavStreamWriter 回填头部失败（${_path}）：${e}")
        }
        this._file = None
        this._closed = true
        true
    }

    /// 关闭并删除半成品文件（异常路径用）。
    public func abort(): Unit {
        if (_closed) {
            return
        }
        match (_file) {
            case Some(f) =>
                try {
                    f.close()
                } catch (e: Exception) {
                    ()
                }
            case None => ()
        }
        this._file = None
        this._closed = true
        try {
            removeIfExists(Path(_path))
        } catch (e: Exception) {
            ()
        }
    }

    /// 是否已结束（finalize / abort 之后为 true）。
    public func isClosed(): Bool {
        _closed
    }

    // ------------------------------------------------------------------
    // 内部
    // ------------------------------------------------------------------

    private func checkOpen(): Unit {
        if (_closed) {
            throw ClosedResourceException("对已关闭的 WavStreamWriter 执行操作（${_path}）")
        }
    }

    /// 按当前数据量构造头部（`dataBytes` 为已写出的 PCM 字节数）。
    private func buildHeader(dataBytes: Int64): Array<UInt8> {
        let bps = bytesPerSample(_bitsPerSample)
        let pad: Int64 = if (dataBytes % 2 != 0) {
            1
        } else {
            0
        }
        let out = Array<UInt8>(_headerBytes, repeat: 0)
        var p: Int64 = 0
        if (_rf64) {
            let total = _headerBytes + dataBytes + pad
            let riffSize = total - 8
            p = putAscii(out, p, "RF64")
            p = putU32(out, p, 0xFFFFFFFF)
            p = putAscii(out, p, "WAVE")
            p = putAscii(out, p, "ds64")
            p = putU32(out, p, 28)
            p = putU32(out, p, UInt32(riffSize & 0xFFFFFFFF))
            p = putU32(out, p, UInt32((riffSize >> 32) & 0xFFFFFFFF))
            p = putU32(out, p, UInt32(dataBytes & 0xFFFFFFFF))
            p = putU32(out, p, UInt32((dataBytes >> 32) & 0xFFFFFFFF))
            p = putU32(out, p, UInt32(framesWritten & 0xFFFFFFFF))
            p = putU32(out, p, UInt32((framesWritten >> 32) & 0xFFFFFFFF))
            p = putU32(out, p, 0) // 表格条目数
        } else {
            p = putAscii(out, p, "RIFF")
            p = putU32(out, p, UInt32(_headerBytes - 8 + dataBytes + pad))
            p = putAscii(out, p, "WAVE")
        }
        p = putAscii(out, p, "fmt ")
        p = putU32(out, p, 16)
        let formatTag: UInt16 = if (_floatFormat) {
            3
        } else {
            1
        }
        p = putU16(out, p, formatTag)
        p = putU16(out, p, UInt16(_channels))
        p = putU32(out, p, UInt32(_sampleRate))
        p = putU32(out, p, UInt32(_sampleRate * _channels * bps))
        p = putU16(out, p, UInt16(_channels * bps))
        p = putU16(out, p, UInt16(_bitsPerSample))
        p = putAscii(out, p, "data")
        if (_rf64) {
            p = putU32(out, p, 0xFFFFFFFF)
        } else {
            p = putU32(out, p, UInt32(dataBytes))
        }
        out
    }
}
