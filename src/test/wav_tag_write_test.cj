package audio4cj.test

import audio4cj.core.*
import audio4cj.facade.AudioFile
import audio4cj.meta.Tag
import std.collection.ArrayList
import std.fs.*

/* ============================================================================
 * 标签写入回归 —— WAV LIST/INFO（0.3.4）
 *
 * 核心断言口径：
 *   1. **写读往返**：写入后 readTags 字段一致（含中文与 emoji）；
 *   2. **音频逐位不动**：写入前后解码逐样本一致 —— WAV 写入只替换 LIST/INFO，
 *      data 块必须原样搬运，任何偏移/长度重算 bug 都会在这里暴露；
 *   3. **旧标签替换**：对自带 INFO 的文件二次写入后只读得新值；
 *   4. **异常路径**：RIFF 块声明长度越界时拒绝写入，且原文件逐字节不变。
 * ========================================================================== */
@Test
class WavInfoTagWriteTest {
    private func wavReadWholeOf(path: String): Array<UInt8> {
        var out = Array<UInt8>()
        try (f = File(path, Read)) {
            let size = f.length
            let buf = Array<UInt8>(size, repeat: 0)
            let got = f.read(buf)
            out = buf[0..got]
        }
        out
    }

    private func wavWriteCopy(name: String, from: String): String {
        let path = testTmpPath(name)
        File.writeTo(path, wavReadWholeOf(from))
        path
    }

    /// 全字段往返：写入 → readTags 回读一致（含中文与 emoji）。
    @TestCase
    func writeReadRoundtrip() {
        if (gsSkipIfNoFixtures("WavInfoTagWriteTest.writeReadRoundtrip")) {
            return
        }
        let path = wavWriteCopy("a4cj_wav_tag.wav", "testdata/wav/wav_s16_44100_stereo.wav")

        let t = Tag()
        t.title = "WAV 测试标题"
        t.artist = "WAV 艺术家"
        t.album = "WAV 专辑"
        t.year = "2026"
        t.genre = "Electronic"
        t.track = 7
        t.trackTotal = 12
        t.comment = "注释🎵"
        t.composer = "作曲者"
        AudioFile.writeTags(path, t)

        let back = AudioFile.readTags(path)
        @Expect(back.title ?? "", "WAV 测试标题")
        @Expect(back.artist ?? "", "WAV 艺术家")
        @Expect(back.album ?? "", "WAV 专辑")
        @Expect(back.year ?? "", "2026")
        @Expect(back.genre ?? "", "Electronic")
        @Expect(back.comment ?? "", "注释🎵")
        @Expect(back.composer ?? "", "作曲者")
        @Expect(back.track ?? -1, 7)
        @Expect(back.trackTotal ?? -1, 12)

        // 写入后仍是可解码的 WAV，且帧数不变
        let f = AudioFile.open(path)
        let all = f.readAll()
        f.close()
        @Expect(all.frameCount > 0, true)
    }

    /// 写入前后解码逐样本一致（data 块未被改动）。
    @TestCase
    func audioFramesPreserved() {
        if (gsSkipIfNoFixtures("WavInfoTagWriteTest.audioFramesPreserved")) {
            return
        }
        let src = "testdata/wav/wav_s16_44100_stereo.wav"

        let before = ArrayList<Float32>()
        var framesBefore: Int64 = 0
        let f1 = AudioFile.open(src)
        let all = f1.readAll()
        framesBefore = all.frameCount
        for (i in 0..all.samples.size) {
            before.add(all.samples[i])
        }
        f1.close()

        let path = wavWriteCopy("a4cj_wav_tag_preserve.wav", src)
        let t = Tag()
        t.title = "保留音频"
        t.artist = "测试"
        AudioFile.writeTags(path, t)

        let after = ArrayList<Float32>()
        var framesAfter: Int64 = 0
        let f2 = AudioFile.open(path)
        let all2 = f2.readAll()
        framesAfter = all2.frameCount
        for (i in 0..all2.samples.size) {
            after.add(all2.samples[i])
        }
        f2.close()

        @Expect(framesBefore, framesAfter)
        @Expect(before.size, after.size)
        var maxDiff: Float32 = 0.0
        for (i in 0..before.size) {
            let d = before[i] - after[i]
            let a = if (d < 0.0) {
                -d
            } else {
                d
            }
            if (a > maxDiff) {
                maxDiff = a
            }
        }
        @Expect(maxDiff, 0.0)
    }

    /// 对自带 INFO 的文件二次写入：旧字段被替换，新字段可读。
    @TestCase
    func secondWriteReplacesOldTag() {
        if (gsSkipIfNoFixtures("WavInfoTagWriteTest.secondWriteReplacesOldTag")) {
            return
        }
        let path = wavWriteCopy("a4cj_wav_tag_replace.wav", "testdata/wav/wav_info_tagged.wav")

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

    /// RIFF 块声明长度越界 → 拒绝写入，原文件逐字节不变。
    @TestCase
    func truncatedRiffIsRejected() {
        if (gsSkipIfNoFixtures("WavInfoTagWriteTest.truncatedRiffIsRejected")) {
            return
        }
        let path = wavWriteCopy("a4cj_wav_tag_broken.wav", "testdata/wav/wav_s16_44100_stereo.wav")

        // 把 "data" 块的长度字段改成 0x7FFFFFFF
        var data = wavReadWholeOf(path)
        var i: Int64 = 12
        var found: Int64 = -1
        while (i + 8 <= data.size) {
            if (data[i] == 0x64 && data[i + 1] == 0x61 && data[i + 2] == 0x74 && data[i + 3] == 0x61) {
                found = i
                break
            }
            i += 1
        }
        @Expect(found >= 0, true)
        if (found >= 0) {
            data[found + 4] = 0xFF
            data[found + 5] = 0xFF
            data[found + 6] = 0xFF
            data[found + 7] = 0x7F
            File.writeTo(path, data)
        }

        let brokenBytes = wavReadWholeOf(path)
        let t = Tag()
        t.title = "不该写进去"
        var threw = false
        try {
            AudioFile.writeTags(path, t)
        } catch (e: Audio4CjException) {
            threw = true
        }
        @Expect(threw, true)

        let afterBytes = wavReadWholeOf(path)
        @Expect(afterBytes.size, brokenBytes.size)
        var same = true
        for (k in 0..brokenBytes.size) {
            if (afterBytes[k] != brokenBytes[k]) {
                same = false
                break
            }
        }
        @Expect(same, true)
    }
}
