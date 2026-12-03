/*
 * Copyright (c) 2026. Licensed under the Apache License, Version 2.0.
 *
 * 流式 FLAC 编码：把长音频分块喂进来、分块吐出字节，内存占用与音频总长无关。
 *
 * 与 flacBytes 的区别只在「文件头里的总样本数」：流式编码时总长尚未可知，
 * STREAMINFO 的 36 位总样本数写 0（规范允许，表示未知），解码器按实际帧
 * 解到流结束为止。其余编码口径（16/24 位、定长 4096 帧分帧、子帧择优、
 * MD5 置 0）与 flacBytes 完全一致，同一段 PCM 用两种方式编码得到的帧内容
 * 逐字节相同。
 */

package audio4cj.encode

import audio4cj.core.Audio4CjException
import audio4cj.pcm.AudioBuffer
import std.collection.ArrayList

/// 流式 FLAC 编码器：`encode` 喂入音频块、返回可直接写出的字节；`finish` 收尾。
///
/// 用法：
/// ```cangjie
/// let enc = FlacStreamEncoder(sampleRate, channels, bitsPerSample: 24)
/// try (s = AudioFile.open("./song.flac")) {
///     while (let Some(chunk) <- s.stream().next()) {
///         out.write(enc.encode(chunk))
///     }
/// }
/// out.write(enc.finish())
/// ```
///
/// 边界：
/// - `sampleRate` 须能用 FLAC 帧头编码；`channels` 1..8；`bitsPerSample` 16 / 24
/// - `encode` 传入的块必须与构造时的采样率/声道数一致，否则抛 `Audio4CjException`
/// - `finish` 之后不能再 `encode`；重复 `finish` 返回空数组
public class FlacStreamEncoder {
    private let _sampleRate: Int64
    private let _channels: Int64
    private let _bitsPerSample: Int64
    private let _declaredFrames: Int64
    private let _bits: Int32
    private let _scale: Float64
    private let _posMax: Float64
    private let _negMax: Float64
    private var _pending: ArrayList<Float32> = ArrayList<Float32>()
    private var _frameIndex: Int64 = 0
    /// 已真正编码进 FLAC 帧的样本帧数（不含仍在 pending 缓冲里的样本）。
    private var _encodedFrames: Int64 = 0
    private var _headerWritten: Bool = false
    private var _finished: Bool = false

    public init(sampleRate: Int64, channels: Int64, bitsPerSample!: Int64 = 16, totalFrames!: Int64 = 0) {
        if (bitsPerSample != 16 && bitsPerSample != 24) {
            throw Audio4CjException("FlacStreamEncoder: 目前仅支持 16 / 24 位编码（收到 ${bitsPerSample}）")
        }
        if (channels < 1 || channels > 8) {
            throw Audio4CjException("FlacStreamEncoder: 声道数 ${channels} 超出 FLAC 支持范围（1..8）")
        }
        if (sampleRate <= 0) {
            throw Audio4CjException("FlacStreamEncoder: 采样率须为正数，实际为 ${sampleRate}")
        }
        if (totalFrames < 0) {
            throw Audio4CjException("FlacStreamEncoder: 总帧数不能为负（${totalFrames}）")
        }
        // 采样率编码表在构造时先校验一次，避免第 4096 帧才报错、已写出部分字节
        let (_, _, _) = sampleRateCode(sampleRate)
        this._sampleRate = sampleRate
        this._channels = channels
        this._bitsPerSample = bitsPerSample
        this._declaredFrames = totalFrames
        this._bits = Int32(bitsPerSample)
        this._scale = Float64(Int64(1) << (bitsPerSample - 1))
        this._posMax = this._scale - 1.0
        this._negMax = -this._scale
    }

    /// 采样率（构造时固定）。
    public prop sampleRate: Int64 {
        get() {
            _sampleRate
        }
    }

    /// 声道数（构造时固定）。
    public prop channels: Int64 {
        get() {
            _channels
        }
    }

    /// 位深（16 / 24）。
    public prop bitsPerSample: Int64 {
        get() {
            _bitsPerSample
        }
    }

    /// 已产出的音频帧数（不含仍在内部缓冲、不足一帧的样本）。
    public prop framesWritten: Int64 {
        get() {
            _encodedFrames
        }
    }

