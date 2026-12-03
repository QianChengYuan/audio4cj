# `audio4cj.encode` —— FLAC 编码（v0.1.5 新增）

把 `audio4cj.pcm.AudioBuffer`（f32 交错 PCM）编码为**完整 FLAC 文件映像**。
纯仓颉实现，零 C 依赖；无损性经双重验证（自解码 roundtrip 逐样本零误差 +
ffmpeg 交叉解码 MD5 与原 WAV 一致）。

## flacBytes

```cangjie
import audio4cj.encode.flacBytes

public func flacBytes(buffer: AudioBuffer, bitsPerSample!: Int64 = 16): Array<Byte>
```

- 输入：`AudioBuffer`（f32 交错，[-1.0, 1.0]，采样率/声道数取自 buffer）
- 输出：完整 FLAC 文件映像（`fLaC` 头 + STREAMINFO + 逐帧），可直接写盘
- `bitsPerSample`：支持 **16 / 24**（s16 / s24 口径，与 `wavBytes` 的缩放一致：
  v × 2^(bits−1)，向零截断 + 钳位），其余值抛 `Audio4CjException`；
  声道数超出 1..8 同样抛出

### 编码策略

| 项 | 行为 |
|---|---|
| 分帧 | 定长 4096 帧，尾帧允许更短（STREAMINFO 的 min/max 块大小按实际值声明） |
| 子帧类型 | 每声道块自动择优：constant / verbatim / fixed 预测阶 0..4 |
| 立体声去相关 | 逐帧在「独立声道 / left-side(8) / right-side(9) / mid-side(10)」中选估计位宽最小者（侧声道多 1 位）；解码侧无需任何改动 |
| 残差 | 单分区（分区阶 0）Rice 编码，k 参数按最小位长遍历 0..14 |
| CRC | 帧头 CRC-8 / 帧 CRC-16，与解码侧同源（format 包 `crc8Of` / `crc16Of`） |
| MD5 | STREAMINFO 内置 0（规范允许，表示未计算） |

### 已知边界

- 压缩率略低于 libFLAC（只用 fixed 预测（阶 0..4），没有 LPC；立体声联合编码
  只做逐帧去相关选择，不做 libFLAC 的「每帧再比一次 verbatim/constant 的全局最优」之外的搜索）
- 非 16/24 位深不支持（8/20/32 位抛 `Audio4CjException`）
- 非实时：逐位写入有优化空间
- 不做重采样：采样率直接透传

### 用法示例

```cangjie
import audio4cj.encode.flacBytes
import std.fs.*

try (f = AudioFile.open("in.wav")) {
    let buf = f.readAll()
    File.writeTo(Path("./out.flac"), flacBytes(buf, bitsPerSample: 16))
    // 24 位：flacBytes(buf, bitsPerSample: 24)
}
```

## FlacStreamEncoder（v0.3.4 新增）

分段编码：内存占用与音频总长无关，适合把长音频（整轨、录音）边解码边落盘。

`cangjie
import audio4cj.encode.FlacStreamEncoder

public class FlacStreamEncoder {
    public init(sampleRate: Int64, channels: Int64, bitsPerSample!: Int64 = 16, totalFrames!: Int64 = 0)
    public func encode(buffer: AudioBuffer): Array<Byte>
    public func finish(): Array<Byte>
    public prop framesWritten: Int64
}
`

| 项 | 行为 |
|---|---|
| 输出 | ncode 返回「本次可以立刻写出的字节」（首帧带 LaC + STREAMINFO），inish 返回尾块 |
| 分帧 | 内部攒满 4096 帧就编一帧；不足的样本留到下次，最大缓冲约 4096 × channels × 4 字节 |
| 总样本数 | 默认未知（STREAMINFO 写 0）；若调用方已知总长，传 	otalFrames 可让 ffprobe/播放器报出正确时长 |
| 一致性 | 同一段 PCM 用 lacBytes 与 FlacStreamEncoder 编码，帧内容逐字节相同 |
| 状态机 | inish 后不能再 ncode（抛 Audio4CjException）；重复 inish 返回空数组 |
| 参数校验 | 采样率/声道数与构造时不一致、位深非 16/24、声道数超出 1..8 均抛 Audio4CjException |

分块的大小不必是 4096 的倍数，任意切块都会被正确拼接：

`cangjie
import audio4cj.encode.FlacStreamEncoder
import audio4cj.facade.AudioFile
import std.fs.*

let out = ArrayList<Byte>()
try (f = AudioFile.open("in.flac")) {
    let enc = FlacStreamEncoder(f.info().sampleRate, f.info().channels, totalFrames: f.info().totalFrames)
    var s = f.stream()
    while (let Some(buf) <- s.next()) {
        for (b in enc.encode(buf)) {
            out.add(b)
        }
    }
}
for (b in enc.finish()) {
    out.add(b)
}
File.writeTo(Path("./out.flac"), out.toArray())
`

> 与 lacBytes 的选择：短音频（一次拿得到完整 AudioBuffer）直接用 lacBytes 更简单；
> 长音频或不希望整体驻留内存时用 FlacStreamEncoder。