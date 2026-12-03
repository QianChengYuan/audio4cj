package audio4cj.format

import audio4cj.core.*

/* ============================================================================
 * ALAC（Apple Lossless Audio Codec）解码内核 —— v0.3.4
 *
 * 位流与算法依据：ALAC 作为 QuickTime 的编解码器被逆向整理成"每声道独立的
 * rice 残差 + 自适应 LPC 预测 + 可选立体声去相关"的流水线。本文件按公开的
 * 算法结构独立实现（不复制任何实现代码），并只支持 ALAC 规范内的以下子集：
 *   - 采样位深 16 / 20 / 24 / 32，声道 1..8
 *   - 无压缩帧（is_compressed=0）与压缩帧（含 extra bits、单/立体声去相关）
 *   - prediction type 15 的"二次自适应 FIR"（参考编码器不产出，但解码端兼容）
 * 不支持：加密帧、bps > 32 的非标准组合（直接抛 CorruptedFileException）。
 *
 * 术语：
 *   - "包"= MP4 的一个 sample = ALAC 的一帧（frameLength 个采样，最后一帧可能更短）
 *   - element 的语义见下方 decodeElement 注释
 * ========================================================================== */

/// ALAC 的配置（来自 MP4 的 `alac` magic cookie）。
protected struct AlacConfig {
    let frameLength: Int64
    let bitDepth: Int64
    let channels: Int64
    let sampleRate: Int64
    /// rice 历史增益（cookie 的 history_mult，规范值 40）。
    let riceHistoryMult: Int64
    /// rice 初始历史（cookie 的 initial_history，规范值 10）。
    let riceInitialHistory: Int64
    /// rice 参数上限（cookie 的 rice_limit，规范值 14）。
    let riceLimit: Int64

    init(
        frameLength: Int64,
        bitDepth: Int64,
        channels: Int64,
        sampleRate: Int64,
        riceHistoryMult: Int64,
        riceInitialHistory: Int64,
        riceLimit: Int64
    ) {
        this.frameLength = frameLength
        this.bitDepth = bitDepth
        this.channels = channels
        this.sampleRate = sampleRate
        // verbatim（不压缩）ALAC 的 cookie 会把三个 rice 参数写成 0
        // （ffmpeg -compression_level 0 即如此）。libavcodec 的
        // alac_set_info 对 0 填默认值（40/10/14），并不是"参数非法"，
        // 因此这里同样归一化，避免把合法文件判成损坏。
        this.riceHistoryMult = if (riceHistoryMult > 0) { riceHistoryMult } else { 40 }
        this.riceInitialHistory = if (riceInitialHistory > 0) { riceInitialHistory } else { 10 }
        this.riceLimit = if (riceLimit > 0) { riceLimit } else { 14 }
    }

    /// 校验 cookie / 轨道参数，非法时抛 CorruptedFileException。
    func validate(path: String): Unit {
        if (this.frameLength <= 0 || this.frameLength > 4096 * 4096) {
            throw CorruptedFileException("ALAC 帧长非法（${this.frameLength}）：${path}")
        }
        if (this.bitDepth != 16 && this.bitDepth != 20 && this.bitDepth != 24 &&
            this.bitDepth != 32) {
            throw FormatNotSupportedException(
                "ALAC 位深 ${this.bitDepth} 暂不支持（仅 16/20/24/32）：${path}")
        }
        if (this.channels < 1 || this.channels > 8) {
            throw FormatNotSupportedException(
                "ALAC 声道数 ${this.channels} 暂不支持（仅 1..8）：${path}")
        }
        if (this.riceHistoryMult <= 0 || this.riceLimit <= 0 || this.riceLimit > 30) {
            throw CorruptedFileException("ALAC rice 参数非法：${path}")
        }
        if (this.sampleRate <= 0) {
            throw CorruptedFileException("ALAC 采样率非法：${path}")
        }
    }
}

// ----------------------------------------------------------------------------
// MSB-first 位读取器
// ----------------------------------------------------------------------------

private class AlacBits {
    private let _data: Array<UInt8>
    private var _bitPos: Int64 = 0
    private let _bitLen: Int64

    init(data: Array<UInt8>) {
        this._data = data
        this._bitLen = Int64(data.size) * 8
    }

    func bitsLeft(): Int64 {
        this._bitLen - this._bitPos
    }

