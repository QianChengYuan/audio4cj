package audio4cj.format

import audio4cj.core.*
import audio4cj.meta.*
import audio4cj.pcm.f32ToBytes
import audio4cj.pcm.readUInt32LE
import std.collection.ArrayList

/* ============================================================================
 * Ogg Vorbis demuxer + 解码装配（FormatReader 实现）
 *
 * 【为什么不能照搬 Ogg-FLAC 的"页体拼接"】
 *   Ogg-FLAC 的解码器只认一条连续字节流，packet 边界对它没有意义，所以
 *   ogg_flac_source.cj 可以直接把所有页体接起来。Vorbis 完全相反：
 *   每个音频 packet 自带 mode/floor/residue 的完整状态，**必须按 packet 边界**
 *   交给解码内核；跨页 packet 的字节要按 lacing 值重组。因此本文件实现
 *   一个真正的 Ogg packet reader，而不是字节源适配器。
 *
 * 【分块交付】
 *   一个 Vorbis packet 通常只产出约 1/2 块大小（几百到一千帧）。若一包一个
 *   Packet，上层 FrameStream 的调用次数会非常多。这里累积到约
 *   VORBIS_CHUNK_FRAMES 帧再交付，Packet.data 是**已解码的 f32 交错 PCM 字节**
 *   （与 MP3 / FLAC 一致），VorbisPcmDecoder 只做字节视角转换。
 *
 * 【总帧数与尾部裁剪】
 *   Ogg 最后一页的 granule position 就是全流 PCM 总帧数（含首包 priming 的
 *   扣除）。初始化时扫描一遍页头（只 seek 过页体，不解码）拿到它，
 *   既用于 info().totalFrames，也用于把最后一包多解出的 padding 裁掉。
 *   这一步是必要的：Vorbis 的最后一个 packet 通常不是整块。
 *
 * 【seek】
 *   第一版刻意不实现 granule 页级定位，而是"重开 + 从流首解码丢弃到目标帧"。
 *   最坏 O(n)，但状态机只有一条路径，正确性容易保证；返回实际落点毫秒。
 *   后续若要做页级定位，只需替换 seekTo 内部的推进方式，decode 内核不变。
 *
 * 【CRC】
 *   每页整页校验（CRC 字段先置零），与 ogg_flac_source.cj 同一套
 *   crc32Ogg。损坏页不会被静默喂给解码器。
 * ========================================================================== */

/// 每块交付的目标帧数（约 0.09 秒 @44.1kHz）。
private let VORBIS_CHUNK_FRAMES: Int64 = 4096

/// Ogg 页头长度。
private let VORBIS_OGG_HEADER_SIZE: Int64 = 27

/// Ogg 页头类型位。
private let VORBIS_OGG_HTYPE_CONTINUED: UInt8 = 0x01
private let VORBIS_OGG_HTYPE_BOS: UInt8 = 0x02
private let VORBIS_OGG_HTYPE_EOS: UInt8 = 0x04

/// Ogg 文件布局扫描结果（只读页头，不解码音频）。
protected struct OggStreamLayout {
    /// 文件第一条逻辑流的 serial（解码主键）。
    let firstSerial: Int64
    /// 各逻辑流末页 granule 之和；单流时即该流末 granule，无有效 granule 时为 -1。
    let totalFrames: Int64
    /// 是否包含多条逻辑流（链式 Ogg）。
    let chained: Bool
    /// 各逻辑流的累计帧数边界：第 i 段结束于第 `segmentEnds[i]` 帧。
    ///
    /// Vorbis 的最后一个 packet 会越过 granule 继续产出 overlap 尾巴，单流时
    /// 由"总帧数"一刀裁掉；链式流里每段都有自己的 granule，必须在段边界裁，
    /// 否则前段的 padding 会混进后段的开头（整体错位）。
    let segmentEnds: ArrayList<Int64>

    init(firstSerial: Int64, totalFrames: Int64, chained: Bool, segmentEnds: ArrayList<Int64>) {
        this.firstSerial = firstSerial
        this.totalFrames = totalFrames
        this.chained = chained
        this.segmentEnds = segmentEnds
    }
}

/// Ogg Vorbis 读取器。
protected class VorbisFormatReader <: FormatReader {
    private let _path: String
    private var _src: ByteSource
    private var _closed: Bool = false

    /// 选定逻辑流的 serial（文件中第一个 BOS 页）。
    private var _serial: Int64 = -1

