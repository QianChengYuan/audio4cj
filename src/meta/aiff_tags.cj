package audio4cj.meta

import std.fs.*
import std.io.*
import std.collection.ArrayList
import audio4cj.core.*

/* ============================================================================
 * AIFF / AIFC 标签读写
 *
 * AIFF 本身没有统一标签块，常见做法有两种并存：
 *   1. 文本块：`NAME`（标题）、`AUTH`（作者）、`ANNO`（注释）、`(c) `（版权）
 *      —— 由早期的 Sound Designer / AIFF 规范定义，只能承载纯文本；
 *   2. `ID3 ` 块：把一整段 ID3v2 原样塞进 FORM 容器（iTunes / ffmpeg 等工具
 *      的写法），能承载封面、曲序、作曲等全部字段。
 *
 * 读取顺序：先解析 `ID3 ` 块，再用文本块补齐 ID3 未覆盖的字段；两者都没有时
 * 返回空 `Tag`。写入时统一写 `ID3 ` 块（`serializeId3v23`），替换旧的
 * `ID3 ` 块；音频块（`SSND`）逐字节保留。
 *
 * 注意：meta 包不能依赖 format 包（format 已 import meta，反向会成环），
 * 因此这里只用 std.fs 的 File 做定位读取，不使用 ByteSource。
 * ========================================================================== */

private let AIFF_TAG_MAX_CHUNKS: Int64 = 4096

/// 读取 AIFF/AIFC 的标签：`ID3 ` 块优先，`NAME`/`AUTH`/`ANNO`/`(c) ` 补缺。
protected func readAiffTagsFromFile(path: String): Tag {
    var tag = Tag()
    var hasId3 = false
    var textTitle = ""
    var textArtist = ""
    var textComment = ""

    try (f = File(path, Read)) {
        let fileLen = f.length
        if (fileLen < 12) {
            return tag
        }
        let head = readAt(f, 0, 12)
        if (!matchAsciiAt(head, 0, "FORM")) {
            throw CorruptedFileException("不是 AIFF/AIFC 文件（缺少 FORM 标识）：${path}")
        }

        var pos = 12
        var chunks = 0
        while (pos + 8 <= fileLen && chunks < AIFF_TAG_MAX_CHUNKS) {
            chunks += 1
            let ch = readAt(f, pos, 8)
            let id = asciiOfBytes(ch, 0, 4)
            let size = Int64(readBigU32(ch, 4))
            let bodyStart = pos + 8
            if (size < 0 || size > fileLen - bodyStart) {
                break
            }

            if (id == "ID3 ") {
                let body = readAt(f, bodyStart, size)
                tag = parseId3v2(body)
                hasId3 = true
            } else if (id == "NAME") {
                let v = decodeAiffText(readAt(f, bodyStart, size))
                if (textTitle.isEmpty()) {
                    textTitle = v
                }
            } else if (id == "AUTH") {
                let v = decodeAiffText(readAt(f, bodyStart, size))
                if (textArtist.isEmpty()) {
                    textArtist = v
                }
            } else if (id == "ANNO") {
                let v = decodeAiffText(readAt(f, bodyStart, size))
                if (textComment.isEmpty()) {
                    textComment = v
                }
            } else if (id == "(c) ") {
                let v = decodeAiffText(readAt(f, bodyStart, size))
                if (!v.isEmpty()) {
                    tag.extra["copyright"] = v
                }
            }
            pos = bodyStart + size + (size % 2)
        }
    }

    // ID3 优先；ID3 缺失的字段才由文本块补缺（与读取顺序的注释一致）。
    if (!hasId3 || tag.title.isNone()) {
        if (!textTitle.isEmpty()) {
            tag.title = textTitle
        }
    }
    if (!hasId3 || tag.artist.isNone()) {
        if (!textArtist.isEmpty()) {
            tag.artist = textArtist
        }
    }
    if (!hasId3 || tag.comment.isNone()) {
        if (!textComment.isEmpty()) {
            tag.comment = textComment
        }
    }

    tag
}

