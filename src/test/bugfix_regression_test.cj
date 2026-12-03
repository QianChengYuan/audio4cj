package audio4cj.test

import audio4cj.facade.AudioFile
import audio4cj.core.ClosedResourceException
import audio4cj.encode.flacBytes
import audio4cj.format.AudioSource
import audio4cj.core.FormatNotSupportedException
import audio4cj.meta.Tag
import audio4cj.pcm.AudioBuffer
import audio4cj.pcm.analyzeSamples
import audio4cj.pcm.wavBytes
import audio4cj.stream.FrameStream
import std.fs.*
import std.collection.ArrayList

/* ============================================================================
 * 缺陷修复回归测试（本轮审查发现的真实 bug，逐条锁死）
 *
 * 每个用例都对应一个已修复缺陷，且**能在修复前失败**：
 *   1. 截断 WAV 静默补零        —— src/format/wav.cj nextPacket 整缓冲交付
 *   2. 8-bit 奇数样本缺 RIFF pad —— src/pcm/wav_writer.cj 未补奇数填充
 *   3. NaN/Inf 抛标准库异常      —— src/pcm/convert.cj 先 Int64() 后钳位
 *   4. FLAC 96 kHz 采样率截断    —— src/encode/flac_encoder.cj 只写 16 位
 *   5. MP3 gapless 未生效/口径错 —— src/format/mp3.cj + mp3_anchor.cj
 *   6. Ogg-FLAC 时长恒为不可知   —— src/format/ogg_flac_source.cj granule
 *   7. MP3 写标签丢音频          —— src/meta/file_tags.cj 旧标签长度越界
 *   8. MP3 强度立体声越界崩溃    —— src/format/mp3_stereo.cj 切片长度
 *   9. 分析接口被非有限样本污染  —— src/pcm/analysis.cj 未过滤 NaN/Inf
 *  10. 流取消/关闭标志非原子     —— src/stream/frame_stream.cj 跨线程读写
 *  11. 截断 FLAC 静默当正常结束  —— src/format/flac_bitstream.cj None 契约
 *  12. Vorbis sequence_p 双重累加 —— codebook 解包 + 交织残差路径各加一次
 *  13. 链式 Ogg 只解第一条流     —— src/format/vorbis.cj 整页跳过其他 serial
 * ========================================================================== */

private func bugfixRamp(frames: Int64, channels: Int64, sampleRate: Int64): AudioBuffer {
    let n = frames * channels
    let samples = Array<Float32>(n, repeat: 0.0)
    for (i in 0..n) {
        samples[i] = Float32(Float64(i % 64) / 128.0 - 0.25)
    }
    AudioBuffer(sampleRate, channels, samples)
}

private func bugfixReadAllBytes(path: String): Array<UInt8> {
    var out = Array<UInt8>()
    try (f = File(path, Read)) {
        let size = f.length
        out = Array<UInt8>(size, repeat: 0)
        f.read(out)
    }
    out
}

@Test
class BugfixRegressionTest {
    /// 缺陷 1：data 块声明长度大于文件实际长度时，读取必须只交付**真实存在**的
    /// 采样；修复前会把整段对齐缓冲（尾部为零）一起交付，凭空多出静音帧。
    @TestCase
    func truncatedWavDoesNotInventSilentFrames() {
        let buf = bugfixRamp(1000, 2, 8000)
        let full = wavBytes(buf, bitsPerSample: 16)
        // 砍掉末尾 100 字节：data 只剩 4300 字节 = 1075 帧（44 字节头 + 4 字节/帧）
        let keep = full.size - 100
        let cut = Array<UInt8>(keep, repeat: 0)
        for (i in 0..keep) {
            cut[i] = full[i]
        }
        let path = testTmpPath("a4cj_bugfix_trunc.wav")
        File.writeTo(path, cut)

        try (f = AudioFile.open(path)) {
            let expected = (keep - 44) / 4
            // info() 与 readAll() 必须是同一口径（readAll() 会关闭句柄，先读 info）
            @Expect(f.info().totalFrames, expected)
            @Expect(f.readAll().frameCount, expected)
        }
    }

