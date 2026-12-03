# `audio4cj.pcm` API 参考

> PCM 数据层：统一采样缓冲与位深转换工具。
>
> ```cangjie
> import audio4cj.pcm.*
> ```

## 一、统一 PCM 表示

本库所有解码输出的 PCM 都遵循同一约定：

| 约定 | 值 |
|---|---|
| 样本类型 | **`Float32`** |
| 取值范围 | `[-1.0, 1.0]` |
| 声道布局 | **交错**（interleaved），即 `L R L R ...` |
| 采样率 | **沿用源文件**，不做统一（见 [核心契约 5](../README.md#5-库不统一采样率只统一位深与声道布局)） |

## 二、`AudioBuffer`

一块 f32 交错 PCM 数据（**不可变快照，可跨线程读取**）。

```cangjie
public class AudioBuffer {
    public let sampleRate: Int64
    public let channels: Int64

    public init(sampleRate: Int64, channels: Int64, samples: Array<Float32>)

    public prop samples: Array<Float32>
    public prop sampleCount: Int64
    public prop frameCount: Int64
    public func isEmpty(): Bool
}
```

### 2.1 构造

```cangjie
public init(sampleRate: Int64, channels: Int64, samples: Array<Float32>)
```

| 参数 | 说明 |
|---|---|
| `sampleRate` | 采样率（Hz） |
| `channels` | 声道数 |
| `samples` | **f32 交错**样本数组 |

构造后内部持有传入数组的引用，`samples` 属性返回的是**同一份数据**（未做防御性拷贝）。构造后请勿再修改原数组内容，否则会破坏「不可变快照」的语义。

### 2.2 成员

| 成员 | 类型 | 说明 |
|---|---|---|
| `sampleRate` | `Int64` | 采样率（Hz），源文件实际值 |
| `channels` | `Int64` | 声道数 |
| `samples` | `Array<Float32>`（只读属性） | 交错样本数据 |
| `sampleCount` | `Int64`（只读属性） | **样本总数** = `samples.size` = 帧数 × 声道数 |
| `frameCount` | `Int64`（只读属性） | **帧数**。若 `channels <= 0` 返回 `0`（防御性处理，**不抛异常**） |
| `isEmpty()` | `Bool` | 是否为空缓冲（`samples.size == 0`） |

> ⚠️ 注意区分 `sampleCount` 与 `frameCount`：**立体声下 `sampleCount` 是 `frameCount` 的 2 倍**。

### 2.3 使用示例

```cangjie
import audio4cj.facade.AudioFile

main() {
    try (f = AudioFile.open("./demo.wav")) {
        let buf = f.readAll()
        println("帧数: ${buf.frameCount}，样本数: ${buf.sampleCount}，声道: ${buf.channels}")

        // 按帧遍历（注意跨声道步长）
        let ch = buf.channels
        for (frame in 0..buf.frameCount) {
            let left = buf.samples[frame * ch]
            // ...
        }
    }
}
```

## 三、位深转换

### 3.1 `isSupportedPcmFormat`

```cangjie
public func isSupportedPcmFormat(bitsPerSample: Int64, isFloatFormat: Bool): Bool
```

判断是否为本模块支持的位深 / 格式组合。

| 参数 | 说明 |
|---|---|
| `bitsPerSample` | 位深 |
| `isFloatFormat` | 是否为 IEEE 浮点格式（WAV 的 `wFormatTag == 3`） |

**返回值**：

- `isFloatFormat == true` → 仅 `bitsPerSample == 32` 返回 `true`（WAV `formatTag = 3`，含 extensible 子格式 3）；
- `isFloatFormat == false` 且 `bitsPerSample ∈ {8, 16, 24, 32}` → `true`；
- 其他位深 → `false`（含 **64 位浮点**：本库统一表示是 f32，明确拒绝好过静默降精度）。

> 调用 `pcmToF32` 之前应先用本函数校验，避免得到空结果。

### 3.2 `bytesPerSample`

```cangjie
public func bytesPerSample(bitsPerSample: Int64): Int64
```

计算单个样本占用的字节数，公式为 `(bitsPerSample + 7) / 8`。

| 输入 | 输出 |
|---|---|
| `8` | `1` |
| `16` | `2` |
| `24` | `3` |
| `32` | `4` |

### 3.3 `pcmToF32`

```cangjie
public func pcmToF32(data: Array<UInt8>, bitsPerSample: Int64): Array<Float32>
```

把交错整型 PCM 转换为 f32 交错样本。

| 参数 | 说明 |
|---|---|
| `data` | 原始 PCM 字节流（**小端**） |
| `bitsPerSample` | 位深：`8` / `16` / `24` / `32` |

**返回值**：f32 交错样本数组。位深不受支持时返回空数组。

**归一化规则**（与主流解码器口径一致）：

| 位深 | 数据类型 | 归一化公式 |
|---|---|---|
| 8 | **无符号**（中点 128） | `(v - 128) / 128.0` |
| 16 | 有符号 | `v / 32768.0` |
| 24 | 有符号（紧凑 3 字节） | `v / 8388608.0` |
| 32 | 有符号 | `v / 2147483648.0` |

**行为细节**：

- 字节流长度不足一个完整样本时，**尾部多余字节被忽略**（不报错）；
- 负的满量程（如 `-32768`）映射到 `-1.0`，正的满量程（如 `32767`）映射到**略小于 1.0**（`0.99997...`）——这是业界通行做法；
- **不做声道与采样率变换**。

```cangjie
import audio4cj.pcm.pcmToF32
import audio4cj.pcm.isSupportedPcmFormat

main() {
    let raw: Array<UInt8> = [0x00, 0x80, 0x00, 0x40]   // 16-bit：-32768, 16384
    if (isSupportedPcmFormat(16, false)) {
        let f = pcmToF32(raw, 16)
        println(f[0])   // -1.0
        println(f[1])   // 0.5
    }
}
```

### 3.4 `f32ToPcm`

```cangjie
public func f32ToPcm(samples: Array<Float32>, bitsPerSample: Int64): Array<UInt8>
```

`pcmToF32` 的**逆变换**：把 f32 交错样本写回整型 PCM 字节。归一化与 `pcmToF32`
严格互逆，因此支持「写出 → 读回」的往返验证。取值一律**向零截断**（除数是 2 的幂，
截断即可精确往返），不做四舍五入。

**会钳位，不会回绕。** 超出 `[-1.0, 1.0]` 的输入被夹到量程边界 —— 回绕会把一个轻微
过冲变成刺耳的爆音（正峰变负峰），那是听感上的故障；钳位只是削顶，属可接受的失真。
`NaN` 一律写 `0`，`±Inf` 同样按量程边界处理：这些值不会被直接送入整型转换，
`wavBytes` / `flacBytes` 对浮点输入始终按上述钳位语义输出，不抛标准库溢出异常。

两处**固有的**不可逆（来自整型 PCM 本身，不是实现缺陷）：

| 情形 | 说明 |
|---|---|
| 正满量程 | 只能编到 `32767`，读回是 `32767/32768 ≈ 0.99997` 而非 `1.0`（负端 `-32768` 才能到 `-1.0`） |
| 32 位 | **不保证往返精确** —— f32 只有 24 位有效位，承载不了 int32 |

## 四、字节解析工具

解析二进制格式时使用的小端读取工具。三者在 `data` 越界时都会抛出仓颉内置的越界异常，**调用方需自行保证 `offset` 合法**。

### 4.1 `readUInt8`

```cangjie
public func readUInt8(data: Array<UInt8>, offset: Int64): UInt8
```

读取 1 字节。

### 4.2 `readUInt16LE`

```cangjie
public func readUInt16LE(data: Array<UInt8>, offset: Int64): UInt16
```

读取 2 字节**无符号小端**。

### 4.3 `readUInt32LE`

```cangjie
public func readUInt32LE(data: Array<UInt8>, offset: Int64): UInt32
```

读取 4 字节**无符号小端**。

### 4.4 关于有符号读取

`signed` 版本（`readInt16LE` / `readInt24LE` / `readInt32LE`）是**包内私有实现**，不对外暴露。若需自行解析有符号 PCM，注意仓颉的数值转换**默认带溢出检查**：

```cangjie
// ❌ 错误：当原始值 > 32767 时会抛 OverflowException
let v = Int16(readUInt16LE(data, 0))

// ✅ 正确：先加宽再手动做符号扩展
let raw = Int32(readUInt16LE(data, 0))
let v = if (raw > 32767) { raw - 65536 } else { raw }
```

`pcmToF32` 内部已按此方式处理，直接调用它即可，无需自己实现。

## 五、WAV 打包

```cangjie
public func wavBytes(buffer: AudioBuffer, bitsPerSample!: Int64 = 16, floatFormat!: Bool = false): Array<UInt8>
```

把一个音频缓冲打包成**内存中的 WAV**（PCM 整型或 IEEE 浮点）。这是本库的「写出方向」：

| 用途 | 说明 |
|---|---|
| 转存 | 把 FLAC 等解码结果落成 WAV |
| 播放 | 交给只接受 WAV 的播放接口（如 Windows `PlaySound`，见 `examples/windows_playback/`） |
| 自验证 | 写出的字节交回本库自己的 WAV 读取器，构成往返测试 |

| 参数 | 说明 |
|---|---|
| `buffer` | 采样率与声道数取自它；**打包本身不做重采样与声道变换**（需要统一采样率/声道时显式调用 `resample` / `remixChannels`，见第七节） |
| `bitsPerSample` | 整型 8 / 16 / 24 / 32，缺省 **16**（最通用的交换格式；交给系统播放时比 32 位浮点更少踩驱动差异） |
| `floatFormat` | 为 `true` 时写出 **32 位 IEEE 浮点** WAV（`wFormatTag = 3`，样本按位写出、不做数值量化），此时 `bitsPerSample` 只能是 32；缺省 `false` |

**抛出**：`Audio4CjException` —— 位深不受支持、声道数非正、数据区超过 WAV 的 32 位长度上限（约 4 GiB；长音频请用第八节的 `WavStreamWriter` + `rf64: true`）。

> 只产出字节、不写文件：写文件只多一行 `std.fs`，而"拿到字节"能被更多场景复用
> （内存播放、网络发送、二次加工）。产物落到哪里应由使用者决定。

```cangjie
try (f = AudioFile.open("./song.flac")) {
    let wav = wavBytes(f.readAll())        // 缺省 16 位
    File.writeTo("song.wav", wav)
}
```

## 六、PCM 分析工具（v0.2.0 新增）

纯 PCM 上层统计：峰值 / RMS / dBFS / LUFS / 波形峰值包络。全部为**纯函数**（无状态、可并发调用），
空输入返回 0 值标量或空数组，**绝不抛异常**（统计空数据不是错误）。

### 6.1 `PcmStats` 与 `analyzeBuffer`

```cangjie
public class PcmStats {
    public let peak: Float64       // 峰值绝对值，[0.0, 1.0]
    public let rms: Float64        // RMS 电平
    public let peakDbfs: Float64   // 20*log10(peak)
    public let rmsDbfs: Float64    // 20*log10(rms)
    public let lufs: Float64       // 近似综合响度（简化口径，见下）
    public let sampleCount: Int64  // 样本总数（含全部声道）

    public static func empty(): PcmStats  // 全零统计快照（peak/rms = 0，dBFS/LUFS = -200）
}

public func analyzeBuffer(buf: AudioBuffer): PcmStats
public func analyzeSamples(samples: Array<Float32>, channels: Int64): PcmStats
```

| 字段 | 口径 |
|---|---|
| `peakDbfs` / `rmsDbfs` | dBFS 以满幅正弦（峰值 1.0）为 0 dB 参照；全零缓冲钳为 **-200.0**（避免负无穷不可序列化） |
| `lufs` | **未加权简化**：`-0.691 + 10*log10(通道平均能量)`，按**帧数**归一（立体声与等电平单声道读数一致）。K 加权滤波（完整 ITU-R BS.1770）不在范围内 —— **广播级计量请外接专业库**，此值适合波形概览与相对比较 |
| 非有限样本 | 统计前先规整：**NaN → 0**、**±Inf → ±1.0**（0 dBFS）。否则 `peak`/`sumSq` 累计会被污染，`peakDbfs`/`rmsDbfs`/`lufs` 全变 NaN。**有限**值不被钳位（浮点文件可以 >1.0，从而得到正的 dBFS 过载读数） |

```cangjie
import audio4cj.pcm.*

try (f = AudioFile.open("./song.flac")) {
    let st = analyzeBuffer(f.readAll())
    println("峰值 ${st.peakDbfs} dBFS，响度约 ${st.lufs} LUFS")
}
```

### 6.2 `peakEnvelope`

```cangjie
public func peakEnvelope(buf: AudioBuffer, bins: Int64): Array<Float32>
```

波形峰值包络，面向 **UI 波形绘制**：把整个缓冲按帧均分为 `bins` 桶，每桶取所有声道样本的最大绝对值（[0.0, 1.0]）。
帧数不足 `bins` 时点数自动缩到帧数；`bins <= 0` 或空缓冲返回空数组。

```cangjie
let env = peakEnvelope(buf, 200)   // 进度条宽度 200px → 200 个包络点
```

## 七、重采样与声道变换（v0.3.4 新增）

解码得到的采样率与声道数随容器而定，本库**不做隐式转换**（`wavBytes` / `flacBytes` 都原样保留）。
需要统一时用下面两个显式纯函数；它们都无状态、可并发调用，输入缓冲不被修改。

### 7.1 重采样 `resample`

```cangjie
public enum ResampleQuality {
    | Fast
    | Balanced
    | Best
}

public func resample(buffer: AudioBuffer, targetSampleRate: Int64, quality!: ResampleQuality = ResampleQuality.Balanced): AudioBuffer
```

Kaiser 窗加窗 sinc（β = 8），每相位 256 个相位、抽头数 2 × 半宽：

| 质量档 | 半宽 | 每目标样本抽头 | 典型用途 |
|---|---|---|---|
| `Fast` | 8 | 16 | 预览、语音 |
| `Balanced`（缺省） | 24 | 48 | 通用转存 |
| `Best` | 64 | 128 | 离线母带 |

- 系数逐相位归一化（直流不漂移）；低通截止取 `0.45 × min(1, 输出率/输入率)`，下采样不会混叠。
- 输出帧数 = `ceil(源帧数 × 输出率 / 源率)`；目标率等于源率时返回**逐位拷贝**（不重采样）。
- 代价参考：4800 帧立体声 `Balanced` 约 3 ms（SDK 1.2.0，单线程）。
- **抛出**：`Audio4CjException` —— 目标采样率 ≤ 0。

### 7.2 声道变换 `remixChannels` / `remixFromVorbisOrder`

```cangjie
public func remixChannels(buffer: AudioBuffer, targetChannels: Int64): AudioBuffer
public func remixFromVorbisOrder(buffer: AudioBuffer): AudioBuffer
```

`remixChannels` 的规则（文档化，不随版本悄悄变）：

| 变换 | 规则 |
|---|---|
| N → 1 | 非 LFE 声道等权平均 |
| N → 2 | FL、FR 增益 1；C 0.707；环绕 0.707，按左/右交替分配；LFE 丢弃 |
| N → 2 防削顶 | 整体再乘 `1 / (1 + 0.707 + 0.707 × 环绕数)` |
| 1 → N | 复制到所有声道 |
| 2 → N | 左→奇数位、右→偶数位 |
| 其他 | 抛 `Audio4CjException` |

`remixFromVorbisOrder` 处理的是**声道顺序约定**而非混音：Vorbis 的 6 声道序是
`[FL, FC, FR, RL, RR, LFE]`、WAV 是 `[FL, FR, FC, LFE, BL, BR]`；3 声道 Vorbis 是
`[FL, FC, FR]`、WAV 是 `[FL, FR, FC]`。本库解码一律**原样输出 Vorbis 序**（不做隐式重排），
需要交给按 WAV 序解释的消费者时显式调用它。

```cangjie
import audio4cj.pcm.AudioBuffer
import audio4cj.pcm.resample
import audio4cj.pcm.remixChannels
import audio4cj.pcm.remixFromVorbisOrder
import audio4cj.pcm.wavBytes

main() {
    let pcm: AudioBuffer = /* 解码 6 声道 Vorbis 的结果 */
    let stereo = remixChannels(remixFromVorbisOrder(pcm), 2)   // 先换成 WAV 序，再下混立体声
    let cd = resample(stereo, 44100)                            // 48 kHz → 44.1 kHz
    File.writeTo(Path("./cd.wav"), wavBytes(cd))
}
```

## 八、流式写出（`WavStreamWriter`，v0.3.4 新增）

`wavBytes` 要求整段 PCM 先驻留内存，且 WAV 的 32 位长度字段把单文件卡在约 4 GiB。
`WavStreamWriter` 边写边落盘，并可用 RF64（`ds64` 块，64 位长度）承载更大的数据：

```cangjie
public class WavStreamWriter {
    public init(path: String, sampleRate: Int64, channels: Int64,
                bitsPerSample!: Int64 = 16, floatFormat!: Bool = false, rf64!: Bool = false)
    public func write(buffer: AudioBuffer): Int64      // 返回本次写出的帧数
    public func finalize(): Bool                       // 回填头部并关闭；幂等
    public func abort(): Unit                          // 关闭并删除半成品
    public prop framesWritten: Int64
    public prop dataBytes: Int64
}
```

约定：

- 打开时写**占位头**，`finalize()` 回填真实长度；忘记 `finalize` 的文件头长度是 0。
- 所有块的采样率与声道数必须与打开时一致（WAV 的 `fmt` 块只写一次），否则抛 `Audio4CjException`。
- `rf64: false`（默认）下数据超过 32 位长度上限时 `write` **抛异常**并提示改用 `rf64: true`，不静默写出损坏文件。
- RF64 文件本库也能读回：`WavFormatReader` 支持 `RF64` + `ds64`，`info().totalFrames` 取 `ds64` 的 sampleCount。
- 门面便捷入口：`AudioFile.openRecorder(path, sampleRate, channels, bitsPerSample!, floatFormat!, rf64!)`。

```cangjie
let rec = AudioFile.openRecorder("long.wav", 48000, 2, bitsPerSample: 24, rf64: true)
while (let Some(chunk) <- stream.next()) {
    rec.write(chunk)
}
rec.finalize()
```

## 九、完整示例：手工构造 PCM 并转换

```cangjie
import audio4cj.pcm.AudioBuffer
import audio4cj.pcm.pcmToF32

main() {
    // 16-bit 立体声，两帧：L0 R0 L1 R1
    let raw: Array<UInt8> = [
        0x00, 0x80,     // L0 = -32768 → -1.0
        0x00, 0x40,     // R0 =  16384 →  0.5
        0xFF, 0x7F,     // L1 =  32767 →  0.99997...
        0x00, 0x00      // R1 =      0 →  0.0
    ]

    let samples = pcmToF32(raw, 16)
    let buf = AudioBuffer(44100, 2, samples)

    println("帧数: ${buf.frameCount}")        // 2
    println("样本数: ${buf.sampleCount}")     // 4
    println("L0: ${buf.samples[0]}")          // -1.0
    println("R0: ${buf.samples[1]}")          // 0.5
}
```
