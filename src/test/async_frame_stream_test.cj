package audio4cj.test

import audio4cj.facade.AudioFile
import audio4cj.stream.AsyncFrameStream
import audio4cj.core.Audio4CjException
import std.fs.*
import std.collection.ArrayList
import std.sync.*

/* ============================================================================
 * AsyncFrameStream 测试 —— 开发文档 §10 M5（有界队列背压）
 *
 * 自包含：在内存中构造 WAV 字节流写入临时文件，不依赖外部素材。
 *
 * 覆盖重点：
 *   1. 异步流的输出与同步流**逐块一致**（否则背压实现引入了数据错误）；
 *   2. 队列容量为 1（最严格的背压）时不丢帧；
 *   3. 取消/关闭**不会死锁** —— 这是本实现最需要保障的一点：
 *      生产者在队列满时阻塞，若消费者不再取数据，必须能借助超时 + 标志
 *      自行退出，否则 close() 会永久挂起；
 *   4. close 幂等、关闭后 next() 抛异常（与 FrameStream 语义一致）。
 *
 * 注意：单次读取上限为 64 KiB（见 format/wav.cj 的 nextPacket），
 * 因此 16-bit 单声道下约 32768 帧/块；用例统一构造 10 万帧以产生多块。
 * ========================================================================== */
private func asyncAppendAscii(out: ArrayList<UInt8>, s: String): Unit {
    for (b in s.toArray()) {
        out.add(b)
    }
}

private func asyncAppendUInt16LE(out: ArrayList<UInt8>, v: Int64): Unit {
    out.add(UInt8(v & 0xFF))
    out.add(UInt8((v >> 8) & 0xFF))
}

private func asyncAppendUInt32LE(out: ArrayList<UInt8>, v: Int64): Unit {
    out.add(UInt8(v & 0xFF))
    out.add(UInt8((v >> 8) & 0xFF))
    out.add(UInt8((v >> 16) & 0xFF))
    out.add(UInt8((v >> 24) & 0xFF))
}

/// 构造 16-bit 单声道 WAV（样本值为可预测的锯齿波，便于比对首尾）。
private func asyncBuildWav(frameCount: Int64): Array<UInt8> {
    let bytesPerSample: Int64 = 2
    let dataSize = frameCount * bytesPerSample
    let riffSize = 4 + 8 + 16 + 8 + dataSize

    let out = ArrayList<UInt8>()
    asyncAppendAscii(out, "RIFF")
    asyncAppendUInt32LE(out, riffSize)
    asyncAppendAscii(out, "WAVE")

    asyncAppendAscii(out, "fmt ")
    asyncAppendUInt32LE(out, 16)
    asyncAppendUInt16LE(out, 1) // PCM
    asyncAppendUInt16LE(out, 1) // 单声道
    asyncAppendUInt32LE(out, 44100)
    asyncAppendUInt32LE(out, 88200)
    asyncAppendUInt16LE(out, 2) // nBlockAlign
    asyncAppendUInt16LE(out, 16) // 位深

    asyncAppendAscii(out, "data")
    asyncAppendUInt32LE(out, dataSize)

    for (i in 0..frameCount) {
        let sample = Int32(i % 2000) - 1000
        out.add(UInt8(sample & 0xFF))
        out.add(UInt8((sample >> 8) & 0xFF))
    }

    out.toArray()
}

