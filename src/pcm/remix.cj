/*
 * Copyright (c) 2026. Licensed under the Apache License, Version 2.0.
 *
 * 声道变换（混音）：把多声道 PCM 下混为单声道/立体声，或把单声道/立体声
 * 上混到多声道。本库解码后只保留 `channels` 数字、不携带声道布局，因此这里
 * 采用 WAV/AVI 顺序的通行约定，并把每个容器的假设写在文档里：
 *
 *   1ch: [M]
 *   2ch: [FL, FR]
 *   3ch: [FL, FR, FC]
 *   4ch: [FL, FR, BL, BR]
 *   5ch: [FL, FR, FC, BL, BR]
 *   6ch: [FL, FR, FC, LFE, BL, BR]
 *   8ch: [FL, FR, FC, LFE, BL, BR, SL, SR]
 *
 * 注意：Vorbis 6 声道的解复用顺序是 [FL, FC, FR, RL, RR, LFE]（与 WAV 不同），
 * 从 .ogg 解出的 6 声道若要做混音，应先按容器顺序重排，或者直接用这里提供的
 * `remixFromVorbisOrder`。本函数只做声道数变换，不做声道重排。
 */

package audio4cj.pcm

import audio4cj.core.Audio4CjException

/// 把 `buffer` 的声道数变换为 `targetChannels`。
///
/// - 下混到 1 声道：非 LFE 声道等权平均；下混到 2 声道：ITU 风格系数
///   （前左/前右 1.0，中置 0.707，后/侧环绕 0.707，LFE 丢弃），再整体缩放
///   避免过载（增益 = 1 / (1 + 0.707 × 参与下混的额外声道数)）
/// - 上混到更多声道：单声道复制到 FL/FR（其余置 0），立体声前左/前右直通
///   （其余置 0，不做杜比定向逻辑之类的推断）
/// - 声道数不变时返回一份拷贝
/// - 目标声道数不在 1..8 → `Audio4CjException`
public func remixChannels(buffer: AudioBuffer, targetChannels: Int64): AudioBuffer {
    if (targetChannels < 1 || targetChannels > 8) {
        throw Audio4CjException("remixChannels: 目标声道数 ${targetChannels} 超出支持范围（1..8）")
    }
    // AudioBuffer.samples 每次访问都会 clone 整块；这里只取一次
    let srcSamples = buffer.samples
    let src = buffer.channels
    let frames = buffer.frameCount
    if (src < 1 || src > 8) {
        throw Audio4CjException("remixChannels: 源声道数 ${src} 超出支持范围（1..8）")
    }
    if (src == targetChannels) {
        return AudioBuffer(buffer.sampleRate, src, copySamples(buffer.samples))
    }
    let out = Array<Float32>(frames * targetChannels, repeat: 0.0)

    if (targetChannels == 1) {
        // 下混到单声道：所有非 LFE 声道等权平均
        let lfeIndex = lfeChannelIndex(src)
        var count: Int64 = 0
        var ch: Int64 = 0
        while (ch < src) {
            if (ch != lfeIndex) {
                count += 1
            }
            ch += 1
        }
        if (count < 1) {
            count = 1
        }
        var f: Int64 = 0
        while (f < frames) {
            var acc = 0.0
            ch = 0
            while (ch < src) {
                if (ch != lfeIndex) {
                    acc += Float64(srcSamples[f * src + ch])
                }
                ch += 1
            }
            out[f] = Float32(acc / Float64(count))
            f += 1
        }
        return AudioBuffer(buffer.sampleRate, 1, out)
    }

    if (targetChannels == 2 && src > 2) {
        // 下混到立体声：前左/前右 1.0，中置与环绕 0.707，LFE 丢弃。
        // 布局按本文件头部的表：4ch 是 [FL,FR,BL,BR]，没有中置；
        // 6/7/8ch 的 LFE 在索引 3，环绕从索引 4 开始（7ch 的 4/5/6 都是环绕）。
        let lfeIndex = lfeChannelIndex(src)
        let hasCenter = src == 3 || src == 5 || src >= 6
        var gain = 1.0
        if (hasCenter) {
            gain += 0.707
        }
        let firstSurround = if (hasCenter) {
            if (lfeIndex >= 0) { 4 } else { 3 }
        } else {
            2
        }
        let surroundCount = src - firstSurround
        gain += 0.707 * Float64(surroundCount)
        let scale = 1.0 / gain
        var f: Int64 = 0
        while (f < frames) {
            var l = Float64(srcSamples[f * src])
            var r = Float64(srcSamples[f * src + 1])
            if (hasCenter) {
                let c = Float64(srcSamples[f * src + 2])
                l += 0.707 * c
                r += 0.707 * c
            }
            // 环绕声道按出现顺序交替进左/右（跳过 LFE）
            var surroundIndex: Int64 = 0
            var ch = firstSurround
            while (ch < src) {
                if (ch != lfeIndex) {
                    if (surroundIndex % 2 == 0) {
                        l += 0.707 * Float64(srcSamples[f * src + ch])
                    } else {
                        r += 0.707 * Float64(srcSamples[f * src + ch])
                    }
                    surroundIndex += 1
                }
                ch += 1
            }
            out[f * 2] = Float32(l * scale)
            out[f * 2 + 1] = Float32(r * scale)
            f += 1
        }
        return AudioBuffer(buffer.sampleRate, 2, out)
    }

    if (targetChannels == 2 && src == 1) {
        var f: Int64 = 0
        while (f < frames) {
            let v = srcSamples[f]
            out[f * 2] = v
            out[f * 2 + 1] = v
            f += 1
        }
        return AudioBuffer(buffer.sampleRate, 2, out)
    }

    if (src == 1) {
        // 单声道上混：复制到前左/前右，其余声道静音
        var f: Int64 = 0
        while (f < frames) {
            let v = srcSamples[f]
            out[f * targetChannels] = v
            if (targetChannels >= 2) {
                out[f * targetChannels + 1] = v
            }
            f += 1
        }
        return AudioBuffer(buffer.sampleRate, targetChannels, out)
    }

    if (src == 2) {
        // 立体声上混：FL/FR 直通，中置/LFE/环绕静音
        var f: Int64 = 0
        while (f < frames) {
            out[f * targetChannels] = srcSamples[f * 2]
            out[f * targetChannels + 1] = srcSamples[f * 2 + 1]
            f += 1
        }
        return AudioBuffer(buffer.sampleRate, targetChannels, out)
    }

    throw Audio4CjException("remixChannels: 暂不支持 ${src} 声道到 ${targetChannels} 声道的变换（支持 1↔N、2↔N、N→1、N→2）")
}