/// 写入 AIFF/AIFC 的标签：重建 FORM，替换/追加 `ID3 ` 块，其余块原样保留。
protected func writeAiffTagsToFile(path: String, tag: Tag): Unit {
    var fileBytes = Array<UInt8>()
    try (f = File(path, Read)) {
        fileBytes = readAt(f, 0, f.length)
    }

    if (fileBytes.size < 12 || !matchAsciiAt(fileBytes, 0, "FORM")) {
        throw CorruptedFileException("不是 AIFF/AIFC 文件（缺少 FORM 标识）：${path}")
    }
    let formType = asciiOfBytes(fileBytes, 8, 4)
    if (formType != "AIFF" && formType != "AIFC") {
        throw CorruptedFileException("FORM 子类型 ${formType} 不是 AIFF/AIFC：${path}")
    }

    let id3Bytes = serializeId3v23(tag)

    // 收集原块（除 ID3 外），并把新 ID3 插在 SSND 之前（没有 SSND 则追加到末尾）。
    var out = ArrayList<UInt8>()
    out.add(UInt8(70))
    out.add(UInt8(79))
    out.add(UInt8(82))
    out.add(UInt8(77))
    out.add(0u8)
    out.add(0u8)
    out.add(0u8)
    out.add(0u8)
    var i = 0
    while (i < 4) {
        out.add(fileBytes[8 + i])
        i += 1
    }

    var id3Written = false
    var pos = 12
    var chunks = 0
    while (pos + 8 <= fileBytes.size && chunks < AIFF_TAG_MAX_CHUNKS) {
        chunks += 1
        let id = asciiOfBytes(fileBytes, pos, 4)
        let size = Int64(readBigU32(fileBytes, pos + 4))
        let bodyStart = pos + 8
        if (size < 0 || bodyStart + size > fileBytes.size) {
            throw CorruptedFileException("AIFF 块 ${id} 长度越界：${path}")
        }
        if (id == "ID3 ") {
            if (!id3Written) {
                appendChunk(out, "ID3 ", id3Bytes)
                id3Written = true
            }
        } else {
            if (!id3Written && id == "SSND") {
                appendChunk(out, "ID3 ", id3Bytes)
                id3Written = true
            }
            appendChunkSlice(out, id, fileBytes, bodyStart, size)
        }
        pos = bodyStart + size + (size % 2)
    }
    if (!id3Written) {
        appendChunk(out, "ID3 ", id3Bytes)
    }

    let body = out.toArray()
    let formSize = body.size - 8
    body[4] = UInt8((formSize >> 24) & 0xFF)
    body[5] = UInt8((formSize >> 16) & 0xFF)
    body[6] = UInt8((formSize >> 8) & 0xFF)
    body[7] = UInt8(formSize & 0xFF)
    atomicReplace(path, body)
}

// ---------------------------------------------------------------------------
// 局部工具
// ---------------------------------------------------------------------------

private func readAt(f: File, off: Int64, n: Int64): Array<UInt8> {
    f.seek(SeekPosition.Begin(off))
    let buf = Array<UInt8>(n, repeat: 0)
    var got: Int64 = 0
    while (got < n) {
        let r = f.read(buf[got..n])
        if (r <= 0) {
            break
        }
        got += r
    }
    if (got != n) {
        throw CorruptedFileException("AIFF 读取越界（需要 ${n} 字节，实际 ${got}）")
    }
    buf
}

private func readBigU32(b: Array<UInt8>, off: Int64): UInt32 {
    (UInt32(b[off]) << 24) | (UInt32(b[off + 1]) << 16) | (UInt32(b[off + 2]) << 8) | UInt32(b[off + 3])
}

private func putBigU32(b: ArrayList<UInt8>, v: Int64) {
    b.add(UInt8((v >> 24) & 0xFF))
    b.add(UInt8((v >> 16) & 0xFF))
    b.add(UInt8((v >> 8) & 0xFF))
    b.add(UInt8(v & 0xFF))
}

private func asciiOfBytes(b: Array<UInt8>, off: Int64, n: Int64): String {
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

/// AIFF 文本块没有编码声明：先按 UTF-8 严格解码，失败则按 Latin-1。
private func decodeAiffText(body: Array<UInt8>): String {
    var end = body.size
    while (end > 0 && body[end - 1] == 0u8) {
        end -= 1
    }
    if (end <= 0) {
        return ""
    }
    decodeUtf8Safe(body[0..end])
}

private func appendChunk(out: ArrayList<UInt8>, id: String, body: Array<UInt8>) {
    appendChunkSlice(out, id, body, 0, body.size)
}

private func appendChunkSlice(out: ArrayList<UInt8>, id: String, src: Array<UInt8>, start: Int64, size: Int64) {
    var i = 0
    while (i < 4) {
        out.add(UInt8(id[i]))
        i += 1
    }
    putBigU32(out, size)
    var k = 0
    while (k < size) {
        out.add(src[start + k])
        k += 1
    }
    if (size % 2 != 0) {
        out.add(0u8)
    }
}
