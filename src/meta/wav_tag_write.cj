/**
 * WAV `LIST/INFO` 标签写入（安全子集）。
 *
 * 只重写 `LIST`（类型 `INFO`）这一个元数据块，其余 RIFF 块（`fmt `、`data`、
 * 未知块）逐位保留；新的 `LIST` 块插在 `data` 之前，没有 `data` 时追加到末尾。
 * RIFF 文件长度字段随之重算，块体仍按 RIFF 规则维持偶数字节。
 * RF64 源文件（data 长度用 0xFFFFFFFF 哨兵 + ds64 记录真实长度）也支持：
 * 写标签后会输出等价的标准 RIFF（文件仍小于 4 GiB 的前提下）。
 *
 * 之所以只重写这一个块：`data` 块里是原始采样，任何重排都可能改变播放时长
 * 或破坏别的工具的偏移假设；`LIST/INFO` 是纯粹的文本元数据，可以被安全替换。
 */
package audio4cj.meta

import std.collection.ArrayList
import std.fs.*
import audio4cj.core.Audio4CjException
import audio4cj.pcm.readUInt32LE

/// 一个 RIFF 块在文件中的位置。
private struct WavChunk {
    let id: String
    let bodyStart: Int64
    let bodyLen: Int64

    init(id: String, bodyStart: Int64, bodyLen: Int64) {
        this.id = id
        this.bodyStart = bodyStart
        this.bodyLen = bodyLen
    }
}

/// 追加 4 字节小端无符号整数。
private func wavPutU32LE(out: ArrayList<UInt8>, v: Int64): Unit {
    let value = UInt32(v & 0xFFFFFFFF)
    out.add(UInt8(value & 0xFF))
    out.add(UInt8((value >> 8) & 0xFF))
    out.add(UInt8((value >> 16) & 0xFF))
    out.add(UInt8((value >> 24) & 0xFF))
}

/// 追加 ASCII 标识（调用方保证只传 4 字节标识）。
private func wavPutAscii(out: ArrayList<UInt8>, text: String): Unit {
    for (b in text.toArray()) {
        out.add(b)
    }
}

/// 追加一个 INFO 子块：4 字节 ID + 4 字节长度 + UTF-8 文本 + 奇数字节填充。
private func wavPutInfoSub(out: ArrayList<UInt8>, id: String, value: String): Unit {
    let text = value.toArray()
    wavPutAscii(out, id)
    wavPutU32LE(out, Int64(text.size))
    for (b in text) {
        out.add(b)
    }
    // RIFF 规则：块体为奇数长度时补 1 字节
    if (text.size % 2 != 0) {
        out.add(0)
    }
}

/// 把 `tag` 的标准字段序列化成 `INFO` 子块集合。
///
/// 只写 `INAM`/`IART`/`IPRD`/`ICRD`/`IGNR`/`ICMT`/`ITRK`/`IMUS` 八个通行 ID；
/// `extra` 兜底字段与封面等二进制内容不写入（与 MP3 / FLAC 的「安全子集」口径一致）。
private func wavBuildInfoBody(tag: Tag): Array<UInt8> {
    let out = ArrayList<UInt8>()
    wavPutAscii(out, "INFO")

    if (let Some(v) <- tag.title) {
        if (!v.isEmpty()) {
            wavPutInfoSub(out, "INAM", v)
        }
    }
    if (let Some(v) <- tag.artist) {
        if (!v.isEmpty()) {
            wavPutInfoSub(out, "IART", v)
        }
    }
    if (let Some(v) <- tag.album) {
        if (!v.isEmpty()) {
            wavPutInfoSub(out, "IPRD", v)
        }
    }
    if (let Some(v) <- tag.year) {
        if (!v.isEmpty()) {
            wavPutInfoSub(out, "ICRD", v)
        }
    }
    if (let Some(v) <- tag.genre) {
        if (!v.isEmpty()) {
            wavPutInfoSub(out, "IGNR", v)
        }
    }
    if (let Some(v) <- tag.comment) {
        if (!v.isEmpty()) {
            wavPutInfoSub(out, "ICMT", v)
        }
    }
    if (let Some(cur) <- tag.track) {
        let text = if (let Some(total) <- tag.trackTotal) {
            "${cur}/${total}"
        } else {
            "${cur}"
        }
        wavPutInfoSub(out, "ITRK", text)
    }
    if (let Some(v) <- tag.composer) {
        if (!v.isEmpty()) {
            wavPutInfoSub(out, "IMUS", v)
        }
    }

    out.toArray()
}