    /// 缺陷 2：8-bit WAV 的 data 为奇数长度时必须补 1 字节 RIFF 填充，
    /// 否则 chunk 边界错位（规范违规）。
    @TestCase
    func wav8BitOddSampleCountWritesPadByte() {
        let buf = bugfixRamp(4001, 1, 8000)
        let bytes = wavBytes(buf, bitsPerSample: 8)
        // 44 字节头 + 4001 字节 data + 1 字节 pad
        @Expect(bytes.size, 4046)
        // RIFF 块长 = 文件长 - 8，且包含 pad
        let riffSize = Int64(bytes[4]) | (Int64(bytes[5]) << 8) | (Int64(bytes[6]) << 16) |
            (Int64(bytes[7]) << 24)
        @Expect(riffSize, 4038)

        let path = testTmpPath("a4cj_bugfix_odd8.wav")
        File.writeTo(path, bytes)
        try (f = AudioFile.open(path)) {
            @Expect(f.readAll().frameCount, 4001)
        }
    }

    /// 缺陷 3：浮点样本为 NaN / ±Inf 时应按钳位语义处理（夹到边界），
    /// 而不是在 `Int64(x)` 处抛标准库 OverflowException。
    @TestCase
    func nanAndInfSamplesAreClampedNotThrown() {
        let samples = Array<Float32>(6, repeat: 0.0)
        samples[0] = 0.0 / 0.0 // NaN
        samples[1] = 1.0 / 0.0 // +Inf
        samples[2] = -1.0 / 0.0 // -Inf
        samples[3] = 2.0
        samples[4] = -2.0
        samples[5] = 0.5
        let buf = AudioBuffer(8000, 1, samples)

        // WAV 16 位：NaN → 0，±Inf 与超界 → 夹到边界
        let path = testTmpPath("a4cj_bugfix_nan.wav")
        File.writeTo(path, wavBytes(buf, bitsPerSample: 16))
        try (f = AudioFile.open(path)) {
            let out = f.readAll().samples
            @Expect(out.size, 6)
            @Expect(out[0], 0.0)
            @Assert(out[1] <= 1.0 && out[1] > 0.9)
            @Assert(out[2] >= -1.0 && out[2] < -0.9)
            @Assert(out[3] <= 1.0 && out[3] > 0.9)
            @Assert(out[4] >= -1.0 && out[4] < -0.9)
        }

        // FLAC 编码路径同样不得抛标准库异常
        let flac = flacBytes(buf, bitsPerSample: 16)
        @Assert(flac.size > 42)
    }

    /// 缺陷 4：FLAC 帧头采样率只有 4 位码点，96 kHz / 88.2 kHz 必须走
    /// code 11/1，否则会被截成 30464 Hz 这类非法值（修复前实测 96000→30464）。
    @TestCase
    func flacHighSampleRatesRoundTrip() {
        let rates = [88200, 96000, 192000]
        for (rate in rates) {
            let buf = bugfixRamp(1200, 2, rate)
            let bytes = flacBytes(buf, bitsPerSample: 24)
            @Assert(bytes.size > 100)
            let path = testTmpPath("a4cj_bugfix_flac_${rate}.flac")
            File.writeTo(path, bytes)
            try (f = AudioFile.open(path)) {
                @Expect(f.info().sampleRate, rate)
                @Expect(f.info().channels, 2)
                @Expect(f.readAll().frameCount, 1200)
            }
        }
    }

