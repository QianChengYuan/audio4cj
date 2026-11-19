package audio4cj.format

import std.core.*
import std.fs.*
import std.time.*

/* ============================================================================
 * Vorbis 分段计时（诊断用，默认零开销）
 *
 * 【为什么要它】Vorbis 侧先试的两个"位读取"优化（码本 8 位前缀快表、字节粒度取位）
 *   实测分别是 −0.2%（噪声内）与 +3.6%（更差），说明瓶颈不在码本符号解码。要继续
 *   优化就必须先知道时间花在哪一段 —— MP3 侧的经验是：盲猜的改动全部不省钱，
 *   量化之后才拿到过 −21% / −39% 这种量级的收益。
 *
 * 【开关】与 MP3 / FLAC 共用同一个哨兵：仓库根下的 `testdata/diag/phase_timing.on`。
 *   哨兵不存在时，每个计时点只做一次布尔判断、**不读时钟**（这一点比 MP3 侧的
 *   无条件取时更省：那里的取时是"先量后判"）。
 *
 * 【为什么是 500 包而不是 10000】本库的 Vorbis 测试素材只有 2 秒、几十个包，
 *   10000 包那种间隔永远打不出来。500 包足以摊平单包抖动，且基准会重复解码同一
 *   素材、计数器跨轮累计，稳态样本并不缺。
 * ========================================================================== */

/// 分段计时累计器（字段全是区间增量的累加值，打印时再取差）。
protected class VorbisPhaseStats {
    var checked: Bool = false
    var enabled: Bool = false
    var packets: Int64 = 0

    /// 五段：floor 解码 / residue（含反耦合）/ floor 合成 / IMDCT / 重叠相加+输出
    var floorNs: Int64 = 0
    var residueNs: Int64 = 0
    var synthNs: Int64 = 0
    var mdctNs: Int64 = 0
    var emitNs: Int64 = 0

    /// 整包（decodePacket 全身）耗时
    var totalNs: Int64 = 0

    var lastPackets: Int64 = 0
    var lastFloorNs: Int64 = 0
    var lastResidueNs: Int64 = 0
    var lastSynthNs: Int64 = 0
    var lastMdctNs: Int64 = 0
    var lastEmitNs: Int64 = 0
    var lastTotalNs: Int64 = 0
}

protected let VORBIS_PHASE = VorbisPhaseStats()
private let VORBIS_PHASE_BASE = MonoTime.now()

/// 打印间隔（单位：包）。
private let VORBIS_PHASE_INTERVAL: Int64 = 500

/// 单调时钟读数（纳秒，相对进程内基准点）。
protected func vorbisPhaseNow(): Int64 {
    (MonoTime.now() - VORBIS_PHASE_BASE).toNanoseconds()
}

/// 每包调用一次：首次调用探测哨兵，之后只做一次布尔判断。
protected func vorbisPhaseTick(): Unit {
    if (!VORBIS_PHASE.checked) {
        VORBIS_PHASE.checked = true
        VORBIS_PHASE.enabled = exists(Path("testdata/diag/phase_timing.on"))
        if (VORBIS_PHASE.enabled) {
            println("VORBISPHASE 分段计时已开启（每 ${VORBIS_PHASE_INTERVAL} 包一行，单位 us）")
        }
    }
}

/// 每包结束调用一次：累计包数，按固定间隔打印**区间增量**。
///
/// 【为什么打印增量而不是累计值】累计值会被误读成瞬时值：一旦早期包含热身段，
/// 后面的行就会被"稀释"，看表的人得不到稳态数字。这一条与 MP3 PHASE 同源。
protected func vorbisPhasePacketDone(): Unit {
    if (!VORBIS_PHASE.enabled) {
        return
    }
    VORBIS_PHASE.packets += 1
    if (VORBIS_PHASE.packets - VORBIS_PHASE.lastPackets < VORBIS_PHASE_INTERVAL) {
        return
    }

    let dFloor = VORBIS_PHASE.floorNs - VORBIS_PHASE.lastFloorNs
    let dResidue = VORBIS_PHASE.residueNs - VORBIS_PHASE.lastResidueNs
    let dSynth = VORBIS_PHASE.synthNs - VORBIS_PHASE.lastSynthNs
    let dMdct = VORBIS_PHASE.mdctNs - VORBIS_PHASE.lastMdctNs
    let dEmit = VORBIS_PHASE.emitNs - VORBIS_PHASE.lastEmitNs
    let dTotal = VORBIS_PHASE.totalNs - VORBIS_PHASE.lastTotalNs

    VORBIS_PHASE.lastPackets = VORBIS_PHASE.packets
    VORBIS_PHASE.lastFloorNs = VORBIS_PHASE.floorNs
    VORBIS_PHASE.lastResidueNs = VORBIS_PHASE.residueNs
    VORBIS_PHASE.lastSynthNs = VORBIS_PHASE.synthNs
    VORBIS_PHASE.lastMdctNs = VORBIS_PHASE.mdctNs
    VORBIS_PHASE.lastEmitNs = VORBIS_PHASE.emitNs
    VORBIS_PHASE.lastTotalNs = VORBIS_PHASE.totalNs

    let pct = if (dTotal <= 0) {
        0
    } else {
        dResidue * 100 / dTotal
    }
    // 五段之和应略小于"整包"：差值是包类型位、plan 解析与阶段之间的零头。
    println(
        "VORBISPHASE ${VORBIS_PHASE.packets} 包：floor 解码 ${dFloor / 1000} us、residue ${dResidue / 1000} us、" +
            "floor 合成 ${dSynth / 1000} us、IMDCT ${dMdct / 1000} us、重叠相加+输出 ${dEmit / 1000} us、" +
            "**整包 ${dTotal / 1000} us**（residue 占 ${pct}%）")
}