    func readBit(): Int64 {
        if (this._bitPos >= this._bitLen) {
            throw CorruptedFileException("ALAC 位流提前结束")
        }
        let byteIndex = this._bitPos / 8
        let bitIndex = 7 - (this._bitPos % 8)
        let v = (Int64(this._data[byteIndex]) >> bitIndex) & 1
        this._bitPos += 1
        v
    }

    /// 读 n 位（n <= 32），返回无符号值。
    func readBits(n: Int64): Int64 {
        if (n <= 0) {
            return 0
        }
        if (this.bitsLeft() < n) {
            throw CorruptedFileException("ALAC 位流提前结束（需要 ${n} 位，剩余 ${this.bitsLeft()}）")
        }
        var v = 0
        var k = 0
        while (k < n) {
            v = (v << 1) | this.readBit()
            k += 1
        }
        v
    }

    /// 读 n 位有符号（补码）值。
    func readSignedBits(n: Int64): Int64 {
        let raw = this.readBits(n)
        if (raw >= (1 << (n - 1))) {
            raw - (1 << n)
        } else {
            raw
        }
    }

    /// 不前进地读 n 位。
    func peekBits(n: Int64): Int64 {
        let save = this._bitPos
        let v = this.readBits(n)
        this._bitPos = save
        v
    }

    func skip(n: Int64): Unit {
        if (n < 0 || this._bitPos + n > this._bitLen) {
            throw CorruptedFileException("ALAC 位流跳过越界")
        }
        this._bitPos += n
    }
}

// ----------------------------------------------------------------------------
// 数学辅助
// ----------------------------------------------------------------------------

/// 向下取整的 log2（0 视为 0）—— 与解码算法的 av_log2 口径一致。
private func alacLog2(v: Int64): Int64 {
    if (v <= 0) {
        return 0
    }
    var r = 0
    var x = v
    while (x > 1) {
        x = x >> 1
        r += 1
    }
    r
}

/// 取低 32 位并按 int32 解释（模拟 C 的 `(int)` 截断）。
private func alacToInt32(v: Int64): Int64 {
    let low = v & 0xFFFFFFFF
    if (low >= 0x80000000) {
        low - 0x100000000
    } else {
        low
    }
}

/// 符号：>0 返回 1，<0 返回 -1，=0 返回 0。
private func alacSign(v: Int64): Int64 {
    if (v > 0) {
        1
    } else if (v < 0) {
        -1
    } else {
        0
    }
}

/// 把 Int64 截到 bps 位有符号范围。
private func alacSignExtend(v: Int64, bps: Int64): Int64 {
    if (bps >= 64) {
        return v
    }
    let mask = (1 << bps) - 1
    let low = v & mask
    if (low >= (1 << (bps - 1))) {
        low - (1 << bps)
    } else {
        low
    }
}

/// 读取 unary-0-9 编码（前导 1 的个数，0 终止；最多 9 个 1，不消耗终止 0）。
private func alacUnary09(br: AlacBits): Int64 {
    var i = 0
    while (i < 9 && br.readBit() != 0) {
        i += 1
    }
    i
}

/// 读取一个 rice 编码的标量。
private func alacDecodeScalar(br: AlacBits, k: Int64, bps: Int64): Int64 {
    var x = alacUnary09(br)
    if (x > 8) {
        // 逃生码：直接读 bps 位
        x = br.readBits(bps)
    } else if (k != 1) {
        let extra = br.peekBits(k)
        x = (x << k) - x
        if (extra > 1) {
            x = x + extra - 1
            br.skip(k)
        } else {
            br.skip(k - 1)
        }
    }
    x
}