    /// 缺陷 5：MP3 必须按 LAME gapless 信息裁掉编码延迟与尾部填充，
    /// 且 info().totalFrames / seekTo() 与解码结果同一口径。
    @TestCase
    func mp3GaplessTrimsDelayAndPadding() {
        if (gsSkipIfNoFixtures("mp3GaplessTrimsDelayAndPadding")) {
            return
        }
        // 单声道：Xing 声明 78 × 1152 = 89856；裁掉 delay 576 + padding 1080 = 88200
        try (f = AudioFile.open("testdata/mp3/mp3_noise_64k_mono.mp3")) {
            @Expect(f.info().totalFrames, 88200)
            @Expect(f.readAll().frameCount, 88200)
        }
        // 再开一次只验 seek（readAll 会关闭句柄）
        try (f = AudioFile.open("testdata/mp3/mp3_noise_64k_mono.mp3")) {
            @Expect(f.seekTo(0), 0)
            let landed = f.seekTo(500)
            @Assert(landed >= 470 && landed <= 530)
        }
        // 立体声 joint：声明 40 × 1152 = 46080；裁掉 576 + 1404 = 44100
        try (g = AudioFile.open("testdata/mp3/mp3_cbr_128k.mp3")) {
            @Expect(g.info().totalFrames, 44100)
            @Expect(g.readAll().frameCount, 44100)
        }
    }

    /// 缺陷 6：Ogg 封装的 FLAC 常在 STREAMINFO 里写 0 总样本数，
    /// 必须用末页 granule 补出时长（修复前恒为 0 / totalFrames = -1）。
    @TestCase
    func oggFlacDurationComesFromLastGranule() {
        if (gsSkipIfNoFixtures("oggFlacDurationComesFromLastGranule")) {
            return
        }
        try (f = AudioFile.open("testdata/ogg/ogg_flac.oga")) {
            let info = f.info()
            @Assert(info.totalFrames > 0)
            @Assert(info.durationMs > 0)
            @Expect(f.readAll().frameCount, info.totalFrames)
        }
    }

    /// 缺陷 7：旧 ID3v2 头声明的长度大于文件实际长度时，写标签不能把音频
    /// 整段跳过（修复前会生成只剩新标签的 82 字节文件）。
    @TestCase
    func mp3WriteTagsKeepsAudioWhenOldTagSizeLies() {
        if (gsSkipIfNoFixtures("mp3WriteTagsKeepsAudioWhenOldTagSizeLies")) {
            return
        }
        let src = bugfixReadAllBytes("testdata/mp3/mp3_cbr_128k.mp3")
        @Assert(src.size > 1000)
        // 伪造 v2.3 头，声明 5,000,000 字节（远大于真实文件）
        src[0] = 0x49
        src[1] = 0x44
        src[2] = 0x33
        src[3] = 0x03
        src[4] = 0x00
        src[5] = 0x00
        let lie: Int64 = 5_000_000
        src[6] = UInt8((lie >> 21) & 0x7F)
        src[7] = UInt8((lie >> 14) & 0x7F)
        src[8] = UInt8((lie >> 7) & 0x7F)
        src[9] = UInt8(lie & 0x7F)

        let path = testTmpPath("a4cj_bugfix_bigid3.mp3")
        File.writeTo(path, src)
        let tag = Tag()
        tag.title = "Bugfix"
        AudioFile.writeTags(path, tag)

        let after = bugfixReadAllBytes(path)
        // 音频必须还在：新文件至少和原文件一样大（新标签只多不少）
        @Assert(after.size >= src.size)
        // 且仍能解码出音频帧
        try (f = AudioFile.open(path)) {
            @Assert(f.readAll().frameCount > 0)
        }
    }

