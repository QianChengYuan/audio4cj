package audio4cj.test

import audio4cj.core.*
import audio4cj.facade.AudioFile
import audio4cj.meta.Tag
import std.fs.*

/* ============================================================================
 * 标签写入回归 —— Ogg Vorbis comment（0.3.4）
 *
 * 核心断言口径：
 *   1. **写读往返**：writeTags 后 readTags 的标准字段与写入值一致
 *      （含中文与 emoji，覆盖 UTF-8 路径；TRACKNUMBER "n/total" 数字对）；
 *   2. **音频逐位不动**：写入前后各解码一次，逐样本完全一致 ——
 *      Ogg 写入只重写 id/comment/setup 三个头部页，音频页原样搬运，
 *      任何重排/CRC/序号 bug 都会在这里以静默截断或错位暴露；
 *   3. **旧标签替换**：二次写入后只读得新值，不残留旧字段；
 *   4. **异常路径**：Ogg-FLAC 的标签在 FLAC 块链里，不在 Vorbis comment
 *      包头，写入入口必须显式拒绝而不是写坏文件。
 * ========================================================================== */
@Test
class OggVorbisTagWriteTest {
    private func oggReadWholeOf(path: String): Array<UInt8> {
        var out = Array<UInt8>()
        try (f = File(path, Read)) {
            let size = f.length
            let buf = Array<UInt8>(size, repeat: 0)
            let got = f.read(buf)
            out = buf[0..got]
        }
        out
    }

    private func oggWriteCopy(name: String, from: String): String {
        let path = testTmpPath(name)
        File.writeTo(path, oggReadWholeOf(from))
        path
    }

    /// 全字段往返：写入 → readTags 回读一致（含中文与 emoji）。
    @TestCase
    func writeReadRoundtrip() {
        if (gsSkipIfNoFixtures("OggVorbisTagWriteTest.writeReadRoundtrip")) {
            return
        }
        let path = oggWriteCopy("a4cj_ogg_tag.ogg", "testdata/ogg/ogg_vorbis_q4.ogg")

        let t = Tag()
        t.title = "Ogg 测试标题"
        t.artist = "Ogg 艺术家"
        t.album = "Ogg 专辑"
        t.albumArtist = "专辑艺术家"
        t.year = "2026"
        t.genre = "Electronic"
        t.track = 5
        t.trackTotal = 11
        t.comment = "注释🎧"
        t.composer = "作曲者"
        AudioFile.writeTags(path, t)

        let back = AudioFile.readTags(path)
        @Expect(back.title.getOrThrow(), "Ogg 测试标题")
        @Expect(back.artist.getOrThrow(), "Ogg 艺术家")
        @Expect(back.album.getOrThrow(), "Ogg 专辑")
        @Expect(back.albumArtist.getOrThrow(), "专辑艺术家")
        @Expect(back.year.getOrThrow(), "2026")
        @Expect(back.genre.getOrThrow(), "Electronic")
        @Expect(back.track.getOrThrow(), 5)
        @Expect(back.trackTotal.getOrThrow(), 11)
        @Expect(back.comment.getOrThrow(), "注释🎧")
        @Expect(back.composer.getOrThrow(), "作曲者")
    }

    /// 音频逐位不动：写入前后解码结果逐样本一致、帧数一致、时长一致。
    @TestCase
    func audioFramesPreserved() {
        if (gsSkipIfNoFixtures("OggVorbisTagWriteTest.audioFramesPreserved")) {
            return
        }
        let path = oggWriteCopy("a4cj_ogg_frames.ogg", "testdata/ogg/ogg_vorbis_q4.ogg")

        let before = AudioFile.open(path)
        let beforeInfo = before.info()
        let beforePcm = before.readAll()

        let t = Tag()
        t.title = "写入后音频不变"
        t.artist = "audio4cj"
        t.comment = "这是一条比较长的注释，用来让 comment 包变大，触发页重排"
        AudioFile.writeTags(path, t)

        let after = AudioFile.open(path)
        let afterInfo = after.info()
        let afterPcm = after.readAll()

        @Expect(afterInfo.sampleRate, beforeInfo.sampleRate)
        @Expect(afterInfo.channels, beforeInfo.channels)
        @Expect(afterInfo.totalFrames, beforeInfo.totalFrames)
        @Expect(afterPcm.frameCount, beforePcm.frameCount)
        @Expect(afterPcm.samples.size, beforePcm.samples.size)
        var maxDiff = 0.0
        for (i in 0..beforePcm.samples.size) {
            let d = Float64(afterPcm.samples[i]) - Float64(beforePcm.samples[i])
            let ad = if (d < 0.0) {
                -d
            } else {
                d
            }
            if (ad > maxDiff) {
                maxDiff = ad
            }
        }
        @Expect(maxDiff, 0.0)
    }

    /// 二次写入：只读得新值，旧字段不残留。
    @TestCase
    func secondWriteReplacesOldTag() {
        if (gsSkipIfNoFixtures("OggVorbisTagWriteTest.secondWriteReplacesOldTag")) {
            return
        }
        let path = oggWriteCopy("a4cj_ogg_replace.ogg", "testdata/ogg/ogg_vorbis_q8.ogg")

        let first = Tag()
        first.title = "旧标题"
        first.artist = "旧艺术家"
        first.album = "旧专辑"
        AudioFile.writeTags(path, first)

        let second = Tag()
        second.title = "新标题"
        AudioFile.writeTags(path, second)

        let back = AudioFile.readTags(path)
        @Expect(back.title.getOrThrow(), "新标题")
        @Expect(back.artist.isNone(), true)
        @Expect(back.album.isNone(), true)
    }

    /// Ogg-FLAC 的标签在 FLAC 块链里：写入必须显式拒绝。
    @TestCase
    func oggFlacWriteIsRejected() {
        if (gsSkipIfNoFixtures("OggVorbisTagWriteTest.oggFlacWriteIsRejected")) {
            return
        }
        let path = oggWriteCopy("a4cj_ogg_flac_reject.oga", "testdata/ogg/ogg_flac.oga")
        let before = oggReadWholeOf(path)
        let t = Tag()
        t.title = "不应写入"
        @AssertThrows[FormatNotSupportedException](AudioFile.writeTags(path, t))
        // 失败路径不得触碰原文件
        let after = oggReadWholeOf(path)
        @Expect(after.size, before.size)
        var same = true
        for (i in 0..before.size) {
            if (before[i] != after[i]) {
                same = false
                break
            }
        }
        @Expect(same, true)
    }
}
