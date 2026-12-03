/*
 * MP4/M4A `ilst` 标签写入（安全子集，0.3.4）。
 *
 * 策略：不改动 mdat 里的采样数据，只重建 moov 末尾的 udta/meta/ilst，
 * 并把 moov 追加到文件尾。若原 moov 在 mdat 之前，mdat 会前移 oldMoovSize，
 * 因此需要把 stco/co64 里指向 moov 之后的 chunk 偏移统一减去该值。
 *
 * 拒绝场景：分片 MP4（存在 moof）、没有 moov、块结构损坏 —— 一律抛
 * Audio4CjException，且不触碰原文件。
 */
package audio4cj.meta

import std.collection.ArrayList
import std.fs.*
import audio4cj.core.Audio4CjException

/// 一个 MP4 box 的位置与尺寸。
private struct Mp4BoxInfo {
    let boxType: String
    let start: Int64
    let size: Int64
    let headerLen: Int64

    init(boxType: String, start: Int64, size: Int64, headerLen: Int64) {
        this.boxType = boxType
        this.start = start
        this.size = size
        this.headerLen = headerLen
    }
}

/// 断言 `meta` 这类 box 的子 box 起点偏移（full box 多 4 字节 version/flags）。
private func mp4ChildOffset(box: Mp4BoxInfo): Int64 {
    if (box.boxType == "meta") {
        box.start + box.headerLen + 4
    } else {
        box.start + box.headerLen
    }
}

private func mp4PutU32BE(out: ArrayList<UInt8>, v: Int64): Unit {
    let value = UInt32(v & 0xFFFFFFFF)
    out.add(UInt8((value >> 24) & 0xFF))
    out.add(UInt8((value >> 16) & 0xFF))
    out.add(UInt8((value >> 8) & 0xFF))
    out.add(UInt8(value & 0xFF))
}

private func mp4PutU64BE(out: ArrayList<UInt8>, v: Int64): Unit {
    mp4PutU32BE(out, v >> 32)
    mp4PutU32BE(out, v)
}

/// 读出 4 字节 box 类型（ASCII）。
private func mp4TypeAt(data: Array<UInt8>, offset: Int64): String {
    decodeLatin1(safeSlice(data, offset + 4, 4))
}

/// 列出 `[start, end)` 内的 box。
private func mp4ListBoxes(data: Array<UInt8>, start: Int64, end: Int64, limit: String): ArrayList<Mp4BoxInfo> {
    let boxes = ArrayList<Mp4BoxInfo>()
    var offset = start
    while (offset + 8 <= end) {
        let rawSize = Int64(readUInt32BE(data, offset))
        let boxType = mp4TypeAt(data, offset)
        var size = rawSize
        var headerLen: Int64 = 8
        if (rawSize == 1) {
            if (offset + 16 > end) {
                throw Audio4CjException("MP4 盒子 ${boxType} 的 64 位长度字段不完整：${limit}")
            }
            size = Int64((Int64(readUInt32BE(data, offset + 8)) << 32) |
                Int64(readUInt32BE(data, offset + 12)))
            headerLen = 16
        } else if (rawSize == 0) {
            size = end - offset
        }
        if (size < headerLen || offset + size > end) {
            throw Audio4CjException("MP4 盒子 ${boxType} 长度越界，拒绝写入以免损坏文件：${limit}")
        }
        boxes.add(Mp4BoxInfo(boxType, offset, size, headerLen))
        offset += size
    }
    boxes
}

/// 复制一段字节到输出。
private func mp4AppendRange(out: ArrayList<UInt8>, data: Array<UInt8>, start: Int64, length: Int64): Unit {
    var i: Int64 = 0
    while (i < length) {
        out.add(data[start + i])
        i += 1
    }
}

/// 构造一个完整 box：8 字节头 + 载荷（类型以原始 4 字节给出，用于 ©xxx 这类非 ASCII 类型）。
private func mp4BuildBoxRaw(boxType: Array<UInt8>, payload: Array<UInt8>): Array<UInt8> {
    let out = ArrayList<UInt8>()
    mp4PutU32BE(out, Int64(payload.size) + 8)
    for (b in boxType) {
        out.add(b)
    }
    for (b in payload) {
        out.add(b)
    }
    out.toArray()
}