    /// 缺陷 8：帧头 mode_ext 声明了强度立体声时，解码不得因
    /// `slice(576, left.size)` 这类越界切片抛 IndexOutOfBoundsException。
    @TestCase
    func mp3IntensityStereoFramesDoNotOverflow() {
        if (gsSkipIfNoFixtures("mp3IntensityStereoFramesDoNotOverflow")) {
            return
        }
        let src = bugfixReadAllBytes("testdata/mp3/mp3_cbr_128k.mp3")
        // 逐帧把 joint stereo 的强度立体声位置 1（128 kbps/44.1 kHz 立体声帧长 417）
        var patched: Int64 = 0
        var i: Int64 = 0
        while (i + 4 < src.size && patched < 40) {
            if (src[i] == 0xFF && (src[i + 1] & 0xE0) == 0xE0 && (src[i + 1] & 0x18) != 0x08) {
                src[i + 3] = src[i + 3] | 0x10
                patched += 1
                i += 417
            } else {
                i += 1
            }
        }
        @Assert(patched > 0)

        let path = testTmpPath("a4cj_bugfix_is.mp3")
        File.writeTo(path, src)
        var frames: Int64 = 0
        try {
            try (f = AudioFile.open(path)) {
                frames = f.readAll().frameCount
            }
        } catch (e: Exception) {
            // 契约：只允许库级异常；出现标准库下标/溢出异常即修复回退
            let msg = e.toString()
            @Assert(!msg.contains("IndexOutOfBounds") && !msg.contains("OutOfBounds"))
            return
        }
        @Assert(frames > 0)
    }

    /// 缺陷 9：analysis 的 NaN/Inf 穿透（第二轮遗留项）。
    /// 修复前 peak/rms/lufs 会全变 NaN —— 不可序列化、不可比较。
    @TestCase
    func analysisSanitizesNonFiniteSamples(): Unit {
        let nan = 0.0 / 0.0
        let inf = 1.0 / 0.0
        let samples = Array<Float32>(6, repeat: 0.0)
        samples[0] = Float32(nan)
        samples[1] = Float32(inf)
        samples[2] = Float32(-inf)
        samples[3] = 0.5
        samples[4] = -0.25
        samples[5] = 0.0
        let stats = analyzeSamples(samples, 1)
        @Expect(stats.peak, 1.0)
        @Expect(stats.peakDbfs, 0.0)
        @Expect(stats.rmsDbfs != stats.rmsDbfs, false)
        @Expect(stats.lufs != stats.lufs, false)
        @Assert(stats.rms > 0.0 && stats.rms < 1.0)
    }

    /// 缺陷 10：FrameStream 的状态标志被 AsyncFrameStream 跨线程读写（第二轮遗留项）。
    /// 修复后标志是原子类型；本用例只锁语义：取消 → None，关闭 → 抛库级异常。
    @TestCase
    func frameStreamKeepsContractAfterCancelAndClose(): Unit {
        let s = FrameStream()
        @Expect(s.isCancelled(), false)
        s.cancel()
        @Expect(s.isCancelled(), true)
        let afterCancel = s.next()
        @Expect(afterCancel.isNone(), true)
        var threw = false
        try {
            s.close()
            s.next()
        } catch (e: ClosedResourceException) {
            threw = true
        }
        @Expect(threw, true)
    }

    /// 缺陷 11：FLAC 声明了总长却提前结束，历史实现把 None 当正常结束返回。
    /// 修复后必须抛库级异常，而不是交出"少一半"的 PCM。
    @TestCase
    func truncatedFlacFailsInsteadOfReturningPartial(): Unit {
        let buf = bugfixRamp(44100, 2, 44100)
        let flac = flacBytes(buf, bitsPerSample: 16)
        let dir = "target/test-tmp"
        if (!exists(Path(dir))) {
            Directory.create(dir)
        }
        let cut = dir + "/bugfix_truncated.flac"
        let keep = flac.size * 3 / 5
        File.writeTo(cut, flac.slice(0, keep))
        var threw = false
        try (f = AudioFile.open(cut)) {
            @Expect(f.info().totalFrames, 44100)
            f.readAll()
        } catch (e: Exception) {
            threw = true
            @Assert(!e.toString().contains("IndexOutOfBounds"))
        }
        @Expect(threw, true)
    }