/// 从 Vorbis 解复用顺序重排到 WAV 顺序（目前只用于 6 声道）。
///
/// Vorbis 6ch 顺序为 `[FL, FC, FR, RL, RR, LFE]`，WAV 6ch 顺序为
/// `[FL, FR, FC, LFE, BL, BR]`。本库解码 .ogg 时保留 Vorbis 顺序，
/// 要与其它按 WAV 顺序处理的下游拼接前应先调用本函数。
public func remixFromVorbisOrder(buffer: AudioBuffer): AudioBuffer {
    let ch = buffer.channels
    if (ch == 2) {
        return AudioBuffer(buffer.sampleRate, ch, copySamples(buffer.samples))
    }
    if (ch != 3 && ch != 4 && ch != 6) {
        throw Audio4CjException("remixFromVorbisOrder: 仅支持 2 / 3 / 4 / 6 声道（收到 ${ch}）")
    }
    // 3ch: [FL, FC, FR] → [FL, FR, FC]；4ch: [FL, FR, RL, RR] 保持；6ch 见文档
    let map: Array<Int64> = if (ch == 3) {
        [0, 2, 1]
    } else if (ch == 4) {
        [0, 1, 2, 3]
    } else {
        [0, 2, 1, 5, 3, 4]
    }
    let frames = buffer.frameCount
    let srcSamples = buffer.samples
    let out = Array<Float32>(frames * ch, repeat: 0.0)
    var f: Int64 = 0
    while (f < frames) {
        var dst: Int64 = 0
        while (dst < ch) {
            out[f * ch + dst] = srcSamples[f * ch + map[dst]]
            dst += 1
        }
        f += 1
    }
    AudioBuffer(buffer.sampleRate, ch, out)
}

/// LFE 声道的下标（按 WAV 顺序约定）；没有 LFE 时返回 -1。
private func lfeChannelIndex(channels: Int64): Int64 {
    // 6.1/7.1 与 5.1 一样把 LFE 放在第 4 个声道（索引 3）；4ch 无 LFE。
    if (channels >= 6) {
        3
    } else {
        -1
    }
}

/// 环绕声道个数（WAV 顺序约定）：4ch 有 2 个、5ch 有 2 个、6ch 有 2 个、8ch 有 4 个。
private func surroundChannelCount(channels: Int64): Int64 {
    // 与 remixChannels 的下混分支保持一致：4ch 的 2 个后置、5ch 的 2 个环绕、
    // 6ch 的 2 个环绕、7ch 的 3 个、8ch 的 4 个。
    if (channels == 4) {
        2
    } else if (channels == 5) {
        2
    } else if (channels == 6) {
        2
    } else if (channels == 7) {
        3
    } else if (channels >= 8) {
        4
    } else {
        0
    }
}


