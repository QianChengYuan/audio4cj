/*
 * Copyright (c) 2026. Licensed under the Apache License, Version 2.0.
 *
 * 重采样与声道变换回归。
 */

package audio4cj.test

import audio4cj.core.Audio4CjException
import audio4cj.pcm.AudioBuffer
import audio4cj.pcm.ResampleQuality
import audio4cj.pcm.remixChannels
import audio4cj.pcm.remixFromVorbisOrder
import audio4cj.pcm.resample
import std.math.*

@Test
class PcmResampleRemixTest {
    /// 上采样后帧数按比例增长，声道数不变。
    @TestCase
    func resampleUpsampleGrowsFrameCount(): Unit {
        let buffer = makeSine(1000, 1, 8000, 440.0)
        let out = resample(buffer, 16000)
        @Expect(out.sampleRate, 16000)
        @Expect(out.channels, 1)
        @Expect(out.frameCount, 2000)
    }

    /// 采样率相同时必须是逐位拷贝（不引入任何滤波误差）。
    @TestCase
    func resampleSameRateIsBitExactCopy(): Unit {
        let buffer = makeSine(500, 2, 44100, 1000.0)
        let out = resample(buffer, 44100)
        @Expect(out.frameCount, 500)
        var bitEqual = true
        for (i in 0..buffer.samples.size) {
            if (out.samples[i].toBits() != buffer.samples[i].toBits()) {
                bitEqual = false
            }
        }
        @Expect(bitEqual)
    }

    /// 直流增益必须为 1：常数输入的输出（去掉边缘）应仍是同一常数。
    @TestCase
    func resamplePreservesDcLevel(): Unit {
        let samples = Array<Float32>(2000, repeat: 0.5)
        let buffer = AudioBuffer(44100, 1, samples)
        let out = resample(buffer, 48000, quality: ResampleQuality.Best)
        var maxErr = 0.0
        // 边缘用边界复制延拓，窗函数会带来一点偏差，检查中段即可
        for (i in 200..1800) {
            let err = abs(Float64(out.samples[i]) - 0.5)
            if (err > maxErr) {
                maxErr = err
            }
        }
        @Expect(maxErr < 1e-5)
    }

    /// 440 Hz 正弦从 44100 重采样到 48000 后，应逼近解析生成的 440 Hz 正弦。
    @TestCase
    func resampleSineFollowsAnalyticReference(): Unit {
        let srcFrames: Int64 = 4410
        let buffer = makeSine(srcFrames, 1, 44100, 440.0)
        let out = resample(buffer, 48000, quality: ResampleQuality.Balanced)
        @Expect(out.frameCount, 4800)
        var maxErr = 0.0
        // 跳过两端各 200 帧（边界延拓差异）
        for (i in 200..4600) {
            let ref = 0.5 * sin(2.0 * 3.141592653589793 * 440.0 * Float64(i) / 48000.0)
            let err = abs(Float64(out.samples[i]) - ref)
            if (err > maxErr) {
                maxErr = err

            }
        }
        @Expect(maxErr < 0.01)
    }

    /// 下采样（48000 → 8000）不应崩溃且帧数正确。
    @TestCase
    func resampleDownsampleKeepsRatio(): Unit {
        let buffer = makeSine(4800, 1, 48000, 440.0)
        let out = resample(buffer, 8000)
        @Expect(out.frameCount, 800)
        @Expect(out.sampleRate, 8000)
    }

    /// 非法采样率抛库异常。
    @TestCase
    func resampleRejectsInvalidRate(): Unit {
        let buffer = makeSine(100, 1, 44100, 440.0)
        try {
            resample(buffer, 0)
            @Fail("目标采样率 0 应被拒绝")
        } catch (e: Audio4CjException) {
            ()
        }
    }