    /// 缺陷 12：Vorbis `sequence_p=1` 的码本被"双重累加"——解包阶段累加一次，
    /// 解码的交织残差路径（residue type 2）又加了一次，实测与 libvorbis/ffmpeg
    /// 差 0.67 dB。语料是合成件 `testdata/ogg/vorbis_seqp1_constructed.ogg`：
    /// 用 libvorbis q5 编码一段粉噪，再把 codebook 28 的 `sequence_p` 位翻成 1
    /// 并重算该页 CRC（现网编码器不会产出该配置，原因见 docs/api/codec.md）。
    /// 断言前 12 个交错样本与 libvorbis（libsndfile 1.2.2）解出的参考值一致。
    @TestCase
    func vorbisSequencePCodebookMatchesLibvorbis(): Unit {
        let expected: Array<Float64> = [
            0.060552, 0.058392, -0.013840, -0.011483,
            0.029510, 0.028991, 0.071446, 0.069086,
            0.071860, 0.075863, 0.000192, -0.002486
        ]
        try (f = AudioFile.open("testdata/ogg/vorbis_seqp1_constructed.ogg")) {
            let all = f.readAll()
            @Expect(all.frameCount, 88200)
            var i: Int64 = 0
            while (i < expected.size) {
                let diff = Float64(all.samples[i]) - expected[i]
                @Assert(diff < 5e-6 && diff > -5e-6)
                i += 1
            }
        }
    }

    /// 缺陷 13：链式 Ogg（多条逻辑流首尾拼接）此前只解第一条流——后续逻辑流
    /// 的页面被当作"其他 serial"整页跳过，表现为静默丢后半段（拼接的 2 s 文件
    /// 只出 1 s）。现在 EOS 后继续找下一条 BOS 并重建解码内核，总帧数取各段
    /// 末 granule 之和。语料 `testdata/ogg/vorbis_chained.ogg` 由 q4 与 q8 两个
    /// 1 秒立体声片段直接字节拼接；断言总帧数为两段之和、readAll 帧数等于
    /// totalFrames、前后两半 PCM 分别等于两段单独解码结果。
    @TestCase
    func chainedOggDecodesAllLogicalStreams(): Unit {
        let first = AudioFile.open("testdata/ogg/ogg_vorbis_q4.ogg")
        let firstFrames = first.info().totalFrames
        let firstPcm = first.readAll()
        let second = AudioFile.open("testdata/ogg/ogg_vorbis_q8.ogg")
        let secondFrames = second.info().totalFrames
        let secondPcm = second.readAll()

        let chained = AudioFile.open("testdata/ogg/vorbis_chained.ogg")
        let info = chained.info()
        @Expect(info.totalFrames, firstFrames + secondFrames)
        let all = chained.readAll()
        @Expect(all.frameCount, info.totalFrames)

        var i: Int64 = 0
        while (i < firstPcm.samples.size) {
            let diff = Float64(all.samples[i]) - Float64(firstPcm.samples[i])
            @Assert(diff < 1e-6 && diff > -1e-6)
            i += 1
        }
        i = 0
        while (i < secondPcm.samples.size) {
            let diff = Float64(all.samples[firstPcm.samples.size + i]) - Float64(secondPcm.samples[i])
            @Assert(diff < 1e-6 && diff > -1e-6)
            i += 1
        }
        @Expect(all.samples.size, firstPcm.samples.size + secondPcm.samples.size)
    }

    /// 缺陷 15：多路复用 Ogg（音视频复用 / Skeleton 这类并行 BOS）曾被按
    /// 「每个 BOS 开新段」误判成链式流：第一段在第二个 BOS 处结算出 0 帧，
    /// 时长又累加了别的逻辑流的 granule，最终 `readAll` 一帧都不出。
    /// 分段只能按「上一段 EOS 后的第一个 BOS」推进。
    @TestCase
    func multiplexedOggDecodesFirstStream(): Unit {
        let f = AudioFile.open("testdata/ogg/vorbis_multiplexed.ogg")
        try {
            let info = f.info()
            @Expect(info.totalFrames, 44100)
            @Expect(f.readAll().frameCount, 44100)
        } finally {
            f.close()
        }
    }