private func asyncWrite(name: String, bytes: Array<UInt8>): String {
    let path = testTmpPath(name)
    File.writeTo(path, bytes)
    path
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

@Test
class AsyncFrameStreamTest {
    /// 异步流与同步流输出一致：块数、帧数、首尾样本三项都要相同
    @TestCase
    func asyncStreamMatchesSyncStream() {
        let n: Int64 = 100000
        let path = asyncWrite("a4cj_async_cmp.wav", asyncBuildWav(n))

        // ---- 同步基线 ----
        var syncFrames: Int64 = 0
        var syncChunks: Int64 = 0
        var syncFirst: Float32 = 0.0
        var syncLast: Float32 = 0.0

        try (f = AudioFile.open(path)) {
            let s = f.stream()
            while (let Some(buf) <- s.next()) {
                if (syncChunks == 0 && buf.sampleCount > 0) {
                    syncFirst = buf.samples[0]
                }
                if (buf.sampleCount > 0) {
                    syncLast = buf.samples[buf.sampleCount - 1]
                }
                syncFrames += buf.frameCount
                syncChunks += 1
            }
        }

        // ---- 异步（队列容量 2，刻意制造背压）----
        var asyncFrames: Int64 = 0
        var asyncChunks: Int64 = 0
        var asyncFirst: Float32 = 0.0
        var asyncLast: Float32 = 0.0

        try (f2 = AudioFile.open(path)) {
            try (s2 = AsyncFrameStream.start(f2.stream(), queueCapacity: 2)) {
                while (let Some(buf) <- s2.next()) {
                    if (asyncChunks == 0 && buf.sampleCount > 0) {
                        asyncFirst = buf.samples[0]
                    }
                    if (buf.sampleCount > 0) {
                        asyncLast = buf.samples[buf.sampleCount - 1]
                    }
                    asyncFrames += buf.frameCount
                    asyncChunks += 1
                }
            }
        }

        @Assert(syncFrames == n)
        @Assert(asyncFrames == n)
        @Assert(syncChunks == asyncChunks)
        @Assert(syncFirst == asyncFirst)
        @Assert(syncLast == asyncLast)

        remove(path)
    }

    /// 队列容量为 1（最严格背压）时仍然不丢帧
    @TestCase
    func capacityOneDoesNotLoseFrames() {
        let n: Int64 = 100000
        let path = asyncWrite("a4cj_async_small.wav", asyncBuildWav(n))

        try (f = AudioFile.open(path)) {
            try (s = AsyncFrameStream.start(f.stream(), queueCapacity: 1)) {
                var frames: Int64 = 0
                var chunks: Int64 = 0
                while (let Some(buf) <- s.next()) {
                    frames += buf.frameCount
                    chunks += 1
                }
                @Assert(frames == n)
                @Assert(chunks > 1) // 确认确实分包了
            }
        }

        remove(path)
    }

    /// 容量非法时立即抛异常（不做静默降级）
    @TestCase
    func invalidCapacityThrows() {
        let path = asyncWrite("a4cj_async_bad.wav", asyncBuildWav(1000))

        try (f = AudioFile.open(path)) {
            @AssertThrows[Audio4CjException](
                AsyncFrameStream.start(f.stream(), queueCapacity: 0)
            )
        }

        remove(path)
    }

    /// 只消费一块就关闭：生产者应能自行解除阻塞并退出，不产生死锁
    @TestCase
    func cancelEndsStreamWithoutDeadlock() {
        let n: Int64 = 200000
        let path = asyncWrite("a4cj_async_cancel.wav", asyncBuildWav(n))

        try (f = AudioFile.open(path)) {
            let s = AsyncFrameStream.start(f.stream(), queueCapacity: 2)

            let first = s.next()
            @Assert(first.isSome())

            // 此刻队列大概率是满的、生产者阻塞在入队处；
            // close() 必须能在一两个超时周期内完成，否则说明实现有死锁缺陷。
            s.close()
            @Assert(s.isClosed())
        }

        remove(path)
    }

    /// close 幂等；关闭后 next() 抛异常（与 FrameStream 的既有语义一致）
    @TestCase
    func closeIsIdempotentAndNextAfterCloseThrows() {
        let path = asyncWrite("a4cj_async_close.wav", asyncBuildWav(10000))

        try (f = AudioFile.open(path)) {
            let s = AsyncFrameStream.start(f.stream())

            s.close()
            s.close() // 第二次应无副作用
            @Assert(s.isClosed())

            @AssertThrows[Audio4CjException](s.next())
        }

        remove(path)
    }

    /// 完整消费后 isEnded 为真，且帧数与文件声明一致
    @TestCase
    func isEndedAfterFullConsumption() {
        let n: Int64 = 100000
        let path = asyncWrite("a4cj_async_end.wav", asyncBuildWav(n))

        try (f = AudioFile.open(path)) {
            try (s = AsyncFrameStream.start(f.stream())) {
                var frames: Int64 = 0
                while (let Some(buf) <- s.next()) {
                    frames += buf.frameCount
                }
                @Assert(frames == n)
                @Assert(s.isEnded())
            }
        }

        remove(path)
    }

    // ------------------------------------------------------------------
    // 多消费者（广播扇出）
    // ------------------------------------------------------------------

    /// 三个消费者（主 + 2 跟随者）收到同一份块序列：块数/帧数/末样本一致。
    ///
    /// 素材刻意取 2 块（50000 帧 < 2×32768），使生产者不会因队列满而阻塞 ——
    /// 这样「先读完主消费者、再依次读跟随者」是确定性的，不会死锁。
    @TestCase
    func fanoutConsumersReceiveIdenticalChunks() {
        let n: Int64 = 50000
        let path = asyncWrite("a4cj_async_fanout.wav", asyncBuildWav(n))

        try (f = AudioFile.open(path)) {
            try (s = AsyncFrameStream.start(f.stream(), queueCapacity: 4)) {
                let f1 = s.subscribe(queueCapacity: 4)
                let f2 = s.subscribe(queueCapacity: 4)
                @Assert(s.consumerCount() == 3)

                var chunks: Int64 = 0
                var frames: Int64 = 0
                var last: Float32 = 0.0
                while (let Some(buf) <- s.next()) {
                    if (buf.sampleCount > 0) {
                        last = buf.samples[buf.sampleCount - 1]
                    }
                    frames += buf.frameCount
                    chunks += 1
                }
                @Assert(frames == n)
                @Assert(s.isEnded())

                // 跟随者 A
                var aChunks: Int64 = 0
                var aFrames: Int64 = 0
                var aLast: Float32 = 0.0
                while (let Some(b) <- f1.next()) {
                    if (b.sampleCount > 0) {
                        aLast = b.samples[b.sampleCount - 1]
                    }
                    aFrames += b.frameCount
                    aChunks += 1
                }

                // 跟随者 B
                var bChunks: Int64 = 0
                var bFrames: Int64 = 0
                var bLast: Float32 = 0.0
                while (let Some(c) <- f2.next()) {
                    if (c.sampleCount > 0) {
                        bLast = c.samples[c.sampleCount - 1]
                    }
                    bFrames += c.frameCount
                    bChunks += 1
                }

                @Assert(aChunks == chunks)
                @Assert(bChunks == chunks)
                @Assert(aFrames == n)
                @Assert(bFrames == n)
                @Assert(aLast == last)
                @Assert(bLast == last)
                @Assert(f1.isEnded())
                @Assert(f2.isEnded())
            }
        }

        remove(path)
    }

    /// 流结束后再订阅：新消费者应立即拿到 None，而不是永久阻塞。
    @TestCase
    func subscribeAfterEndReturnsEndedFollower() {
        let n: Int64 = 50000
        let path = asyncWrite("a4cj_async_sub_end.wav", asyncBuildWav(n))

        try (f = AudioFile.open(path)) {
            try (s = AsyncFrameStream.start(f.stream(), queueCapacity: 4)) {
                while (let Some(_) <- s.next()) {
                    ()
                }
                @Assert(s.isEnded())

                let late = s.subscribe()
                let got = late.next()
                @Assert(got.isNone())
                @Assert(late.isEnded())
            }
        }

        remove(path)
    }

    /// 跟随者中途关闭：生产者跳过它继续跑完，主消费者不丢帧、不死锁。
    ///
    /// 这里用 4 块素材 + 容量 2，确保生产者**会**因为跟随者队列满而阻塞过；
    /// 关闭后它必须靠超时+放弃标记解除阻塞，否则主消费者永远等不到结尾。
    @TestCase
    func followerCloseDoesNotBlockProducer() {
        let n: Int64 = 120000
        let path = asyncWrite("a4cj_async_follower_close.wav", asyncBuildWav(n))

        try (f = AudioFile.open(path)) {
            try (s = AsyncFrameStream.start(f.stream(), queueCapacity: 2)) {
                let follower = s.subscribe(queueCapacity: 2)
                follower.close()
                @Assert(follower.isClosed())

                var frames: Int64 = 0
                while (let Some(buf) <- s.next()) {
                    frames += buf.frameCount
                }
                @Assert(frames == n)
                @Assert(s.isEnded())
                @Assert(s.consumerCount() == 0)
            }
        }

        remove(path)
    }

    // ------------------------------------------------------------------
    // 暂停 / 恢复
    // ------------------------------------------------------------------

    /// 暂停状态下 close()：生产者必须在若干轮询周期内退出汇合，不得死锁。
    @TestCase
    func pauseThenCloseDoesNotDeadlock() {
        let path = asyncWrite("a4cj_async_pause_close.wav", asyncBuildWav(200000))

        try (f = AudioFile.open(path)) {
            let s = AsyncFrameStream.start(f.stream(), queueCapacity: 2)
            s.pause()
            @Assert(s.isPaused())

            // 若实现有缺陷（关闭不解除暂停），这里会永久挂起。
            s.close()
            @Assert(s.isClosed())
            @Assert(!s.isPaused())
        }

        remove(path)
    }

    /// 暂停 → 恢复后仍能完整读完，且帧数不变（暂停不得丢块/错位）。
    @TestCase
    func pauseResumeThenFullRead() {
        let n: Int64 = 100000
        let path = asyncWrite("a4cj_async_pause_resume.wav", asyncBuildWav(n))

        try (f = AudioFile.open(path)) {
            try (s = AsyncFrameStream.start(f.stream(), queueCapacity: 2)) {
                s.pause()
                @Assert(s.isPaused())
                sleep(Duration.millisecond * 30) // 让生产者停在暂停点
                s.resume()
                @Assert(!s.isPaused())

                var frames: Int64 = 0
                while (let Some(buf) <- s.next()) {
                    frames += buf.frameCount
                }
                @Assert(frames == n)
                @Assert(s.isEnded())
            }
        }

        remove(path)
    }
}
