package audio4cj.codec

import audio4cj.core.*
import audio4cj.pcm.AudioBuffer
import audio4cj.format.Packet
import audio4cj.pcm.reinterpretF32Bytes

/* ============================================================================
 * ALAC 解码器（编码器侧包装）—— v0.3.4
 *
 * 与 FLAC 解码器同构：ALAC 的熵解码/预测解码在 `format/Mp4AlacFormatReader`
 * 内完成（读取器持有解码内核与采样表），本类只把 Packet.data 里的 f32 交错
 * 字节重解释为 `AudioBuffer`，不含任何算法处理。
 * ========================================================================== */

/// ALAC 解码器包装。位深如实报告（16 / 20 / 24 / 32）。
protected class AlacPcmDecoder <: Decoder {
    private let _sampleRate: Int64
    private let _channels: Int64
    private let _bitsPerSample: Int64
    private let _totalFrames: Int64

    public init(sampleRate: Int64, channels: Int64, bitsPerSample: Int64, totalFrames: Int64) {
        this._sampleRate = sampleRate
        this._channels = channels
        this._bitsPerSample = bitsPerSample
        this._totalFrames = totalFrames
    }

    public func decode(packet: Packet): AudioBuffer {
        let samples = reinterpretF32Bytes(packet.data)
        AudioBuffer(this._sampleRate, this._channels, samples)
    }

    public func codecParams(): CodecParameters {
        let p = CodecParameters()
        p.sampleRate = this._sampleRate
        p.channels = this._channels
        p.bitDepth = this._bitsPerSample
        p.totalFrames = this._totalFrames
        p
    }

    public func reset(): Unit {
        ()
    }
}
