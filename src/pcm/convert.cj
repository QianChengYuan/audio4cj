package audio4cj.pcm

/* ============================================================================
 * 位深转换 —— 开发文档 §3.2（pcm/convert.cj）
 *
 * 职责：把整型 PCM 字节流转换为统一的 f32 交错表示，取值范围 [-1.0, 1.0]。
 *
 * 归一化约定（与主流解码器口径一致）：
 *   8  bit  无符号： (v - 128) / 128.0
 *   16 bit  有符号： v / 32768.0
 *   24 bit  有符号： v / 8388608.0
 *   32 bit  有符号： v / 2147483648.0
 *   32 bit  浮点  ： **不做数值运算**，直接按位重解释为 f32（见下）
 *
 * 说明：
 *   - 全部按**小端**解析（WAV 规范）
 *   - 负的满量程（如 -32768）映射到 -1.0，正的满量程映射到略小于 1.0，
 *     这是业界通行做法
 *   - 本函数不做声道与采样率变换（本库不统一采样率，见 §5）
 *
 * 【32 位浮点为什么走"位重解释"而不是归一化公式】
 *   浮点 PCM 的载荷本身就是 IEEE-754 单精度样本，只需要换一个视角读取同一块
 *   内存（`reinterpretF32Bytes`，见 pcm/bitview.cj）。若改成"拆符号/阶码/尾数
 *   再手工拼回"，就要自己实现舍入，最低位会与参考实现不一致 —— 本项目的判据是
 *   "逐位相同、容差 0"。位视角转换天然一致，且顺带把 -0.0 / Inf / NaN 原样带过去。
 *   注意它**不是**取值范围归一化：浮点 WAV 允许 |样本| > 1.0（削波前素材），
 *   本库据此照原样输出，钳位交给消费方（与既有整型路径的口径一致：整型路径
 *   也只是除以满量程，不额外限制）。
 * ========================================================================== */

/// 是否为本模块支持的位深 / 格式组合。
///
/// 浮点只支持 32 位（WAV `formatTag = 3`，或 extensible 的子格式 3）——
/// 64 位浮点 WAV 在真实素材里极罕见，且本库统一表示就是 f32，收进来只能降精度，
/// 故明确不支持而不是静默截断。
public func isSupportedPcmFormat(bitsPerSample: Int64, isFloatFormat: Bool): Bool {
    if (isFloatFormat) {
        return bitsPerSample == 32
    }
    match (bitsPerSample) {
        case 8 | 16 | 24 | 32 => true
        case _ => false
    }
}

/// 计算单个样本占用的字节数。
public func bytesPerSample(bitsPerSample: Int64): Int64 {
    (bitsPerSample + 7) / 8
}

/// 把交错 PCM 转换为 f32 交错样本。
///
/// - 整型：按位深归一化到 [-1.0, 1.0)（见文件头约定）
/// - 浮点（`isFloatFormat: true`，仅 32 位）：按位重解释，不做数值转换
/// - data 长度不足一个完整样本时，尾部多余字节被忽略
/// - 调用方须先用 isSupportedPcmFormat 校验
public func pcmToF32(data: Array<UInt8>, bitsPerSample: Int64, isFloatFormat!: Bool = false): Array<Float32> {
    if (isFloatFormat) {
        // 32 位浮点：载荷即 f32 的小端字节表示，换视角读取即可（见文件头说明）
        if (bitsPerSample != 32) {
            return Array<Float32>()
        }
        return reinterpretF32Bytes(data)
    }

    let bps = bytesPerSample(bitsPerSample)
    if (bps <= 0) {
        return Array<Float32>()
    }

    let sampleCount = data.size / bps
    let out = Array<Float32>(sampleCount, repeat: 0.0)

    match (bitsPerSample) {
        case 8 =>
            // 8 bit WAV 为**无符号**，中点为 128
            for (i in 0..sampleCount) {
            let raw = Float32(data[i * bps])
            out[i] = (raw - 128.0) / 128.0
        }
        case 16 => for (i in 0..sampleCount) {
            out[i] = Float32(readInt16LE(data, i * bps)) / 32768.0
        }
        case 24 => for (i in 0..sampleCount) {
            out[i] = Float32(readInt24LE(data, i * bps)) / 8388608.0
        }
        case 32 => for (i in 0..sampleCount) {
            out[i] = Float32(readInt32LE(data, i * bps)) / 2147483648.0
        }
        case _ => return Array<Float32>()
    }

    out
}

