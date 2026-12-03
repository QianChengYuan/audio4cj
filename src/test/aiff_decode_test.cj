package audio4cj.test

import audio4cj.facade.AudioFile
import audio4cj.pcm.AudioBuffer
import std.fs.*

/* ============================================================================
 * AIFF / AIFC 解码回归
 *
 * 金标思路：所有 AIFF 夹具都由仓库内同名 WAV 用 ffmpeg 无重采样转码而来
 * （16/24/8 位整型与 32 位浮点），内容是同一段信号，因此「AIFF 解码结果」
 * 必须与「对应 WAV 解码结果」逐样本一致。这样无需外部金标文件，也覆盖了
 * 大端→小端整理、8 位符号翻转、AIFC 压缩类型分派这三条新增路径。
 *
 * 注意：AudioBuffer.samples 是 prop，每次访问都会 clone 整块数组，
 * 因此所有循环都先取出局部变量。
 * ========================================================================== */

private func maxAbsDiff(a: Array<Float32>, b: Array<Float32>): Float64 {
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

private func readAllSamples(path: String): AudioBuffer {
    let f = AudioFile.open(path)
    var out = AudioBuffer(0, 0, Array<Float32>())
    try {
        out = f.readAll()
    } finally {
        f.close()
    }
    out
}

@Test
class AiffDecodeTest {
    @TestCase
    func aiffPcm16MatchesWavSource(): Unit {
        let a = readAllSamples("testdata/aiff/aiff_s16_44100_stereo.aiff")
        let w = readAllSamples("testdata/wav/wav_s16_44100_stereo.wav")
        @Expect(a.sampleRate, w.sampleRate)
        @Expect(a.channels, w.channels)
        @Expect(a.frameCount, w.frameCount)
        @Expect(maxAbsDiff(a.samples, w.samples), 0.0)
    }

    @TestCase
    func aifcSowtMatchesWavSource(): Unit {
        let a = readAllSamples("testdata/aiff/aifc_sowt_44100_stereo.aifc")
        let w = readAllSamples("testdata/wav/wav_s16_44100_stereo.wav")
        @Expect(a.frameCount, w.frameCount)
        @Expect(maxAbsDiff(a.samples, w.samples), 0.0)
    }

    @TestCase
    func aifcFloat32MatchesWavSource(): Unit {
        let a = readAllSamples("testdata/aiff/aifc_f32_44100_stereo.aifc")
        let w = readAllSamples("testdata/wav/wav_s16_44100_stereo.wav")
        @Expect(a.frameCount, w.frameCount)
        // 16 位整数转 f32 在两端都是 IEEE float32，值应完全相同
        @Expect(maxAbsDiff(a.samples, w.samples), 0.0)
    }

    @TestCase
    func aiffPcm24MatchesWavSource(): Unit {
        let a = readAllSamples("testdata/aiff/aiff_s24_44100_stereo.aiff")
        let w = readAllSamples("testdata/wav/wav_s24_44100_stereo.wav")
        @Expect(a.frameCount, w.frameCount)
        @Expect(maxAbsDiff(a.samples, w.samples), 0.0)
    }

    @TestCase
    func aiffPcm8Decodes(): Unit {
        let a = readAllSamples("testdata/aiff/aiff_s8_44100_mono.aiff")
        let w = readAllSamples("testdata/wav/wav_u8_44100_mono.wav")
        @Expect(a.channels, 1)
        @Expect(a.frameCount, w.frameCount)
        @Expect(maxAbsDiff(a.samples, w.samples), 0.0)
    }

    @TestCase
    func aiffInfoAndFormat(): Unit {
        let f = AudioFile.open("testdata/aiff/aiff_s16_44100_stereo.aiff")
        try {
            let info = f.info()
            @Expect(info.sampleRate, 44100)
            @Expect(info.channels, 2)
            @Expect(info.bitDepth, 16)
            @Expect(info.totalFrames, 44100)
            @Expect(info.durationMs, 1000)
            @Expect(f.format().codec, "pcm")
            @Expect(f.format().container, "aiff")
        } finally {
            f.close()
        }
    }

    @TestCase
    func aiffSeekIsSampleAccurate(): Unit {
        let full = readAllSamples("testdata/aiff/aiff_s16_44100_stereo.aiff")
        let fullSamples = full.samples
        let f = AudioFile.open("testdata/aiff/aiff_s16_44100_stereo.aiff")
        try {
            let landed = f.seekTo(500)
            @Expect(landed, 500)
            let part = f.readFrames(1000)
            @Expect(part.frameCount, 1000)
            let partSamples = part.samples
            let start = 500 * 44100 / 1000
            var maxDiff = 0.0
            var i = 0
            while (i < 1000 * 2) {
                let d = Float64(partSamples[i]) - Float64(fullSamples[start * 2 + i])
                let ad = if (d < 0.0) { -d } else { d }
                if (ad > maxDiff) {
                    maxDiff = ad
                }
                i += 1
            }
            @Expect(maxDiff, 0.0)
        } finally {
            f.close()
        }
    }

    @TestCase
    func aiffOpenBytesMatchesFile(): Unit {
        var bytes = Array<UInt8>()
        try (f = File("testdata/aiff/aiff_s16_44100_stereo.aiff", Read)) {
            let size = f.length
            bytes = Array<UInt8>(size, repeat: 0)
            f.read(bytes)
        }
        let fromBytes = AudioFile.openBytes(bytes)
        var a = AudioBuffer(0, 0, Array<Float32>())
        try {
            a = fromBytes.readAll()
        } finally {
            fromBytes.close()
        }
        let w = readAllSamples("testdata/aiff/aiff_s16_44100_stereo.aiff")
        @Expect(a.frameCount, w.frameCount)
        @Expect(maxAbsDiff(a.samples, w.samples), 0.0)
    }

    @TestCase
    func malformedAiffIsRejected(): Unit {
        // FORM 头但缺 COMM/SSND：必须报结构损坏，而不是返回空音频
        let bad: Array<UInt8> = [0x46, 0x4F, 0x52, 0x4D, 0, 0, 0, 4, 0x41, 0x49, 0x46, 0x46]
        var thrown = ""
        try {
            let f = AudioFile.openBytes(bad)
            f.close()
        } catch (e: Exception) {
            thrown = e.message
        }
        @Expect(thrown.isEmpty(), false)
    }
}
