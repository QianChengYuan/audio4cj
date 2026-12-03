package audio4cj.format

import audio4cj.core.*
import std.collection.ArrayList

/* ============================================================================
 * MP4 音频轨道解析（采样表 + 编解码 cookie）—— v0.3.4
 *
 * 为什么需要单独一层：
 *   本库的读取器（FormatReader）面向"编码包序列"。MP4 把编码包放在 mdat 里、
 *   用 stbl 下的 stsz/stsc/stco/stts 四张表描述"每个包在哪、有多大、播多久"。
 *   因此 ALAC 解码要先把这四张表读出来，才能按包喂给解码内核。
 *
 * 只解析单轨音频：
 *   本库其余容器都只有一条音频流；MP4 理论上可多轨，这里取**第一条 hdlr 为
 *   `soun` 的轨道**，其余忽略（多轨选择属于上层产品决策，不在解码器范围内）。
 *
 * 支持范围（v0.3.4）：
 *   - 采样表：stsz（定长/变长）、stsc、stco/co64、stts（仅用于时长换算）
 *   - 编解码：`alac` 采样条目（ALAC）；`mp4a`+esds 仅识别 objectTypeIndication
 *     以便给出"是 AAC/MP3 而非 ALAC"的精确报错
 *   - 不支持：分片 MP4（moof）、加密（sinf 存在时直接拒绝）
 * ========================================================================== */

/// 单条 MP4 音频轨道的解析结果（不可变快照）。
protected struct Mp4AudioTrack {
    /// 采样条目类型：`alac` / `mp4a`。
    let entryType: String
    /// 编解码标识：`alac` / `mp3` / `aac` / `unknown`。
    let codec: String
    let sampleRate: Int64
    let channels: Int64
    let bitDepth: Int64
    /// 媒体时间标尺（mdhd timescale），用于把 stts 时长换算成秒。
    let timescale: Int64
    /// 声明总时长（timescale 单位）。
    let duration: Int64
    /// ALAC 每帧样本数（cookie 里的 frameLength）。
    let frameLength: Int64
    /// ALAC rice 参数（cookie 里的 history_mult / initial_history / rice_limit）。
    let riceHistoryMult: Int64
    let riceInitialHistory: Int64
    let riceLimit: Int64
    /// 每个编码包的绝对文件偏移与字节数（等长，索引一致）。
    let sampleOffsets: Array<Int64>
    let sampleSizes: Array<Int64>
    /// moov 在文件中的偏移与长度（供标签读取复用）。
    let moovOffset: Int64
    let moovSize: Int64

    init(
        entryType: String,
        codec: String,
        sampleRate: Int64,
        channels: Int64,
        bitDepth: Int64,
        timescale: Int64,
        duration: Int64,
        frameLength: Int64,
        riceHistoryMult: Int64,
        riceInitialHistory: Int64,
        riceLimit: Int64,
        sampleOffsets: Array<Int64>,
        sampleSizes: Array<Int64>,
        moovOffset: Int64,
        moovSize: Int64
    ) {
        this.entryType = entryType
        this.codec = codec
        this.sampleRate = sampleRate
        this.channels = channels
        this.bitDepth = bitDepth
        this.timescale = timescale
        this.duration = duration
        this.frameLength = frameLength
        this.riceHistoryMult = riceHistoryMult
        this.riceInitialHistory = riceInitialHistory
        this.riceLimit = riceLimit
        this.sampleOffsets = sampleOffsets
        this.sampleSizes = sampleSizes
        this.moovOffset = moovOffset
        this.moovSize = moovSize
    }

    /// 以帧为单位的声明总样本数（mdhd 时长），不可知时 -1。
    func declaredFrames(): Int64 {
        if (this.timescale <= 0 || this.duration <= 0 || this.sampleRate <= 0) {
            return -1
        }
        if (this.timescale == this.sampleRate) {
            return this.duration
        }
        this.duration * this.sampleRate / this.timescale
    }
}

// ----------------------------------------------------------------------------
// 大端读取小工具（format 包内的 mp4 解析只此一处需要；不依赖 meta 包的私有实现）
// ----------------------------------------------------------------------------

private func mp4U16(data: Array<UInt8>, at: Int64): Int64 {
    Int64(data[at]) * 256 + Int64(data[at + 1])
}

private func mp4U32(data: Array<UInt8>, at: Int64): Int64 {
    Int64(data[at]) * 16777216 + Int64(data[at + 1]) * 65536 +
        Int64(data[at + 2]) * 256 + Int64(data[at + 3])
}

