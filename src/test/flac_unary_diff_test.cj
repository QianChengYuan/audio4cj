package audio4cj.test

import audio4cj.format.BitReader
import audio4cj.core.CorruptedFileException

/* ============================================================================
 * BitReader 快路径回归守卫（差分测试）
 *
 * 【为什么存在】BitReader 的 readUnary 有按字节扫描的性能快路径（见
 * flac_bits.cj），曾出过一处"掩码后高位被误算成前导零"的实错：单测的小手工
 * 用例没拦住，只在真实流上炸。本文件用两条互补手段堵住这类错误：
 *   · 前导零表逐值校验（1..255 全覆盖）；
 *   · 随机流上与**完全独立的参考游标**（RefCursor，逐位、零快路径）对拍 ——
 *     返回值、位位置、抛异常时机三者一致。对拍覆盖随机位宽（含 0 与 57..64）、
 *     随机位起点与长 0 串；今后给 readBits 加快路径时无需改造即可直接复用。
 * 随机源用本地 xorshift（固定种子，可复现），不依赖素材、不写盘（满足包内
 * 测试判据①②，但默认不登记进 cjpm.toml 的 include，即不随包分发）。
 * 【历史】readBits 的"单字节段 + 64 位窗口"快路径已试不省钱（见
 * eval_work/prof/summary.md §8），已回退；本测试当时拦截了它的一处
 * 抛异常语义偏差（流尾截断时先消费后抛），证明其对位级改动有效。
 * ========================================================================== */

/// 简易 xorshift64，避免乘法溢出检查与 std.random API 依赖
var gSeed: UInt64 = 0x2545F4914F6CDD1D

private func lcgNext(): UInt64 {
    var x = gSeed
    x = x ^ (x << 13)
    x = x ^ (x >> 7)
    x = x ^ (x << 17)
    gSeed = x
    x
}

/// 与 BitReader 完全独立实现的逐位参考游标（故意不用任何快路径）
private class RefCursor {
    private let data: Array<UInt8>
    private var pos: Int64 = 0

    init(data: Array<UInt8>) {
        this.data = data
    }

    private func length(): Int64 {
        data.size * 8
    }

    func bitPosition(): Int64 {
        pos
    }

    func seekTo(bit: Int64): Unit {
        pos = bit
    }

    func readBit(): Bool {
        if (pos >= length()) {
            throw CorruptedFileException("ref 流耗尽")
        }
        let bit = (UInt64(data[pos / 8]) >> UInt64(7 - pos % 8)) & UInt64(1)
        pos += 1
        bit == UInt64(1)
    }

    func readBits(count: Int64): UInt64 {
        if (count < 0 || count > 64) {
            throw CorruptedFileException("ref 非法位宽：${count}")
        }
        // 与 BitReader 同语义：先整体校验、抛出时不消费任何位
        // （否则流尾截断时本游标会"消费到尽头再抛"，位位置对拍会误报）
        if (pos + count > length()) {
            throw CorruptedFileException("ref 流耗尽")
        }
        var v: UInt64 = 0
        var i: Int64 = 0
        while (i < count) {
            v = v << 1
            if (readBit()) {
                v = v | UInt64(1)
            }
            i += 1
        }
        v
    }

    func readUnary(): Int64 {
        var c: Int64 = 0
        while (!readBit()) {
            c += 1
        }
        c
    }
}

@Test
class FlacBitsDiffTest {
    @TestCase
    func leadZeroTableExhaustive() {
        // 对每个非零字节值 v：构造 [v, 0x80]，readUnary 应返回 v 的前导零个数
        var bad: Int64 = 0
        var v: Int64 = 1
        while (v <= 255) {
            // 期望值：v 从最高位起的连续 0 个数
            var expect: Int64 = 0
            var t = v
            while ((t & 0x80) == 0) {
                expect += 1
                t = t << 1
            }
            let data = Array<UInt8>(2, repeat: 0u8)
            data[0] = UInt8(v)
            data[1] = 0x80u8
            let r = BitReader(data)
            let got = r.readUnary()
            if (got != expect) {
                bad += 1
                println("表错误：v=${v} expect=${expect} got=${got}")
            }
            v += 1
        }
        @Expect(bad, 0)
    }

    @TestCase
    func diffRandomReadsWithReference() {
        var round: Int64 = 0
        var mismatch: Int64 = 0
        while (round < 200) {
            // 随机缓冲：偏向全 0 字节以制造长一元码；随机位起点
            let n = Int64(lcgNext() % 3000) + 1
            let data = Array<UInt8>(n, repeat: 0)
            var i: Int64 = 0
            while (i < n) {
                let roll = lcgNext() % 4
                if (roll == 0) {
                    data[i] = 0 // 25% 全 0，制造跨字节长 0 串
                } else {
                    data[i] = UInt8(lcgNext() % 256)
                }
                i += 1
            }

            let startBit = lcgNext() % UInt64(n * 8 - 1)
            let fast = BitReader(data)
            let ref = RefCursor(data)
            fast.seekToBit(Int64(startBit))
            ref.seekTo(Int64(startBit)) // 参考游标推进到同一起点

            var steps: Int64 = 0
            var alive = true
            while (steps < 100 && alive) {
                // 一轮对拍：随机一种读取（readBits 随机位宽 / readUnary）
                var threwF = false
                var threwR = false
                var badPair = false
                let kind = lcgNext() % 4
                let beforePos = fast.bitPosition()
                let beforeRef = ref.bitPosition()
                if (kind == 3) {
                    // 一元码
                    var iv: Int64 = 0
                    var rv: Int64 = 0
                    try {
                        iv = fast.readUnary()
                    } catch (e: Exception) {
                        threwF = true
                    }
                    try {
                        rv = ref.readUnary()
                    } catch (e: Exception) {
                        threwR = true
                    }
                    if (threwF != threwR || (!threwF && iv != rv)) {
                        badPair = true
                        println("一元码不一致：round=${round} step=${steps} fast=${iv} ref=${rv}")
                    }
                } else {
                    // 定长读取：偏小位宽（Rice 余数/头部字段主区间），含 0；
                    // 少量 57..64 覆盖回退段
                    var count = Int64(lcgNext() % 40) // 0..39
                    if (lcgNext() % 16 == 0) {
                        count = 57 + Int64(lcgNext() % 8) // 57..64
                    }
                    var fv: UInt64 = 0
                    var rv: UInt64 = 0
                    try {
                        fv = fast.readBits(count)
                    } catch (e: Exception) {
                        threwF = true
                    }
                    try {
                        rv = ref.readBits(count)
                    } catch (e: Exception) {
                        threwR = true
                    }
                    if (threwF != threwR || (!threwF && fv != rv)) {
                        badPair = true
                        println("位读不一致：round=${round} step=${steps} count=${count} fast=${fv} ref=${rv}")
                    }
                }
                if (fast.bitPosition() != ref.bitPosition()) {
                    badPair = true
                    let bi = beforePos / 8
                    println(
                        "位位置不一致：round=${round} step=${steps} kind=${kind} fast ${beforePos}->${fast.bitPosition()} ref ${beforeRef}->${ref.bitPosition()}")
                    let last = min(bi + 3, data.size - 1)
                    var dump = ""
                    var di = bi
                    while (di <= last) {
                        dump += "${data[di]} "
                        di += 1
                    }
                    println("  字节 ${bi}..${last}：${dump}")
                }
                if (badPair) {
                    mismatch += 1
                }
                if (threwF) {
                    alive = false // 流耗尽，本轮结束
                }
                steps += 1
            }
            round += 1
        }
        @Expect(mismatch, 0)
    }
}