    /// 三个头包解析出的配置与元数据。
    private var _setup: VorbisSetup = VorbisSetup()
    private var _core: ?VorbisDecoderCore = None
    private var _metadata: Tag = Tag()
    private var _sampleRate: Int64 = 0
    private var _channels: Int64 = 0
    private var _totalFrames: Int64 = -1

    /// 文件是否由多条逻辑流首尾拼接（链式 Ogg）。
    ///
    /// 链式文件（`oggcat` 等工具拼接出的长音频）里每条逻辑流都有自己的
    /// BOS/EOS 与 granule 起点。此前的实现只认第一条流的 serial，后续逻辑流
    /// 的页面被整页跳过——表现为「只解出第一段，不报错」，是静默丢数据。
    /// 现在改为：第 N 条流 EOS 后继续找下一条 BOS 并重建解码内核，
    /// 总帧数取各段末 granule 之和。
    private var _chained: Bool = false

    /// 各逻辑流的累计帧数边界与当前所处段号（见 OggStreamLayout.segmentEnds）。
    private var _segmentEnds: ArrayList<Int64> = ArrayList<Int64>()
    private var _segmentIndex: Int64 = 0
    /// 当前段结束的累计帧数；-1 表示"用 _totalFrames"（单流语义）。
    private var _segmentEndFrames: Int64 = -1

    // ---- 当前页状态 ----
    private var _pageBody: Array<UInt8> = Array<UInt8>(0, repeat: 0)
    private var _pageLaces: Array<UInt8> = Array<UInt8>(0, repeat: 0)
    private var _pageLaceIndex: Int64 = 0
    private var _pageBodyOffset: Int64 = 0
    private var _curSerial: Int64 = -1
    private var _curHtype: UInt8 = 0
    private var _curGranule: Int64 = -1
    private var _curEos: Bool = false

    /// 跨页 packet 的暂存区。
    private var _pendingPacket: ArrayList<UInt8> = ArrayList<UInt8>()

    // ---- 交付状态 ----
    private var _framesDelivered: Int64 = 0
    private var _pendingPcm: ArrayList<Float32> = ArrayList<Float32>()
    private var _streamEnded: Bool = false
    private var _drained: Bool = false

    protected init(path: String) {
        _path = path
        _src = FileByteSource(path)
        try {
            openStream()
        } catch (e: Exception) {
            _src.close()
            throw e
        }
    }

    /// 从调用方提供的字节源构造（openBytes 内存直通）。
    protected init(source: ByteSource, path: String) {
        _path = path
        _src = source
        try {
            openStream()
        } catch (e: Exception) {
            source.close()
            throw e
        }
    }

    // ------------------------------------------------------------------
    // FormatReader
    // ------------------------------------------------------------------

    public func tracks(): Array<Track> {
        [Track(0, "vorbis", _sampleRate, _channels)]
    }

    public func nextPacket(): ?Packet {
        if (_closed) {
            throw ClosedResourceException("对已关闭的 Vorbis reader 执行操作：${_path}")
        }
        if (_drained) {
            return None
        }
        while (true) {
            let pendingFrames = _pendingPcm.size / _channels
            if (pendingFrames >= VORBIS_CHUNK_FRAMES) {
                break
            }
            if (_streamEnded) {
                break
            }
            match (nextRawPacket()) {
                case Some(raw) =>
                    // 解码内核必须每包现取：链式 Ogg 切换到下一段时
                    // nextRawPacket 会重建 _core，若在循环外缓存旧内核，
                    // 新流的头几个包会用上一段的内核状态解码（实测首块
                    // 输出 128 帧而非 576 帧、整体错位并少 896 帧）。
                    match (decoderCore().decodePacket(raw)) {
                        case Some(chunk) =>
                            var i: Int64 = 0
                            while (i < chunk.samples.size) {
                                _pendingPcm.add(chunk.samples[i])
                                i += 1
                            }
                        case None => ()
                    }
                case None => _streamEnded = true
            }
        }

        var frames = _pendingPcm.size / _channels
        // 段边界优先于全局总长：链式流每段各有自己的 granule，先按段裁，
        // 到边界就切下一段；单流时二者相同。
        let segmentLimit = if (_segmentEndFrames >= 0) {
            _segmentEndFrames
        } else {
            _totalFrames
        }
        if (segmentLimit >= 0) {
            let maxFrames = segmentLimit - _framesDelivered
            if (maxFrames <= 0) {
                if (tryNextChainedStream()) {
                    return nextPacket()
                }
                _drained = true
                _pendingPcm = ArrayList<Float32>()
                return None
            }
            if (frames > maxFrames) {
                frames = maxFrames
            }
        }
        if (frames <= 0) {
            if (_streamEnded) {
                if (tryNextChainedStream()) {
                    return nextPacket()
                }
                _drained = true
            }
            _pendingPcm = ArrayList<Float32>()
            return None
        }

        let sampleCount = frames * _channels
        let samples = Array<Float32>(sampleCount, repeat: 0.0)
        var i: Int64 = 0
        while (i < sampleCount) {
            samples[i] = _pendingPcm[i]
            i += 1
        }
        let rest = ArrayList<Float32>()
        i = sampleCount
        while (i < _pendingPcm.size) {
            rest.add(_pendingPcm[i])
            i += 1
        }
        _pendingPcm = rest

        let timestampMs = _framesDelivered * 1000 / _sampleRate
        let durationMs = frames * 1000 / _sampleRate
        _framesDelivered += frames
        if (_totalFrames >= 0 && _framesDelivered >= _totalFrames) {
            _drained = true
        }
        Packet(0, f32ToBytes(samples), timestampMs, durationMs)
    }