/// rice 残差解压（对应 ALAC 的 "entropy decode" 段）。
private func alacRiceDecompress(
    br: AlacBits,
    out: Array<Int32>,
    nb: Int64,
    bps: Int64,
    mult: Int64,
    initialHistory: Int64,
    riceLimit: Int64
): Unit {
    var history = initialHistory
    var signModifier: Int64 = 0
    var i = 0
    while (i < nb) {
        if (br.bitsLeft() <= 0) {
            throw CorruptedFileException("ALAC rice 数据提前结束")
        }
        var k = alacLog2((history >> 9) + 3)
        if (k > riceLimit) {
            k = riceLimit
        }
        var x = alacDecodeScalar(br, k, bps)
        x += signModifier
        signModifier = 0
        let value = (x >> 1) ^ (-(x & 1))
        out[i] = Int32(alacToInt32(value))
        // 更新历史
        if (x > 0xFFFF) {
            history = 0xFFFF
        } else {
            history += x * mult - ((history * mult) >> 9)
        }
        // 连续 0 的特殊块
        if (history < 128 && i + 1 < nb) {
            var k2 = 7 - alacLog2(history) + ((history + 16) >> 6)
            if (k2 > riceLimit) {
                k2 = riceLimit
            }
            var blockSize = alacDecodeScalar(br, k2, 16)
            if (blockSize > 0) {
                if (blockSize >= nb - i) {
                    blockSize = nb - i - 1
                }
                var j = i + 1
                while (j <= i + blockSize) {
                    out[j] = 0
                    j += 1
                }
                i += blockSize
            }
            if (blockSize <= 0xFFFF) {
                signModifier = 1
            }
            history = 0
        }
        i += 1
    }
}

/// 自适应 LPC 预测（对应 ALAC 的 "prediction" 段）。
private func alacLpcPrediction(
    err: Array<Int32>,
    out: Array<Int32>,
    nb: Int64,
    bps: Int64,
    coefs: Array<Int64>,
    order: Int64,
    quant: Int64
): Unit {
    if (nb <= 0) {
        return
    }
    out[0] = err[0]
    if (nb <= 1) {
        return
    }
    if (order == 0) {
        var i = 1
        while (i < nb) {
            out[i] = err[i]
            i += 1
        }
        return
    }
    if (order == 31) {
        // 一阶预测：直接累加
        var i = 1
        while (i < nb) {
            let v = alacSignExtend(Int64(out[i - 1]) + Int64(err[i]), bps)
            out[i] = Int32(alacToInt32(v))
            i += 1
        }
        return
    }
    var i = 1
    while (i <= order && i < nb) {
        let v = alacSignExtend(Int64(out[i - 1]) + Int64(err[i]), bps)
        out[i] = Int32(alacToInt32(v))
        i += 1
    }
    let rounding = 1 << (quant - 1)
    while (i < nb) {
        // 预测基准点：d = out[i - order - 1]，pred[j] = out[i - order + j]
        let d = Int64(out[i - order - 1])
        // 注意：参考实现里 val 是 32 位 int，每一项都按 32 位回绕后累加；
        // 之后 (val + rounding) 提升到 64 位再右移。这里逐步按 32 位回绕以保持一致。
        var val: Int64 = 0
        var j = 0
        while (j < order) {
            val = alacToInt32(val + (Int64(out[i - order + j]) - d) * coefs[j])
            j += 1
        }
        val = (val + rounding) >> quant
        // error 在 C 里是 unsigned，参与加法后按 32 位回绕；这里显式取 32 位。
        var errorVal: Int64 = Int64(err[i]) & 0xFFFFFFFF
        val = alacToInt32(val + d + errorVal)
        out[i] = Int32(alacToInt32(alacSignExtend(val, bps)))
        // 自适应系数更新：参考实现用 sign_only(error_val)（±1，而不是 0/1）——
        // 这里必须是带符号的 ±1，否则负误差时系数只增不减、并且下面的
        // 循环条件 (int)(error_val * error_sign) > 0 也会判错。
        let errorSigned = alacToInt32(errorVal)
        let errorSign = if (errorSigned > 0) {
            1
        } else if (errorSigned < 0) {
            -1
        } else {
            0
        }
        if (errorSign != 0) {
            var t = 0
            // 条件用 int32 视角：(int)(error_val * error_sign) > 0
            while (t < order && alacToInt32(errorVal) * errorSign > 0) {
                var dv = d - Int64(out[i - order + t])
                // 参考实现：sign = sign_only(d - pred[j]) * error_sign
                let sign = alacSign(dv) * errorSign
                coefs[t] = alacWrapI16(coefs[t] - sign)
                // 参考实现：val *= (unsigned)sign 后仍按 int32 保存，随后
                // (val >> lpc_quant) 是带符号右移（负值向下取整）。这一步的符号
                // 决定循环条件 (int)(error_val * error_sign) > 0 是否继续，必须照做。
                let dvSigned = alacToInt32(dv * sign)
                let term = ((dvSigned >> quant) * (t + 1)) & 0xFFFFFFFF
                errorVal = (errorVal - term) & 0xFFFFFFFF
                t += 1
            }
        }
        i += 1
    }
}