/// 扫描 RIFF 块结构，返回按出现顺序排列的块列表。
///
/// 任何块声明长度越过文件末尾都直接拒绝 —— 写标签必须保证音频数据不被误删。
private func wavScanChunks(data: Array<UInt8>, path: String): ArrayList<WavChunk> {
    let isRf64 = matchAsciiAt(data, 0, "RF64")
    if (data.size < 12 || !(isRf64 || matchAsciiAt(data, 0, "RIFF")) || !matchAsciiAt(data, 8, "WAVE")) {
        throw Audio4CjException("不是合法的 RIFF/RF64/WAVE 文件，无法写入 INFO 标签：${path}")
    }
    // RF64 的 data 块长度是 0xFFFFFFFF 哨兵，真实长度在 ds64 里（必须是第一个块）。
    var realDataSize: Int64 = -1
    if (isRf64) {
        if (data.size >= 48 && matchAsciiAt(data, 12, "ds64") && Int64(readUInt32LE(data, 16)) >= 28) {
            let lo = Int64(readUInt32LE(data, 20))
            let hi = Int64(readUInt32LE(data, 24))
            if (hi <= 0x7FFFFFFF) {
                realDataSize = (hi << 32) | lo
            }
        }
        if (realDataSize < 0) {
            throw Audio4CjException("RF64 文件缺少可用的 ds64 头，无法定位音频数据：${path}")
        }
    }

    let chunks = ArrayList<WavChunk>()
    var offset: Int64 = 12
    while (offset + 8 <= data.size) {
        let id = decodeLatin1(safeSlice(data, offset, 4))
        var size = Int64(readUInt32LE(data, offset + 4))
        if (size == 0xFFFFFFFF && id == "data") {
            size = realDataSize
        }
        let bodyStart = offset + 8
        if (size < 0 || bodyStart + size > data.size) {
            throw Audio4CjException("WAV 块 ${id} 声明长度超出文件，拒绝写入以免损坏音频：${path}")
        }
        chunks.add(WavChunk(id, bodyStart, size))
        // 奇数长度块后有 1 字节填充
        offset = bodyStart + size + (size % 2)
    }
    chunks
}

/// 把一个块原样（重算长度/填充）追加到输出。
private func wavPutChunk(out: ArrayList<UInt8>, data: Array<UInt8>, chunk: WavChunk): Unit {
    wavPutAscii(out, chunk.id)
    wavPutU32LE(out, chunk.bodyLen)
    var i: Int64 = 0
    while (i < chunk.bodyLen) {
        out.add(data[chunk.bodyStart + i])
        i += 1
    }
    if (chunk.bodyLen % 2 != 0) {
        out.add(0)
    }
}

/// 写入 WAV `LIST/INFO` 标签。
///
/// 流程：读全文件 → 校验 RIFF 块结构 → 生成新的 `INFO` 块体 → 丢弃旧的
/// `LIST/INFO` → 在 `data` 之前插入新块（没有 `data` 则追加）→ 重算 RIFF 长度
/// → 原子替换原文件。任一步失败都不会留下半截文件。
protected func writeWavInfoTagsToFile(path: String, tag: Tag): Unit {
    let f = File(path, Read)
    let size = f.length
    if (size <= 0 || size > Int64(UInt32.Max)) {
        f.close()
        throw Audio4CjException("WAV 文件大小异常（${size} 字节），无法写入 INFO 标签：${path}")
    }
    let data = Array<UInt8>(size, repeat: 0)
    f.read(data)
    f.close()

    let chunks = wavScanChunks(data, path)
    let infoBody = wavBuildInfoBody(tag)

    let out = ArrayList<UInt8>()
    wavPutAscii(out, "RIFF")
    let riffSizeIndex = out.size
    wavPutU32LE(out, 0)
    wavPutAscii(out, "WAVE")

    var infoWritten = false
    for (chunk in chunks) {
        // 旧的 LIST/INFO 丢弃，由新块替换
        if (chunk.id == "LIST" && chunk.bodyLen >= 4 && matchAsciiAt(data, chunk.bodyStart, "INFO")) {
            continue
        }
        // RF64 源在这里统一改写成 RIFF（我们只支持写 < 4 GiB 的文件，
        // 且读入内存本身就限制了这个上限），ds64 不再需要。
        if (chunk.id == "ds64") {
            continue
        }
        if (!infoWritten && chunk.id == "data" && infoBody.size > 4) {
            wavPutAscii(out, "LIST")
            wavPutU32LE(out, Int64(infoBody.size))
            for (b in infoBody) {
                out.add(b)
            }
            if (infoBody.size % 2 != 0) {
                out.add(0)
            }
            infoWritten = true
        }
        wavPutChunk(out, data, chunk)
    }
    if (!infoWritten && infoBody.size > 4) {
        wavPutAscii(out, "LIST")
        wavPutU32LE(out, Int64(infoBody.size))
        for (b in infoBody) {
            out.add(b)
        }
        if (infoBody.size % 2 != 0) {
            out.add(0)
        }
    }

    let riffSize = out.size - 8
    if (riffSize > Int64(UInt32.Max)) {
        throw Audio4CjException("写入 INFO 标签后 WAV 超过 4 GB 上限，无法写入：${path}")
    }
    let riffValue = UInt32(riffSize)
    out[riffSizeIndex] = UInt8(riffValue & 0xFF)
    out[riffSizeIndex + 1] = UInt8((riffValue >> 8) & 0xFF)
    out[riffSizeIndex + 2] = UInt8((riffValue >> 16) & 0xFF)
    out[riffSizeIndex + 3] = UInt8((riffValue >> 24) & 0xFF)

    atomicReplace(path, out.toArray())
}