    public func seekTo(timestampMs: Int64): Int64 {
        if (_closed) {
            throw ClosedResourceException("对已关闭的 Vorbis reader 执行操作：${_path}")
        }
        var targetMs = timestampMs
        if (targetMs < 0) {
            targetMs = 0
        }
        // 饱和换算：timestampMs 取 Int64.Max 时直接乘 _sampleRate 会抛标准库
        // OverflowException（历史缺陷）；WAV/FLAC/MP3 已统一走该函数，此处对齐。
        var targetFrame = msToFramesSaturating(targetMs, _sampleRate)
        if (_totalFrames >= 0 && targetFrame > _totalFrames) {
            targetFrame = _totalFrames
        }

        // 重开并重新定位到音频数据起点（三个头包之后）。不重新扫描 granule：
        // _setup / _metadata / _totalFrames 已在 init 时固定。
        _src.reopen()
        resetPageState()
        if (!readPage()) {
            throw CorruptedFileException("Vorbis seek 时文件为空：${_path}")
        }
        if ((_curHtype & VORBIS_OGG_HTYPE_BOS) == 0) {
            throw CorruptedFileException("Vorbis seek 时首页缺少 BOS 标志：${_path}")
        }
        _serial = _curSerial
        var headerCount: Int64 = 0
        while (headerCount < 3) {
            match (nextRawPacket()) {
                case Some(_) => headerCount += 1
                case None => throw CorruptedFileException("Vorbis seek 时头包不足：${_path}")
            }
        }

        _core = VorbisDecoderCore(_setup)
        _framesDelivered = 0
        _pendingPcm = ArrayList<Float32>()
        _streamEnded = false
        _drained = false
        // 链式流：seek 回到第一段，段边界从头部重新累计。
        _segmentIndex = 0
        _segmentEndFrames = if (_segmentEnds.size > 0) {
            _segmentEnds[0]
        } else {
            -1
        }

        // 注意：不能用循环外的 core。链式 Ogg 在这里可能跨段，
        // tryNextChainedStream() 会重建 _core，继续用旧实例解新流的包
        // 会得到错位 PCM（首块帧数错、整段少帧且逐样本都不同）。
        while (_framesDelivered < targetFrame && !_streamEnded) {
            match (nextRawPacket()) {
                case Some(raw) => match (decoderCore().decodePacket(raw)) {
                    case Some(chunk) =>
                        // 段边界裁剪：granule 之外的那一小截是编码器 overlap 尾巴，
                        // 不是可交付音频。若把整块都计入 _framesDelivered，越过段尾
                        // 后 tryNextChainedStream() 的 keep = (end - delivered)*ch
                        // 会变成负数，把下一段的真实帧也清掉（seek 后整段错位）。
                        let segLimit = if (_segmentEndFrames >= 0) {
                            _segmentEndFrames
                        } else {
                            _totalFrames
                        }
                        var chunkFrames = chunk.frames
                        if (segLimit >= 0 && _framesDelivered + chunkFrames > segLimit) {
                            chunkFrames = segLimit - _framesDelivered
                            if (chunkFrames < 0) {
                                chunkFrames = 0
                            }
                        }
                        let need = targetFrame - _framesDelivered
                        if (chunkFrames <= need) {
                            _framesDelivered += chunkFrames
                        } else {
                            // 目标落在块中间：把剩余样本留到 _pendingPcm，
                            // 下一次 nextPacket 从 targetFrame 继续交付。
                            let rest = ArrayList<Float32>()
                            var idx = need * _channels
                            let end = chunkFrames * _channels
                            while (idx < end) {
                                rest.add(chunk.samples[idx])
                                idx += 1
                            }
                            _pendingPcm = rest
                            _framesDelivered = targetFrame
                        }
                    case None => ()
                }
                case None => _streamEnded = true
            }
        }

        if (_totalFrames >= 0 && _framesDelivered >= _totalFrames) {
            _drained = true
        }
        _framesDelivered * 1000 / _sampleRate
    }

