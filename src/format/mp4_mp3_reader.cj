package audio4cj.format

import audio4cj.core.{AudioInfo, ClosedResourceException, CorruptedFileException, FormatNotSupportedException, Track}
import audio4cj.meta.Tag

/* ============================================================================
 * MP3-in-MP4 支持：把「MP4 轨道里的逐包字节」重新拼成连续 MP3 流
 *
 * MP4 里的 MP3 轨道不是连续字节流：`stsc/stco/stsz` 把每个 MPEG 帧存成一条
 * 采样（sample），采样之间可能隔着别的轨道的数据。MP3 解码器需要的是首尾相接
 * 的帧序列，因此这里做一个虚拟字节源：
 *   - `length()` = 所有采样字节数之和
 *   - 虚拟偏移 → (采样下标, 采样内偏移)，读取时定位到真实文件偏移再读
 *   - `reopen()` 只把虚拟游标归零（底层定位由每次读取重新 seek，天然支持任意回跳）
 *
 * MP3 读取器（`Mp3FormatReader`）对数据源的要求就是「一个从 0 开始的连续
 * MPEG 流」，因此样本表适配层之下可以直接复用既有解码路径：Xing/LAME 头、
 * 帧同步搜索、码率切换、seek 全部照常工作。
 *
 * 注意：MP3-in-MP4 的采样表通常不带 ID3v2，`Mp3FormatReader` 会在第一个
 * 同步字之前找不到标签——这是正常的，标签在容器层（`moov/udta/meta/ilst`）。
 * ========================================================================== */

/// 「MP4 采样表 → 连续 MP3 字节流」适配源。
protected class Mp4Mp3SampleSource <: SeekableByteSource {
    private let _path: String
    private let _file: SeekableByteSource
    private let _offsets: Array<Int64>
    private let _sizes: Array<Int64>
    /// 前缀和：`_ends[i]` = 前 i+1 个采样的字节总数（虚拟偏移的段边界）。
    private let _ends: Array<Int64>
    private var _pos: Int64 = 0
    private var _closed: Bool = false

    protected init(file: SeekableByteSource, offsets: Array<Int64>, sizes: Array<Int64>, path: String) {
        this._path = path
        this._file = file
        this._offsets = offsets
        this._sizes = sizes
        let ends = Array<Int64>(offsets.size, repeat: 0)
        var acc: Int64 = 0
        var i = 0
        while (i < offsets.size) {
            acc += sizes[i]
            ends[i] = acc
            i += 1
        }
        this._ends = ends
    }

    /// 虚拟流总字节数。
    public func length(): Int64 {
        if (_ends.size == 0) {
            0
        } else {
            _ends[_ends.size - 1]
        }
    }

    public func pos(): Int64 {
        _pos
    }

    public func seekTo(offset: Int64): Unit {
        let total = length()
        if (offset < 0 || offset > total) {
            throw CorruptedFileException(
                "seek 越界（${offset}，MP4 内 MP3 流长 ${total} 字节）：${_path}"
            )
        }
        _pos = offset
    }

    public func skip(n: Int64): Unit {
        seekTo(_pos + n)
    }

    /// 虚拟游标归零；底层文件不需要重开（每次读取都会按采样表重新定位）。
    public func reopen(): Unit {
        _pos = 0
    }

    public func close(): Unit {
        if (!_closed) {
            _closed = true
            _file.close()
        }
    }

    private func ensureOpen(): Unit {
        if (_closed) {
            throw ClosedResourceException("MP4 内 MP3 数据源已关闭：${_path}")
        }
    }

    /// 返回包含虚拟偏移 `pos` 的采样下标（`_ends[i] > pos` 的最小 i）。
    private func indexAt(pos: Int64): Int64 {
        var lo: Int64 = 0
        var hi: Int64 = _ends.size - 1
        while (lo < hi) {
            let mid = (lo + hi) / 2
            if (_ends[mid] <= pos) {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        lo
    }

    /// 从当前虚拟位置把至多 `want` 字节读进 `dst[start..]`，返回实际字节数。
    ///
    /// 一次读取可能跨多个采样：按采样逐个定位读取，把结果拼进目标缓冲。
    private func copyInto(dst: Array<UInt8>, start: Int64, want: Int64): Int64 {
        ensureOpen()
        let total = length()
        if (_pos >= total || want <= 0) {
            return 0
        }
        var limit = want
        let remain = total - _pos
        if (limit > remain) {
            limit = remain
        }
        var got: Int64 = 0
        while (got < limit) {
            let at = _pos + got
            let idx = indexAt(at)
            let base = if (idx == 0) {
                0
            } else {
                _ends[idx - 1]
            }
            let local = at - base
            let avail = _sizes[idx] - local
            var take = limit - got
            if (take > avail) {
                take = avail
            }
            _file.seekTo(_offsets[idx] + local)
            let chunk = _file.readExact(take)
            var k: Int64 = 0
            while (k < take) {
                dst[start + got + k] = chunk[k]
                k += 1
            }
            got += take
        }
        _pos += got
        got
    }

    public func readSome(buf: Array<UInt8>): Int64 {
        copyInto(buf, 0, buf.size)
    }

    public func readExact(n: Int64): Array<UInt8> {
        ensureOpen()
        let out = Array<UInt8>(n, repeat: 0)
        var got: Int64 = 0
        while (got < n) {
            let r = copyInto(out, got, n - got)
            if (r <= 0) {
                throw CorruptedFileException(
                    "MP4 内 MP3 流提前结束（需 ${n} 字节，已得 ${got}）：${_path}"
                )
            }
            got += r
        }
        out
    }
}

/// MP4/MP3 容器读取器：解析轨道采样表，交给既有 `Mp3FormatReader`。
///
/// 门面只在 `mp4TrackCodec()` 判定为 `mp3` 时构造它；AAC/未知编码不会走到这里。
protected class Mp4Mp3FormatReader <: FormatReader {
    private let _inner: Mp3FormatReader

    /// 打开 MP4 文件里的 MP3 轨道。
    public init(path: String) {
        this(FileByteSource(path), path)
    }

    /// 从任意可定位数据源打开（`openBytes` 的内存源走这里）。
    protected init(src: SeekableByteSource, path: String) {
        try {
            let track = mp4ReadAudioTrack(src, path)
            if (track.codec != "mp3") {
                throw FormatNotSupportedException(
                    "MP4 内音频编码为 ${track.codec}，本读取器只处理 MP3 轨道：${path}"
                )
            }
            let sampleSource = Mp4Mp3SampleSource(src, track.sampleOffsets, track.sampleSizes, path)
            this._inner = Mp3FormatReader(sampleSource, path)
        } catch (e: Exception) {
            src.close()
            throw e
        }
    }

    public func tracks(): Array<Track> {
        _inner.tracks()
    }

    public func nextPacket(): ?Packet {
        _inner.nextPacket()
    }

    public func seekTo(timestampMs: Int64): Int64 {
        _inner.seekTo(timestampMs)
    }

    public func metadata(): Tag {
        _inner.metadata()
    }

    public func info(): AudioInfo {
        _inner.info()
    }

    public func close(): Unit {
        _inner.close()
    }

    public func isClosed(): Bool {
        _inner.isClosed()
    }

    public func sampleRate(): Int64 {
        _inner.sampleRate()
    }

    public func channels(): Int64 {
        _inner.channels()
    }

    public func totalFrames(): Int64 {
        _inner.totalFrames()
    }
}
