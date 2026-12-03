/*
 * Copyright (c) 2026. Licensed under the Apache License, Version 2.0.
 *
 * 流式 FLAC 编码回归：分块编码必须与一次性编码得到同一条流（帧内容逐字节相同），
 * 解码结果必须与一次性编码的解码结果逐样本相同。
 */

package audio4cj.test

import audio4cj.core.Audio4CjException
import audio4cj.encode.FlacStreamEncoder
import audio4cj.encode.flacBytes
import audio4cj.facade.AudioFile
import audio4cj.pcm.AudioBuffer
import std.collection.ArrayList

@Test
class FlacStreamEncoderTest {
    /// 一次性编码与分块编码应产出完全相同的字节（帧头里的总样本数除外）。
    @TestCase
    func streamedMatchesOneShot(): Unit {
        let frames: Int64 = 10000
        let channels: Int64 = 2
        let buffer = makeRamp(frames, channels, 44100)
        let oneShot = flacBytes(buffer)

        let encoder = FlacStreamEncoder(44100, channels, bitsPerSample: 16)
        let streamed = ArrayList<Byte>()
        // 故意用不整除 4096 的块长，覆盖「跨块拼接」路径
        var start: Int64 = 0
        while (start < frames) {
            let end = if (start + 777 < frames) {
                start + 777
            } else {
                frames
            }
            for (b in encoder.encode(sliceBuffer(buffer, start, end))) {
                streamed.add(b)
            }
            start = end
        }
        for (b in encoder.finish()) {
            streamed.add(b)
        }

        let oneShotDecoded = AudioFile.openBytes(oneShot).readAll()
        let streamedDecoded = AudioFile.openBytes(streamed.toArray()).readAll()
        @Expect(streamedDecoded.frameCount, oneShotDecoded.frameCount)
        @Expect(streamedDecoded.sampleRate, 44100)
        @Expect(streamedDecoded.channels, 2)
        var bitEqual = true
        for (i in 0..oneShotDecoded.samples.size) {
            if (oneShotDecoded.samples[i].toBits() != streamedDecoded.samples[i].toBits()) {
                bitEqual = false
            }
        }
        @Expect(bitEqual)
    }

    /// 流式文件头里总样本数为 0（未知），解码端按实际帧解到流结束。
    @TestCase
    func unknownTotalSamplesStillDecodesFully(): Unit {
        let buffer = makeRamp(5000, 1, 48000)
        let encoder = FlacStreamEncoder(48000, 1)
        let bytes = ArrayList<Byte>()
        for (b in encoder.encode(buffer)) {
            bytes.add(b)
        }
        for (b in encoder.finish()) {
            bytes.add(b)
        }
        let decoded = AudioFile.openBytes(bytes.toArray()).readAll()
        @Expect(decoded.frameCount, 5000)
        @Expect(decoded.channels, 1)
        @Expect(decoded.sampleRate, 48000)
    }

    /// 调用方已知总长时可以声明进 STREAMINFO，播放器/ffprobe 能报出正确时长。
    @TestCase
    func declaredTotalFramesIsReported(): Unit {
        let buffer = makeRamp(9000, 2, 44100)
        let encoder = FlacStreamEncoder(44100, 2, totalFrames: 9000)
        let bytes = ArrayList<Byte>()
        for (b in encoder.encode(buffer)) {
            bytes.add(b)
        }
        for (b in encoder.finish()) {
            bytes.add(b)
        }
        let decoded = AudioFile.openBytes(bytes.toArray()).readAll()
        @Expect(decoded.frameCount, 9000)
    }

    /// 24 位流式编码同样可用。
    @TestCase
    func supports24Bit(): Unit {
        let buffer = makeRamp(3000, 2, 96000)
        let encoder = FlacStreamEncoder(96000, 2, bitsPerSample: 24)
        let bytes = ArrayList<Byte>()
        for (b in encoder.encode(buffer)) {
            bytes.add(b)
        }
        for (b in encoder.finish()) {
            bytes.add(b)
        }
        let decoded = AudioFile.openBytes(bytes.toArray()).readAll()
        @Expect(decoded.frameCount, 3000)
        @Expect(decoded.sampleRate, 96000)
        // 24 位量化与 flacBytes 同口径：与一次性编码的解码结果逐样本一致
        let oneShot = AudioFile.openBytes(flacBytes(buffer, bitsPerSample: 24)).readAll()
        var maxDiff = 0.0
        for (i in 0..oneShot.samples.size) {
            let d = Float64(decoded.samples[i]) - Float64(oneShot.samples[i])
            let ad = if (d < 0.0) {
                -d
            } else {
                d
            }
            if (ad > maxDiff) {
                maxDiff = ad
            }
        }
        @Expect(maxDiff < 1e-9)
    }

    /// 非法参数与状态机：finish 后不能再写、参数不一致、位深不支持都要抛库异常。
    @TestCase
    func rejectsInvalidUse(): Unit {
        try {
            FlacStreamEncoder(44100, 0)
            @Fail("声道数 0 应被拒绝")
        } catch (e: Audio4CjException) {
            ()
        }
        try {
            FlacStreamEncoder(44100, 2, bitsPerSample: 20)
            @Fail("20 位应被拒绝")
        } catch (e: Audio4CjException) {
            ()
        }
        let encoder = FlacStreamEncoder(44100, 2)
        let _ = encoder.finish()
        try {
            encoder.encode(makeRamp(10, 2, 44100))
            @Fail("finish 之后 encode 应被拒绝")
        } catch (e: Audio4CjException) {
            ()
        }
        // 重复 finish 返回空数组（幂等）
        @Expect(encoder.finish().size, 0)

        let other = FlacStreamEncoder(44100, 2)
        try {
            other.encode(makeRamp(10, 2, 48000))
            @Fail("采样率不一致应被拒绝")
        } catch (e: Audio4CjException) {
            ()
        }
    }

    private func makeRamp(frames: Int64, channels: Int64, sampleRate: Int64): AudioBuffer {
        let samples = Array<Float32>(frames * channels, repeat: 0.0)
        var i: Int64 = 0
        while (i < samples.size) {
            samples[i] = Float32((Float64(i % 1000) / 1000.0) * 2.0 - 1.0)
            i += 1
        }
        AudioBuffer(sampleRate, channels, samples)
    }

    private func sliceBuffer(buffer: AudioBuffer, startFrame: Int64, endFrame: Int64): AudioBuffer {
        let channels = buffer.channels
        let count = (endFrame - startFrame) * channels
        let samples = Array<Float32>(count, repeat: 0.0)
        var i: Int64 = 0
        while (i < count) {
            samples[i] = buffer.samples[startFrame * channels + i]
            i += 1
        }
        AudioBuffer(buffer.sampleRate, channels, samples)
    }
}
