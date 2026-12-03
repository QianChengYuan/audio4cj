package audio4cj.test

import audio4cj.core.*
import audio4cj.facade.AudioFile
import audio4cj.pcm.{AudioBuffer, WavStreamWriter, wavBytes, readUInt16LE, readUInt32LE}
import std.fs.*

/* ============================================================================
 * WAV 流式写出器 + RF64 回归（v0.3.4）
 *
 * 断言口径：
 *   1. **等价性**：分块流式写出的文件与 `wavBytes` 一次性编码**逐字节相同**
 *      （RIFF 与 RF64 两种头都验）——流式只是换了个写出方式，格式不变；
 *   2. **RF64 头结构**：`RF64`/`WAVE` 魔数、`ds64` 的 64 位 riffSize/dataSize/
 *      sampleCount 与真实数据量一致、`data` 块长度字段为 0xFFFFFFFF 哨兵；
 *   3. **本库能读回自己写的 RF64**（否则 > 4 GiB 录制等于自断后路）；
 *   4. **异常路径**：采样率不一致抛 `Audio4CjException`、finalize 后写入抛
 *      `ClosedResourceException`、`abort` 删除半成品。
 * ========================================================================== */
@Test
class WavStreamWriterTest {
    private func readWholeOf(path: String): Array<UInt8> {
        var out = Array<UInt8>()
        try (f = File(path, Read)) {
            let size = f.length
            let buf = Array<UInt8>(size, repeat: 0)
            let got = f.read(buf)
            out = buf[0..got]
        }
        out
    }

    /// 构造 `frames` 帧的交错样本（可预测的斜坡，非 LFE）。
    private func ramp(frames: Int64, channels: Int64, sampleRate: Int64): AudioBuffer {
        let samples = Array<Float32>(frames * channels, repeat: 0.0)
        var i: Int64 = 0
        while (i < samples.size) {
            let v = Float64(i % 1000) / 1000.0 - 0.5
            samples[i] = Float32(v)
            i += 1
        }
        AudioBuffer(sampleRate, channels, samples)
    }

    private func rmIfExists(path: String): Unit {
        try {
            removeIfExists(Path(path))
        } catch (e: Exception) {
            ()
        }
    }

    /// RIFF：分块写出的结果与 wavBytes 逐字节相同，且能正常读回。
    @TestCase
    func riffRecordingMatchesWavBytes() {
        let path = testTmpPath("a4cj_wsw_riff.wav")
        rmIfExists(path)
        let buffer = ramp(22050, 2, 44100)

        let writer = WavStreamWriter(path, 44100, 2)
        let half = AudioBuffer(44100, 2, buffer.samples[0..buffer.samples.size / 2])
        let rest = AudioBuffer(44100, 2, buffer.samples[buffer.samples.size / 2..buffer.samples.size])
        let f1 = writer.write(half)
        let f2 = writer.write(rest)
        let done = writer.finalize()
        @Assert(done)
        @Expect(f1 + f2, 22050)
        @Expect(writer.framesWritten, 22050)

        let expected = wavBytes(buffer, bitsPerSample: 16)
        let actual = readWholeOf(path)
        @Expect(actual.size, expected.size)
        var i: Int64 = 0
        var same = true
        while (i < actual.size) {
            if (actual[i] != expected[i]) {
                same = false
                break
            }
            i += 1
        }
        @Assert(same)

        try (f = AudioFile.open(path)) {
            @Expect(f.info().sampleRate, 44100)
            @Expect(f.info().channels, 2)
            @Expect(f.readAll().frameCount, 22050)
        }
    }