/// 把系数截到 int16（参考实现的 lpc_coefs 是 int16_t，自适应用 16 位回绕）。
private func alacWrapI16(v: Int64): Int64 {
    let low = v & 0xFFFF
    if (low >= 0x8000) {
        low - 0x10000
    } else {
        low
    }
}

/// 立体声去相关（左 = 差 + 校正，右 = 差）。
private func alacDecorateStereo(
    out: Array<Array<Int32>>, chIndex: Int64, nb: Int64, decorrShift: Int64, weight: Int64
): Unit {
    var i = 0
    while (i < nb) {
        let b0 = Int64(out[chIndex + 1][i])
        let a = Int64(out[chIndex][i]) - ((b0 * weight) >> decorrShift)
        let b = b0 + a
        out[chIndex][i] = Int32(alacToInt32(b))
        out[chIndex + 1][i] = Int32(alacToInt32(a))
        i += 1
    }
}

/// 追加低位的 extra bits。
private func alacAppendExtraBits(
    out: Array<Array<Int32>>,
    chIndex: Int64,
    extra: Array<Array<Int32>>,
    nb: Int64,
    channels: Int64,
    extraBits: Int64
): Unit {
    var ch = 0
    while (ch < channels) {
        var i = 0
        while (i < nb) {
            let base: Int64 = Int64(out[chIndex + ch][i]) & 0xFFFFFFFF
            let v = ((base << extraBits) | (Int64(extra[ch][i]) & 0xFFFFFFFF)) & 0xFFFFFFFF
            out[chIndex + ch][i] = Int32(alacToInt32(v))
            i += 1
        }
        ch += 1
    }
}

/* ============================================================================
 * 帧解码器
 * ========================================================================== */

/// ALAC 帧解码器（无内部跨帧状态：每帧自带全部参数）。
protected class AlacFrameDecoder {
    private let _config: AlacConfig

    public init(config: AlacConfig) {
        this._config = config
    }

    /// 解码一帧，返回 (每声道采样, 帧内采样数)。
    ///
    /// 抛出：`CorruptedFileException`（位流损坏/截断）、
    ///       `FormatNotSupportedException`（bps/声道组合超出实现范围）。
    func decodeFrame(data: Array<UInt8>, path: String): (Array<Array<Int32>>, Int64) {
        let br = AlacBits(data)
        let channels = this._config.channels
        let empty: Array<Int32> = Array<Int32>(0, repeat: 0)
        let out = Array<Array<Int32>>(channels, repeat: empty)
        var ch = 0
        while (ch < channels) {
            out[ch] = Array<Int32>(this._config.frameLength, repeat: 0)
            ch += 1
        }
        // 注意：上面的声道分配循环用掉了 ch，必须归零再进入 element 循环。
        ch = 0
        var gotEnd = false
        var nbSamples: Int64 = 0
        while (br.bitsLeft() >= 3) {
            let element = br.readBits(3)
            if (element == 7) {
                gotEnd = true
                break
            }
            // 0 = 单声道 element，1 = 立体声 element，3 = LFE（按单声道处理）
            if (element != 0 && element != 1 && element != 3) {
                throw FormatNotSupportedException(
                    "ALAC 帧内含不支持的 element 类型 ${element}：${path}")
            }
            let elementChannels = if (element == 1) { 2 } else { 1 }
            if (ch + elementChannels > channels) {
                throw CorruptedFileException("ALAC 帧的 element 声道数超出轨道声道数：${path}")
            }
            let nb = this.decodeElement(br, out, ch, elementChannels, path)
            if (nbSamples == 0) {
                nbSamples = nb
            } else if (nb != nbSamples) {
                throw CorruptedFileException("ALAC 帧内各 element 的采样数不一致：${path}")
            }
            ch += elementChannels
        }
        if (!gotEnd) {
            throw CorruptedFileException("ALAC 帧缺少结束标志（END element）：${path}")
        }
        if (ch != channels) {
            throw CorruptedFileException(
                "ALAC 帧只解出 ${ch}/${channels} 个声道：${path}")
        }
        if (nbSamples <= 0) {
            throw CorruptedFileException("ALAC 帧没有采样：${path}")
        }
        // 最后一个 element 之外的声道填充由上层按 nbSamples 截断
        (out, nbSamples)
    }