private func mp4U64(data: Array<UInt8>, at: Int64): Int64 {
    mp4U32(data, at) * 4294967296 + mp4U32(data, at + 4)
}

private func mp4TypeAt(data: Array<UInt8>, at: Int64): String {
    String([
        Rune(data[at]), Rune(data[at + 1]), Rune(data[at + 2]), Rune(data[at + 3])
    ])
}

/// 一个 box 的位置与大小（`start` 指向 box 头，`bodyStart` 指向内容）。
private struct Mp4BoxPos {
    let start: Int64
    let bodyStart: Int64
    let size: Int64

    init(start: Int64, bodyStart: Int64, size: Int64) {
        this.start = start
        this.bodyStart = bodyStart
        this.size = size
    }
}

/// 在 `[start, end)` 内顺序遍历子 box，返回 (位置, 类型) 列表。
///
/// 这里刻意**不用回调**：回调要读调用方的 `var` 状态（已选的 box、已解析的字段），
/// 而仓颉不允许把捕获可变变量的闭包传给别的函数。返回列表让调用方用 for 循环处理，
/// 逻辑反而更直白。
private func mp4Children(
    data: Array<UInt8>,
    start: Int64,
    end: Int64
): Array<(Mp4BoxPos, String)> {
    let result = ArrayList<(Mp4BoxPos, String)>()
    var pos = start
    while (pos + 8 <= end) {
        var size = mp4U32(data, pos)
        let boxType = mp4TypeAt(data, pos + 4)
        var headerLen = 8
        if (size == 1) {
            if (pos + 16 > end) {
                break
            }
            size = mp4U64(data, pos + 8)
            headerLen = 16
        } else if (size == 0) {
            size = end - pos
        }
        if (size < headerLen || pos + size > end) {
            break
        }
        result.add((Mp4BoxPos(pos, pos + headerLen, size), boxType))
        pos += size
    }
    result.toArray()
}

/// 在 `[start, end)` 内找第一个类型为 `want` 的子 box。
private func mp4FindChild(
    data: Array<UInt8>, start: Int64, end: Int64, want: String
): ?Mp4BoxPos {
    for ((b, t) in mp4Children(data, start, end)) {
        if (t == want) {
            return b
        }
    }
    None
}

/// 顶层扫描：返回 (moov 偏移, moov 大小)；遇到 moof 视为分片 MP4。
private func mp4LocateMoov(
    source: SeekableByteSource, totalLen: Int64, path: String
): (Int64, Int64) {
    var pos = 0
    while (pos + 8 <= totalLen) {
        source.seekTo(pos)
        // 只先读 8 字节基础头：尾部最后一个 box 可能只剩 8 字节（如 free），
        // 无条件读 16 字节会把合法文件误报成「字节流提前结束」而不是继续找 moov。
        let head = source.readExact(8)
        var size = Int64(head[0]) * 16777216 + Int64(head[1]) * 65536 +
            Int64(head[2]) * 256 + Int64(head[3])
        let boxType = String([Rune(head[4]), Rune(head[5]), Rune(head[6]), Rune(head[7])])
        var headerLen = 8
        if (size == 1) {
            if (pos + 16 > totalLen) {
                throw CorruptedFileException("MP4 64 位 box 头越界：${path}")
            }
            size = mp4U64(source.readExact(8), 0)
            headerLen = 16
        } else if (size == 0) {
            size = totalLen - pos
        }
        if (boxType == "moof") {
            throw FormatNotSupportedException("分片 MP4（moof）暂不支持解码：${path}")
        }
        if (boxType == "moov") {
            return (pos, size)
        }
        if (size < headerLen) {
            break
        }
        pos += size
    }
    throw CorruptedFileException("MP4 缺少 moov box：${path}")
}

