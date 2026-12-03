package audio4cj.format

import audio4cj.core.ClosedResourceException
import audio4cj.core.CorruptedFileException
import std.fs.*
import std.io.* // SeekPosition 定义于 std.io（Seekable 接口所在包）

/* ============================================================================
 * 字节源抽象 —— "音频字节流从哪里来"（审查改进方向 3.1 的落地）
 *
 * 【为什么需要它】
 *   各容器读取器（FLAC / MP3 / WAV / Ogg-FLAC）真正依赖的只有一件事：
 *   **能按顺序拿到容器约定的字节流**，而与"字节来自裸文件还是内存"无关。
 *   把这件事抽出来之后，`AudioFile.openBytes` 可以把内存字节直接喂给
 *   任何读取器，不再需要"写临时文件再按路径打开"的桥接。
 *
 * 【虚拟偏移：所有源上的偏移口径】
 *   源上的偏移一律是**容器解码流的偏移**：
 *     - 裸文件容器（WAV/MP3/原生 FLAC）：偏移 N == 文件偏移 N
 *     - Ogg 封装：偏移 N == 重建流偏移 N（如何换算成文件偏移由源自理，
 *       见 ogg_flac_source.cj 的"虚拟偏移"说明）
 *   解码器的窗口偏移 / 游标 / 首帧偏移 / SEEKTABLE 定位点全部按此口径记账，
 *   因此"换源"不影响任何记账逻辑。这一点必须守住：记账错位的表现是
 *   **静默的错位音频**，不会报错，只会听起来不对。
 *
 * 【两层接口】
 *   ByteSource           —— 顺序读取 + 回到起点（reopen）。所有容器够用。
 *   SeekableByteSource   —— 额外提供绝对定位（seekTo）与总长（length）。
 *                           WAV（INFO 块回跳）与 MP3（audioStart 定位、
 *                           标签读取）需要；Ogg 重建流给不出有意义的
 *                           绝对定位，故不在此层。
 *
 * 【为什么 skip 是独立方法，而不是"读掉再扔"的循环】
 *   跳过的量可能很大（SEEKTABLE 定位点可达文件后段），"读掉再扔"要为
 *   被跳过的内容分配缓冲。文件源能直接 seek 越过，内存源就是移动游标 ——
 *   接口留出这个方法，实现才有优化的余地。
 * ========================================================================== */
/// 顺序字节源。
protected interface ByteSource {
    /// 精确读取 n 字节；不足即抛异常（不做"读多少算多少"）。
    func readExact(n: Int64): Array<UInt8>

    /// 跳过 n 字节；**不足以跳满时抛异常**（与 readExact 同一口径）。
    ///
    /// 【为什么"跳不足"必须抛，而不是跳到哪算哪】源的读取位置与解码器的
    /// 游标 / 窗口偏移必须始终一致。若跳不足却静默返回，源已停在流末尾而
    /// 调用方仍按原偏移记账 —— 二者错位后取到的数据会"看起来正常但内容
    /// 错位"，属于最难查的一类缺陷。抛异常把它挡在当场。
    func skip(n: Int64): Unit

    /// 尽量填满 `buf`，返回实际读到的字节数；**0 表示数据流正常结束**。
    func readSome(buf: Array<UInt8>): Int64

    /// 回到流起点（0 偏移），并复位源内部状态。
    ///
    /// 【为什么是"回到起点"而不是随机 seek】seek 的目标可能落在当前读取
    /// 位置**之前**，而窗口只前向回填。对文件实现这是"重开文件"（既回避
    /// "能否后退"的问题，也顺带复位页缓存等内部状态）；对内存实现是
    /// 游标归零。
    func reopen(): Unit

    /// 释放底层资源（幂等）。
    func close(): Unit
}

/// 可随机定位的字节源（在顺序能力之上追加绝对定位、位置查询与总长）。
protected interface SeekableByteSource <: ByteSource {
    /// 绝对定位到流内偏移 `offset`（0 = 流起点）。
    ///
    /// 越界（offset < 0 或 > length）抛 `CorruptedFileException`；
    /// 定位到 length（流末尾）合法，此后 readSome 返回 0。
    func seekTo(offset: Int64): Unit

    /// 当前读取位置（流内偏移；0 = 流起点）。
    func pos(): Int64