    /// 喂入一块音频，返回本次可写出的 FLAC 字节（首帧会带文件头）。
    ///
    /// 返回的字节可以立刻落盘/发网络；不足一个 4096 帧块的样本留在内部，
    /// 因此峰值内存约为 `4096 × channels × 4` 字节加上本次输入块。
    public func encode(buffer: AudioBuffer): Array<Byte> {
        if (_finished) {
            throw Audio4CjException("FlacStreamEncoder: finish() 之后不能再 encode")
        }
        if (buffer.sampleRate != _sampleRate) {
            throw Audio4CjException(
                "FlacStreamEncoder: 采样率不一致（构造 ${_sampleRate} Hz，收到 ${buffer.sampleRate} Hz）")
        }
        if (buffer.channels != _channels) {
            throw Audio4CjException("FlacStreamEncoder: 声道数不一致（构造 ${_channels}，收到 ${buffer.channels}）")
        }
        for (v in buffer.samples) {
            _pending.add(v)
        }

        let out = ArrayList<Byte>()
        if (!_headerWritten) {
            // 总样本数未知 → 写 0；min 块大小按 16 声明（规范允许最后一帧更短）
            for (b in buildStreamInfo(_sampleRate, _channels, _declaredFrames, 16, FLAC_BLOCK_FRAMES, _bitsPerSample)) {
                out.add(b)
            }
            _headerWritten = true
        }

        let blockSamples = FLAC_BLOCK_FRAMES * _channels
        while (_pending.size >= blockSamples) {
            let ints = convertBlock(0, FLAC_BLOCK_FRAMES)
            appendFrame(out, ints, FLAC_BLOCK_FRAMES)
            // ArrayList 没有「按索引删除区间」，这里用重建的方式丢弃已消费的样本
            let keep = ArrayList<Float32>()
            var i = blockSamples
            while (i < _pending.size) {
                keep.add(_pending[i])
                i += 1
            }
            _pending = keep
        }
        return out.toArray()
    }

    /// 收尾：把缓冲里的残余样本编成最后一帧（可能不足 4096 帧）。
    public func finish(): Array<Byte> {
        if (_finished) {
            return Array<Byte>(0, repeat: 0)
        }
        _finished = true
        let out = ArrayList<Byte>()
        if (!_headerWritten) {
            for (b in buildStreamInfo(_sampleRate, _channels, _declaredFrames, 16, FLAC_BLOCK_FRAMES, _bitsPerSample)) {
                out.add(b)
            }
            _headerWritten = true
        }
        let framesInBlock = _pending.size / _channels
        if (framesInBlock > 0) {
            let ints = convertBlock(0, framesInBlock)
            appendFrame(out, ints, framesInBlock)
        }
        _pending = ArrayList<Float32>()
        return out.toArray()
    }

    private func convertBlock(startFrame: Int64, frames: Int64): Array<Int64> {
        let ints = Array<Int64>(frames * _channels, repeat: 0)
        var i: Int64 = 0
        while (i < frames * _channels) {
            var v = Float64(_pending[startFrame * _channels + i]) * _scale
            // 与 flacBytes 同口径：NaN 按静音、超界按边界钳位（不抛标准库异常）
            if (v != v) {
                v = 0.0
            }
            if (v > _posMax) {
                v = _posMax
            }
            if (v < _negMax) {
                v = _negMax
            }
            ints[i] = Int64(v)
            i += 1
        }
        ints
    }

    private func appendFrame(out: ArrayList<Byte>, ints: Array<Int64>, framesInBlock: Int64): Unit {
        let blocks = ArrayList<Array<Int64>>()
        for (ch in 0.._channels) {
            var block = Array<Int64>(framesInBlock, repeat: 0)
            for (fr in 0..framesInBlock) {
                block[fr] = ints[fr * _channels + ch]
            }
            blocks.add(block)
        }
        var spec = FrameSpec()
        spec.blocks = blocks.toArray()
        spec.framesInBlock = framesInBlock
        spec.bits = _bits
        spec.channels = _channels
        spec.sampleRate = _sampleRate
        spec.frameIndex = _frameIndex
        _encodedFrames += framesInBlock
        for (b in encodeFrame(spec)) {
            out.add(b)
        }
        _frameIndex += 1
    }
}