/// 读 esds，返回 objectTypeIndication（失败返回 -1）。
private func mp4EsdsObjectType(data: Array<UInt8>, start: Int64, end: Int64): Int64 {
    // esds 内容：version/flags(4)，随后是 ES_Descriptor（tag 0x03）
    var pos = start + 4
    if (pos >= end || data[pos] != 0x03u8) {
        return -1
    }
    pos += 1
    // 描述符长度是 7 位续长编码
    var len = 0
    var shift = 0
    while (pos < end && shift < 28) {
        let b = data[pos]
        pos += 1
        len = len | (Int64(b & 0x7Fu8) << shift)
        if ((b & 0x80u8) == 0u8) {
            break
        }
        shift += 7
    }
    // ES_ID(2) + flags(1)
    pos += 3
    if (pos >= end || data[pos] != 0x04u8) {
        return -1
    }
    // DecoderConfigDescriptor：tag(0x04) + **7 位续长编码**的长度 + objectTypeIndication。
    // 长度字段宽度随描述符长度变化（MP3 轨道常见 4 字节 80 80 80 0D，AAC 常见 1 字节）；
    // 旧代码固定 +2（只跳 1 字节长度），遇到多字节长度会把长度字节当成编码值。
    pos += 1
    shift = 0
    while (pos < end && shift < 28) {
        let b = data[pos]
        pos += 1
        if ((b & 0x80u8) == 0u8) {
            break
        }
        shift += 7
    }
    if (pos >= end) {
        return -1
    }
    Int64(data[pos])
}

/// 解析 stsd，返回 (entryType, codec, sampleRate, channels, bitDepth, alac cookie 字段)。
private func mp4ParseStsd(
    data: Array<UInt8>, start: Int64, end: Int64, path: String
): (String, String, Int64, Int64, Int64, Int64, Int64, Int64, Int64) {
    if (start + 8 > end) {
        throw CorruptedFileException("MP4 stsd 过短：${path}")
    }
    let entryCount = mp4U32(data, start + 4)
    if (entryCount < 1) {
        throw CorruptedFileException("MP4 音频轨道没有采样条目：${path}")
    }
    let entryStart = start + 8
    if (entryStart + 8 > end) {
        throw CorruptedFileException("MP4 采样条目越界：${path}")
    }
    let entrySize = mp4U32(data, entryStart)
    if (entrySize < 36 || entryStart + entrySize > end) {
        throw CorruptedFileException("MP4 采样条目长度非法：${path}")
    }
    let entryType = mp4TypeAt(data, entryStart + 4)
    if (entryType.startsWith("enc")) {
        // 加密轨道用 enca/encv 包裹真实采样条目，内部 sinf 描述加密方式；
        // 这里按 spec 直接拒绝，避免被当成未知编码给出误导性报错。
        throw FormatNotSupportedException("加密的 MP4 音频轨道（${entryType}）暂不支持：${path}")
    }
    // AudioSampleEntry：8 字节头之后 28 字节固定字段
    let fields = entryStart + 8
    var channels = mp4U16(data, fields + 16)
    var bitDepth = mp4U16(data, fields + 18)
    // samplerate 是 16.16 定点，取整数部分；但 96 kHz 这类高采样率
    // 在 stsd 里常被写成半值（FFmpeg 写 48000），以 ALAC cookie 为准更可靠。
    var sampleRate = mp4U32(data, fields + 24) / 65536
    var codec = "unknown"
    var frameLength = 0
    var riceHistoryMult = 0
    var riceInitialHistory = 0
    var riceLimit = 0
    var cookieBits = 0
    var cookieChannels = 0
    if (entryType == "alac") {
        codec = "alac"
    }
    // 子 box：alac cookie / esds / wave...
    // QuickTime 的音频采样条目会用 version=1，在标准 28 字节之后多 16 字节
    //（samplesPerPacket/bytesPerPacket/bytesPerFrame/bytesPerSample），
    // 子 box 起点随之移到 +44；包在 wave 里的 ALAC cookie 也常见于 .mov。
    let entryVersion = mp4U16(data, fields + 8)
    let childStart = fields + if (entryVersion == 1) { 44 } else { 28 }
    for ((b, t) in mp4Children(data, childStart, entryStart + entrySize)) {
        if (t == "alac" && b.size >= 36) {
            let (fl, rh, ri, rl, cb, cc, cr) = mp4ReadAlacCookie(data, b)
            frameLength = fl
            riceHistoryMult = rh
            riceInitialHistory = ri
            riceLimit = rl
            cookieBits = cb
            cookieChannels = cc
            if (cr > 0 && cr <= 768000) {
                sampleRate = cr
            }
        } else if (t == "wave") {
            // QuickTime 的音频采样条目把真实配置包在 wave box 里：
            //   wave { frma{type}, alac{36 字节 cookie}, ... }
            // 不展开这一层就会把 frameLength 当 0，把合法 .mov 判成损坏。
            for ((wb, wt) in mp4Children(data, b.bodyStart, b.start + b.size)) {
                if (wt == "alac" && wb.size >= 36) {
                    let (fl, rh, ri, rl, cb, cc, cr) = mp4ReadAlacCookie(data, wb)
                    frameLength = fl
                    riceHistoryMult = rh
                    riceInitialHistory = ri
                    riceLimit = rl
                    cookieBits = cb
                    cookieChannels = cc
                    if (cr > 0 && cr <= 768000) {
                        sampleRate = cr
                    }
                }
            }
        } else if (t == "esds") {
            codec = mp4ObjectTypeToCodec(mp4EsdsObjectType(data, b.bodyStart, b.start + b.size))
        }
    }
    // cookie 才是解码器真正使用的参数（libavcodec 也以 extradata 初始化）；
    // stsd 的 samplesize 有时写 0 或与 cookie 不符，因此 cookie 有效时优先。
    if (cookieBits > 0 && cookieBits <= 64) {
        bitDepth = cookieBits
    }
    if (cookieChannels > 0 && cookieChannels <= 32) {
        channels = cookieChannels
    }
    (entryType, codec, sampleRate, channels, bitDepth, frameLength,
        riceHistoryMult, riceInitialHistory, riceLimit)
}