    /// 缺陷 16：链式 Ogg 的 seek 路径在循环外缓存了解码内核，
    /// 跨段后仍用旧内核解新流——帧数对、但 PCM 全错（实测 maxdiff 0.176）。
    @TestCase
    func chainedOggSeekIntoSecondStreamMatchesFullDecode(): Unit {
        let all = AudioFile.open("testdata/ogg/vorbis_chained.ogg").readAll()
        let f = AudioFile.open("testdata/ogg/vorbis_chained.ogg")
        try {
            let landed = f.seekTo(1100)
            let got = f.readFrames(1000)
            let startFrame = landed * 44100 / 1000
            @Expect(got.frameCount, 1000)
            @Expect(startFrame + 1000 <= all.frameCount, true)
            var i: Int64 = 0
            var maxDiff = 0.0
            while (i < got.samples.size) {
                let d = Float64(got.samples[i]) - Float64(all.samples[startFrame * 2 + i])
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
            @Expect(maxDiff < 1e-6, true)
        } finally {
            f.close()
        }
    }

    /// 缺陷 17：首段末页缺 EOS 的链式文件，时长按 BOS 分段会把第二段算进
    /// totalFrames，但解码换流只认 EOS → 报 2 s 却只出 1 s。两者必须一致。
    @TestCase
    func chainedOggWithoutEosStaysConsistent(): Unit {
        let f = AudioFile.open("testdata/ogg/vorbis_missing_eos.ogg")
        try {
            let info = f.info()
            let all = f.readAll()
            @Expect(info.totalFrames, all.frameCount)
            @Expect(all.frameCount, 44100)
        } finally {
            f.close()
        }
    }

    /// 缺陷 18：comment 超过约 60 KB 时会跨页；重写头部页时若不给后续页
    /// 打 CONTINUED(0x01)，写出的文件连本库自己都打不开。
    @TestCase
    func largeCommentAcrossPagesStaysReadable(): Unit {
        let path = testTmpPath("a4cj_ogg_bigcomment.ogg")
        File.writeTo(path, bugfixReadAllBytes("testdata/ogg/ogg_vorbis_q4.ogg"))
        let sb = StringBuilder()
        var i: Int64 = 0
        while (i < 70000) {
            sb.append("x")
            i += 1
        }
        let t = Tag()
        t.title = "大注释"
        t.comment = sb.toString()
        AudioFile.writeTags(path, t)

        let back = AudioFile.readTags(path)
        @Expect(back.title.getOrThrow(), "大注释")
        @Expect(back.comment.getOrThrow().size, 70000)
        let f = AudioFile.open(path)
        try {
            @Expect(f.info().totalFrames, 44100)
            @Expect(f.readAll().frameCount, 44100)
        } finally {
            f.close()
        }
    }

    /// 缺陷 19：只有头部页、没有音频页的退化文件写标签时，末页补 EOS
    /// 曾直接覆盖 htype=0x04，把唯一的 BOS 位覆盖掉，写出的文件非法。
    @TestCase
    func headerOnlyOggKeepsBosAfterTagWrite(): Unit {
        let path = testTmpPath("a4cj_ogg_header_only.ogg")
        File.writeTo(path, bugfixReadAllBytes("testdata/ogg/vorbis_header_only.ogg"))
        let t = Tag()
        t.title = "只有头部"
        AudioFile.writeTags(path, t)
        let back = AudioFile.readTags(path)
        @Expect(back.title.getOrThrow(), "只有头部")
        let f = AudioFile.open(path)
        try {
            @Expect(f.info().totalFrames, 0)
            @Expect(f.readAll().frameCount, 0)
        } finally {
            f.close()
        }
    }
    /// 缺陷 14：库只提供 open(path) 与 openBytes——网络流、加密文件、数据库大字段
    /// 等来源要么先落盘、要么整体读进内存。0.3.4 增加公开的 `AudioSource`
    /// 扩展点后，自定义来源必须与 openBytes 走同一条解码路径（逐样本一致），
    /// 且成功/失败都要把源关闭（否则网络连接会泄漏）。
    @TestCase
    func customAudioSourceMatchesOpenBytes(): Unit {
        let bytes = bugfixReadAllBytes("testdata/wav/wav_s16_44100_stereo.wav")
        let expected = AudioFile.openBytes(bytes).readAll()

        let source = BugfixMemSource(bytes)
        let actual = AudioFile.openSource(source).readAll()
        @Expect(actual.frameCount, expected.frameCount)
        @Expect(actual.channels, expected.channels)
        @Expect(actual.sampleRate, expected.sampleRate)
        var maxDiff = 0.0
        for (i in 0..expected.samples.size) {
            let d = Float64(actual.samples[i]) - Float64(expected.samples[i])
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
        // readAll() 读完后 AudioFile 会关闭源：自定义源必须收到 close。
        @Expect(source.isClosed())

        // 失败路径也要关闭源，否则自定义源（网络连接等）会泄漏。
        let bad = BugfixMemSource([0x00u8, 0x01u8, 0x02u8, 0x03u8])
        try {
            AudioFile.openSource(bad)
            @Fail("不支持的字节流应抛 FormatNotSupportedException")
        } catch (e: FormatNotSupportedException) {
            ()
        }
        @Expect(bad.isClosed())
    }

    /// wavBytes 的浮点模式：0.3.4 起支持 32 位 IEEE 浮点 WAV 写出，
    /// 要求读回后逐位一致（不经数值转换），且 fmt 的 wFormatTag 为 3。
    @TestCase
    func wavFloat32RoundTripsExactly(): Unit {
        let buffer = bugfixRamp(400, 2, 48000)
        let bytes = wavBytes(buffer, bitsPerSample: 32, floatFormat: true)
        // fmt 块从偏移 20 开始：wFormatTag(2) + channels(2) + sampleRate(4) + ...
        @Expect(bytes[20], 3u8)
        @Expect(bytes[21], 0u8)

        let decoded = AudioFile.openBytes(bytes).readAll()
        @Expect(decoded.sampleRate, 48000)
        @Expect(decoded.channels, 2)
        @Expect(decoded.frameCount, 400)
        @Expect(decoded.samples.size, buffer.samples.size)
        var bitsEqual = true
        for (i in 0..buffer.samples.size) {
            if (decoded.samples[i].toBits() != buffer.samples[i].toBits()) {
                bitsEqual = false
            }
        }
        @Expect(bitsEqual)
    }
}

/// 回归用内存数据源：实现公开的 `AudioSource`，验证 openSource 与 openBytes
/// 走同一解码路径，且成功/失败时都能正确地关闭调用方资源。
class BugfixMemSource <: AudioSource {
    private let _data: Array<UInt8>
    private var _pos: Int64 = 0
    private var _closed: Bool = false

    init(data: Array<UInt8>) {
        _data = data
    }

    public func read(buffer: Array<UInt8>, offset: Int64, count: Int64): Int64 {
        if (_closed || _pos >= _data.size || count <= 0) {
            return 0
        }
        let avail = _data.size - _pos
        let take = if (count < avail) {
            count
        } else {
            avail
        }
        var i: Int64 = 0
        while (i < take) {
            buffer[offset + i] = _data[_pos + i]
            i += 1
        }
        _pos += take
        take
    }

    public func seek(offset: Int64, whence: Int64): Int64 {
        let base = match (whence) {
            case 0 => 0
            case 1 => _pos
            case 2 => _data.size
            case _ => 0
        }
        let target = base + offset
        _pos = if (target < 0) {
            0
        } else if (target > _data.size) {
            _data.size
        } else {
            target
        }
        _pos
    }

    public func position(): Int64 {
        _pos
    }

    public func length(): Int64 {
        _data.size
    }

    public func close(): Unit {
        _closed = true
    }

    public func isClosed(): Bool {
        _closed
    }
}