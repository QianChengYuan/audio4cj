package audio4cj.test

import audio4cj.facade.AudioFile
import std.collection.*
import std.fs.*
import std.sync.*
import std.time.*

/* ============================================================================
 * 资源占用探针：给 `scripts/diag/resource_probe.py` 提供"可被外部采样的解码负载"
 *
 * 【它回答什么】
 *   `docs/music-quality-benchmark.md` 的 D6「资源占用（CPU / 内存）」此前只有方法、
 *   没有数字：仓库侧没有进程内采集手段（仓颉是否提供内存/CPU 统计 API 尚未核实），
 *   于是 CPU 占用率与峰值内存一直是 `notMeasured`。本用例负责**制造可观测的负载**，
 *   真正的数字由外部采样器读进程的 CPU 时间与工作集峰值 —— 两侧分工明确：
 *     · 仓颉侧：按指定方式解码，并打印 `RESPROBE ...` 行（帧数 / 音频时长 / 墙钟）；
 *     · Python 侧：`Get-Process` 读 `audio4cj.test` 的 CPU 与 `PeakWorkingSet64`。
 *
 * 【三种负载】
 *   `stream`  —— 全速 stream() 解完，输出丢弃（测流式峰值内存与纯解码耗时）；
 *   `readall` —— readAll() 一次性读完（测"整文件驻留"的峰值内存，作为对照）；
 *   `pace`    —— 按 1× 实时节奏消费（每帧 sleep 到它的播放时刻），用于测**播放场景
 *                下的 CPU 占用率**：占用率 = 进程 CPU 时间 / 墙钟。全速解码时这个数
 *                恒为 100%，只有配上节奏才有意义。
 *
 * 【默认不工作，也不判失败】
 *   清单 `testdata/diag/resource.list` 不存在时只打印一行"跳过"就返回 —— 与
 *   `diag_dump_test.cj` 同一惯例（诊断任务不该拖慢常规 `cjpm test`，且清单由
 *   `resource_probe.py` 在每次采样前写入）。
 *   **注意**：这不是"靠守卫静默跳过"的正确性用例，而是仓库外的诊断设施出口；
 *   它不进 `cjpm.toml` 的打包白名单，也不会给使用者带来任何依赖。
 *
 * 【清单格式】每行一条，`#` 开头为注释：
 *     <源音频路径>|<模式>
 *     musics/song.flac|stream
 *     musics/song.flac|readall
 *     musics/song.flac|pace
 *
 * 【运行方式】清单就绪后：
 *     cjpm test --filter probeResource --show-all-output
 *   `--show-all-output` 必需：测试框架默认捕获 PASSED 用例的 stdout。
 * ========================================================================== */

/// 诊断清单路径（相对仓库根 —— `cjpm test` 的工作目录即仓库根）。
let RP_LIST: String = "testdata/diag/resource.list"

/// `pace` 模式默认只播放这么长的音频（秒）：采样要跑真实时间，太长没人等。
let RP_PACE_SECONDS: Int64 = 10

/// 读取清单，返回 (源路径, 模式) 列表；文件不存在返回空列表。
private func rpLoadList(): ArrayList<(String, String)> {
    let jobs = ArrayList<(String, String)>()
    if (!exists(Path(RP_LIST))) {
        return jobs
    }

    try (f = File(RP_LIST, Read)) {
        let size = f.length
        let buf = Array<UInt8>(size, repeat: 0)
        let got = f.read(buf)
        let text = String.fromUtf8(buf[0..got])

        for (line in text.lines()) {
            let s = line.trimAscii()
            if (s.isEmpty() || s.startsWith("#")) {
                continue
            }
            let parts = s.split("|")
            if (parts.size < 2) {
                continue
            }
            let src = parts[0].trimAscii()
            let mode = parts[1].trimAscii()
            if (src.isEmpty() || mode.isEmpty()) {
                continue
            }
            jobs.add((src, mode))
        }
    }
    jobs
}

/// 全速流式解码（输出丢弃）。返回 (帧数, 墙钟微秒)。
///
/// 【为什么只取最后一个样本累加】目的是防止整条解码被优化掉，而不是校验内容；
/// 逐样本累加会让"测 CPU 占用"变成"测加法"，污染被测对象。
private func rpStream(src: String): (Int64, Int64) {
    var frames: Int64 = 0
    var sink: Float32 = 0.0
    var sr: Int64 = 0
    let t0 = MonoTime.now()
    try (f = AudioFile.open(src)) {
        sr = f.info().sampleRate
        let st = f.stream()
        while (true) {
            match (st.next()) {
                case Some(buf) =>
                    frames += buf.frameCount
                    let s = buf.samples
                    if (s.size > 0) {
                        sink += s[s.size - 1]
                    }
                case None => break
            }
        }
        st.close()
    }
    let wallUs = (MonoTime.now() - t0).toMicroseconds()
    println("RESPROBE kind=stream file=${src} sr=${sr} frames=${frames} wallUs=${wallUs} sink=${sink}")
    // 给外部采样器留一个窗口：短素材全速解码只要几毫秒，50ms 轮询可能一次都抓不到。
    // 这段停留发生在所有计时之后，不影响上面任何数字。
    sleep(250 * Duration.millisecond)
    (frames, wallUs)
}

