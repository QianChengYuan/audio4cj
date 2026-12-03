package audio4cj.meta

import audio4cj.core.Audio4CjException
import std.collection.*
import std.fs.*

/* ============================================================================
 * Ogg Vorbis 标签写入 —— Vorbis comment 的安全子集
 *
 * 与 MP3 / FLAC 的写入同一条纪律：
 *   - **音频页逐位不动**：只重写「id / comment / setup」三个头部包所在的页，
 *     其后所有音频页原样保留（仅在头部页数变化时改序号并重算 CRC）；
 *   - 只写 `Tag` 的标准字段（复用 `serializeVorbisComment`，与 FLAC 写侧同源）；
 *   - 原子落盘：先写 `<path>.a4cj_tmp.<时间戳>` 再换名覆盖。
 *
 * Ogg 页结构（RFC 3533）：
 *   [0..4) "OggS"  [4] 版本=0  [5] header_type  [6..14) granule（小端 64 位）
 *   [14..18) serial（小端 32 位） [18..22) page_sequence  [22..26) CRC
 *   [26] 段数 n  [27..27+n) 段表（每字节就是该段长度，255 表示续段）
 *
 * 包重建规则：段表里出现 <255 的段即标志一个包结束；长度恰为 255 的倍数
 * 时要再补一个 0 长度段。这里只处理 Vorbis（id 包以 \x01vorbis 开头），
 * Ogg-FLAC / Opus 的标签结构不同，写入入口会显式拒绝。
 *
 * 依赖方向：meta 不能反向依赖 format，因此 CRC 与页拼装在此重复实现一份
 * （与 `src/format/ogg_crc.cj` 同为 Ogg 规范的多项式 0x04C11DB7、初值 0）。
 * ========================================================================== */

/// Ogg 页头固定部分（"OggS" + 版本 + 类型 + granule + serial + seq + CRC + 段数）。
private let OGG_HEADER_BYTES: Int64 = 27

/// 单页页体上限：段表最多 255 段、每段最多 255 字节。
private let OGG_MAX_PAGE_BODY: Int64 = 255 * 255

/// 一个 Ogg 页在文件里的位置与头部字段。
private struct OggPageMeta {
    let offset: Int64
    let htype: UInt8
    let granule: Int64
    let serial: Int64
    let seq: Int64
    let headerLen: Int64
    let bodyLen: Int64
    let bodyStart: Int64

    init(offset: Int64, htype: UInt8, granule: Int64, serial: Int64, seq: Int64, headerLen: Int64,
        bodyLen: Int64, bodyStart: Int64) {
        this.offset = offset
        this.htype = htype
        this.granule = granule
        this.serial = serial
        this.seq = seq
        this.headerLen = headerLen
        this.bodyLen = bodyLen
        this.bodyStart = bodyStart
    }
}

/// 小端读 32 位整数（返回 Int64，避免无符号运算与类型转换噪音）。
private func oggReadU32LE(data: Array<UInt8>, offset: Int64): Int64 {
    Int64(data[offset]) | (Int64(data[offset + 1]) << 8) | (Int64(data[offset + 2]) << 16) |
        (Int64(data[offset + 3]) << 24)
}

/// 小端读 64 位整数（Ogg granule 是 64 位；负值表示未定）。
private func oggReadU64LE(data: Array<UInt8>, offset: Int64): Int64 {
    (oggReadU32LE(data, offset) & 0xFFFFFFFF) | (oggReadU32LE(data, offset + 4) << 32)
}

/// 小端写 32 位整数。
private func oggPutU32LE(out: ArrayList<UInt8>, v: Int64): Unit {
    out.add(UInt8(v & 0xFF))
    out.add(UInt8((v >> 8) & 0xFF))
    out.add(UInt8((v >> 16) & 0xFF))
    out.add(UInt8((v >> 24) & 0xFF))
}

/// 小端写 64 位整数。
private func oggPutU64LE(out: ArrayList<UInt8>, v: Int64): Unit {
    oggPutU32LE(out, v & 0xFFFFFFFF)
    oggPutU32LE(out, (v >> 32) & 0xFFFFFFFF)
}