    public func metadata(): Tag {
        _metadata
    }

    public func info(): AudioInfo {
        let durationMs = if (_totalFrames >= 0 && _sampleRate > 0) {
            // 夹住乘法：_totalFrames 来自文件尾部 granule，虽然 readGranule 已
            // 拒绝最高位，仍可能大到 *1000 溢出（抛出标准库异常）。
            if (_totalFrames > Int64.Max / 1000) {
                Int64.Max / _sampleRate
            } else {
                _totalFrames * 1000 / _sampleRate
            }
        } else {
            0
        }
        AudioInfo(_sampleRate, _channels, 32, durationMs, _totalFrames)
    }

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
    // 装配用只读访问器（facade 在构造 Decoder 时需要）
    // ------------------------------------------------------------------

    public func sampleRate(): Int64 {
        _sampleRate
    }

    public func channels(): Int64 {
        _channels
    }

    public func totalFrames(): Int64 {
        _totalFrames
    }

    // ------------------------------------------------------------------
    // 初始化：定位流、扫描 granule、解析三个头包
    // ------------------------------------------------------------------

    private func openStream(): Unit {
        // 先扫全文页头：拿到首条流 serial、链式段数与该文件的总帧数。
        // 单流文件的 totalFrames 就是末页 granule（与旧实现一致）。
        let layout = scanStreamLayout()
        _chained = layout.chained
        _segmentEnds = layout.segmentEnds
        _segmentIndex = 0
        _segmentEndFrames = if (_segmentEnds.size > 0) {
            _segmentEnds[0]
        } else {
            -1
        }

        _src.reopen()
        resetPageState()

        if (!readPage()) {
            throw CorruptedFileException("Ogg 文件为空：没有任何页面（${_path}）")
        }
        if ((_curHtype & VORBIS_OGG_HTYPE_BOS) == 0) {
            throw CorruptedFileException("Ogg 首个页面缺少 BOS 标志，不是规范的 Ogg 流（${_path}）")
        }
        _serial = _curSerial

        let identification = match (nextRawPacket()) {
            case Some(p) => p
            case None => throw CorruptedFileException("Vorbis identification 头包缺失：${_path}")
        }
        let comment = match (nextRawPacket()) {
            case Some(p) => p
            case None => throw CorruptedFileException("Vorbis comment 头包缺失：${_path}")
        }
        let setupPacket = match (nextRawPacket()) {
            case Some(p) => p
            case None => throw CorruptedFileException("Vorbis setup 头包缺失：${_path}")
        }

        _setup = VorbisSetup.parse(identification, setupPacket)
        VorbisSetup.validateComment(comment)
        _metadata = parseVorbisComment(comment[7..comment.size])
        _sampleRate = _setup.sampleRate
        _channels = _setup.channels
        _totalFrames = layout.totalFrames
        _core = VorbisDecoderCore(_setup)
        _framesDelivered = 0
        _pendingPcm = ArrayList<Float32>()
        _streamEnded = false
        _drained = false
    }

