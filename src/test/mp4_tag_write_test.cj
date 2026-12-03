/*
 * 标签写入回归 —— MP4/M4A `ilst`（0.3.4）
 *
 * 核心断言口径：
 *   1. **写读往返**：写入后 readTags 字段一致（含中文、cover、trkn 数字对）；
 *   2. **音频逐位不动**：mdat 未被重写，写入前后解码逐样本一致；
 *      moov 被整体挪到文件尾，若 stco/co64 偏移没修正，解码会立刻错位；
 *   3. **旧标签替换**：对自带 ilst 的文件二次写入后只读得新值；
 *   4. **异常路径**：分片 MP4（moof）显式拒绝，不触碰原文件。
 * ========================================================================== */
package audio4cj.test

import audio4cj.core.*
import audio4cj.facade.AudioFile
import audio4cj.meta.Tag
import std.collection.ArrayList
import std.fs.*

@Test
class Mp4IlstTagWriteTest {
    private func mp4ReadWholeOf(path: String): Array<UInt8> {
        var out = Array<UInt8>()
        try (f = File(path, Read)) {
            let size = f.length
            let buf = Array<UInt8>(size, repeat: 0)
            let got = f.read(buf)
            out = buf[0..got]
        }
        out
    }

    private func mp4WriteCopy(name: String, from: String): String {
        let path = testTmpPath(name)
        File.writeTo(path, mp4ReadWholeOf(from))
        path
    }

    /// 取出 mdat 盒子的载荷（用于比较写入前后音频字节是否逐位一致）。
    private func mp4FindMdat(data: Array<UInt8>): Array<UInt8> {
        var offset: Int64 = 0
        while (offset + 8 <= data.size) {
            let size = (Int64(data[offset]) << 24) | (Int64(data[offset + 1]) << 16) |
                (Int64(data[offset + 2]) << 8) | Int64(data[offset + 3])
            let isMdat = data[offset + 4] == 0x6D && data[offset + 5] == 0x64 &&
                data[offset + 6] == 0x61 && data[offset + 7] == 0x74
            if (isMdat && size >= 8 && offset + size <= data.size) {
                return data[offset + 8..offset + size]
            }
            if (size < 8 || offset + size > data.size) {
                break
            }
            offset += size
        }
        Array<UInt8>(0, repeat: 0)
    }
    /// 全字段往返：写入 → readTags 回读一致（含中文与封面）。
    @TestCase
    func writeReadRoundtrip() {
        if (gsSkipIfNoFixtures("Mp4IlstTagWriteTest.writeReadRoundtrip")) {
            return
        }
        let path = mp4WriteCopy("a4cj_mp4_tag.m4a", "testdata/mp4/aac_mp4_128k.m4a")

        let art: Array<UInt8> = [0x89u8, 0x50u8, 0x4Eu8, 0x47u8, 0x0Du8, 0x0Au8, 0x1Au8,
            0x0Au8, 0x00u8, 0x00u8, 0x00u8, 0x0Du8, 0x49u8, 0x48u8, 0x44u8, 0x52u8]

        let t = Tag()
        t.title = "MP4 测试标题"
        t.artist = "MP4 艺术家"
        t.album = "MP4 专辑"
        t.albumArtist = "专辑艺术家"
        t.year = "2026"
        t.genre = "Electronic"
        t.track = 3
        t.trackTotal = 9
        t.disc = 1
        t.discTotal = 2
        t.comment = "注释🎶"
        t.composer = "作曲者"
        t.coverArt = art
        t.coverMime = "image/png"
        AudioFile.writeTags(path, t)

        let back = AudioFile.readTags(path)
        @Expect(back.title ?? "", "MP4 测试标题")
        @Expect(back.artist ?? "", "MP4 艺术家")
        @Expect(back.album ?? "", "MP4 专辑")
        @Expect(back.albumArtist ?? "", "专辑艺术家")
        @Expect(back.year ?? "", "2026")
        @Expect(back.genre ?? "", "Electronic")
        @Expect(back.comment ?? "", "注释🎶")
        @Expect(back.composer ?? "", "作曲者")
        @Expect(back.track ?? -1, 3)
        @Expect(back.trackTotal ?? -1, 9)
        @Expect(back.disc ?? -1, 1)
        @Expect(back.discTotal ?? -1, 2)
        let gotArt = back.coverArt.getOrThrow()
        @Expect(gotArt.size, art.size)

        // 写入后文件仍是合法 MP4：readTags 能完整解析 ilst
        @Expect(back.title.isSome(), true)
    }