/// Ogg 页 CRC（多项式 0x04C11DB7，初值 0，不反射，无最终异或）。
///
/// 调用方必须保证 CRC 字段已被清零（写页时先留 0 再算，改写页时先把
/// [22, 26) 清 0 再算，最后仅回填这 4 字节）。
private func oggCrc32(data: Array<UInt8>, start: Int64, length: Int64): UInt32 {
    var crc: UInt32 = 0
    var i = start
    let end = start + length
    while (i < end) {
        crc = crc ^ (UInt32(data[i]) << 24)
        var bit: Int64 = 0
        while (bit < 8) {
            if ((crc & 0x80000000u32) != 0) {
                crc = (crc << 1) ^ 0x04C11DB7u32
            } else {
                crc = crc << 1
            }
            bit += 1
        }
        i += 1
    }
    crc
}

/// 解析整文件的页头，返回每页的元信息（不复制页体）。
private func oggParsePages(data: Array<UInt8>, path: String): ArrayList<OggPageMeta> {
    let pages = ArrayList<OggPageMeta>()
    var offset: Int64 = 0
    while (offset + OGG_HEADER_BYTES <= data.size) {
        if (!matchAsciiAt(data, offset, "OggS")) {
            throw Audio4CjException("Ogg 标签写入：页头魔数缺失（偏移 ${offset}）：${path}")
        }
        let htype = data[offset + 5]
        let granule = oggReadU64LE(data, offset + 6)
        let serial = oggReadU32LE(data, offset + 14)
        let seq = oggReadU32LE(data, offset + 18)
        let nseg = Int64(data[offset + 26])
        let headerLen = OGG_HEADER_BYTES + nseg
        if (offset + headerLen > data.size) {
            throw Audio4CjException("Ogg 标签写入：段表越界（偏移 ${offset}）：${path}")
        }
        var bodyLen: Int64 = 0
        var i: Int64 = 0
        while (i < nseg) {
            bodyLen += Int64(data[offset + OGG_HEADER_BYTES + i])
            i += 1
        }
        let bodyStart = offset + headerLen
        if (bodyStart + bodyLen > data.size) {
            throw Audio4CjException("Ogg 标签写入：页体越界（偏移 ${offset}）：${path}")
        }
        pages.add(OggPageMeta(offset, htype, granule, serial, seq, headerLen, bodyLen, bodyStart))
        offset = bodyStart + bodyLen
    }
    if (pages.size == 0) {
        throw Audio4CjException("Ogg 标签写入：文件里没有任何完整页：${path}")
    }
    pages
}

/// 从头三个包（id / comment / setup）所在的页里取出这三个包。
///
/// 返回 (包列表, 头部页数)。第 4 个包若与 setup 同页出现，说明该页已混入
/// 音频数据，这种布局极少见且重写风险高，直接拒绝而不是猜。
private func oggExtractHeaderPackets(
    data: Array<UInt8>,
    pages: ArrayList<OggPageMeta>,
    path: String
): (ArrayList<Array<UInt8>>, Int64) {
    let packets = ArrayList<Array<UInt8>>()
    var current = ArrayList<UInt8>()
    var pageIndex: Int64 = 0
    while (pageIndex < pages.size && packets.size < 3) {
        let page = pages[pageIndex]
        let nseg = page.headerLen - OGG_HEADER_BYTES
        // 逐段拼接页体：bodyPos 是当前段在页体里的起点
        var bodyPos: Int64 = 0
        var i: Int64 = 0
        var completedInPage: Int64 = 0
        while (i < nseg) {
            let segLen = Int64(data[page.offset + OGG_HEADER_BYTES + i])
            let start = page.bodyStart + bodyPos
            var k: Int64 = 0
            while (k < segLen) {
                current.add(data[start + k])
                k += 1
            }
            bodyPos += segLen
            if (segLen < 255) {
                packets.add(current.toArray())
                current = ArrayList<UInt8>()
                completedInPage += 1
                if (packets.size == 3) {
                    break
                }
            }
            i += 1
        }
        if (packets.size == 3 && i + 1 < nseg) {
            throw Audio4CjException("Ogg 标签写入：头部页混入了音频包，暂不支持重写：${path}")
        }
        if (packets.size < 3 && completedInPage == 0 && i >= nseg) {
            // 整页都是续段，继续读下一页
        }
        pageIndex += 1
    }
    if (packets.size < 3) {
        throw Audio4CjException("Ogg 标签写入：头部包不足 3 个（id / comment / setup）：${path}")
    }
    (packets, pageIndex)
}