/// 读取 ALAC cookie（36 字节，bodyStart 指向 version），
/// 返回 (frameLength, riceHistoryMult, riceInitialHistory, riceLimit,
///       位深, 声道, 采样率)；越界字段按 0 返回（由调用方决定是否采用）。
private func mp4ReadAlacCookie(
    data: Array<UInt8>, b: Mp4BoxPos
): (Int64, Int64, Int64, Int64, Int64, Int64, Int64) {
    // ALACSpecificConfig：size(4) tag(4) version(4) frameLength(4)
    //   compatibleVersion sampleSize(1) historyMult(1) initialHistory(1) riceLimit(1)
    //   channels(1) maxRun(2) maxFrameBytes(4) avgBitRate(4) sampleRate(4)
    // 注意 bodyStart 指向 version，因此 frameLength 在 +4、位深 +9、
    // 三个 rice 参数分别在 +10/+11/+12、声道在 +13、采样率在 +24。
    let c = b.bodyStart
    let frameLength = mp4U32(data, c + 4)
    (frameLength, Int64(data[c + 10]), Int64(data[c + 11]), Int64(data[c + 12]),
        Int64(data[c + 9]), Int64(data[c + 13]), mp4U32(data, c + 24))
}

private func mp4ObjectTypeToCodec(objType: Int64): String {
    if (objType == 0x6B || objType == 0x69) {
        return "mp3"
    } else if (objType == 0x40) {
        return "aac"
    } else if (objType == 0x67) {
        return "aac" // MPEG-2 AAC
    }
    "unknown"
}

/// 解析 stts，返回每包时长（timescale 单位）序列。
private func mp4ParseStts(data: Array<UInt8>, start: Int64, end: Int64): Array<Int64> {
    let durations = ArrayList<Int64>()
    if (start + 8 > end) {
        return []
    }
    let count = mp4U32(data, start + 4)
    var pos = start + 8
    var entry = 0
    while (entry < count && pos + 8 <= end) {
        let runLen = mp4U32(data, pos)
        let delta = mp4U32(data, pos + 4)
        var k = 0
        while (k < runLen) {
            durations.add(delta)
            k += 1
        }
        pos += 8
        entry += 1
    }
    durations.toArray()
}

/// 解析 stsz，返回每包字节数。
private func mp4ParseStsz(data: Array<UInt8>, start: Int64, end: Int64): Array<Int64> {
    if (start + 12 > end) {
        return []
    }
    let uniform = mp4U32(data, start + 4)
    let count = mp4U32(data, start + 8)
    // 采样数直接来自文件且用于预分配：畸形文件写 count=0xFFFFFFFF 会触发
    // 约 34 GB 的 Array 分配。这里按「50M 个采样」设上限（远超任何真实音频）。
    if (count > 50_000_000) {
        throw CorruptedFileException("MP4 stsz 采样数异常（${count}），文件可能已损坏")
    }
    let sizes = Array<Int64>(count, repeat: uniform)
    if (uniform != 0) {
        return sizes
    }
    var pos = start + 12
    var i = 0
    while (i < count && pos + 4 <= end) {
        sizes[i] = mp4U32(data, pos)
        pos += 4
        i += 1
    }
    sizes
}