/// 把 f32 交错样本转换为整型 PCM 字节 —— `pcmToF32` 的**逆变换**。
///
/// 归一化与 `pcmToF32` 严格互逆，因此支持"写出 → 读回"的往返验证：
///   8  bit 无符号： v * 128.0 + 128
///   16 bit 有符号： v * 32768.0
///   24 bit 有符号： v * 8388608.0
///   32 bit 有符号： v * 2147483648.0
/// 取值一律**向零截断**而非四舍五入 —— 除数是 2 的幂，截断即可精确往返。
///
/// 【会钳位，不会回绕】超出 [-1.0, 1.0] 的输入被夹到量程边界。
/// 回绕会把一个轻微过冲变成刺耳的爆音（正峰变负峰）—— 那是听感上的故障；
/// 钳位只是削顶，是可接受的失真。
///
/// 【两处固有不可逆，均来自整型 PCM 本身】
///   · 正满量程无法精确表示：32767/32768 ≈ 0.99997 而非 1.0
///     （负端 -32768 才能到 -1.0，业界通行）；
///   · 32 位**不保证往返精确**：f32 只有 24 位有效位，无法无损承载 int32。
///
/// 与 `pcmToF32` 一致，调用方须先用 `isSupportedPcmFormat` 校验；
/// 位深不受支持时返回**空数组**。
public func f32ToPcm(samples: Array<Float32>, bitsPerSample: Int64): Array<UInt8> {
    let bps = bytesPerSample(bitsPerSample)
    if (bps <= 0 || !isSupportedPcmFormat(bitsPerSample, false)) {
        return Array<UInt8>()
    }

    let out = Array<UInt8>(samples.size * bps, repeat: 0)

    match (bitsPerSample) {
        case 8 => for (i in 0..samples.size) {
            // 8 bit WAV 为无符号，中点为 128
            out[i] = UInt8(quantizeToInt64(Float64(samples[i]) * 128.0 + 128.0, 0.0, 255.0))
        }
        case 16 => for (i in 0..samples.size) {
            writeInt16LE(out, i * 2, quantizeToInt64(Float64(samples[i]) * 32768.0, -32768.0, 32767.0))
        }
        case 24 => for (i in 0..samples.size) {
            writeInt24LE(out, i * 3, quantizeToInt64(Float64(samples[i]) * 8388608.0, -8388608.0, 8388607.0))
        }
        case _ => for (i in 0..samples.size) {
            writeInt32LE(
                out,
                i * 4,
                quantizeToInt64(Float64(samples[i]) * 2147483648.0, -2147483648.0, 2147483647.0)
            )
        }
    }

    out
}

/// 在**浮点域**先钳位、再转 Int64。
///
/// 原来写成 `clampInt64(Int64(v * scale), lo, hi)`：钳位发生在转换之后，
/// 而 `Int64(NaN)` / `Int64(±Inf)` / `Int64(1e30)` 在仓颉里直接抛
/// `OverflowException`（标准库异常），调用方拿不到本库的 Audio4CjException。
/// NaN 按静音（0）处理，±Inf 与超界值按边界处理。
private func quantizeToInt64(v: Float64, lo: Float64, hi: Float64): Int64 {
    if (v != v) {
        return 0
    }
    var x = v
    if (x < lo) {
        x = lo
    }
    if (x > hi) {
        x = hi
    }
    Int64(x)
}

/// 把整数夹到 [lo, hi]。
private func clampInt64(v: Int64, lo: Int64, hi: Int64): Int64 {
    if (v < lo) {
        lo
    } else if (v > hi) {
        hi
    } else {
        v
    }
}