    /// 流总字节数。
    func length(): Int64
}

/// 精确读取的公共实现：从 `src` 逐次 `readSome` 拼满 n 字节，不足即抛。
///
/// FileByteSource 与 OggFlacByteSource 共用（此前是两份逐字节同构的拷贝，
/// 修一处漏一处的风险）；`label` 用于异常消息标识来源（路径或容器名）。
/// MemoryByteSource 不走此路径 —— 它持有原数组，可用 O(1) 切片直取。
protected func readExactFrom(src: ByteSource, n: Int64, label: String): Array<UInt8> {
    let out = Array<UInt8>(n, repeat: 0)
    var got: Int64 = 0
    while (got < n) {
        let scratch = Array<UInt8>(n - got, repeat: 0)
        let r = src.readSome(scratch)
        if (r <= 0) {
            throw CorruptedFileException("${label}：字节流提前结束（需 ${n} 字节，已得 ${got}）")
        }
        var i: Int64 = 0
        while (i < r) {
            out[got + i] = scratch[i]
            i += 1
        }
        got += r
    }
    out
}

/// 裸文件字节源：源偏移与文件偏移一一对应。
protected class FileByteSource <: SeekableByteSource {
    private let _path: String
    private var _file: File
    private var _pos: Int64 = 0
    private var _closed: Bool = false

    protected init(path: String) {
        this._path = path
        this._file = File(path, Read)
    }

    /// 精确读取 n 字节；不足则抛异常（公共实现见 readExactFrom）。
    /// _pos 由 readSome 逐次累计（成功时恰为 +n），此处不再重复累加。
    public func readExact(n: Int64): Array<UInt8> {
        readExactFrom(this, n, _path)
    }

    /// 跳过 n 字节：文件源直接定位越过（无需为被跳过的内容分配缓冲）。
    public func skip(n: Int64): Unit {
        seekTo(_pos + n)
    }

    public func readSome(buf: Array<UInt8>): Int64 {
        let r = _file.read(buf)
        if (r > 0) {
            _pos += r
        }
        r
    }

    public func seekTo(offset: Int64): Unit {
        if (offset < 0 || offset > _file.length) {
            throw CorruptedFileException("seek 越界（${offset}，文件长 ${_file.length}）：${_path}")
        }
        _file.seek(SeekPosition.Begin(offset))
        _pos = offset
    }

    public func pos(): Int64 {
        _pos
    }

    public func length(): Int64 {
        _file.length
    }

    public func reopen(): Unit {
        _file.close()
        _file = File(_path, Read)
        _pos = 0
    }

    public func close(): Unit {
        if (!_closed) {
            _closed = true
            _file.close()
        }
    }
}

/// 内存字节源：字节全部驻留在数组里（`openBytes` 的直通载体）。
///
/// reopen = 游标归零；seekTo = 游标赋值。无任何系统资源，close 为空操作。
protected class MemoryByteSource <: SeekableByteSource {
    private let _data: Array<UInt8>
    private var _pos: Int64 = 0

    /// 持有调用方传入的数组（不拷贝）：读取器的窗口/游标都不会修改它，
    /// 共享是安全的；拷贝一份反而让 openBytes 的内存占用翻倍。
    protected init(data: Array<UInt8>) {
        this._data = data
    }

    public func readExact(n: Int64): Array<UInt8> {
        if (_pos + n > _data.size) {
            throw CorruptedFileException("字节流提前结束（需 ${n} 字节，已得 ${_data.size - _pos}）")
        }
        let out = _data[_pos.._pos + n]
        _pos += n
        out
    }

    public func skip(n: Int64): Unit {
        if (n < 0 || _pos + n > _data.size) {
            throw CorruptedFileException("skip 越界（需跳 ${n} 字节，仅剩 ${_data.size - _pos}）")
        }
        _pos += n
    }

    public func readSome(buf: Array<UInt8>): Int64 {
        let remaining = _data.size - _pos
        if (remaining <= 0) {
            return 0
        }
        let take = if (buf.size < remaining) {
            buf.size
        } else {
            remaining
        }
        var i: Int64 = 0
        while (i < take) {
            buf[i] = _data[_pos + i]
            i += 1
        }
        _pos += take
        take
    }

    public func seekTo(offset: Int64): Unit {
        if (offset < 0 || offset > _data.size) {
            throw CorruptedFileException("seek 越界（${offset}，流长 ${_data.size}）")
        }
        _pos = offset
    }