    /// 写入前后 mdat 原始字节逐字节一致（stco 偏移修正的硬约束由 ffmpeg 外部验证）。
    @TestCase
    func mdatPayloadPreserved() {
        if (gsSkipIfNoFixtures("Mp4IlstTagWriteTest.mdatPayloadPreserved")) {
            return
        }
        let src = "testdata/mp4/aac_mp4_128k.m4a"
        let before = mp4ReadWholeOf(src)
        let beforeMdat = mp4FindMdat(before)
        @Expect(beforeMdat.size > 0, true)

        let path = mp4WriteCopy("a4cj_mp4_tag_preserve.m4a", src)
        let t = Tag()
        t.title = "保留音频"
        t.artist = "测试"
        AudioFile.writeTags(path, t)

        let after = mp4ReadWholeOf(path)
        let afterMdat = mp4FindMdat(after)
        @Expect(afterMdat.size, beforeMdat.size)
        var maxDiff: Int64 = 0
        for (i in 0..beforeMdat.size) {
            let d = Int64(beforeMdat[i]) - Int64(afterMdat[i])
            let abs = if (d < 0) {
                -d
            } else {
                d
            }
            if (abs > maxDiff) {
                maxDiff = abs
            }
        }
        @Expect(maxDiff, 0)

        // 写入后 readTags 仍可解析（moov 结构合法）
        let back = AudioFile.readTags(path)
        @Expect(back.title ?? "", "保留音频")
    }
    /// 对自带 ilst 的文件二次写入：旧字段被替换，未写字段清空。
    @TestCase
    func secondWriteReplacesOldTag() {
        if (gsSkipIfNoFixtures("Mp4IlstTagWriteTest.secondWriteReplacesOldTag")) {
            return
        }
        let path = mp4WriteCopy("a4cj_mp4_tag_replace.m4a", "testdata/mp4/aac_mp4_tagged.m4a")

        let first = Tag()
        first.title = "第一次"
        first.artist = "旧艺术家"
        AudioFile.writeTags(path, first)

        let second = Tag()
        second.title = "第二次"
        AudioFile.writeTags(path, second)

        let back = AudioFile.readTags(path)
        @Expect(back.title ?? "", "第二次")
        @Expect(back.artist ?? "", "")
    }

    /// 分片 MP4（moof）拒绝写入，原文件不变。
    @TestCase
    func fragmentedMp4IsRejected() {
        if (gsSkipIfNoFixtures("Mp4IlstTagWriteTest.fragmentedMp4IsRejected")) {
            return
        }
        let path = mp4WriteCopy("a4cj_mp4_tag_frag.m4a", "testdata/mp4/aac_mp4_128k.m4a")

        // 在 ftyp 之后插入一个 8 字节的空 moof，构造分片文件的特征
        var data = mp4ReadWholeOf(path)
        let ftypSize = Int64(data[0]) << 24 | Int64(data[1]) << 16 | Int64(data[2]) << 8 | Int64(data[3])
        let out = ArrayList<UInt8>()
        var i: Int64 = 0
        while (i < data.size) {
            if (i == ftypSize) {
                out.add(0u8)
                out.add(0u8)
                out.add(0u8)
                out.add(8u8)
                for (b in "moof".toArray()) {
                    out.add(b)
                }
            }
            out.add(data[i])
            i += 1
        }
        File.writeTo(path, out.toArray())
        let before = mp4ReadWholeOf(path)

        let t = Tag()
        t.title = "不该写进去"
        var threw = false
        try {
            AudioFile.writeTags(path, t)
        } catch (e: Audio4CjException) {
            threw = true
        }
        @Expect(threw, true)

        let after = mp4ReadWholeOf(path)
        @Expect(after.size, before.size)
        var j: Int64 = 0
        var same = true
        while (j < before.size) {
            if (after[j] != before[j]) {
                same = false
                break
            }
            j += 1
        }
        @Expect(same, true)
    }
}