    /// 扫描全文页头，得到首条流的 serial、链式段数与总帧数。
    ///
    /// 【为什么在 open 阶段就扫全文】
    ///   info().totalFrames / durationMs 必须立刻可用；链式文件的总时长是各段
    ///   末 granule 之和，无法只靠"文件末尾那一个 granule"得到。扫描只读
    ///   27 字节页头 + 段表，页体一律 seek 跳过，代价 O(页数)（4 KB/页的
    ///   10 分钟音频约 2500 页），与逐页解码相比可以忽略。
    private func scanStreamLayout(): OggStreamLayout {
        _src.reopen()
        var firstSerial: Int64 = -1
        var total: Int64 = 0
        var streams: Int64 = 0
        var segSerial: Int64 = -1
        var segLast: Int64 = -1
        var segEnded = false
        let ends = ArrayList<Int64>()
        while (true) {
            let head = readFully(VORBIS_OGG_HEADER_SIZE)
            if (head == None) {
                break
            }
            let h = head.getOrThrow()
            if (!(h[0] == 0x4F && h[1] == 0x67 && h[2] == 0x67 && h[3] == 0x53)) {
                throw CorruptedFileException("Ogg 页起始处缺少 \"OggS\" 捕获模式（${_path}）")
            }
            if (h[4] != 0) {
                throw CorruptedFileException("Ogg 结构版本为 ${h[4]}，本实现只支持 0（${_path}）")
            }
            let serial = Int64(readUInt32LE(h, 14))
            let htype = h[5]
            let granule = readGranule(h)
            let isBos = (htype & VORBIS_OGG_HTYPE_BOS) != 0
            let isEos = (htype & VORBIS_OGG_HTYPE_EOS) != 0
            let segCount = Int64(h[26])
            let table = match (readFully(segCount)) {
                case Some(t) => t
                case None => throw CorruptedFileException("Ogg 段表被截断（${_path}）")
            }
            var bodyLen: Int64 = 0
            var i: Int64 = 0
            while (i < segCount) {
                bodyLen += Int64(table[i])
                i += 1
            }
            if (firstSerial < 0) {
                firstSerial = serial
            }
            if (isBos && segSerial < 0) {
                segSerial = serial
                segLast = -1
                segEnded = false
            } else if (isBos && segEnded) {
                // 上一段已 EOS，这个 BOS 才是真正的链式下一段。
                if (segLast >= 0) {
                    total += segLast
                }
                ends.add(total)
                streams += 1
                segSerial = serial
                segLast = -1
                segEnded = false
            }
            // 其余 BOS（上一段未结束时出现）属于同一文件里的并行复用流
            // （音视频复用、Skeleton 等），不参与分段：只解第一段，
            // 但也不能把它的 granule 计入时长。
            if (serial == segSerial && !isBos) {
                if (granule >= 0) {
                    segLast = granule
                }
                if (isEos) {
                    segEnded = true
                }
            }
            if (bodyLen > 0) {
                _src.skip(bodyLen)
            }
        }
        if (segSerial >= 0) {
            if (segLast >= 0) {
                total += segLast
            }
            ends.add(total)
            streams += 1
        }
        OggStreamLayout(firstSerial, if (streams > 0) { total } else { -1 }, streams > 1, ends)
    }

    // ------------------------------------------------------------------
    // Ogg 页读取 / packet 重组
    // ------------------------------------------------------------------

    /// 读下一页到 _pageBody / _pageLaces，并整页校验 CRC。
    /// 返回 false 表示源在页边界处干净结束。
    private func readPage(): Bool {
        let head = readFully(VORBIS_OGG_HEADER_SIZE)
        if (head == None) {
            return false
        }
        let h = head.getOrThrow()
        if (!(h[0] == 0x4F && h[1] == 0x67 && h[2] == 0x67 && h[3] == 0x53)) {
            throw CorruptedFileException("Ogg 页面起始处缺少 \"OggS\" 捕获模式（${_path}）")
        }
        if (h[4] != 0) {
            throw CorruptedFileException("Ogg 结构版本为 ${h[4]}，本实现只支持 0（${_path}）")
        }

        let segCount = Int64(h[26])
        let table = match (readFully(segCount)) {
            case Some(t) => t
            case None => throw CorruptedFileException("Ogg 段表被截断（${_path}）")
        }
        var bodyLen: Int64 = 0
        var i: Int64 = 0
        while (i < segCount) {
            bodyLen += Int64(table[i])
            i += 1
        }
        let body = match (readFully(bodyLen)) {
            case Some(b) => b
            case None => throw CorruptedFileException("Ogg 页体被截断（${_path}）")
        }

        // CRC 覆盖整页，计算前必须把页头里的 CRC 字段置零。
        let page = Array<UInt8>(VORBIS_OGG_HEADER_SIZE + segCount + bodyLen, repeat: 0)
        i = 0
        while (i < VORBIS_OGG_HEADER_SIZE) {
            page[i] = h[i]
            i += 1
        }
        page[22] = 0
        page[23] = 0
        page[24] = 0
        page[25] = 0
        i = 0
        while (i < segCount) {
            page[VORBIS_OGG_HEADER_SIZE + i] = table[i]
            i += 1
        }
        i = 0
        while (i < bodyLen) {
            page[VORBIS_OGG_HEADER_SIZE + segCount + i] = body[i]
            i += 1
        }
        let stored = readUInt32LE(h, 22)
        let actual = crc32Ogg(page, 0, page.size)
        if (stored != actual) {
            throw CorruptedFileException("Ogg 页 CRC 校验失败：页头 ${stored}，实算 ${actual}（${_path}）")
        }

        _pageBody = body
        _pageLaces = table
        _pageLaceIndex = 0
        _pageBodyOffset = 0
        _curSerial = Int64(readUInt32LE(h, 14))
        _curHtype = h[5]
        _curGranule = readGranule(h)
        _curEos = ((_curHtype & VORBIS_OGG_HTYPE_EOS) != 0) && (_curSerial == _serial)
        true
    }