    public func pos(): Int64 {
        _pos
    }

    public func length(): Int64 {
        _data.size
    }

    public func reopen(): Unit {
        _pos = 0
    }

    public func close(): Unit {
        // 内存源无系统资源；保持幂等空操作以对齐接口契约
    }
}
/// 调用方提供音频数据来源的公开扩展点（0.3.4）。
///
/// 【为什么需要它】`open(path)` 与 `openBytes` 覆盖了"磁盘文件"和"整段内存"，
/// 但网络流、数据库大字段、自定义容器、加密文件等场景既不想整体读进内存，
/// 也不希望先落盘。实现本接口即可把任意字节来源接到解码器上。
///
/// 【接口放在 format 包，而不是 facade】适配器必须实现本包内的
/// `SeekableByteSource`；把接口放在同一包内可以避免 format 反过来依赖 facade。
///
/// 【调用约定（务必照做，否则会出现静默错位而不是报错）】
///   - `read` 只允许返回 `<= count` 的字节数，返回 0 表示**正常结束**；
///   - `length()` 必须返回准确的总字节数（探测、seek 越界判断、FLAC 定位都依赖它）；
///   - `seek` 的 whence：0 = 起点、1 = 当前位置、2 = 末尾，返回定位后的绝对位置；
///   - 必须支持**任意位置**定位（读取器会回跳：WAV 的 INFO 块、MP3 的 audioStart、
///     FLAC 的 seektable 定位、以及 seekTo 的重开）；
///   - `close` 必须幂等；`AudioFile` 关闭或 `readAll()` 读完后会调用它。
public interface AudioSource {
    /// 读取至多 `count` 字节到 `buffer[offset .. offset+count]`；返回实际字节数，0 = 流结束。
    func read(buffer: Array<UInt8>, offset: Int64, count: Int64): Int64

    /// 定位并返回新位置。`whence`：0 = 起点，1 = 当前位置，2 = 末尾。
    func seek(offset: Int64, whence: Int64): Int64

    /// 当前绝对位置（从流起点算）。
    func position(): Int64

    /// 流的总字节数。
    func length(): Int64

    /// 释放底层资源（幂等）。
    func close(): Unit
}

/// 把公开的 `AudioSource` 适配成内部 `SeekableByteSource`。
///
/// 异常口径：一旦关闭，任何操作都抛 `ClosedResourceException`（与其它读取器
/// 一致）；越界定位抛 `CorruptedFileException`（与 FileByteSource 一致）。
protected class ExternalByteSource <: SeekableByteSource {
    private let _source: AudioSource
    private let _label: String
    private var _closed: Bool = false

    protected init(source: AudioSource, label: String) {
        this._source = source
        this._label = label
    }

    public func readExact(n: Int64): Array<UInt8> {
        ensureOpen()
        readExactFrom(this, n, _label)
    }

    public func skip(n: Int64): Unit {
        ensureOpen()
        seekTo(pos() + n)
    }

    public func readSome(buf: Array<UInt8>): Int64 {
        ensureOpen()
        if (buf.size == 0) {
            return 0
        }
        let r = _source.read(buf, 0, buf.size)
        if (r < 0 || r > buf.size) {
            throw CorruptedFileException("${_label}：自定义 AudioSource.read 返回了非法字节数 ${r}")
        }
        r
    }

    public func reopen(): Unit {
        ensureOpen()
        seekTo(0)
    }

    public func seekTo(offset: Int64): Unit {
        ensureOpen()
        let total = _source.length()
        if (offset < 0 || offset > total) {
            throw CorruptedFileException("seek 越界（${offset}，流长 ${total}）：${_label}")
        }
        _source.seek(offset, 0)
    }

    public func pos(): Int64 {
        ensureOpen()
        _source.position()
    }

    public func length(): Int64 {
        if (_closed) {
            throw ClosedResourceException("对已关闭的音频数据源执行操作：${_label}")
        }
        _source.length()
    }

    public func close(): Unit {
        if (!_closed) {
            _closed = true
            _source.close()
        }
    }

    private func ensureOpen(): Unit {
        if (_closed) {
            throw ClosedResourceException("对已关闭的音频数据源执行操作：${_label}")
        }
    }
}
