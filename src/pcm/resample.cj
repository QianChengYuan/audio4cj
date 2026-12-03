/*
 * Copyright (c) 2026. Licensed under the Apache License, Version 2.0.
 *
 * 重采样：任意采样率之间的高质量转换（窗函数 sinc 插值）。
 *
 * 本库解码后统一为 f32 交错 PCM，但不统一采样率；播放/混音/上传往往需要
 * 目标采样率，因此这里提供纯仓颉实现的重采样，不依赖任何 C 库。
 *
 * 算法：加窗 sinc 插值（Kaiser 窗）。把输出样本在源采样轴上的小数位置
 * 量化成 256 个相位，预计算「相位 × taps」的权重表并把每行归一化，
 * 之后每个输出样本只做 `2×half` 次乘加：
 *     y[n] = Σ_k x[center+k] · w[phase][k]
 * 这比逐样本现算 sinc 快一个数量级以上，同时保持同样的滤波特性。
 */

package audio4cj.pcm

import audio4cj.core.Audio4CjException
import std.math.*

/// 重采样质量档：直接影响每侧使用的 sinc 半宽（taps）与滤波器陡度。
public enum ResampleQuality {
    /// 快：半宽 8，适合实时预览；高频略有损失。
    | Fast
    /// 平衡：半宽 24，缺省档，48→44.1 这类常用转换的阻带已足够。
    | Balanced
    /// 精细：半宽 64，接近专业重采样器，代价是 3 倍左右的运算量。
    | Best
}

/// 每个输出样本周期的相位量化数（越大越精确，256 已足够）。
private let RESAMPLE_PHASES: Int64 = 256

/// 把 `buffer` 重采样到 `targetSampleRate`，返回新的 `AudioBuffer`。
///
/// - 声道数保持不变；输出帧数 = `round(frameCount × target / source)`（至少 1 帧）
/// - 采样率不变时直接返回一份拷贝（不引入任何滤波误差）
/// - 目标采样率非正、或源采样率非正 → `Audio4CjException`
public func resample(buffer: AudioBuffer, targetSampleRate: Int64, quality!: ResampleQuality = ResampleQuality.Balanced): AudioBuffer {
    if (targetSampleRate <= 0) {
        throw Audio4CjException("resample: 目标采样率须为正数，实际为 ${targetSampleRate}")
    }
    if (buffer.sampleRate <= 0) {
        throw Audio4CjException("resample: 源采样率须为正数，实际为 ${buffer.sampleRate}")
    }
    let channels = buffer.channels
    let srcFrames = buffer.frameCount
    // AudioBuffer.samples 每次访问都会 clone 整块；热路径必须只取一次（否则 O(n²)）
    let srcSamples = buffer.samples
    if (channels <= 0 || srcFrames <= 0) {
        return AudioBuffer(targetSampleRate, channels, Array<Float32>(0, repeat: 0.0))
    }
    if (buffer.sampleRate == targetSampleRate) {
        return AudioBuffer(targetSampleRate, channels, copySamples(srcSamples))
    }

    let ratio = Float64(targetSampleRate) / Float64(buffer.sampleRate)
    let baseHalf: Int64 = match (quality) {
        case Fast => 8
        case Balanced => 24
        case Best => 64
    }
    // 截止频率：上采样时到源 Nyquist 的 90%，下采样时到目标 Nyquist 的 90%
    let qualityRatio = if (ratio < 1.0) {
        ratio
    } else {
        1.0
    }
    let fc = 0.45 * qualityRatio
    // 抗混叠：滤波器的过渡带必须按「源样本」计宽 1/ratio 倍。
    // 半宽只看目标截止频率时的 8/24/64 是错的：192k→8k 时过渡带会落到
    // 3.6 kHz 以上，4.5 kHz 之类的成分会以 -5 dB 直接折叠回来。
    var half = Int64(Float64(baseHalf) / qualityRatio + 0.5)
    if (half < baseHalf) {
        half = baseHalf
    }
    // 上限避免极端比例（如 384k→8k）把相位表撑爆内存。
    if (half > 1024) {
        half = 1024
    }
    let taps = half * 2
    let beta = 8.0
    let table = buildKernelTable(half, taps, fc, beta)

    let invRatio = 1.0 / ratio
    let dstFrames = Int64(Float64(srcFrames) * ratio + 0.5)
    let outFrames = if (dstFrames < 1) {
        1
    } else {
        dstFrames
    }
    let out = Array<Float32>(outFrames * channels, repeat: 0.0)

    var n: Int64 = 0
    while (n < outFrames) {
        let t = Float64(n) * invRatio
        let center = Int64(floor(t))
        var frac = t - Float64(center)
        if (frac < 0.0) {
            frac = 0.0
        }
        var phase = Int64(frac * Float64(RESAMPLE_PHASES))
        if (phase >= RESAMPLE_PHASES) {
            phase = RESAMPLE_PHASES - 1
        }
        let base = phase * taps
        var ch: Int64 = 0
        while (ch < channels) {
            var acc = 0.0
            var k: Int64 = 0
            while (k < taps) {
                let w = table[base + k]
                if (w != 0.0) {
                    let idx = clampIndex(center + 1 - half + k, srcFrames)
                    acc += Float64(srcSamples[idx * channels + ch]) * w
                }
                k += 1
            }
            out[n * channels + ch] = Float32(acc)
            ch += 1
        }
        n += 1
    }
    return AudioBuffer(targetSampleRate, channels, out)
}

