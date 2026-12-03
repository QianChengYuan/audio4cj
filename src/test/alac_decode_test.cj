/*
 * ALAC（Apple Lossless）解码回归。
 *
 * 素材说明：
 *   testdata/mp4/alac_s16_44100_stereo.m4a —— 由 testdata/wav/wav_s16_44100_stereo.wav
 *   经 ffmpeg `-c:a alac` 转出。ALAC 是无损编码，因此解码结果应当与源 WAV **逐位相等**
 *   （16 位整型 → f32 的换算在同一条路径上完成，不存在二次量化误差）。
 */

package audio4cj.test

import audio4cj.core.*
import std.fs.*
import audio4cj.facade.AudioFile

@Test
class AlacDecodeTest {
    private let alacPath = "testdata/mp4/alac_s16_44100_stereo.m4a"
private let multiChPath = "testdata/mp4/alac_6ch_tone.m4a"
private let highRatePath = "testdata/mp4/alac_96k_stereo.m4a"
    private let wavPath = "testdata/wav/wav_s16_44100_stereo.wav"
    private let aacPath = "testdata/mp4/aac_s16_44100_stereo.m4a"

    @TestCase
    func opensAlacAndReportsInfo(): Unit {
        let f = AudioFile.open(alacPath)
        try {
            let info = f.info()
            @Expect(info.sampleRate, 44100)
            @Expect(info.channels, 2)
            @Expect(info.bitDepth, 16)
            @Expect(info.totalFrames, 44100)
            @Expect(f.format().container, "mp4")
            @Expect(f.format().codec, "alac")
            @Expect(f.format().mimeType, "audio/mp4")
        } finally {
            f.close()
        }
    }

    @TestCase
    func decodedPcmMatchesSourceWavExactly(): Unit {
        let a = AudioFile.open(alacPath)
        let w = AudioFile.open(wavPath)
        try {
            let alac = a.readAll()
            let wav = w.readAll()
            @Expect(alac.frameCount, wav.frameCount)
            @Expect(alac.channels, wav.channels)
            // samples 是 prop，每次访问都会 clone 整块数组 —— 必须先取出来再循环。
            let aSamples = alac.samples
            let wSamples = wav.samples
            @Expect(aSamples.size, wSamples.size)
            var maxDiff = 0.0
            for (i in 0..aSamples.size) {
                let diff = Float64(aSamples[i]) - Float64(wSamples[i])
                let magnitude = if (diff < 0.0) {
                    -diff
                } else {
                    diff
                }
                if (magnitude > maxDiff) {
                    maxDiff = magnitude
                }
            }
            @Expect(maxDiff, 0.0)
        } finally {
            a.close()
            w.close()
        }
    }

    @TestCase
    func seekReturnsRequestedPosition(): Unit {
        // ALAC 帧可独立解码，seek 精确到样本：900 ms 落在第 9 帧内部（39690 = 9 × 4096 + 2826）。
        let f1 = AudioFile.open(alacPath)
        @Expect(f1.seekTo(900), 900)
        let buf = f1.readFrames(10)
        @Expect(buf.frameCount, 10)
        @Expect(buf.sampleRate, 44100)
        // 与从头全量解码后取第 39690 帧的结果逐样本一致
        let f2 = AudioFile.open(alacPath)
        let all = f2.readAll()
        let allSamples = all.samples
        let bufSamples = buf.samples
        for (i in 0..bufSamples.size) {
            @Expect(bufSamples[i], allSamples[39690 * 2 + i])
        }
        // 1000 ms 正好落在末帧边界（44100 = 10 × 4096 + 3140），其后没有样本
        let f3 = AudioFile.open(alacPath)
        @Expect(f3.seekTo(1000), 1000)
        let tail = f3.readFrames(10)
        @Expect(tail.frameCount, 0)
    }

    @TestCase
    func openBytesDecodesMp4WithoutTempFile(): Unit {
        let bytes = bugfixReadAllBytes(alacPath)
        let f = AudioFile.openBytes(bytes)
        try {
            @Expect(f.info().sampleRate, 44100)
            @Expect(f.info().channels, 2)
            @Expect(f.info().totalFrames, 44100)
            @Expect(f.readAll().frameCount, 44100)
        } finally {
            f.close()
        }
    }

    @TestCase
    func multichannelAlacUsesWaveChannelOrder(): Unit {
        // fixture：6 声道、每声道一个不同频率的正弦（FL=200/FR=300/FC=400/
        // LFE=500/BL=600/BR=700 Hz）。ALAC 码流按 C/L/R/Ls/Rs/LFE 排列，
        // 读出必须是 WAV 的 FL/FR/FC/LFE/BL/BR 顺序，靠过零率验证。
        let f = AudioFile.open(multiChPath)
        try {
            @Expect(f.info().channels, 6)
            let samples = f.readAll().samples
            let expected = [200, 300, 400, 500, 600, 700]
            var ch = 0
            while (ch < 6) {
                var crossings = 0
                var i = 1
                while (i < 44100) {
                    let a = samples[(i - 1) * 6 + ch]
                    let b = samples[i * 6 + ch]
                    if ((a <= 0.0 && b > 0.0) || (a >= 0.0 && b < 0.0)) {
                        crossings += 1
                    }
                    i += 1
                }
                // 1 秒正弦的过零次数约为 2*频率，允许 ±3 的量化误差
                let expectedCrossings = expected[ch] * 2
                @Expect(crossings >= expectedCrossings - 3 && crossings <= expectedCrossings + 3, true)
                ch += 1
            }
        } finally {
            f.close()
        }
    }