    /// 解码一个 element，把结果写入 `out[chIndex..chIndex+chCount)`，返回采样数。
    private func decodeElement(
        br: AlacBits,
        out: Array<Array<Int32>>,
        chIndex: Int64,
        chCount: Int64,
        path: String
    ): Int64 {
        br.skip(4) // element 实例标签
        br.skip(12) // 保留位
        let hasSize = br.readBit() == 1
        let extraBits = br.readBits(2) * 8
        let bitDepth = this._config.bitDepth
        let bps = bitDepth - extraBits + chCount - 1
        if (bps > 32 || bps < 1) {
            throw FormatNotSupportedException(
                "ALAC 有效位深 ${bps} 超出实现范围（位深 ${bitDepth}、extra ${extraBits}）：${path}")
        }
        let isCompressed = br.readBit() == 0
        let nb = if (hasSize) {
            br.readBits(32)
        } else {
            this._config.frameLength
        }
        if (nb <= 0 || nb > this._config.frameLength) {
            throw CorruptedFileException("ALAC 帧采样数 ${nb} 非法：${path}")
        }
        let empty: Array<Int32> = Array<Int32>(0, repeat: 0)
        let errors = Array<Array<Int32>>(chCount, repeat: empty)
        let extras = Array<Array<Int32>>(chCount, repeat: empty)
        var c = 0
        while (c < chCount) {
            errors[c] = Array<Int32>(nb, repeat: 0)
            extras[c] = Array<Int32>(nb, repeat: 0)
            c += 1
        }
        var decorrShift = 0
        var decorrWeight = 0
        if (isCompressed) {
            decorrShift = br.readBits(8)
            decorrWeight = br.readBits(8)
            if (chCount == 2 && decorrWeight != 0 && decorrShift > 31) {
                throw CorruptedFileException("ALAC 立体声去相关参数非法：${path}")
            }
            let predictionType = Array<Int64>(chCount, repeat: 0)
            let lpcQuant = Array<Int64>(chCount, repeat: 0)
            let riceMult = Array<Int64>(chCount, repeat: 0)
            let lpcOrder = Array<Int64>(chCount, repeat: 0)
            let coefs = Array<Array<Int64>>(chCount, repeat: Array<Int64>(0, repeat: 0))
            c = 0
            while (c < chCount) {
                predictionType[c] = br.readBits(4)
                lpcQuant[c] = br.readBits(4)
                riceMult[c] = br.readBits(3)
                lpcOrder[c] = br.readBits(5)
                if (lpcOrder[c] >= this._config.frameLength || lpcQuant[c] == 0) {
                    throw CorruptedFileException("ALAC 预测阶数/量化参数非法：${path}")
                }
                coefs[c] = Array<Int64>(lpcOrder[c], repeat: 0)
                var i = lpcOrder[c] - 1
                while (i >= 0) {
                    coefs[c][i] = br.readSignedBits(16)
                    i -= 1
                }
                c += 1
            }
            if (extraBits > 0) {
                var i = 0
                while (i < nb) {
                    var cc = 0
                    while (cc < chCount) {
                        extras[cc][i] = Int32(br.readBits(extraBits))
                        cc += 1
                    }
                    i += 1
                }
            }
            c = 0
            while (c < chCount) {
                let mult = riceMult[c] * this._config.riceHistoryMult / 4
                alacRiceDecompress(
                    br, errors[c], nb, bps, mult, this._config.riceInitialHistory,
                    this._config.riceLimit
                )
                if (predictionType[c] == 15) {
                    // 规范外的"自适应 FIR 跑两遍"：第一遍用固定 31 阶
                    alacLpcPrediction(
                        errors[c], errors[c], nb, bps, Array<Int64>(0, repeat: 0), 31, 0)
                }
                alacLpcPrediction(
                    errors[c], out[chIndex + c], nb, bps, coefs[c], lpcOrder[c], lpcQuant[c]
                )
                c += 1
            }
        } else {
            // 未压缩：直接读 bitDepth 位有符号样本
            var i = 0
            while (i < nb) {
                var cc = 0
                while (cc < chCount) {
                    out[chIndex + cc][i] = Int32(br.readSignedBits(bitDepth))
                    cc += 1
                }
                i += 1
            }
        }
        if (isCompressed && chCount == 2 && decorrWeight != 0) {
            alacDecorateStereo(out, chIndex, nb, decorrShift, decorrWeight)
        }
        if (isCompressed && extraBits > 0) {
            alacAppendExtraBits(out, chIndex, extras, nb, chCount, extraBits)
        }
        nb
    }
}