    /// 取下一个完整 packet（只处理选定 serial），None 表示流正常结束。
    private func nextRawPacket(): ?Array<UInt8> {
        while (true) {
            if (_pageLaceIndex < _pageLaces.size) {
                let lace = Int64(_pageLaces[_pageLaceIndex])
                _pageLaceIndex += 1
                var i: Int64 = 0
                while (i < lace) {
                    _pendingPacket.add(_pageBody[_pageBodyOffset + i])
                    i += 1
                }
                _pageBodyOffset += lace
                if (lace < 255) {
                    let packet = _pendingPacket.toArray()
                    _pendingPacket = ArrayList<UInt8>()
                    return packet
                }
                continue
            }

            if (_curEos) {
                if (_pendingPacket.size > 0) {
                    throw CorruptedFileException("Ogg Vorbis 流在 packet 中途结束（EOS 页缺少终止 lacing）")
                }
                // 链式 Ogg：当前逻辑流结束后接上下一段，而不是当作文件结束。
                if (tryNextChainedStream()) {
                    continue
                }
                return None
            }

            if (!readPage()) {
                if (_pendingPacket.size > 0) {
                    throw CorruptedFileException("Ogg Vorbis 流在文件末尾的 packet 中途结束")
                }
                return None
            }

            if (_curSerial != _serial) {
                // 其他逻辑流的页面：整页跳过（_curEos 已按 serial 过滤）。
                _pageLaceIndex = _pageLaces.size
                continue
            }

            let continued = (_curHtype & VORBIS_OGG_HTYPE_CONTINUED) != 0
            if (_pendingPacket.size > 0 && !continued) {
                throw CorruptedFileException("Ogg Vorbis packet 跨页但下一页缺少 continued 标志")
            }
            if (_pendingPacket.size == 0 && continued) {
                throw CorruptedFileException("Ogg Vorbis 页面续包标志与 packet 边界不一致")
            }
        }
        // 理论不可达（上面的 while true 只会 return / throw）；仅为让返回类型
        // 在所有控制流上都成立。
        None
    }