/// 预计算「相位 × taps」权重表：第 p 行对应小数位置 `p/RESAMPLE_PHASES`，
/// 行内按 x = frac − k（k 从 1−half 到 half）求加窗 sinc，并归一化到和为 1。
private func buildKernelTable(half: Int64, taps: Int64, fc: Float64, beta: Float64): Array<Float64> {
    let table = Array<Float64>(RESAMPLE_PHASES * taps, repeat: 0.0)
    var p: Int64 = 0
    while (p < RESAMPLE_PHASES) {
        let frac = Float64(p) / Float64(RESAMPLE_PHASES)
        let base = p * taps
        var sum = 0.0
        var k: Int64 = 0
        while (k < taps) {
            let x = frac - Float64(1 - half + k)
            var w = 0.0
            if (x >= -Float64(half) && x <= Float64(half)) {
                w = sincWeight(x, fc, half, beta)
            }
            table[base + k] = w
            sum += w
            k += 1
        }
        if (sum != 0.0) {
            k = 0
            while (k < taps) {
                table[base + k] = table[base + k] / sum
                k += 1
            }
        }
        p += 1
    }
    table
}

private func sincWeight(x: Float64, fc: Float64, half: Int64, beta: Float64): Float64 {
    let arg = 2.0 * fc * x
    let sinc = if (arg == 0.0) {
        1.0
    } else {
        sin(3.141592653589793 * arg) / (3.141592653589793 * arg)
    }
    let r = x / Float64(half)
    // Kaiser 窗：I0(β√(1−r²)) / I0(β)；β 越大旁瓣越低、主瓣越宽
    let w = besselI0(beta * sqrt(1.0 - r * r)) / besselI0(beta)
    2.0 * fc * sinc * w
}

private func besselI0(x: Float64): Float64 {
    // 级数展开 I0(x) = Σ ((x/2)^k / k!)^2，x ≤ 8 时收敛很快
    var sum = 1.0
    var term = 1.0
    var k: Int64 = 1
    while (k <= 32) {
        term = term * (x / (2.0 * Float64(k))) * (x / (2.0 * Float64(k)))
        sum += term
        if (term < sum * 1e-17) {
            break
        }
        k += 1
    }
    sum
}

private func clampIndex(i: Int64, frames: Int64): Int64 {
    if (i < 0) {
        0
    } else if (i >= frames) {
        frames - 1
    } else {
        i
    }
}

internal func copySamples(samples: Array<Float32>): Array<Float32> {
    let copy = Array<Float32>(samples.size, repeat: 0.0)
    var i: Int64 = 0
    while (i < samples.size) {
        copy[i] = samples[i]
        i += 1
    }
    copy
}