    @TestCase
    func highSampleRateAlacReadsCookieRate(): Unit {
        // stsd 的 16.16 采样率字段对 96 kHz 会写成 48000，真正值在 ALAC cookie 里。
        let f = AudioFile.open(highRatePath)
        try {
            @Expect(f.info().sampleRate, 96000)
            @Expect(f.info().channels, 2)
            @Expect(f.info().totalFrames, 115200)
            let landed = f.seekTo(500)
            @Expect(landed >= 495 && landed <= 505, true)
            @Expect(f.readFrames(100).frameCount, 100)
        } finally {
            f.close()
        }
    }

    @TestCase
    func aacTrackIsRejectedWithCodecName(): Unit {
        var message = ""
        try {
            let f = AudioFile.open(aacPath)
            f.close()
        } catch (e: FormatNotSupportedException) {
            message = e.message
        }
        @Expect(message.contains("aac"), true)
    }

    @TestCase
    func truncatedSampleTableIsRejected(): Unit {
        // 造一个长度截断到只剩 ftyp + 半个 moov 的文件：应当报损坏而不是崩溃
        let bytes = bugfixReadAllBytes(alacPath)
        let broken = bytes[0..40]
        var rejected = false
        try {
            let f = AudioFile.openBytes(broken)
            f.close()
        } catch (e: Exception) {
            rejected = true
        }
        @Expect(rejected, true)
    }

    @TestCase
    func videoTrackBeforeAudioTrackStillOpens(): Unit {
        // 视频轨同样带 stsd 且 hdlr=vide：只能认 soun 轨道，不能把视频轨
        // 当音频轨解析（否则 avc1 的保留字节会被读成 channels/bitDepth）。
        let f = AudioFile.open("testdata/mp4/alac_video_track_first.m4a")
        try {
            @Expect(f.info().sampleRate, 44100)
            @Expect(f.info().channels, 2)
            @Expect(f.info().totalFrames, 44100)
            @Expect(f.readAll().frameCount, 44100)
        } finally {
            f.close()
        }
    }

    @TestCase
    func stcoBeforeStszStillDecodes(): Unit {
        // ISO 14496-12 不规定 stbl 子 box 顺序：stco 在 stsz 之前时，
        // stsz 的解析上界不能借用 stco 的结束位置。
        let f = AudioFile.open("testdata/mp4/alac_stco_before_stsz.m4a")
        try {
            @Expect(f.info().sampleRate, 44100)
            @Expect(f.info().totalFrames, 44100)
            @Expect(f.readFrames(1000).frameCount, 1000)
        } finally {
            f.close()
        }
    }

    @TestCase
    func quicktimeWaveWrappedCookieDecodes(): Unit {
        // QuickTime 把 ALAC cookie 包在 wave{frma, alac} 里，不展开这层
        // 就会把 frameLength 当 0。ALAC 无损，可与源 WAV 逐样本比对。
        let f = AudioFile.open("testdata/mp4/alac_quicktime_wave.mov")
        let wav = AudioFile.open("testdata/wav/wav_s16_44100_stereo.wav")
        try {
            @Expect(f.info().sampleRate, 44100)
            @Expect(f.info().channels, 2)
            let samples = f.readFrames(13230).samples
            let expected = wav.readFrames(13230).samples
            @Expect(samples.size, expected.size)
            var i = 0
            var maxDiff = 0.0
            while (i < samples.size) {
                let d = Float64(samples[i]) - Float64(expected[i])
                let a = if (d < 0.0) { -d } else { d }
                if (a > maxDiff) {
                    maxDiff = a
                }
                i += 1
            }
            @Expect(maxDiff, 0.0)
        } finally {
            f.close()
            wav.close()
        }
    }

    @TestCase
    func verbatimAlacWithZeroRiceParamsDecodes(): Unit {
        // ffmpeg -compression_level 0 的 verbatim ALAC cookie 里三个 rice
        // 参数都是 0，libavcodec 会填默认值而不是拒收。
        let f = AudioFile.open("testdata/mp4/alac_verbatim.m4a")
        try {
            @Expect(f.info().sampleRate, 44100)
            @Expect(f.info().totalFrames, 13230)
            let samples = f.readAll().samples
            let wav = AudioFile.open("testdata/wav/wav_s16_44100_stereo.wav")
            try {
                let expected = wav.readFrames(13230).samples
                @Expect(samples.size, expected.size)
                var i = 0
                var maxDiff = 0.0
                while (i < samples.size) {
                    let d = Float64(samples[i]) - Float64(expected[i])
                    let a = if (d < 0.0) { -d } else { d }
                    if (a > maxDiff) {
                        maxDiff = a
                    }
                    i += 1
                }
                @Expect(maxDiff, 0.0)
            } finally {
                wav.close()
            }
        } finally {
            f.close()
        }
    }
}

private func bugfixReadAllBytes(path: String): Array<UInt8> {
    let file = File(path, Read)
    try {
        let size = Int64(file.length)
        let out = Array<UInt8>(size, repeat: 0)
        file.read(out)
        out
    } finally {
        file.close()
    }
}