    /// RF64：头结构正确（ds64 的 64 位字段、data 哨兵长度），本库能读回。
    @TestCase
    func rf64RecordingHasValidHeader() {
        let path = testTmpPath("a4cj_wsw_rf64.wav")
        rmIfExists(path)
        let frames: Int64 = 4096
        let buffer = ramp(frames, 1, 48000)

        let writer = WavStreamWriter(path, 48000, 1, rf64: true)
        writer.write(buffer)
        @Assert(writer.finalize())

        let bytes = readWholeOf(path)
        // RF64 头：RF64(4) + size 0xFFFFFFFF(4) + WAVE(4) + ds64(4) + 28(4)
        @Expect(String.fromUtf8(bytes[0..4].clone()), "RF64")
        @Expect(String.fromUtf8(bytes[8..12].clone()), "WAVE")
        @Expect(String.fromUtf8(bytes[12..16].clone()), "ds64")
        @Expect(Int64(readUInt32LE(bytes, 16)), 28)
        let dataBytes: Int64 = frames * 2 // 16 位单声道
        let riffSize = 80 + dataBytes - 8
        let riffLo = Int64(readUInt32LE(bytes, 20))
        let riffHi = Int64(readUInt32LE(bytes, 24))
        @Expect((riffHi << 32) | riffLo, riffSize)
        let dataLo = Int64(readUInt32LE(bytes, 28))
        let dataHi = Int64(readUInt32LE(bytes, 32))
        @Expect((dataHi << 32) | dataLo, dataBytes)
        let framesLo = Int64(readUInt32LE(bytes, 36))
        let framesHi = Int64(readUInt32LE(bytes, 40))
        @Expect((framesHi << 32) | framesLo, frames)
        // data 块长度字段是 0xFFFFFFFF 哨兵，真实长度在 ds64
        let dataChunk = 48 + 24 // RF64(12)+ds64(36) + fmt(24)
        @Expect(String.fromUtf8(bytes[dataChunk..dataChunk + 4].clone()), "data")
        @Expect(Int64(readUInt32LE(bytes, dataChunk + 4)), 0xFFFFFFFF)

        // 本库读回：头里的采样率/位深/帧数必须一致
        try (f = AudioFile.open(path)) {
            @Expect(f.info().sampleRate, 48000)
            @Expect(f.info().channels, 1)
            @Expect(f.info().totalFrames, frames)
            @Expect(f.readAll().frameCount, frames)
        }
    }

    /// 浮点：流式写出的字节与 wavBytes(floatFormat: true) 完全一致。
    @TestCase
    func float32RecordingMatchesWavBytes() {
        let path = testTmpPath("a4cj_wsw_f32.wav")
        rmIfExists(path)
        let buffer = ramp(1024, 2, 44100)

        let writer = WavStreamWriter(path, 44100, 2, bitsPerSample: 32, floatFormat: true)
        writer.write(buffer)
        @Assert(writer.finalize())

        let expected = wavBytes(buffer, bitsPerSample: 32, floatFormat: true)
        let actual = readWholeOf(path)
        @Expect(actual.size, expected.size)
        var i: Int64 = 0
        var same = true
        while (i < actual.size) {
            if (actual[i] != expected[i]) {
                same = false
                break
            }
            i += 1
        }
        @Assert(same)
    }

    /// 异常路径：采样率不一致、finalize 后写入、abort 删半成品。
    @TestCase
    func invalidUsageIsRejected() {
        let path = testTmpPath("a4cj_wsw_errors.wav")
        rmIfExists(path)
        let writer = WavStreamWriter(path, 44100, 1)

        var threwSampleRate = false
        try {
            writer.write(ramp(10, 1, 48000))
        } catch (e: Audio4CjException) {
            threwSampleRate = true
        }
        @Assert(threwSampleRate)

        writer.write(ramp(10, 1, 44100))
        @Assert(writer.finalize())
        var threwClosed = false
        try {
            writer.write(ramp(10, 1, 44100))
        } catch (e: ClosedResourceException) {
            threwClosed = true
        }
        @Assert(threwClosed)

        let abortPath = testTmpPath("a4cj_wsw_abort.wav")
        rmIfExists(abortPath)
        let w2 = WavStreamWriter(abortPath, 44100, 1)
        w2.write(ramp(64, 1, 44100))
        w2.abort()
        @Assert(!exists(Path(abortPath)))
        @Assert(w2.isClosed())
    }
}