    /// 立体声下混单声道：等权平均。
    @TestCase
    func remixStereoToMonoAverages(): Unit {
        let samples = Array<Float32>(8, repeat: 0.0)
        // 两帧：L=1.0/R=0.0，L=0.0/R=0.5
        samples[0] = 1.0
        samples[1] = 0.0
        samples[2] = 0.0
        samples[3] = 0.5
        samples[4] = 0.25
        samples[5] = 0.25
        samples[6] = -1.0
        samples[7] = 1.0
        let out = remixChannels(AudioBuffer(44100, 2, samples), 1)
        @Expect(out.channels, 1)
        @Expect(out.frameCount, 4)
        @Expect(Float64(out.samples[0]), 0.5)
        @Expect(Float64(out.samples[1]), 0.25)
        @Expect(Float64(out.samples[2]), 0.25)
        @Expect(Float64(out.samples[3]), 0.0)
    }

    /// 单声道上混立体声：左右相同。
    @TestCase
    func remixMonoToStereoDuplicates(): Unit {
        let samples: Array<Float32> = [0.1, 0.2, 0.3]
        let out = remixChannels(AudioBuffer(48000, 1, samples), 2)
        @Expect(out.channels, 2)
        @Expect(out.frameCount, 3)
        for (i in 0..3) {
            @Expect(out.samples[i * 2].toBits(), samples[i].toBits())
            @Expect(out.samples[i * 2 + 1].toBits(), samples[i].toBits())
        }
    }

    /// 6 声道下混立体声：只有 FL 有信号时，左声道 = 1/(1+0.707+2*0.707)，右声道 0。
    @TestCase
    func remixSixToOneUsesDocumentedGains(): Unit {
        let frameCount: Int64 = 3
        let samples = Array<Float32>(frameCount * 6, repeat: 0.0)
        var f: Int64 = 0
        while (f < frameCount) {
            samples[f * 6] = 1.0 // FL
            f += 1
        }
        let out = remixChannels(AudioBuffer(48000, 6, samples), 2)
        let expected = 1.0 / (1.0 + 0.707 + 0.707 * 2.0)
        f = 0
        while (f < frameCount) {
            @Expect(abs(Float64(out.samples[f * 2]) - expected) < 1e-6)
            @Expect(abs(Float64(out.samples[f * 2 + 1])) < 1e-9)
            f += 1
        }
    }

    /// Vorbis 6 声道顺序 → WAV 顺序的重排。
    @TestCase
    func vorbisOrderIsRemappedToWavOrder(): Unit {
        // Vorbis: [FL, FC, FR, RL, RR, LFE] → WAV: [FL, FR, FC, LFE, BL, BR]
        let samples: Array<Float32> = [1.0, 2.0, 3.0, 4.0, 5.0, 6.0]
        let out = remixFromVorbisOrder(AudioBuffer(48000, 6, samples))
        @Expect(Float64(out.samples[0]), 1.0) // FL
        @Expect(Float64(out.samples[1]), 3.0) // FR
        @Expect(Float64(out.samples[2]), 2.0) // FC
        @Expect(Float64(out.samples[3]), 6.0) // LFE
        @Expect(Float64(out.samples[4]), 4.0) // RL → BL
        @Expect(Float64(out.samples[5]), 5.0) // RR → BR
    }

    /// 不支持的目标声道数抛库异常。
    @TestCase
    func remixRejectsUnsupportedCount(): Unit {
        let buffer = makeSine(10, 2, 44100, 440.0)
        try {
            remixChannels(buffer, 9)
            @Fail("目标 9 声道应被拒绝")
        } catch (e: Audio4CjException) {
            ()
        }
    }

    private func makeSine(frames: Int64, channels: Int64, sampleRate: Int64, freq: Float64): AudioBuffer {
        let samples = Array<Float32>(frames * channels, repeat: 0.0)
        var f: Int64 = 0
        while (f < frames) {
            let v = Float32(0.5 * sin(2.0 * 3.141592653589793 * freq * Float64(f) / Float64(sampleRate)))
            var ch: Int64 = 0
            while (ch < channels) {
                samples[f * channels + ch] = v
                ch += 1
            }
            f += 1
        }
        AudioBuffer(sampleRate, channels, samples)
    }
}