/// 依据段表与页体拼出一个 Ogg 页（CRC 自动计算）。
private func oggEmitPage(
    serial: Int64,
    seq: Int64,
    htype: UInt8,
    laces: ArrayList<UInt8>,
    body: ArrayList<UInt8>
): Array<UInt8> {
    let out = ArrayList<UInt8>()
    out.add(0x4Fu8) // 'O'
    out.add(0x67u8) // 'g'
    out.add(0x67u8) // 'g'
    out.add(0x53u8) // 'S'
    out.add(0x00u8)
    out.add(htype)
    oggPutU64LE(out, 0)
    oggPutU32LE(out, serial)
    oggPutU32LE(out, seq)
    oggPutU32LE(out, 0) // CRC 占位
    out.add(UInt8(laces.size))
    for (l in laces) {
        out.add(l)
    }
    for (b in body) {
        out.add(b)
    }
    let pageBytes = out.toArray()
    let crc = oggCrc32(pageBytes, 0, Int64(pageBytes.size))
    pageBytes[22] = UInt8(Int64(crc) & 0xFF)
    pageBytes[23] = UInt8((Int64(crc) >> 8) & 0xFF)
    pageBytes[24] = UInt8((Int64(crc) >> 16) & 0xFF)
    pageBytes[25] = UInt8((Int64(crc) >> 24) & 0xFF)
    pageBytes
}

/// 改写页头类型标志并重算 CRC（用于给最后一页补 EOS）。
private func oggSetHtype(pageBytes: Array<UInt8>, htype: UInt8): Unit {
    pageBytes[5] = htype
    pageBytes[22] = 0
    pageBytes[23] = 0
    pageBytes[24] = 0
    pageBytes[25] = 0
    let crc = oggCrc32(pageBytes, 0, Int64(pageBytes.size))
    pageBytes[22] = UInt8(Int64(crc) & 0xFF)
    pageBytes[23] = UInt8((Int64(crc) >> 8) & 0xFF)
    pageBytes[24] = UInt8((Int64(crc) >> 16) & 0xFF)
    pageBytes[25] = UInt8((Int64(crc) >> 24) & 0xFF)
}

/// 把一个或多个包拼成若干 Ogg 页（段表 255 段上限、页体 65025 上限）。
private func oggBuildPages(
    serial: Int64,
    bos: Bool,
    packets: ArrayList<Array<UInt8>>
): ArrayList<Array<UInt8>> {
    let result = ArrayList<Array<UInt8>>()
    var seq: Int64 = 0
    var laces = ArrayList<UInt8>()
    var body = ArrayList<UInt8>()
    // 上一页是否在包中途结束（末段为 255 表示包未结束）。下一页必须带
    // CONTINUED(0x01)，否则严格解析器会把跨页包当成新包的开头。
    var pageContinues = false

    for (packet in packets) {
        let plen = Int64(packet.size)
        if (plen == 0) {
            continue
        }
        var remaining = plen
        var pos: Int64 = 0
        while (true) {
            let seg = if (remaining >= 255) {
                255
            } else {
                remaining
            }
            if (Int64(laces.size) >= 255 || Int64(body.size) + seg > OGG_MAX_PAGE_BODY) {
                var htype = if (result.size == 0 && bos) {
                    0x02u8
                } else {
                    0x00u8
                }
                if (pageContinues) {
                    htype = htype | 0x01u8
                }
                result.add(oggEmitPage(serial, seq, htype, laces, body))
                pageContinues = true
                seq += 1
                laces = ArrayList<UInt8>()
                body = ArrayList<UInt8>()
            }
            laces.add(UInt8(seg))
            var k: Int64 = 0
            while (k < seg) {
                body.add(packet[pos + k])
                k += 1
            }
            pos += seg
            remaining -= seg
            if (seg < 255) {
                break
            }
        }
    }
    if (laces.size > 0) {
        var htype = if (result.size == 0 && bos) {
            0x02u8
        } else {
            0x00u8
        }
        if (pageContinues) {
            htype = htype | 0x01u8
        }
        result.add(oggEmitPage(serial, seq, htype, laces, body))
    }
    result
}