/// 构造一个完整 box：8 字节头 + 载荷（ASCII 类型）。
private func mp4BuildBox(boxType: String, payload: Array<UInt8>): Array<UInt8> {
    let out = ArrayList<UInt8>()
    mp4PutU32BE(out, Int64(payload.size) + 8)
    for (b in boxType.toArray()) {
        out.add(b)
    }
    for (b in payload) {
        out.add(b)
    }
    out.toArray()
}

/// 构造 `data` box（type + locale + 载荷）。
private func mp4DataValue(dataType: Int64, payload: Array<UInt8>): Array<UInt8> {
    let out = ArrayList<UInt8>()
    mp4PutU32BE(out, dataType)
    mp4PutU32BE(out, 0)
    for (b in payload) {
        out.add(b)
    }
    mp4BuildBox("data", out.toArray())
}

/// iTunes 元数据原子类型：© 是单字节 0xA9，不能按 UTF-8 字符串写。
private func mp4CopyrightType(suffix: String): Array<UInt8> {
    let out = ArrayList<UInt8>()
    out.add(0xA9)
    for (b in suffix.toArray()) {
        out.add(b)
    }
    out.toArray()
}

/// 构造一个 UTF-8 文本条目（© 前缀原子）。
private func mp4TextItem(out: ArrayList<UInt8>, suffix: String, value: ?String): Unit {
    if (let Some(v) <- value) {
        if (v.isEmpty()) {
            return
        }
        for (b in mp4BuildBoxRaw(mp4CopyrightType(suffix), mp4DataValue(1, v.toArray()))) {
            out.add(b)
        }
    }
}

/// 构造一个 ASCII 类型（非 © 前缀）的 UTF-8 文本条目，如 ART。
private func mp4AsciiTextItem(out: ArrayList<UInt8>, itemType: String, value: ?String): Unit {
    if (let Some(v) <- value) {
        if (v.isEmpty()) {
            return
        }
        for (b in mp4BuildBox(itemType, mp4DataValue(1, v.toArray()))) {
            out.add(b)
        }
    }
}

/// 构造 trkn / disk 数值对条目。
private func mp4PairItem(out: ArrayList<UInt8>, itemType: String, cur: ?Int64, total: ?Int64): Unit {
    if (let Some(c) <- cur) {
        let t = if (let Some(x) <- total) {
            x
        } else {
            0
        }
        let isTrack = itemType == "trkn"
        let payload: Array<UInt8> = if (isTrack) {
            [0u8, 0u8, UInt8((c >> 8) & 0xFF), UInt8(c & 0xFF),
                UInt8((t >> 8) & 0xFF), UInt8(t & 0xFF), 0u8, 0u8]
        } else {
            [0u8, 0u8, UInt8((c >> 8) & 0xFF), UInt8(c & 0xFF),
                UInt8((t >> 8) & 0xFF), UInt8(t & 0xFF)]
        }
        for (b in mp4BuildBox(itemType, mp4DataValue(0, payload))) {
            out.add(b)
        }
    }
}

/// 把 `Tag` 的标准字段序列化成 ilst 载荷。
private func mp4BuildIlstPayload(tag: Tag): Array<UInt8> {
    let out = ArrayList<UInt8>()
    mp4TextItem(out, "nam", tag.title)
    mp4TextItem(out, "ART", tag.artist)
    mp4TextItem(out, "alb", tag.album)
    mp4AsciiTextItem(out, "aART", tag.albumArtist)
    mp4TextItem(out, "day", tag.year)
    mp4TextItem(out, "gen", tag.genre)
    mp4TextItem(out, "cmt", tag.comment)
    mp4TextItem(out, "wrt", tag.composer)
    if (let Some(v) <- tag.lyrics) {
        if (!v.isEmpty()) {
            for (b in mp4BuildBoxRaw(mp4CopyrightType("lyr"), mp4DataValue(1, v.toArray()))) {
                out.add(b)
            }
        }
    }
    mp4PairItem(out, "trkn", tag.track, tag.trackTotal)
    mp4PairItem(out, "disk", tag.disc, tag.discTotal)
    if (let Some(art) <- tag.coverArt) {
        let isPng = if (let Some(m) <- tag.coverMime) {
            m.contains("png")
        } else {
            false
        }
        let dataType = if (isPng) {
            14
        } else {
            13
        }
        for (b in mp4BuildBox("covr", mp4DataValue(dataType, art))) {
            out.add(b)
        }
    }
    out.toArray()
}