/// `readAll()` 一次性读完（输出驻留整段）。返回 (帧数, 样本数, 墙钟微秒)。
private func rpReadAll(src: String): (Int64, Int64, Int64) {
    let t0 = MonoTime.now()
    var frames: Int64 = 0
    var samples: Int64 = 0
    var sink: Float32 = 0.0
    var sr: Int64 = 0
    try (f = AudioFile.open(src)) {
        sr = f.info().sampleRate
        let buf = f.readAll()
        frames = buf.frameCount
        samples = buf.samples.size
        if (samples > 0) {
            sink = buf.samples[samples - 1]
        }
    }
    let wallUs = (MonoTime.now() - t0).toMicroseconds()
    println(
        "RESPROBE kind=readall file=${src} sr=${sr} frames=${frames} samples=${samples} wallUs=${wallUs} sink=${sink}")
    // 同上：给外部采样器留窗口（读大文件时峰值内存就出现在这一段）
    sleep(250 * Duration.millisecond)
    (frames, samples, wallUs)
}

/// 基线：只打开文件并读头，不产生解码负载。
///
/// 【为什么需要它】外部采样从"进程出现"开始计 CPU，因此 `audio4cj.test` 的启动与
/// 测试框架初始化会被算进任何模式的 cpuMs。跑一遍本模式得到基线，采样脚本据此把
/// 启动成本从各模式里扣掉，剩下的才是真正属于解码/播放的那部分。
private func rpNoop(src: String): Unit {
    let t0 = MonoTime.now()
    var sr: Int64 = 0
    try (f = AudioFile.open(src)) {
        sr = f.info().sampleRate
    }
    let wallUs = (MonoTime.now() - t0).toMicroseconds()
    println("RESPROBE kind=noop file=${src} sr=${sr} wallUs=${wallUs}")
    sleep(250 * Duration.millisecond)
}

/// 按 1× 实时节奏消费，最多 `maxSeconds` 秒音频。返回 (帧数, 音频毫秒, 墙钟微秒)。
///
/// 每块解码完成后，若"应播到的时刻"还没到就 sleep 补齐 —— 这样墙钟几乎等于音频时长，
/// 外部采样拿到的 CPU/墙钟比就是**播放场景的 CPU 占用率**。
private func rpPace(src: String, maxSeconds: Int64): (Int64, Int64, Int64) {
    var frames: Int64 = 0
    var audioMs: Int64 = 0
    var sink: Float32 = 0.0
    let t0 = MonoTime.now()
    // 【只播一遍，不循环】反复"重开文件再播"会把 open 的成本（探测、扫标签、读头）
    // 乘进 CPU 时间 —— 实测 1 秒 FLAC 播 10 遍时，占用率被 open 抬到 3.7%（真实约 0.3%）。
    // 因此这里只做一次播放，素材要够长：仓库内用 mp3_mix_128k_20s（截到 10 秒），
    // 短素材的结果由采样脚本标注 `lowResolution`。
    try (f = AudioFile.open(src)) {
        let info = f.info()
        let frameNs: Int64 = 1_000_000_000 / info.sampleRate
        let limitFrames: Int64 = maxSeconds * info.sampleRate
        let st = f.stream()
        while (true) {
            match (st.next()) {
                case Some(buf) =>
                    frames += buf.frameCount
                    let s = buf.samples
                    if (s.size > 0) {
                        sink += s[s.size - 1]
                    }
                    let dueNs = frames * frameNs
                    let elapsedNs = (MonoTime.now() - t0).toNanoseconds()
                    if (dueNs > elapsedNs) {
                        sleep((dueNs - elapsedNs) * Duration.nanosecond)
                    }
                    if (frames >= limitFrames) {
                        break
                    }
                case None => break
            }
        }
        st.close()
        audioMs = frames * 1000 / info.sampleRate
    }
    let wallUs = (MonoTime.now() - t0).toMicroseconds()
    println("RESPROBE kind=pace file=${src} frames=${frames} audioMs=${audioMs} wallUs=${wallUs} sink=${sink}")
    (frames, audioMs, wallUs)
}

@Test
class DiagResourceProbe {
    /// 按 `testdata/diag/resource.list` 产生可采样的解码负载（三种模式见文件头）。
    ///
    /// 清单不存在或条目源文件不存在 → 打印跳过并返回，**不判失败**。
    @TestCase
    func probeResource() {
        let jobs = rpLoadList()
        if (jobs.isEmpty()) {
            println("跳过（无 ${RP_LIST} 或无有效条目，未请求资源采样）：probeResource")
            return
        }

        for ((src, mode) in jobs) {
            if (!exists(Path(src))) {
                println("跳过（源文件不存在，第三方版权素材不入库）：${src}")
                continue
            }
            match (mode) {
                case "noop" => rpNoop(src)
                case "stream" => rpStream(src)
                case "readall" => rpReadAll(src)
                case "pace" => rpPace(src, RP_PACE_SECONDS)
                case _ => println("跳过（未知模式 ${mode}）：${src}")
            }
        }
        println("资源探针完成：清单 ${jobs.size} 条")
    }
}