/// 解析 stco / co64，返回 chunk 偏移表。
private func mp4ParseChunkOffsets(
    data: Array<UInt8>, start: Int64, end: Int64, wide: Bool
): Array<Int64> {
    if (start + 8 > end) {
        return []
    }
    let count = mp4U32(data, start + 4)
    let step = if (wide) {
        8
    } else {
        4
    }
    let offsets = ArrayList<Int64>()
    var pos = start + 8
    var i = 0
    while (i < count && pos + step <= end) {
        offsets.add(if (wide) {
            mp4U64(data, pos)
        } else {
            mp4U32(data, pos)
        })
        pos += step
        i += 1
    }
    offsets.toArray()
}

/// 解析 stsc，把 chunk 映射展开成每包偏移（配合 stsz / 偏移表）。
private func mp4ExpandSamples(
    chunkOffsets: Array<Int64>,
    sampleSizes: Array<Int64>,
    stscStart: Int64,
    data: Array<UInt8>,
    end: Int64
): (Array<Int64>, Array<Int64>) {
    let offsets = ArrayList<Int64>()
    let sizes = ArrayList<Int64>()
    if (stscStart + 8 > end) {
        return ([], [])
    }
    let entryCount = mp4U32(data, stscStart + 4)
    // 读成 (firstChunk, samplesPerChunk)
    let firsts = ArrayList<Int64>()
    let perChunk = ArrayList<Int64>()
    var pos = stscStart + 8
    var i = 0
    while (i < entryCount && pos + 12 <= end) {
        firsts.add(mp4U32(data, pos))
        perChunk.add(mp4U32(data, pos + 4))
        pos += 12
        i += 1
    }
    var sampleIndex = 0
    var entry = 0
    var chunk = 1
    while (chunk <= chunkOffsets.size) {
        while (entry + 1 < firsts.size && chunk >= firsts[entry + 1]) {
            entry += 1
        }
        let n = if (entry < perChunk.size) {
            perChunk[entry]
        } else {
            0
        }
        var k = 0
        var offset = chunkOffsets[chunk - 1]
        while (k < n && sampleIndex < sampleSizes.size) {
            offsets.add(offset)
            sizes.add(sampleSizes[sampleIndex])
            offset += sampleSizes[sampleIndex]
            sampleIndex += 1
            k += 1
        }
        chunk += 1
    }
    (offsets.toArray(), sizes.toArray())
}

/// 只读查看 MP4 文件第一条音频轨的编码标识（`alac` / `mp3` / `aac` / `unknown`）。
///
/// 门面需要先知道"能不能解"再决定装配哪条路径：ALAC 走 `Mp4AlacFormatReader`，
/// MP3 走 `Mp4Mp3FormatReader`，AAC/未知直接报不支持。这里只解析 moov，
/// 不读采样数据，代价是一次文件打开 + moov 解析。
public func mp4TrackCodec(path: String): String {
    let src = FileByteSource(path)
    try {
        let track = mp4ReadAudioTrack(src, path)
        track.codec
    } finally {
        src.close()
    }
}

/// 同 `mp4TrackCodec`，但面向内存字节（`openBytes` 的 MP4 分支）。
public func mp4TrackCodecOfBytes(bytes: Array<UInt8>): String {
    let src = MemoryByteSource(bytes)
    mp4ReadAudioTrack(src, "<memory:mp4>").codec
}

/// 读取 MP4 的第一条音频轨（不存在则抛 FormatNotSupportedException）。
protected func mp4ReadAudioTrack(
    source: SeekableByteSource, path: String
): Mp4AudioTrack {
    let totalLen = source.length()
    let (moovOffset, moovSize) = mp4LocateMoov(source, totalLen, path)
    source.seekTo(moovOffset)
    let moov = source.readExact(moovSize)
    // moov 内部的绝对偏移 = moov 偏移 + 相对偏移；后续全部用相对坐标解析
    var moovBody = 8
    if (mp4U32(moov, 0) == 1) {
        moovBody = 16
    }
    for ((b, t) in mp4Children(moov, moovBody, moovSize)) {
        if (t == "trak") {
            let parsed = mp4ParseTrak(moov, b, moovOffset, moovSize, path)
            match (parsed) {
                case Some(v) => return v
                case None => ()
            }
        }
    }
    throw FormatNotSupportedException("MP4 中没有音频轨道：${path}")
}