/// 在 `[start, end)` 内按 box 递归遍历，对 stco/co64 的条目做偏移修正。
private func mp4PatchChunkOffsets(data: Array<UInt8>, start: Int64, end: Int64, oldMoovEnd: Int64,
    oldMoovSize: Int64): Unit {
    let boxes = mp4ListBoxes(data, start, end, "stco 修正")
    for (box in boxes) {
        if (box.boxType == "stco") {
            let count = Int64(readUInt32BE(data, box.start + 12))
            var i: Int64 = 0
            while (i < count && box.start + 16 + (i + 1) * 4 <= box.start + box.size) {
                let pos = box.start + 16 + i * 4
                let value = Int64(readUInt32BE(data, pos))
                if (value >= oldMoovEnd) {
                    let updated = value - oldMoovSize
                    let v = UInt32(updated)
                    data[pos] = UInt8((v >> 24) & 0xFF)
                    data[pos + 1] = UInt8((v >> 16) & 0xFF)
                    data[pos + 2] = UInt8((v >> 8) & 0xFF)
                    data[pos + 3] = UInt8(v & 0xFF)
                }
                i += 1
            }
        } else if (box.boxType == "co64") {
            let count = Int64(readUInt32BE(data, box.start + 12))
            var i: Int64 = 0
            while (i < count && box.start + 16 + (i + 1) * 8 <= box.start + box.size) {
                let pos = box.start + 16 + i * 8
                let hi = Int64(readUInt32BE(data, pos))
                let lo = Int64(readUInt32BE(data, pos + 4))
                let value = (hi << 32) | lo
                if (value >= oldMoovEnd) {
                    let updated = value - oldMoovSize
                    let v = UInt64(updated)
                    let hiPart = UInt32((v >> 32) & 0xFFFFFFFF)
                    let loPart = UInt32(v & 0xFFFFFFFF)
                    data[pos] = UInt8((hiPart >> 24) & 0xFF)
                    data[pos + 1] = UInt8((hiPart >> 16) & 0xFF)
                    data[pos + 2] = UInt8((hiPart >> 8) & 0xFF)
                    data[pos + 3] = UInt8(hiPart & 0xFF)
                    data[pos + 4] = UInt8((loPart >> 24) & 0xFF)
                    data[pos + 5] = UInt8((loPart >> 16) & 0xFF)
                    data[pos + 6] = UInt8((loPart >> 8) & 0xFF)
                    data[pos + 7] = UInt8(loPart & 0xFF)
                }
                i += 1
            }
        } else if (box.boxType == "trak" || box.boxType == "mdia" || box.boxType == "minf" ||
            box.boxType == "stbl") {
            mp4PatchChunkOffsets(data, box.start + box.headerLen, box.start + box.size,
                oldMoovEnd, oldMoovSize)
        }
    }
}

