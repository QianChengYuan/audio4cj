/*
 * 标签写入回归 —— AIFF / AIFC 的 `ID3 ` 块（0.3.4）
 *
 * 断言口径：
 *   1. 写读往返：写入后 readTags 字段一致（含中文与封面）；
 *   2. 音频逐位不动：写入前后解码帧数相同、逐样本 maxAbsDiff == 0；
 *   3. 旧标签替换：二次写入后只读得新值；
 *   4. 文本块兼容：只有 NAME/AUTH/ANNO 的老文件仍可读出，写入 ID3 后以
 *      ID3 为准（我们的读取顺序是 ID3 优先、文本块补缺）。
 */
package audio4cj.test

import audio4cj.core.*
import audio4cj.facade.AudioFile
import audio4cj.meta.Tag
import audio4cj.pcm.AudioBuffer
import std.fs.*

@Test
class AiffTagWriteTest {
    private func aiffReadWholeOf(path: String): Array<UInt8> {
        var out = Array<UInt8>()
        try (f = File(path, Read)) {
            let size = f.length
            let buf = Array<UInt8>(size, repeat: 0)
            let got = f.read(buf)
            out = buf[0..got]
        }
        out
    }

    private func aiffWriteCopy(name: String, from: String): String {
        let path = testTmpPath(name)
        File.writeTo(path, aiffReadWholeOf(from))
        path
    }

    private func aiffSamples(path: String): AudioBuffer {
        let f = AudioFile.open(path)
        var out = AudioBuffer(0, 0, Array<Float32>())
        try {
            out = f.readAll()
        } finally {
            f.close()
        }
        out
    }

    private func aiffMaxDiff(a: Array<Float32>, b: Array<Float32>): Float64 {
        let n = if (a.size < b.size) { a.size } else { b.size }
        var m = 0.0
        var i = 0
        while (i < n) {
            let d = Float64(a[i]) - Float64(b[i])
            let ad = if (d < 0.0) { -d } else { d }
            if (ad > m) {
                m = ad
            }
            i += 1
        }
        m
    }

    /// 全字段往返。
    @TestCase
    func writeReadRoundtrip() {
        if (gsSkipIfNoFixtures("AiffTagWriteTest.writeReadRoundtrip")) {
            return
        }
        let path = aiffWriteCopy("a4cj_aiff_tag.aifc", "testdata/aiff/aifc_sowt_44100_stereo.aifc")
        let art: Array<UInt8> = [0x89u8, 0x50u8, 0x4Eu8, 0x47u8, 0x0Du8, 0x0Au8, 0x1Au8,
            0x0Au8, 0x00u8, 0x00u8, 0x00u8, 0x0Du8, 0x49u8, 0x48u8, 0x44u8, 0x52u8]

        let t = Tag()
        t.title = "AIFF 测试标题"
        t.artist = "AIFF 艺术家"
        t.album = "AIFF 专辑"
        t.albumArtist = "专辑艺术家"
        t.year = "2026"
        t.genre = "Electronic"
        t.track = 5
        t.trackTotal = 11
        t.disc = 1
        t.discTotal = 2
        t.comment = "注释🎶"
        t.composer = "作曲者"
        t.coverArt = art
        t.coverMime = "image/png"
        AudioFile.writeTags(path, t)

        let back = AudioFile.readTags(path)
        @Expect(back.title ?? "", "AIFF 测试标题")
        @Expect(back.artist ?? "", "AIFF 艺术家")
        @Expect(back.album ?? "", "AIFF 专辑")
        @Expect(back.albumArtist ?? "", "专辑艺术家")
        @Expect(back.year ?? "", "2026")
        @Expect(back.genre ?? "", "Electronic")
        @Expect(back.comment ?? "", "注释🎶")
        @Expect(back.composer ?? "", "作曲者")
        @Expect(back.track ?? -1, 5)
        @Expect(back.trackTotal ?? -1, 11)
        @Expect(back.disc ?? -1, 1)
        @Expect(back.discTotal ?? -1, 2)
        @Expect(back.coverArt.getOrThrow().size, art.size)
    }

    /// 写入前后音频逐位一致。
    @TestCase
    func audioFramesPreserved() {
        if (gsSkipIfNoFixtures("AiffTagWriteTest.audioFramesPreserved")) {
            return
        }
        let path = aiffWriteCopy("a4cj_aiff_preserve.aiff", "testdata/aiff/aiff_s16_44100_stereo.aiff")
        let before = aiffSamples(path)

        let t = Tag()
        t.title = "写入后音频不变"
        t.artist = "audio4cj"
        AudioFile.writeTags(path, t)

        let after = aiffSamples(path)
        @Expect(after.frameCount, before.frameCount)
        @Expect(after.channels, before.channels)
        @Expect(after.sampleRate, before.sampleRate)
        @Expect(aiffMaxDiff(after.samples, before.samples), 0.0)
    }

    /// 二次写入替换旧 ID3 块。
    @TestCase
    func secondWriteReplacesOldTag() {
        if (gsSkipIfNoFixtures("AiffTagWriteTest.secondWriteReplacesOldTag")) {
            return
        }
        let path = aiffWriteCopy("a4cj_aiff_replace.aiff", "testdata/aiff/aiff_s16_44100_stereo.aiff")

        let first = Tag()
        first.title = "第一版"
        first.artist = "第一版艺术家"
        first.album = "第一版专辑"
        AudioFile.writeTags(path, first)

        let second = Tag()
        second.title = "第二版"
        AudioFile.writeTags(path, second)

        let back = AudioFile.readTags(path)
        @Expect(back.title ?? "", "第二版")
        @Expect(back.artist.isNone(), true)
        @Expect(back.album.isNone(), true)
    }

    /// 只有文本块（无 ID3）的老文件：可读；写入 ID3 后以 ID3 为准。
    @TestCase
    func textChunksAreReadAndSupersededById3() {
        if (gsSkipIfNoFixtures("AiffTagWriteTest.textChunksAreReadAndSupersededById3")) {
            return
        }
        let src = "testdata/aiff/aiff_text_chunks_only.aiff"
        let textOnly = AudioFile.readTags(src)
        @Expect(textOnly.title ?? "", "文本块标题")
        @Expect(textOnly.artist ?? "", "文本块作者")
        @Expect(textOnly.comment ?? "", "文本块注释")
        @Expect(textOnly.extra["copyright"], "audio4cj")

        let path = aiffWriteCopy("a4cj_aiff_textonly.aiff", src)
        let t = Tag()
        t.title = "ID3 标题覆盖"
        AudioFile.writeTags(path, t)

        let back = AudioFile.readTags(path)
        @Expect(back.title ?? "", "ID3 标题覆盖")
        // 读取顺序是「ID3 优先、文本块补缺」：ID3 没写的字段仍由文本块提供。
        @Expect(back.artist ?? "", "文本块作者")
        @Expect(back.comment ?? "", "文本块注释")
        // 音频仍然可解
        let buf = aiffSamples(path)
        @Expect(buf.frameCount > 0, true)
    }
}