/// 把新 Vorbis comment 写回 Ogg 文件（只重写头部页，音频页逐位保留）。
///
/// 异常：文件不是合法 Ogg / 不是 Vorbis / 头部包异常 → `Audio4CjException`。
protected func writeOggVorbisTagsToFile(path: String, tag: Tag): Unit {
    var data: Array<UInt8> = Array<UInt8>()
    try (f = File(path, Read)) {
        let buf = Array<UInt8>(f.length, repeat: 0)
        let got = f.read(buf)
        data = safeSlice(buf, 0, got)
    }

    let pages = oggParsePages(data, path)
    let (packets, headerPages) = oggExtractHeaderPackets(data, pages, path)

    // id / comment / setup 三个包的签名校验：只处理 Vorbis
    let idPacket = packets[0]
    let commentPacket = packets[1]
    let setupPacket = packets[2]
    if (idPacket.size < 7 || idPacket[0] != 0x01u8 || !matchAsciiAt(idPacket, 1, "vorbis")) {
        throw Audio4CjException("Ogg 标签写入：不是 Vorbis 逻辑流（id 包头异常）：${path}")
    }
    if (commentPacket.size < 7 || commentPacket[0] != 0x03u8 || !matchAsciiAt(commentPacket, 1, "vorbis")) {
        throw Audio4CjException("Ogg 标签写入：Vorbis comment 包头异常：${path}")
    }
    if (setupPacket.size < 7 || setupPacket[0] != 0x05u8 || !matchAsciiAt(setupPacket, 1, "vorbis")) {
        throw Audio4CjException("Ogg 标签写入：Vorbis setup 包头异常：${path}")
    }

    // 新 comment 包 = \x03vorbis + 序列化后的 comment 块体
    let newCommentBody = serializeVorbisComment(tag)
    let newComment = ArrayList<UInt8>()
    newComment.add(0x03u8)
    for (b in "vorbis".toArray()) {
        newComment.add(b)
    }
    for (b in newCommentBody) {
        newComment.add(b)
    }
    let newPackets = ArrayList<Array<UInt8>>()
    newPackets.add(idPacket)
    newPackets.add(newComment.toArray())
    newPackets.add(setupPacket)

    let serial = pages[0].serial
    let audioStartPage = headerPages
    let newHeaderPages = oggBuildPages(serial, true, newPackets)
    let delta = Int64(newHeaderPages.size) - headerPages

    let out = ArrayList<UInt8>()
    // 没有音频页（只有头部）时，末页补 EOS
    let hasAudio = audioStartPage < pages.size
    if (!hasAudio && newHeaderPages.size > 0) {
        // 没有音频页的退化文件：末页兼作 EOS，但必须保留 BOS 位
        //（直接写 0x04 会把唯一页的 BOS 覆盖掉，整文件变非法）。
        let last = newHeaderPages[newHeaderPages.size - 1]
        oggSetHtype(last, last[5] | 0x04u8)
    }
    for (page in newHeaderPages) {
        for (b in page) {
            out.add(b)
        }
    }
    // 音频页原样搬运；头部页数变化时改写 page_sequence 并重算 CRC
    var idx = audioStartPage
    while (idx < pages.size) {
        let page = pages[idx]
        let pageBytes = safeSlice(data, page.offset, page.headerLen + page.bodyLen)
        // 链式文件里其他逻辑流有自己的序号空间，只改本流（第一条流）的页
        if (delta != 0 && page.serial == serial) {
            let newSeq = page.seq + delta
            pageBytes[18] = UInt8(newSeq & 0xFF)
            pageBytes[19] = UInt8((newSeq >> 8) & 0xFF)
            pageBytes[20] = UInt8((newSeq >> 16) & 0xFF)
            pageBytes[21] = UInt8((newSeq >> 24) & 0xFF)
            pageBytes[22] = 0
            pageBytes[23] = 0
            pageBytes[24] = 0
            pageBytes[25] = 0
            let crc = oggCrc32(pageBytes, 0, Int64(pageBytes.size))
            pageBytes[22] = UInt8(Int64(crc) & 0xFF)
            pageBytes[23] = UInt8((Int64(crc) >> 8) & 0xFF)
            pageBytes[24] = UInt8((Int64(crc) >> 16) & 0xFF)
            pageBytes[25] = UInt8((Int64(crc) >> 24) & 0xFF)
        }
        for (b in pageBytes) {
            out.add(b)
        }
        idx += 1
    }

    atomicReplace(path, out.toArray())
}