/// 写入 MP4/M4A `ilst` 标签。
protected func writeMp4TagsToFile(path: String, tag: Tag): Unit {
    let f = File(path, Read)
    let size = f.length
    if (size < 16 || size > Int64(UInt32.Max)) {
        f.close()
        throw Audio4CjException("MP4 文件大小异常（${size} 字节），无法写入标签：${path}")
    }
    let data = Array<UInt8>(size, repeat: 0)
    f.read(data)
    f.close()

    let top = mp4ListBoxes(data, 0, data.size, path)
    var moov: ?Mp4BoxInfo = None
    for (box in top) {
        if (box.boxType == "moof") {
            throw Audio4CjException("分片 MP4（moof）暂不支持写入标签：${path}")
        }
        if (box.boxType == "moov") {
            if (moov.isSome()) {
                throw Audio4CjException("MP4 出现多个 moov，拒绝写入：${path}")
            }
            moov = box
        }
    }
    if (moov.isNone()) {
        throw Audio4CjException("MP4 缺少 moov 盒子，无法写入标签：${path}")
    }
    let m = moov.getOrThrow()

    // 找 udta → meta → ilst；缺失时构造新的
    let moovKids = mp4ListBoxes(data, m.start + m.headerLen, m.start + m.size, path)
    var udta: ?Mp4BoxInfo = None
    for (box in moovKids) {
        if (box.boxType == "udta") {
            udta = box
        }
    }
    var meta: ?Mp4BoxInfo = None
    var hdlrBytes: Array<UInt8> = Array<UInt8>(0, repeat: 0)
    if (let Some(u) <- udta) {
        let udtaKids = mp4ListBoxes(data, mp4ChildOffset(u), u.start + u.size, path)
        for (box in udtaKids) {
            if (box.boxType == "meta") {
                meta = box
            }
        }
    }
    if (let Some(mt) <- meta) {
        let metaKids = mp4ListBoxes(data, mp4ChildOffset(mt), mt.start + mt.size, path)
        for (box in metaKids) {
            if (box.boxType == "hdlr") {
                let out = ArrayList<UInt8>()
                mp4AppendRange(out, data, box.start, box.size)
                hdlrBytes = out.toArray()
            }
        }
    }
    if (hdlrBytes.size == 0) {
        // 标准 mhlr/appl hdlr
        let h = ArrayList<UInt8>()
        mp4PutU32BE(h, 0)
        mp4PutU32BE(h, 0)
        for (b in "mdir".toArray()) {
            h.add(b)
        }
        mp4PutU32BE(h, 0)
        mp4PutU32BE(h, 0)
        mp4PutU32BE(h, 0)
        for (b in "appl".toArray()) {
            h.add(b)
        }
        hdlrBytes = mp4BuildBox("hdlr", h.toArray())
    }

    let newIlst = mp4BuildBox("ilst", mp4BuildIlstPayload(tag))

    // 组装新的 moov 载荷：保留 moov 下除 udta 外的全部子块
    let newMoovPayload = ArrayList<UInt8>()
    for (box in moovKids) {
        if (box.boxType == "udta") {
            continue
        }
        mp4AppendRange(newMoovPayload, data, box.start, box.size)
    }
    // udta = (旧 udta 里除 meta 的子块) + 新 meta(hdlr + ilst)
    let newUdtaPayload = ArrayList<UInt8>()
    if (let Some(u) <- udta) {
        for (box in mp4ListBoxes(data, mp4ChildOffset(u), u.start + u.size, path)) {
            if (box.boxType == "meta") {
                continue
            }
            mp4AppendRange(newUdtaPayload, data, box.start, box.size)
        }
    }
    let newMetaPayload = ArrayList<UInt8>()
    mp4PutU32BE(newMetaPayload, 0)
    for (b in hdlrBytes) {
        newMetaPayload.add(b)
    }
    for (b in newIlst) {
        newMetaPayload.add(b)
    }
    for (b in mp4BuildBox("meta", newMetaPayload.toArray())) {
        newUdtaPayload.add(b)
    }
    for (b in mp4BuildBox("udta", newUdtaPayload.toArray())) {
        newMoovPayload.add(b)
    }

    let newMoov = mp4BuildBox("moov", newMoovPayload.toArray())
    var moovBytes = newMoov
    // 原 moov 之后的文件内容会整体前移 oldMoovSize，修正 stco/co64
    mp4PatchChunkOffsets(moovBytes, 8, moovBytes.size, m.start + m.size, m.size)

    let out = ArrayList<UInt8>()
    for (box in top) {
        if (box.boxType == "moov") {
            continue
        }
        mp4AppendRange(out, data, box.start, box.size)
    }
    for (b in moovBytes) {
        out.add(b)
    }

    atomicReplace(path, out.toArray())
}