/// 写 2 字节小端（有符号值按补码回填）。
private func writeInt16LE(out: Array<UInt8>, offset: Int64, v: Int64): Unit {
    let u = UInt32(v & 0xFFFF)
    out[offset] = UInt8(u & 0xFF)
    out[offset + 1] = UInt8((u >> 8) & 0xFF)
}

/// 写 3 字节小端。
private func writeInt24LE(out: Array<UInt8>, offset: Int64, v: Int64): Unit {
    let u = UInt32(v & 0xFFFFFF)
    out[offset] = UInt8(u & 0xFF)
    out[offset + 1] = UInt8((u >> 8) & 0xFF)
    out[offset + 2] = UInt8((u >> 16) & 0xFF)
}

/// 写 4 字节小端。
private func writeInt32LE(out: Array<UInt8>, offset: Int64, v: Int64): Unit {
    let u = UInt32(v & 0xFFFFFFFF)
    out[offset] = UInt8(u & 0xFF)
    out[offset + 1] = UInt8((u >> 8) & 0xFF)
    out[offset + 2] = UInt8((u >> 16) & 0xFF)
    out[offset + 3] = UInt8((u >> 24) & 0xFF)
}

// ---------------------------------------------------------------------------
// 小端整型解析（手写实现，避免依赖未知的 std.binary API）
// ---------------------------------------------------------------------------

/// 读取 1 字节。
public func readUInt8(data: Array<UInt8>, offset: Int64): UInt8 {
    data[offset]
}

/// 读取 2 字节无符号小端。
public func readUInt16LE(data: Array<UInt8>, offset: Int64): UInt16 {
    let lo = UInt16(data[offset])
    let hi = UInt16(data[offset + 1])
    (hi << 8) | lo
}

/// 读取 4 字节无符号小端。
public func readUInt32LE(data: Array<UInt8>, offset: Int64): UInt32 {
    let b0 = UInt32(data[offset])
    let b1 = UInt32(data[offset + 1])
    let b2 = UInt32(data[offset + 2])
    let b3 = UInt32(data[offset + 3])
    (b3 << 24) | (b2 << 16) | (b1 << 8) | b0
}

/// 读取 2 字节有符号小端，返回**加宽后的 Int32**。
///
/// 注意（2026-10-02 实测教训）：**不能**写成 `Int16(readUInt16LE(...))` ——
/// 仓颉的数值类型转换默认带溢出检查，当原始值 > 32767（如 0xFFFF = 65535）时
/// 会抛出：
///     OverflowException: The result would be greater than Int16.Max
/// 因此这里改为返回加宽的 Int32 并手动做符号扩展，调用方再做归一化。
private func readInt16LE(data: Array<UInt8>, offset: Int64): Int32 {
    let raw = Int32(readUInt16LE(data, offset))
    if (raw > 32767) {
        raw - 65536
    } else {
        raw
    }
}

/// 读取 3 字节有符号小端（WAV 的 24-bit 为紧凑 3 字节，需手动符号扩展）。
private func readInt24LE(data: Array<UInt8>, offset: Int64): Int32 {
    let b0 = UInt32(data[offset])
    let b1 = UInt32(data[offset + 1])
    let b2 = UInt32(data[offset + 2])
    let raw = (b2 << 16) | (b1 << 8) | b0

    let signBit = UInt32(0x80) << 16
    if ((raw & signBit) != UInt32(0)) {
        // 负数：减去 2^24 完成符号扩展
        Int32(raw) - 16777216
    } else {
        Int32(raw)
    }
}

/// 读取 4 字节有符号小端，返回**加宽后的 Int64**（同上，规避转换溢出检查）。
private func readInt32LE(data: Array<UInt8>, offset: Int64): Int64 {
    let raw = Int64(readUInt32LE(data, offset))
    if (raw > 2147483647) {
        raw - 4294967296
    } else {
        raw
    }
}