    /// 当前逻辑流 EOS 之后，尝试接上下一条流（链式 Ogg）。
    ///
    /// 【为什么不是"页体拼接"】Vorbis 解码内核的状态按 packet 推进，每段
    /// 逻辑流都有独立的 setup 与解码状态，必须重建内核，而不是把字节接起来。
    ///
    /// 【取舍】只续接采样率/声道数完全一致的下一段：两段 PCM 才能落在同一条
    /// 时间轴上。参数不一致时抛 FormatNotSupportedException —— 静默截断正是
    /// 本次要修的缺陷。元数据取第一段的 comment，后续段只做合法性校验。
    private func tryNextChainedStream(): Bool {
        if (!_chained) {
            return false
        }
        // 先按本段 granule 裁掉重叠尾巴：Vorbis 的最后一个 packet 会越过
        // granule 继续产出 overlap 样本，单流时由总帧数一刀裁掉；链式流里
        // 若不在此处裁，前段 padding 会混进后段开头（整体错位）。
        if (_segmentIndex < _segmentEnds.size) {
            let end = _segmentEnds[_segmentIndex]
            let keep = (end - _framesDelivered) * _channels
            if (keep <= 0) {
                _pendingPcm = ArrayList<Float32>()
            } else if (keep < _pendingPcm.size) {
                let trimmed = ArrayList<Float32>()
                var i: Int64 = 0
                while (i < keep) {
                    trimmed.add(_pendingPcm[i])
                    i += 1
                }
                _pendingPcm = trimmed
            }
        }

        var found = false
        while (readPage()) {
            if ((_curHtype & VORBIS_OGG_HTYPE_BOS) != 0) {
                found = true
                break
            }
            // 非 BOS 页（上一条流的残余页等）：整页跳过。
            _pageLaceIndex = _pageLaces.size
        }
        if (!found) {
            return false
        }

        let newSerial = _curSerial
        _pendingPacket = ArrayList<UInt8>()
        _serial = newSerial
        _curEos = ((_curHtype & VORBIS_OGG_HTYPE_EOS) != 0) && (_curSerial == _serial)

        let identification = match (nextRawPacket()) {
            case Some(p) => p
            case None => throw CorruptedFileException("链式 Ogg 后续逻辑流缺少 identification 头包：${_path}")
        }
        let comment = match (nextRawPacket()) {
            case Some(p) => p
            case None => throw CorruptedFileException("链式 Ogg 后续逻辑流缺少 comment 头包：${_path}")
        }
        let setupPacket = match (nextRawPacket()) {
            case Some(p) => p
            case None => throw CorruptedFileException("链式 Ogg 后续逻辑流缺少 setup 头包：${_path}")
        }
        let setup = VorbisSetup.parse(identification, setupPacket)
        VorbisSetup.validateComment(comment)
        if (setup.sampleRate != _sampleRate || setup.channels != _channels) {
            throw FormatNotSupportedException("链式 Ogg 各段参数不一致（前段 ${_sampleRate} Hz/${_channels} 声道，后段 ${setup.sampleRate} Hz/${setup.channels} 声道），无法拼接解码：${_path}")
        }
        _setup = setup
        _core = VorbisDecoderCore(setup)
        _segmentIndex += 1
        _segmentEndFrames = if (_segmentIndex < _segmentEnds.size) {
            _segmentEnds[_segmentIndex]
        } else {
            -1
        }
        true
    }

    private func resetPageState(): Unit {
        _pageBody = Array<UInt8>(0, repeat: 0)
        _pageLaces = Array<UInt8>(0, repeat: 0)
        _pageLaceIndex = 0
        _pageBodyOffset = 0
        _curSerial = -1
        _curHtype = 0
        _curGranule = -1
        _curEos = false
        _pendingPacket = ArrayList<UInt8>()
    }

    /// 精确读 n 字节；一个字节都读不到时返回 None（干净 EOF）。
    private func readFully(n: Int64): ?Array<UInt8> {
        let out = Array<UInt8>(n, repeat: 0)
        var got: Int64 = 0
        while (got < n) {
            let scratch = Array<UInt8>(n - got, repeat: 0)
            let r = _src.readSome(scratch)
            if (r <= 0) {
                if (got == 0) {
                    return None
                }
                throw CorruptedFileException("Ogg 页在文件末尾被截断（需 ${n} 字节，已得 ${got}）：${_path}")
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

    private func decoderCore(): VorbisDecoderCore {
        match (_core) {
            case Some(c) => c
            case None => throw CorruptedFileException("Vorbis 解码内核尚未初始化：${_path}")
        }
    }

    /// 读 8 字节小端 granule position；全 0xFF 表示"无 packet 在此页结束"。
    ///
    /// granule 是未校验的文件字段：hi 最高位为 1 时 `hi * 2^32` 会溢出 Int64
    /// （实测 hi=0x80000000 即可让 open 阶段抛标准库 OverflowException）。
    /// 这类值不可能是合法采样位置（2^63 样本 ≈ 数百万年），按"位置未知"处理。
    private func readGranule(h: Array<UInt8>): Int64 {
        let lo = Int64(readUInt32LE(h, 6))
        let hi = Int64(readUInt32LE(h, 10))
        if (hi == 0xFFFFFFFF && lo == 0xFFFFFFFF) {
            return -1
        }
        if (hi > 0x7FFFFFFF) {
            return -1
        }
        hi * 4294967296 + lo
    }
}