private func mp4ParseTrak(
    moov: Array<UInt8>,
    trak: Mp4BoxPos,
    moovOffset: Int64,
    moovSize: Int64,
    path: String
): ?Mp4AudioTrack {
    var handler = ""
    var timescale = 0
    var duration = 0
    var stsdStart = -1
    var stsdEnd = -1
    var sttsStart = -1
    var sttsEnd = -1
    var stszStart = -1
    var stcoStart = -1
    var stcoEnd = -1
    var stscStart = -1
    var stscEnd = -1
    var wide = false
    var stblEnd = -1
    let trakEnd = trak.start + trak.size
    // mdia → (mdhd, hdlr, minf → stbl → 表)
    for ((media, t0) in mp4Children(moov, trak.bodyStart, trakEnd)) {
        if (t0 == "mdia") {
            for ((bb, tt) in mp4Children(moov, media.bodyStart, media.start + media.size)) {
                if (tt == "mdhd") {
                    let v = Int64(moov[bb.bodyStart])
                    if (v == 1) {
                        if (bb.bodyStart + 32 <= bb.start + bb.size) {
                            timescale = mp4U32(moov, bb.bodyStart + 20)
                            duration = mp4U64(moov, bb.bodyStart + 24)
                        }
                    } else if (bb.bodyStart + 20 <= bb.start + bb.size) {
                        timescale = mp4U32(moov, bb.bodyStart + 12)
                        duration = mp4U32(moov, bb.bodyStart + 16)
                    }
                } else if (tt == "hdlr") {
                    if (bb.bodyStart + 12 <= bb.start + bb.size) {
                        handler = mp4TypeAt(moov, bb.bodyStart + 8)
                    }
                } else if (tt == "minf") {
                    for ((bbb, ttt) in mp4Children(moov, bb.bodyStart, bb.start + bb.size)) {
                        if (ttt == "stbl") {
                            stblEnd = bbb.start + bbb.size
                            for ((x, tx) in mp4Children(
                                moov, bbb.bodyStart, bbb.start + bbb.size
                            )) {
                                if (tx == "stsd") {
                                    stsdStart = x.bodyStart
                                    stsdEnd = x.start + x.size
                                } else if (tx == "stts") {
                                    sttsStart = x.bodyStart
                                    sttsEnd = x.start + x.size
                                } else if (tx == "stsz") {
                                    stszStart = x.bodyStart
                                } else if (tx == "stco") {
                                    stcoStart = x.bodyStart
                                    stcoEnd = x.start + x.size
                                } else if (tx == "co64") {
                                    stcoStart = x.bodyStart
                                    stcoEnd = x.start + x.size
                                    wide = true
                                } else if (tx == "stsc") {
                                    stscStart = x.bodyStart
                                    stscEnd = x.start + x.size
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    if (handler != "soun") {
        // 只认 hdlr 为 soun 的轨道。视频轨（vide + avc1/hvc1）同样带 stsd，
        // 旧实现「非 soun 但有 stsd 就解析」会把带视频的 .mp4 当音频轨解析，
        // 得到 channels/bitDepth=0 后报「未知编码」，合法文件直接打不开。
        return None
    }
    if (stsdStart < 0) {
        return None
    }
    let (entryType, codec, sampleRate, channels, bitDepth, frameLength,
        riceHistoryMult, riceInitialHistory, riceLimit) =
        mp4ParseStsd(moov, stsdStart, stsdEnd, path)
    if (stszStart < 0 || stcoStart < 0 || stscStart < 0) {
        throw CorruptedFileException("MP4 音频轨道缺少采样表（stsz/stco/stsc）：${path}")
    }
    // stsz 的上界必须是 stbl 的结束位置：ISO 14496-12 不规定 stbl 子 box 顺序，
    // stco 排在 stsz 之前时用 stcoEnd 当上界会得到「没有采样」。
    let sampleSizes = mp4ParseStsz(moov, stszStart, stblEnd)
    let chunkOffsets = mp4ParseChunkOffsets(moov, stcoStart, stcoEnd, wide)
    let (offsets, sizes) = mp4ExpandSamples(
        chunkOffsets, sampleSizes, stscStart, moov, stscEnd
    )
    if (offsets.size != sizes.size) {
        throw CorruptedFileException("MP4 采样表与 chunk 表不一致：${path}")
    }
    // stts 与总帧数无关（ALAC 每包帧数由 cookie 与帧内 has_size 决定），此处不展开
    Mp4AudioTrack(
        entryType,
        codec,
        sampleRate,
        channels,
        bitDepth,
        timescale,
        duration,
        frameLength,
        riceHistoryMult,
        riceInitialHistory,
        riceLimit,
        offsets,
        sizes,
        moovOffset,
        moovSize
    )
}
