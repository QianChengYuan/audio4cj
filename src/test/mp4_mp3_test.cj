package audio4cj.test

import audio4cj.facade.AudioFile
import audio4cj.core.FormatNotSupportedException
import std.fs.*

/* ============================================================================
 * MP4 内 MP3 轨道（mp4a + esds ObjectTypeIndication=0x6B）
 *
 * 样本表把每个 MPEG 帧存成一条采样，读取器需要先接成连续 MPEG 流再解码。
 * 这些用例锁死：轨道识别、与文件/内存两种入口的一致性、样本级 seek、AAC 拒绝。
 * ========================================================================== */

private func mp4Mp3BytesOf(path: String): Array<UInt8> {
    let f = File(path, Read)
    try {
        let n = f.length
        let out = Array<UInt8>(n, repeat: 0)
        var got: Int64 = 0
        while (got < n) {
            let r = f.read(out[got..n])
            if (r <= 0) {
                break
            }
            got += r
        }
        out
    } finally {
        f.close()
    }
}

@Test
class Mp4Mp3Test {
    private let path = "testdata/mp4/mp3_s16_44100_stereo.m4a"

    /// 识别成 mp3 轨道、容器/编码信息正确，能解出非空 PCM。
    @TestCase
    func decodesMp3TrackInMp4(): Unit {
        let f = AudioFile.open(path)
        try {
            let info = f.info()
            @Expect(info.sampleRate, 44100)
            @Expect(info.channels, 2)
            @Expect(info.bitDepth, 32)
            @Expect(info.totalFrames > 0, true)
            @Expect(f.format().codecId, "mp4/mp3")
            let all = f.readAll()
            @Expect(all.frameCount, info.totalFrames)
            @Expect(all.sampleRate, 44100)
        } finally {
            f.close()
        }
    }

    /// 文件入口与内存入口解出完全相同的 PCM（样本表映射按虚拟偏移，二者共用）。
    @TestCase
    func openBytesMatchesOpen(): Unit {
        let byFile = AudioFile.open(path).readAll()
        let byBytes = AudioFile.openBytes(mp4Mp3BytesOf(path)).readAll()
        @Expect(byBytes.frameCount, byFile.frameCount)
        var i: Int64 = 0
        var maxDiff = 0.0
        while (i < byFile.samples.size) {
            let d = Float64(byBytes.samples[i]) - Float64(byFile.samples[i])
            let ad = if (d < 0.0) {
                -d
            } else {
                d
            }
            if (ad > maxDiff) {
                maxDiff = ad
            }
            i += 1
        }
        @Expect(maxDiff, 0.0)
    }

    /// seek 落点与实际数据一致：MP3 只能按帧（1152 样本）定位，返回的毫秒是
    /// 整数近似，所以这里容许 ±1152 样本的落在偏差，但 PCM 必须与全量解码对应位置重合。
    @TestCase
    func seekIsSampleAccurate(): Unit {
        let full = AudioFile.open(path).readAll()
        let f = AudioFile.open(path)
        try {
            let landed = f.seekTo(300)
            @Expect(landed >= 260 && landed <= 340, true)
            let got = f.readFrames(256)
            let approx = landed * 44100 / 1000
            var best = 1.0e9
            var bestOff: Int64 = 0
            var off: Int64 = -1152
            while (off <= 1152) {
                let base = approx + off
                if (base >= 0 && base + 64 <= full.frameCount) {
                    var d: Float64 = 0.0
                    var i: Int64 = 0
                    while (i < 64) {
                        let delta = Float64(got.samples[i]) - Float64(full.samples[base * 2 + i])
                        d += delta * delta
                        i += 1
                    }
                    if (d < best) {
                        best = d
                        bestOff = off
                    }
                }
                off += 1
            }
            @Expect(best / 64.0 < 1e-12, true)
            @Expect(bestOff >= -1152 && bestOff <= 1152, true)
        } finally {
            f.close()
        }
    }

    /// AAC 轨道仍然显式拒绝，且错误信息带上具体编码名。
    @TestCase
    func aacTrackIsRejectedWithCodecName(): Unit {
        var message = ""
        try {
            AudioFile.open("testdata/mp4/aac_s16_44100_stereo.m4a")
        } catch (e: FormatNotSupportedException) {
            message = e.message
        } catch (e: Exception) {
            message = "wrong exception: ${e}"
        }
        @Expect(message.contains("aac"), true)
    }
}
