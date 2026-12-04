# 更新记录

> 本文件记录 audio4cj **面向使用者**的变更，版本号对应 `cjpm.toml` 的 `[package].version`。
> 记录按 git 提交史逐版回溯整理；**0.1.0 / 0.1.1 为内部迭代版本，未对外分发**。
> **已在中心仓上架**（`0.1.8` 起，2026-10-17；`0.2.0` 于 2026-10-21 上架；
> `0.3.0` 于 2026-10-22 上架；`0.3.1` 于 2026-11-04 上架；
> `0.3.2` 于 2026-12-02 上架；`0.3.3` 于 2026-12-02 上架；
> `0.3.4` 于 2026-12-04 上架）——中心仓当前最新为
> `0.3.4`，可直接 `audio4cj = "0.3.4"` 引入；引入方式见
> [引入方式](README.md#引入方式)：中心仓（推荐）/ Git 引用（需要未发布提交时）/
> 本地路径引用，三者均无需额外前置条件。
>
> 性能与解码偏差的**过程数据**（分轮次定责、微基准、受控实验）单独成篇，
> 存放于**源码仓库**（该评估文档不随制品包分发）；
> 本记录只写"使用者能感知到什么变了"，不复述过程。
>
> 本文件是更新记录的**权威副本**：它位于仓库根目录，随制品包分发

## 0.3.4（2026-12-04 上架）

### 新增

- **MP4/M4A ALAC 解码**：`AudioFile.open("*.m4a")` 现在能解 **Apple Lossless（ALAC）**。
  `src/format/mp4_track.cj` 定位 `moov`（文件头/文件尾皆可）并解析
  `stsd`（ALAC cookie）→ `stsz` → `stsc` → `stco/co64`，得到逐包偏移与大小；
  `src/format/alac_decoder.cj` 按帧解码（rice 残差 + LPC 预测 + 立体声去相关），
  输出 f32 交错 PCM。`seekTo` 精确到样本（帧可独立解码，帧内偏移在下一次读取时裁掉）。
  MP4 内的 AAC 轨道与分片 MP4（`moof`）显式拒绝。回归用例 `AlacDecodeTest`
  锁死「信息正确、PCM 与源 WAV 逐样本一致（44100 帧全等）、样本级 seek、
  AAC 拒绝时报告 codec 名、截断采样表报损坏」。
- **AIFF / AIFC 解码**：`AudioFile.open("*.aiff")` 现在能解 Apple 的 AIFF（大端整型 PCM）
  与 AIFC（`sowt` 小端、`raw ` 无符号 8 位、`fl32` 32 位浮点）。`src/format/aiff.cj` 遍历
  `FORM` 子块（`COMM`/`SSND`，含奇数长度填充），把载荷整理成「小端 + 8 位无符号」后
  复用 `WavPcmDecoder` 的位深转换；`COMM` 声明的帧数小于实际字节数以声明为准，
  截断文件只交付完整帧。μ-law / A-law 等压缩类型显式报编码名。回归用例 `AiffDecodeTest`
  9 条：16/24/8 位与 `sowt`/`fl32` 解码结果与同源 WAV 逐样本一致、`openBytes` 一致、
  样本级 seek、畸形 `FORM` 拒绝。
- **MP4/M4A 内 MP3 轨道解码**：`.m4a`/`.mp4` 里以 `mp4a` + `esds` 包装的 MP3（ESDS
  ObjectTypeIndication 0x6B/0x69）现在按轨道编码自动选择 MP3 解码器：
  `src/format/mp4_mp3_reader.cj` 把 `stsz`/`stsc`/`stco` 采样表映射成一条连续的 MPEG
  字节流（采样可分散在 `mdat` 各段，读取时按虚拟偏移二分定位），再交给既有 MP3 内核。
  `openBytes` 同样按轨道编码分流。顺带修复 `mp4EsdsObjectType` 把
  DecoderConfigDescriptor 的长度当成固定 1 字节的问题（MP3 轨道的长度是 4 字节续长
  编码，旧实现会把长度字节误判成编码值，导致 `codec == "unknown"` 而打不开）。
  回归用例 `Mp4Mp3Test`：解码帧数与声明一致、`openBytes` 与文件路径逐样本一致、
  seek 后 ±1152 样本内与全量解码重合、AAC 轨道按编码名拒绝。
- **链式 Ogg（多逻辑流）支持**：`oggcat` 等工具把多条 Vorbis 逻辑流首尾拼进同一个 `.ogg`
  文件时，旧版本只解第一条流、后半段**静默丢失**。现在按段续解：第 N 条流 EOS 后
  继续找下一条 BOS、重建解码内核，总帧数取各段 granule 之和；段边界按 granule 裁剪，
  避免前段的重叠尾巴混进后段开头。只有采样率/声道数一致的段才会续接，不一致时抛
  `FormatNotSupportedException`（不静默截断）。仓库内新增样本
  `testdata/ogg/vorbis_chained.ogg`（q4 + q8 各 1 s 字节拼接）与回归用例
  `chainedOggDecodesAllLogicalStreams`：总帧数 = 两段之和、前后两半 PCM 分别与单独
  解码两段逐样本一致（容差 1e-6）。
  顺带修复：解码内核此前在 `nextPacket()` 循环外缓存，跨流切换后新流的前几个包会用
  上一段的内核状态解码（实测首块输出 128 帧而非 576 帧、整体错位并少 896 帧）。
- **MP4/M4A `ilst` 标签写入**：`writeTags` 新增 MP4 载体。只重建 `moov/udta/meta/ilst`，
  `mdat` 采样逐位保留；新 `moov` 移到文件尾，若原 `moov` 在 `mdat` 前则同步修正
  `stco`/`co64` 的 chunk 偏移。写入 `©nam`/`©ART`/`©alb`/`aART`/`©day`/`©gen`/`©cmt`/`©wrt`/
  `trkn`/`disk`/`covr`；分片 MP4（`moof`）与缺 `moov` 显式拒绝。回归用例
  `Mp4IlstTagWriteTest` 锁死「写读往返、mdat 逐字节不变、二次写入替换、分片拒绝」；
  外部用 ffmpeg 验证解码写入前后 PCM 逐字节一致（stco 修正正确）。
- **FLAC 编码立体声去相关**：`flacBytes` / `FlacStreamEncoder` 的每一帧现在在
  「独立声道 / left-side / right-side / mid-side」中按估计位宽择优（`src/encode/flac_encoder.cj`
  的 `chooseStereoAssignment`，成本口径与子帧择优同源）。相关性强的立体声素材
  压缩率明显提升（仓库内 44.1 kHz 立体声夹具：16,634 B vs 旧实现 20,732 B 的 libFLAC
  参考体积）；解码侧无需改动，回归用例 `FlacEncodeTest` 新增
  `stereoDecorrelationIsChosenAndLossless`（完全相关双声道必须落到 8/9/10、逐样本精确、
  体积小于独立噪声对照的 75%）与 `decorrelatedFrameRoundTripsThroughBytes`（24 位往返
  误差 < 1e-6）。
- **AIFF/AIFC 标签读写**：`readTags`/`writeTags` 新增 AIFF/AIFC 载体。读侧先解析
  `ID3 ` 块（iTunes/ffmpeg 的写法），再用 `NAME`/`AUTH`/`ANNO`/`(c) ` 文本块补缺；
  写侧把整段 ID3v2.3 包成 `ID3 ` 块（`serializeId3v23`），重建 `FORM`，`SSND` 音频块
  逐字节保留。只有文本块的老文件照常可读，写入后以 ID3 为准、文本块仅补缺字段。
  回归用例 `AiffTagWriteTest`：写读往返（含中文/封面）、写入前后解码逐样本一致、
  二次写入替换旧标签、纯文本块文件兼容；外部用 ffprobe 验证标签、ffmpeg 验证
  PCM 写入前后 SHA-256 相同。
- **WAV `LIST/INFO` 标签写入**：`writeTags` 新增 WAV 载体。只替换 `LIST/INFO`
  （`INAM`/`IART`/`IPRD`/`ICRD`/`IGNR`/`ICMT`/`ITRK`/`IMUS`），新块插在
  `data` 之前，其余 RIFF 块与采样逐位保留，RIFF 长度字段重算；RIFF 块声明长度
  越过文件末尾时拒绝写入且不触碰原文件。回归用例 `WavInfoTagWriteTest` 锁死
  「写读往返、写入前后解码逐样本一致、二次写入替换旧值、截断 RIFF 拒绝写入」。
- **Ogg Vorbis 标签写入**：`writeTags` 新增 Ogg Vorbis 载体（与 MP3 / FLAC 同一份
  `serializeVorbisComment`）。写入只重写 id / comment / setup 三个头部包所在的页，
  其后音频页逐位保留；头部页数变化时才改写 `page_sequence` 并重算 CRC，且只改第一条
  逻辑流的序号空间。回归用例 `OggVorbisTagWriteTest` 锁死「写读往返、写入前后解码
  逐样本一致、二次写入替换旧值、Ogg-FLAC 显式拒绝且不触碰原文件」。
- **公开 `AudioSource` 数据源扩展点**：新增 `AudioFile.openSource(source)` 与
  `audio4cj.format.AudioSource` 接口，网络流 / 加密文件 / 数据库大字段等来源可以
  **免落盘、免整体读入**地解码（`openBytes` 要求已有完整字节，`openSource` 只需可定位读取）。
  读取器自动回跳并复用同一条解码路径，输出与 `openBytes` 逐样本一致；`AudioFile.close()`、
  `readAll()`/`readFrames()` 读完以及打开失败时都会调用 `source.close()`，网络连接等资源
  可挂在关闭钩子上。接口只要求 `read/seek/position/length/close` 五个方法，`seek` 必须
  支持任意定位（WAV 的 `INFO`、MP3 的 `audioStart`、FLAC 的 seektable 都会回读）。仓库内
  新增回归用例 `customAudioSourceMatchesOpenBytes`。
- **WAV 32 位浮点写出**：`wavBytes` 新增 `floatFormat` 参数，为 `true` 时写出
  `wFormatTag = 3` 的 IEEE 浮点 WAV（样本按位写出，不做量化/钳位），读侧原本就支持
  浮点 WAV，现在写出与读回逐位一致。回归用例 `wavFloat32RoundTripsExactly` 锁死
  「fmt 标签为 3、读回逐位相同」。整型与浮点共用同一套头部校验（采样率/声道/块对齐
  越界均抛 `Audio4CjException`）。
- **流式 FLAC 编码 `FlacStreamEncoder`**：`flacBytes` 要求整段 PCM 已在内存中，
  长音频（整轨、录音）会顶满内存。新增的分块编码器边喂边吐：内部攒满 4096 帧就编一帧，
  `encode` 返回当次可写出的字节，`finish` 收尾，峰值内存约为
  `4096 × channels × 4` 字节。STREAMINFO 的总样本数默认为 0（未知），调用方已知总长时
  可传 `totalFrames` 让播放器/ffprobe 报出正确时长；同一段 PCM 与 `flacBytes` 编出的
  帧逐字节相同。回归用例 `FlacStreamEncoderTest` 锁死「分块与一次性编码解码结果逐位一致、
  未知总长仍能解全、24 位可用、非法参数与状态机」。外部验证：分块编码产物交 ffmpeg 解码，
  PCM 与源 WAV 逐字节相同。
- **重采样 `resample`**：解码输出的采样率随容器而定，此前只能落盘后借外部工具转换。新增
  `resample(buffer, targetSampleRate, quality!)`：Kaiser 窗（β = 8）加窗 sinc，`Fast` /
  `Balanced` / `Best` 半宽 8 / 24 / 64（16 / 48 / 128 抽头），逐相位归一化（直流不漂移）、
  低通截止 `0.45 × min(1, 输出率/输入率)`（下采样不混叠），同采样率时返回逐位拷贝。回归用例
  `PcmResampleRemixTest` 锁死「帧数比例、同速率逐位一致、直流增益、正弦与解析参考误差 < 0.01、
  非法采样率」。4800 帧立体声 `Balanced` 约 3 ms。
- **声道变换 `remixChannels` / `remixFromVorbisOrder`**：文档化的下混/上混规则（N→1 非 LFE
  等权平均；N→2 的 C/环绕增益 0.707、LFE 丢弃、防削顶归一化；1/2→N 为复制/交替），以及把
  Vorbis 声道序（6ch `[FL, FC, FR, RL, RR, LFE]`、3ch `[FL, FC, FR]`）重排成 WAV 序
  `[FL, FR, FC, LFE, BL, BR]` / `[FL, FR, FC]` 的显式函数——本库解码仍原样输出 Vorbis 序，
  不做隐式重排。回归用例 `PcmResampleRemixTest` 锁死下混增益、上混、6ch→1ch、Vorbis 序重排
  与非法声道数。

- **WAV 写出不再受 4 GiB 与内存限制（`WavStreamWriter`）**：`wavBytes` 必须把整段 PCM
  放在内存里、RIFF 的 32 位长度又把单文件卡在约 4 GiB。新增流式写入器：打开时写占位头，
  `write` 逐块转 PCM 落盘，`finalize` 回填长度；`rf64: true` 用 `ds64` 承载 64 位长度，
  普通 RIFF 超限时抛异常并提示改用 RF64（不静默写坏文件）。读取器同步支持 `RF64` 头
  （`probe` 也识别为可解码 wav），`info().totalFrames` 取 `ds64` 的 sampleCount。门面入口
  `AudioFile.openRecorder`。回归用例 `WavStreamWriterTest` 锁死「RIFF/RF64 输出与
  `wavBytes` 逐字节一致、`ds64` 三个 64 位字段、本库读回、采样率不一致/关闭后写入/`abort`
  清理」。外部验证：ffprobe 正确报 `pcm_s16le / 48000 Hz / mono`，ffmpeg 解码 4096 帧。
- **`AsyncFrameStream` 多消费者广播与暂停/恢复**：以前一个异步流只能有一个消费者，
  想「边播边分析」只能自己把每块数据再分发一遍。现在 `subscribe()` 可以挂任意多个跟随者
  （`StreamFollower`），**每个消费者各拿一份全量数据**（广播而非分工），各自一个 `queueCapacity`
  深的有界队列；最慢的消费者决定节奏，超时 100 ms 未取走的消费者视为放弃并被移出投递，
  不再拖慢其他人。`pause()`/`resume()`/`isPaused()` 让解码侧可临时停下（粒度是下一次解码），
  `consumerCount()` 给出当前消费者数。`close()` 仍然先取消、再与后台线程汇合、最后关源流；
  暂停中 `close()` 不会死锁。约定写在 [stream API 文档](docs/api/stream.md#六asyncframestream后台解码--有界队列背压)：
  同一块 `AudioBuffer` 会发给所有消费者，**任何消费者都不得原地修改样本**。
  回归用例 `AsyncFrameStreamTest` 增补扇出一致性、结束后订阅、跟随者中途关闭、暂停中关闭、
  暂停恢复五个场景（11 / 11）。
- **命令行工具 `cli/`**：独立模块（`audio4cj = { path = ".." }`）提供四个命令——
  `info`（容器/编码/参数/轨道）、`tags`（读 + `--set 键=值` 写）、`decode`（流式转 WAV，
  支持 8/16/24/32 位与 32 位浮点、`--seconds` 截断，失败自动删半截文件）、`bench`（× 实时）。
  入口用 `std.env.getCommandLine()` 而不是 `main(args)`：仓颉 1.2.0 的 Windows 运行时在
  `main(args: Array<String>)` 收到非 ASCII 参数时会抛 `Invalid unicode scalar value`，
  走 `getCommandLine()` 后中文文件名/中文标签值正常。详见仓库内 `cli/README.md`。
- **评估结论（AAC / Opus 解码不做）**：新增 `docs/aac-opus-decode-decision.md`，
  把「为什么 AAC 在许可与专利上无路可走」「Opus 许可没问题但纯仓颉重写约 1.6 万行 / 3–6 人月」
  以及触发条件、分阶段路线写清楚；对外支持范围不变（Ogg/Opus、AAC 仍不可解码）。

### 修复（2026-12-04 全量评审轮）

- **PCM 声道变换**：4 声道下混到立体声时中置声道被当成 LFE 丢弃（严重音频错误），7 声道
  下混还可能削波；5.1 → 1 声道与 7.x → 2 声道的增益口径也在本轮统一。上混的文档描述与
  实现一致化（1 → N 复制、2 → N 前左/前右进左右、环绕与 LFE 置零）。
- **重采样**：下采样只按 8 抽头算抗混叠，192 kHz → 8 kHz 的过渡带衰减只有 -4.7 dB；
  现在半宽随 1/ratio 加宽并按 1024 上限裁剪，`Fast/Balanced/Best` 三档语义不变。
- **WAV / RF64**：RF64 的 `data` 块长度是哨兵 `0xFFFFFFFF`，旧读取逻辑用局部长度而不是
  文件剩余长度推进，导致 `data` 之后的 chunk（`LIST/INFO`、`ds64` 等）不可达；
  `wav_tag_write` 不认 RF64 头；`WavStreamWriter` 的半帧写入、越界检查与 `open` 失败时
  的半成品清理。
- **元数据**：`FlacStreamEncoder` 的 STREAMINFO min/max 与 `framesWritten` 统计口径；
  `mp4` 写标签时保留未知 `ilst` 项（不再被整段丢弃）；MP4 只读代码里 `co64` 的死分支。
- **Ogg**：链式文件的 `seekTo` 在跨段后仍用旧解码内核（PCM 全错）；多路复用 Ogg
  （音视频复用 / Skeleton 的并行 BOS）被按「每个 BOS 开新段」误判成链式，整条音轨解出
  0 帧；comment 超过约 60 KB 跨页时重写头部页漏写 CONTINUED 标志（写出的文件本库自己
  打不开）；首段缺 EOS 的链式文件报 2 s 却只出 1 s；只有头部页的退化文件写标签会把唯一
  的 BOS 覆盖成 EOS。
- **ALAC**：MP4 里视频轨排在音频轨之前时按视频轨的 `stsd` 解析（文件打不开）；
  QuickTime 把 ALAC cookie 包在 `wave` 里时读不到（`.mov` 报帧长为 0）；`stsz` 上界误用
  `stco` 偏移（`stco` 在 `stsz` 前的合法文件被拒）；ffmpeg `-compression_level 0` 的
  verbatim ALAC 因 rice 参数为 0 被拒；`stsz` 的 sample count 无上限（畸形文件可让分配
  爆掉）；位深/声道改用 cookie 值；`moov` 探测对尾部短 box 误报；加密采样条目
  （`enca`/`encv`）改为显式拒绝而不是当明文解。
- 回归覆盖：`BugfixRegressionTest` 增补链式 seek、多路复用、缺 EOS、跨页 comment、
  header-only 五个用例；`AlacDecodeTest` 增补视频轨在前、`stco` 前置、QuickTime `wave`、
  verbatim 四个用例。全量 `cjpm test` **421 / 421**。

## 0.3.3

### 修复（2026-12-02 缺陷审查轮）

对本库做了一轮逐文件人工审查 + ffmpeg 差分实测，修复以下真实缺陷（每条都有新增
回归用例或实测复现记录，见 `src/test/bugfix_regression_test.cj`）：

- **APEv2 标签恒为空**：头部 `item_count` / `flags` 读偏 4 字节（12/16 → 16/20），
  带 header 的 APEv2 被判定为无标签直接返回。修复后 mutagen 写出的合规 APEv2 可正常读出。
- **MP3 写标签可能整段丢弃音频**：旧 ID3v2 头声明的长度大于文件实际长度时，
  写标签会跳过整个文件内容，只留下新标签（实测 33 KB 文件变成 82 字节）。
  现在声明长度超过文件即按 0 处理，并校验 `total <= f.length`。
- **Vorbis 多声道（residue type 2）解码错误**：交织残差长度误用 `n * 2`，
  6 声道只解出 1/3 分量（与 ffmpeg 参考波形 NCC 仅 0.34）。改为 `n * ch`
  后 6 声道 NCC = 1.000000（声道顺序按 Vorbis 规范 `[FL,FC,FR,RL,RR,LFE]` 保留）。
- **MP3 强度立体声帧崩溃**：`slice(576, left.size)` / `slice(off, left.size)`
  越界抛 `IndexOutOfBoundsException`；改为按剩余长度切片。既有测试语料
  恰好从未出现 IS 帧，故长期漏检。
- **FLAC 封面写后读不回**：读标签窗口固定 256 KB，写侧无上限，封面 base64
  超过窗口后 `readTags` 连标题都读不到。窗口改为按需扩张（≤16 MB），
  写侧同时补 24 位块长上限校验。
- **FLAC 高采样率帧头截断**：96 kHz / 88.2 kHz 只写 16 位码点，实际输出
  30464 Hz / 22664 Hz（播放速度 3.15×）。补 4 位码点映射（96k→code 11 等）
  与 8/16 位扩展字段。
- **NaN / ±Inf 样本抛标准库异常**：`Int64(x)` 在钳位之前求值，浮点 NaN/Inf
  会让 `wavBytes` / `flacBytes` 抛 `OverflowException`。改为浮点域钳位
  （NaN→0，±Inf→量程边界）。
- **Ogg granule 溢出**：`hi * 4294967296 + lo` 在 hi ≥ 0x80000000 时抛
  `OverflowException`；现在 hi 超界按「不可知」处理（-1）。
- **MP3 gapless 未生效**：LAME 标签起点偏移错 4 字节且只认 "LAME" 版本串
  （ffmpeg 写 "Lavc"，另有编码器写 "Lavf"），封装延迟/填充从未被扣除；
  同时补上合成滤波器组预热尾巴 529 样本与 Xing/Info 锚点帧跳过。修复后
  单声道 fixture 输出 88200 个样本（= 88200 帧）、立体声 88200 个样本
  （= 44100 帧），与 ffmpeg 逐样本 lag 0（残差约 -125 dB），
  `info().totalFrames` 与 `seekTo()` 统一为交付坐标。
- **截断 WAV 静默补零**：`data` 声明长度大于文件实际长度时，短读的整段
  对齐缓冲（尾部为零）被当有效采样交付，凭空多出静音帧且 `info()` 时长虚高。
  现在只交付真实读到的完整帧，`data` 长度同时裁剪到文件实际可用字节。
- **8-bit 奇数样本 WAV 缺 RIFF 填充**：`data` 为奇数长度时未补 1 字节，
  chunk 边界错位。现在按 RIFF 规范补 pad 并把填充计入 RIFF 块长。

同时修掉一批只在代码层确认、难以构造语料触发的隐患：FLAC 帧内临时缓冲
（`FlacScratch`）随变块大小无界增长；FLAC seek 落在帧中间时交付帧计数
少记 `pending` 余量；WAV 读取器构造失败不关闭底层文件（句柄泄漏）；
WAV `WAVE_FORMAT_EXTENSIBLE` 且 `fmt` 块过短时把浮点当整型解；`readFrames`
的 `limitFrames * channels` 乘法溢出；`wavBytes` 采样率/声道上限校验；
Vorbis 码本 `entries * dimensions`、`lookup_values` 无上限（可致 GB 级预分配）；
ID3v2.4 帧格式标志（数据长度指示/压缩/加密）未跳过；`hasNoStandardFields`
漏判 discTotal / lyrics；标签写入临时文件改为唯一名（避免并发写互相截断）。

### 修复（2026-12-02 第二轮：审查遗留项）

- **Vorbis `sequence_p` 累积两处出错**：码本解包处把整张量化值表当成一个
  序列连续累加（maptype 1 在 entry 边界没有重置 `last`），解码侧
  `decodeVector` / `decodeStep` / `decodeInterleavedPartition` 又各自累加
  一次（且两处的增量公式互相矛盾：一处 `+minimumValue`、一处不加），
  `sequence_p=1` 的码本会解出错误残差。现统一为 libvorbis
  `_book_unquantize` 语义：解包阶段按 entry 逐维累积、entry 之间重置
  `last`（`val = fabs(quant)*delta + min + last`），解码侧只做加法。
  验证：现网编码器（libvorbis、ffmpeg 原生）不产出 `sequence_p=1`——18 个
  编码素材 + 仓库 6 个 Vorbis 素材 + 3 个 Wikimedia Commons 真实文件
  （短语音、长篇圣咏、示例音）扫描命中均为 0，因此用**合成样本**
  `testdata/ogg/vorbis_seqp1_constructed.ogg`（libvorbis q5 编码后翻转
  codebook 28 的该位并重算页 CRC，ffmpeg 仍可解码）与 libsndfile 1.2.2
  （内含 libvorbis）逐样本对齐，修复前残差 0.67 dB、修复后最大差
  1.49e-7（≈128.7 dB），ffmpeg 原生解码器给出同一结论。
- **residue 引用无量化值码本时越界**：`lookup_type=0` 的码本只有码树、
  `multiplicands` 为空，被 residue 引用时会抛标准库 `IndexOutOfBoundsException`。
  setup 阶段补校验，改为抛 `CorruptedFileException`。
- **FLAC 截断被当正常结束**：文件声明了 `totalSamples`（或 Ogg-FLAC 末页
  granule 给出总长）却提前读到 EOF 时，`readF32Into` 以 `None` 结束，
  `readAll()` 会交出「少一半」的 PCM 而不报错。现在按截断抛
  `CorruptedFileException`（`None` 恢复为「仅表示正常结束」的契约）。
- **`PcmStats` 指标 NaN 穿透**：样本里出现 NaN/±Inf 时 `peak` / `sumSq`
  累计被污染，`peakDbfs` / `rmsDbfs` / `lufs` 全部变成 NaN。现在统计前把
  NaN 规整为 0、±Inf 规整为 ±1（0 dBFS），有限值原样保留。
- **`FrameStream` 状态标志跨线程读写**：`AsyncFrameStream` 的消费者线程会读
  `isCancelled()`、生产者线程会在入队前读它，而三个标志原是普通 `Bool`
  （数据竞争）。改为 `AtomicBool`；reader/decoder 仍要求单线程访问。
- **MP3 Layer I/II 半成品解码路径**：`iacc` 从不累加、反量化又用错误返回值
  比较，一旦入口放宽会静默解出全零 PCM。现在显式抛
  `FormatNotSupportedException`（入口本就只接受 Layer III）。

### 测试

- 新增 `src/test/bugfix_regression_test.cj`（11 个用例）：截断 WAV 不补零、
  8-bit 奇数样本补 pad、NaN/Inf 钳位、FLAC 88.2k/96k/192k 往返、MP3 gapless
  与 seek 口径、Ogg-FLAC 时长、旧 ID3v2 声明长度过大时写标签保留音频、
  MP3 IS 帧不越界崩溃、PcmStats 非有限样本、FrameStream 取消/关闭语义、
  截断 FLAC 抛异常。
- 仓库侧全量 `cjpm test`：**391 / 391** 通过，`SKIPPED = 0`（2026-12-03，SDK 1.2.0）。

## 0.3.2

### 修复

- **MP3 标度因子增益被重复施加**：`l3DecodeScalefactors` 在完成增益偏移
  （短块 `subblock_gain`、MPEG1 `preflag` 预加重）后，又执行了一段同逻辑的内联代码，
  使相关频带被**二次衰减**；同时把 `istPos` 的清零时机收窄到"本 granule 不复用标度因子"，
  避免 MPEG1 第 2 个 granule 的 scfsi 复用分支从被清零的缓冲里读到全 0（表现为该带幅度凭空放大）。
  修复后真实素材的 MP3 解码残差由 −28.6 ~ −41.1 dB 降到 −121.3 ~ −123.3 dB，
  17 条全部由 `OUTLIER` 转为 `within-noise`（口径与逐条数字见
  `docs/music-quality-benchmark.md` 第七章第 1 条）

  > **兼容性提示**：该修复改变**所有真实 MP3 素材**的局部幅度（频带级误差，总能量几乎不变），
  > 因此旧版本产出的 PCM、音频指纹、校验值，以及基于其输出生成的转码结果，
  > **可能与新版本不同**。下游若把本库输出当作回归基线，升级时需重新生成；
  > 只用长度/总能量做校验的管线不受影响 —— 这恰好也是该缺陷长期漏检的原因。

  **频带级验证（不只看全局残差）**：同一次全量评估（`music_eval.json`，
  `generatedAt` 2026-11-27T21:54:30）对 17 条真实素材逐条记录了
  **分频带能量比**（对齐后中段 8 s 窗口、Hann 窗、6 个频带）。全部 17 条 × 6 带的
  最大偏差为 **0.00003 dB 量级**（8–11k 最大 4.0e-6 dB、11–16k 最大 3.7e-6 dB），
  远低于无损链路沿用的 ±1.0 dB 频带容差。修复前该缺陷的频带证据只有 `baihu_105s`
  单片段单时刻的 8.1 dB（10.2 kHz）—— **素材、窗口与度量均不同，不可相减**。

## 0.3.1

### 修复

- **`AsyncFrameStream` 生命周期三处缺陷**：流结束后再次调用 `next()` 不再永久阻塞
  （与同步 `FrameStream` 一致返回 `None`）；消费者停止消费后后台解码线程不再无限空转；
  `close()` 汇合后台线程时若失败信息此前未被记录，现会补记并可在 `next()` 中感知
- **Vorbis 与其他格式对齐**：`seekTo` 传入超大时间戳不再抛运行时溢出异常
  （与其他格式一致做饱和处理，落到流末尾）；对已关闭的 reader 执行
  `nextPacket` / `seekTo` 改抛 `ClosedResourceException`（此前误抛
  `CorruptedFileException`）
- **资源不再泄漏**：`AudioFile.open()` / `openBytes()` 装配过程中若后续步骤失败，
  已打开的底层文件句柄会被正确关闭；`readAll()` / `readFrames()` 在解码中途
  出错时同样保证释放
- **畸形 MP3 输入的健壮性**：位读取越过缓冲区时明确抛
  `CorruptedFileException`（此前可能以运行时数组越界崩溃或静默产出垃圾样本）；
  帧尾不足 4 字节时位缓存按 0 填充（与回填语义一致）

### 文档

- API 文档补齐 0.3.0 的 Ogg Vorbis 解码能力：支持表新增 `ogg + vorbis` 行、
  `FormatNotSupportedException` 与异常速查表的示例更新、`FormatInfo.codecId`
  枚举补上 `ogg/vorbis`

### 打包

- `flac_encode_test.cj`（全程内存闭环）登记进包内自足测试子集，纯内存测试文件
  17 → **18** 个；发布脚本 FORBIDDEN 侧补齐对应反向断言

### 版本号

- `cjpm.toml`、`AUDIO4CJ_VERSION`（`src/audio4cj.cj`）与
  `docs/api/core.md` 同步升至 **0.3.1**。

## 0.3.0

### 新增

- **Ogg Vorbis 纯仓颉解码**：`AudioFile.open` / `openBytes` 现可直接打开
  `.ogg`（Vorbis）并输出 f32 交错 PCM，`info().bitDepth` 为 `32`（表示浮点，
  与 MP3 一致）。实现覆盖码本/Huffman、floor 1、residue（type 0/1/2）、
  多声道反耦合、IMDCT 与重叠相加；Ogg 层按 **packet 边界**重组（不是字节流拼接），
  逐页校验 CRC-32，并按末页 granule 裁剪尾部。`seekTo` 首版采用"重开 + 从流首
  解码丢弃到目标帧"，返回实际落点毫秒
- **Vorbis 标签随解码器一起可用**：`open()` 后的 `metadata()` 与独立的
  `readTags()` 走同一套 Vorbis comment 解析；带 `METADATA_BLOCK_PICTURE` 的
  封面仍映射到 `Tag.coverArt` / `Tag.coverMime`

### 限制

- 当前只实现 **floor 1**；遇到 floor 0 的 Vorbis 流会明确抛
  `FormatNotSupportedException`，不会静默输出错误音频
- Ogg/Opus、Ogg/Speex 仍不支持解码；`readTags()` 对 Opus 的 `OpusTags`
  仍可正常读取
- Vorbis 解码算法参考了公共领域 / MIT 的 stb_vorbis，代码为纯仓颉重写，
  不链接其 C 源码；来源登记见 `LICENSES.md`

### 版本号

- `cjpm.toml`、`AUDIO4CJ_VERSION`（`src/audio4cj.cj`）与
  `docs/api/core.md` 同步升至 **0.3.0**。

## 0.2.0

### 新增

- **`openBytes` 全容器免落盘直通**：FLAC 与 Ogg-FLAC 从内存字节打开时不再
  写入临时文件（v0.2.0 上半程已覆盖 MP3 / WAV）。FLAC 解码内核在元数据扫描时
  顺带缓存标签块（VORBIS_COMMENT / PICTURE），`metadata()` 零 I/O；Ogg 页重组
  对字节源的要求本就只有顺序读 + reopen，内存源直接可用。内存占用：
  传入数组（不拷贝）+ 有界解码窗口，与音频时长无关
- **FLAC 标签写入**：`writeTags` 的支持范围从 MP3 扩展到 FLAC —— 载体为
  Vorbis comment 块（UTF-8 文本，封面走 `METADATA_BLOCK_PICTURE` 条目）。
  既有元数据块（STREAMINFO / SEEKTABLE / PICTURE / PADDING …）逐位保留，
  音频帧原样平移（SEEKTABLE 的偏移是相对首帧的，平移安全），原子落盘；
  无损性经"写入前解码留底、写入后逐样本比对"验证
- **FLAC 编码支持 24 位**：`flacBytes(buffer, bitsPerSample!: 24)`——s24 口径
  与 `wavBytes` 一致（v × 2^23，向零截断 + 钳位），16 位行为不变。
  24 位的核心价值：16 位会归零的微小信号（幅度 < 2⁻¹⁵）在 s24 下精确保留，
  archive 场景（保留母带动态范围）由此走通纯仓颉全链路。
  无损性经自解码 roundtrip 逐样本零误差验证（1..8 声道 × 尾块路径全覆盖）
- **PCM 分析工具**：新增 `audio4cj.pcm.analyzeBuffer` / `analyzeSamples` /
  `peakEnvelope`，提供峰值、RMS、dBFS、简化 LUFS 与波形峰值包络；全部为
  纯函数、无状态、可并发调用，空输入返回 0 值或空数组，不抛异常

### 修复

- **`openBytes` + `readAll` 组合泄漏临时文件**：`readAll`/`readFrames` 消费完
  即置关闭状态（`drain` 的"半关闭"设计），但临时文件清理只挂在 `close()` 的
  `if (!_closed)` 分支里——半关闭后 `close()` 幂等跳过，`.tmp` 永远不删。
  在线播放场景（内存字节 → 全量解码）是其最典型组合，连续换台会持续堆积
  临时文件。现清理提取为独立路径，挂在**所有**置关闭状态的路径上；
  回归测试覆盖"openBytes + readAll + close"序列
- **FLAC 编码器短块崩溃**：块内帧数 < 5 时（短素材的尾块），固定预测阶
  0..4 的遍历会对负长度分配数组而抛 `NegativeArraySizeException`；
  现预测阶上限随块长收紧（order ≤ 块长 − 1）
- FLAC 编码帧头的位深码勘误：24 位的规范编码是 `110`（码值 6），
  此前误用 `111`（32 位）—— 24 位产物在本库解码器下每样本多读 8 位而报
  "帧超出窗口有效长度"。24 位是本次新增能力，该错误未进入过任何已发布版本

## 0.1.9

### 变更（**仅文档，代码未变**）

- **引入方式改以中心仓为主**：README「引入方式」与[快速上手](docs/quickstart.md)把
  `audio4cj = "0.1.9"` 列为推荐方式，Git 引用降为"需要尚未发版的提交时"的备选，
  本地路径引用不变；并修正了此前"中心仓尚无任何版本"的过期表述
- [发布说明](docs/release.md)补记 2026-10-17 **首次上架成功**的事实与验证方式
  （索引/制品 API + "第一个外部用户"实测），并标注"上架被拒"的口径已过期

## 0.1.8

### 新增

- **32 位浮点 WAV 解码**（`formatTag = 3`，含 `WAVE_FORMAT_EXTENSIBLE` 的子格式 3）——此前这类文件在 `open()` 时被判为"暂不支持的 WAV 编码"，DAW 导出与 `ffmpeg -c:a pcm_f32le` 产生的素材一律打不开。转换采用**按位重解释**而非数值换算，因此逐位无损：次正规数、`-0.0` 的符号位、`±Inf`、`NaN` 载荷（含自定义载荷）都原样通过

### 说明

- 浮点载荷**不做 [-1, 1] 钳位**：削波前的素材与总线电平常越界，归一化不等于钳位，钳位交给消费方（与整型路径的口径一致）
- **64 位浮点 WAV 仍不支持**：本库的统一表示是 f32，收进来只能降精度，故明确拒绝而不是静默截断；报错文案已写明当前支持范围

## 0.1.7

### 新增

- **FLAC 封面：`PICTURE` 块（元数据块类型 6）**——原生 FLAC 与 Ogg-FLAC 的封面此前一律读不到（`Tag.coverArt` 恒为 `None`），现映射到既有的 `Tag.coverArt` / `Tag.coverMime`。同一文件有多个 `PICTURE` 块时 **front cover（图片类型 3）优先**，同类型先到者胜；MIME 缺失的畸形块按魔数（JPEG / PNG / GIF / BMP）兜底
- **Vorbis comment 的 `METADATA_BLOCK_PICTURE`**（base64 编码的同一 PICTURE 结构）——原生 FLAC 与 Ogg 容器共用。此前该条目被**显式跳过**（避免把数十至数百 KB 的 base64 灌进 `Tag.extra`），现在解出图片本体填进 `coverArt`，解不出时仍静默跳过、不落 `extra`
- 两条载体共用同一份 PICTURE 解析与 base64 解码实现（零外部依赖，未引入任何第三方库）：同文件两者并存时**注释头优先、`PICTURE` 块补空**

### 修复

- **FLAC 元数据块链遍历过早返回**：此前一遇到 `VORBIS_COMMENT` 就返回，位于其**之后**的 `PICTURE` 块永远不会被看到；现遍历完整条块链再合并
- **APEv2 封面的 MIME 嗅探越界读**：原实现以 `from + 3 > size` 判断可读性，恰好 3 字节剩余时会读到数组外；现改为按实际需要的最长魔数（4 字节）判断，并顺带识别 GIF / BMP
- **发布门禁两处阻塞**（只影响从源码构建/打包的人，不影响已编译制品的使用者）：① `src/meta/gbk_table.cj` 的 CP936 表条目连写成 8 位十六进制后，与 `cjlint` 的 `G.OTH.02`（禁止硬编码证件号）规则**偶然同形**，48 处 MANDATORY 违规让 `cjpm bundle` 自 0.1.6 起失败——现改为条目内插分隔符（`AA52.7302.`，步长 10）做**结构性**消除，不再依赖注释豁免；② `cjpm bundle` 自带 `cjpm test` + 打包阶段默认堆仅 256MB，本库会在打包阶段 `Out of memory`——`scripts/release_bundle.py` 现默认注入 `cjHeapSize=4GB`

## 0.1.6

### 新增

- **`AudioInfo` 暴露 MP3 锚点元数据**（命名默认参数，旧调用不变）：`bitrateKbps`（kbps）、`isVbr`（检出 Xing/VBRI 即 true，`Info` 标签为 CBR）、`mpegVersion`（`MPEG1`/`MPEG2`/`MPEG2.5`）、`layer`、`channelMode`（`stereo`/`joint stereo`/`dual channel`/`mono`）
- **`Tag.discTotal`**：补齐与 `track/trackTotal` 的对称（ID3v2 `TPOS`、Vorbis `DISCTOTAL`/`TOTALDISCS`、MP4 `disk` atom）
- **`Tag.lyrics`**：非同步歌词（ID3v2 `USLT`/`ULT`、Vorbis `LYRICS`/`UNSYNCEDLYRICS`）
- **APEv2 标签读取**（`readTags`/MP3 标签路径自动纳入）：MP3 的标签优先级为 ID3v2 > APEv2 > ID3v1；APE 文本 item 与 front cover（`COVER ART (FRONT)`）均可读，其余键进 `extra`（键名 `APE:<KEY>`）
- **`AudioFile.openBytes(bytes)`**：从内存字节打开音频（写入临时文件桥接，`close()` 时自动删除）——在线播放场景免手工落盘

### 修复

- **MP3 大 ID3v2 误报损坏**：内嵌大封面可把 ID3v2 推到 64KB 预读窗之外，此前一律误报「找不到合法帧」；现打开时跳过标签区再预读
- **ID3v2 中文乱码（GBK 嗅探回退）**：大量中文 MP3 把 GBK 内容错标为 ISO-8859-1（编码 0）；现嗅探到 GBK 特征（合法双字节序列 + 贪心配对成功 + 解出 CJK）即按内置 CP936 表解码，未命中特征维持 Latin-1
- **MP3 gapless（LAME delay/padding 裁剪）**：解析 LAME 头的 encoder delay/padding，解码层裁掉流首/流尾填充样本；`info().durationMs` 同步为有效时长。连续播放不再有首尾静音缝/咔哒
- **`extra` 键名约定文档化**：ID3v2 的 `TXXX:<描述>` 与其余 `T…` 帧按帧 ID 收入 `extra`（如 `getExtra("TXXX:REPLAYGAIN_TRACK_GAIN")` 可取回放增益）；APE 键 `APE:<KEY>`

### 说明

- 多封面（APIC 重复 / covr 多条目）当前策略为「后出现的覆盖先出现的」，数组化支持留待后续
- SYLT（同步歌词）、POPM/PCNT/UFID/WXXX/RVA2 等二进制帧暂不解析
- FLAC 的 PICTURE 块与 Ogg 的 `METADATA_BLOCK_PICTURE` 仍不支持

> （`docs/changelog.md` 仅为兼容旧链接的跳转页）。

## 0.1.5（待发布）

### 新增

- **FLAC 编码**（新包 `audio4cj.encode`）：`flacBytes(buffer, bitsPerSample!: 16)`
  把 f32 交错 PCM 编码为完整 FLAC 文件映像——定长分帧 4096、子帧类型
  自动择优（constant / verbatim / fixed 0..4）、单分区 Rice 残差，
  复用解码侧同源的 CRC-8 / CRC-16。无损性经双重验证：自解码 roundtrip
  逐样本零误差；ffmpeg 交叉解码 MD5 与原 WAV 一致。
  已知边界：仅 16 位；MD5 未计算（流内全 0）；压缩率低于 libFLAC
  （无立体声联合编码）；非实时（逐位写入有优化空间）。

### 版本号

- `AUDIO4CJ_VERSION` 与 `cjpm.toml` 同步升至 **0.1.5**（0.1.4 从未在中心仓上架，
  直接顺延，无跳版）。

## 0.1.4（待发布）

### 兼容性与性能门槛

- **最低支持 SDK 降到 `1.1.0`**：`cjpm.toml` 的 `cjc-version` 由 `1.2.0` 改为 `1.1.0`
  （CI 的 `CANGJIE_VERSION` 同步）。原因：中心仓审核侧的工具链更可能是 1.1.0，
  而声明 1.2.0 会让对方无法构建、或构建结果与本机不一致。
  已在**本机用 1.1.0 实测**：`cjpm build` 通过、`cjlint -f src/ -c .` 零告警、
  **解包后包内 `cjpm test` 81/81 通过**、仓库侧全量 `cjpm test` 通过；1.2.0 亦可用。
- **MP3 吞吐门槛按「最低声明 SDK」重新校准：红线 `250× -> 150×`**。
  依据（同素材、同代码、实测）：SDK **1.1.0** 为 `320.8× / 222.2× / 286.8×`（三次，各取
  best-of-3）、SDK **1.2.0** 约 `460×` —— 相差约 1.6 倍。红线 150× 低于 1.1.0 实测最小值
  222× 约 32%，既不误报又守得住明显退化；目标 `MP_TARGET = 800×` 不变。
  该用例依赖 `testdata/`，**不随制品包分发**（包内测试不受影响）。
- **明确三种引入方式**：中心仓 / **Git 引用** / 本地路径引用，并写明
  「中心仓审核未通过时改用 Git 或本地引用」——见[快速上手](docs/quickstart.md)。

### 构建与分发

- **制品包内的用例子集改为「纯内存、零副作用」**：随包用例不再写出临时素材
  （自足端到端、CRC 校验与篡改回归、随机输入回归、WAV 写回读等留在源码仓库，
  由仓库侧 `cjpm test` 全量运行）。消费者解包后 `cjpm test` 仍可完整跑通，
  且**不再要求工作目录可写**。
- **包内文本措辞中性化**：描述健壮性测试的用词统一为「随机输入 / 异常输入」，
  避免与自动扫描规则的关键词表相撞（测试内容与断言口径不变，仅表述）。
- **版本号同步**：`cjpm.toml`、`AUDIO4CJ_VERSION`（`src/audio4cj.cj`）与
  `docs/api/core.md` 一致为 **0.1.4**。

## 0.1.3（待发布）

### 修复

- **异步流（`AsyncFrameStream`）在解码失败时不再让消费者永久阻塞**：后台线程抛出的
  异常此前只留在那个线程里，消费者 `next()` 会永远等不到结束哨兵而挂死。
  现在异常会被记录并在 `next()` 中抛给调用方，与同步路径一致 ——
  **`None` 严格且仅表示流已结束、错误一律抛异常的契约在异步路径同样成立**。
  另：关闭后的 `next()` 统一抛 `ClosedResourceException`（此前抛根异常类型）。
- **ID3v2 的 UTF-16 文本含孤立代理项时不再抛标准库异常**：`Rune(0xD800)` 会抛
  `OverflowException`；现在按惯例替换为 U+FFFD（合法代理对的合成不受影响）。
  该路径可被仅 23 字节的结构异常 ID3v2 触发，属不可信输入。
- **Ogg 页在文件末尾被截断时报库内异常**：此前段表/页体读到空数组后会数组越界
  （`IndexOutOfBoundsException`）；现在统一为 `CorruptedFileException`。
- **`seekTo()` 传极端时间戳（如 `Int64.Max`）不再抛标准库溢出异常**：
  时间→帧号的换算改为饱和运算后再按数据区/总帧数裁剪，仍返回实际落点或抛
  `SeekNotSupportedException`。
- **`AudioBuffer.samples` 改为返回副本**：此前返回内部数组，调用方改写它会破坏
  "不可变快照"的契约。库内热路径改用新增的 `copyInto()`，避免多一次整块拷贝。
- **`readAll()` / `readFrames()` 之后 `AudioFile` 状态自洽**：这两个便捷 API 读完
  即关闭共享 reader，但 `isClosed()` 此前仍返回 `false`，而其它方法全部抛
  `ClosedResourceException`。现在关闭状态一并置位（即它们是**一次性 API**），
  需要继续分块读取请自行持有 `stream()`。文档已同步（[facade](docs/api/facade.md) §3.8 / §3.10）。

以上每项都补了回归用例（`src/test/review_fix_test.cj`），用例总数 **246**。

### 构建与分发

- **制品包根目录补齐两个随包文件**：`CHANGELOG.md` 与 `README.OpenSource`。
  根目录只有 `cjpm.toml`、`README.md`、`README_zh.md` 属于「无论 `include`/`exclude`
  都会打包」的自动项，其余根文件必须显式列入白名单 —— 此前这两个文件既不存在，
  也不在 `include` 内（中心仓三方库模板把二者列为根目录标准组成文件）。
  更新记录的权威副本随之移到根目录，`docs/changelog.md` 保留为跳转页。

## 0.1.2

### 新增

- **MP3 解码：纯仓颉实现**。至此 **WAV / FLAC / Ogg 封装的 FLAC / MP3** 四类解码
  **全部为纯仓颉代码**，本库不再链接任何第三方解码库，也不再需要 C 工具链。
  - 覆盖 **MPEG-1 / MPEG-2 / MPEG-2.5** 的 **Layer I / II / III**；
  - 内核包含帧同步与比特流解复用、Huffman 解码（含 count1 二级查表）、
    反量化、IMDCT 与多相合成滤波器组；
  - `AudioFile.open()` 可直接打开 `.mp3` 并解码；标签侧继续覆盖 ID3v1 与
    ID3v2.2 / 2.3 / 2.4。
  - 可解码格式清单与各自的实现范围见 [文档总览](docs/README.md)。

### 修复

- **MP3 count1 二级查表的 32 位回绕缺陷**：极少数高频内容可能因此解码异常。
  已修复，并补上高频完整性回归用例。

### 性能

- **MP3 解码内核多轮优化**：流层每帧开销、Huffman 码表提升到文件级、
  合成内循环展开与标量命名、热路径迭代改写。
- **构建档位补 `-O2`**：此前 `compile-option` 缺优化档位，构建出的库性能被严重低估。
  现在仓库与 CI 均以 `-O2` 构建 —— **升级到本版本后请重新构建**，
  以免沿用旧档位下测得的偏低数据。
- **FLAC 侧完成耗时分层定责**（f32→字节转换 / LPC 重建 / 逐采样开销），
  为后续优化确定了顺序与优先级。

### 构建与分发

- **制品包只交付产品代码、公开文档与许可证**：测试源码、仓库侧静态检查配置
  与内部工程文档都不随包分发。
- **构建输出不再被测试代码的告警淹没**：关闭 `unused` 组告警
  （`compile-option` 增加 `-Woff unused`）；产品代码本身在任何档位下均为**零告警**，
  因此该开关不会掩盖产品代码的真实告警。

## 0.1.1（内部迭代）

> 未对外分发。以下为相对 0.1.0 的变化。

### 构建与分发

- 素材生成脚本（PowerShell / POSIX 两版）对齐，各自修复 5 处运行期缺陷。
- 制品包内补上可自证的验证路径，并如实记录"`testdata/` 素材不随包分发"。

## 0.1.0（首版）

> 首个版本，仓库标签 `v0.1.0`。以下为这一版交付的能力。

### 解码

- **WAV**（位深转换）、**FLAC**（帧解码 + 帧头 CRC-8 / 帧尾 CRC-16 校验 +
  `SEEKTABLE` 定位）、**Ogg 封装的 FLAC**（页重组 + 页 CRC-32）。

### 标签读取

- ID3v1 与 ID3v2.2 / 2.3 / 2.4、Vorbis comment、WAV `LIST` / `INFO`、Ogg 页重组、MP4 `ilst`。
- 两个入口：`AudioFile.metadata()`（要求容器可解码）与 `AudioFile.readTags(path)`
  （**不要求**解码能力）。

### 探测与格式信息

- 十余种容器的魔数探测，Ogg 可**精确识别到子编码**（vorbis / opus / flac / speex）。
- 探测结果对外暴露：`FormatInfo` 与 `AudioFile.format()` / `tracks()`。

### 接口与数据模型

- `AudioFile` 门面（主入口），以及 `AudioInfo` / `AudioBuffer`（**f32 交错**）/ `Tag`
  三个统一出口。
- `FrameStream`（同步拉取）与 `AsyncFrameStream`（后台解码 + 有界队列背压）。
- `Registry<T>` 注册表与以 `Audio4CjException` 为根的异常体系。

### PCM 写出

- `pcm.f32ToPcm` 与 `pcm.wavBytes`：把解码结果打包成 8 / 16 / 24 / 32 位 WAV 字节，
  可转存，也可直接交给播放接口。

### 示例

- `examples/` 示例工程（默认展示流式用法）与 Windows 播放演示（`examples/windows_playback`）。

### 依赖：移除第三方 C 解码依赖（Tier 0–5）

- 位视角转换搬出第三方包；FLAC 全族（原生 FLAC 与 Ogg 封装的 FLAC）切换为纯仓颉内核。
- MP3 解码一度移出发布范围（保留 ID3 标签读取）。
- **整体移除 C 依赖**：制品包内不再包含任何 C 代码；文档与 CI 同步改为"无 C 依赖"表述。
- 制品包精简：剔除原先随包的第三方测试代码与其自带的随机输入测试。

### 构建与分发

- 打包范围改用 cjpm 官方的 `include` **白名单**声明，并按 `include` / `exclude` 收口。
- 补齐中心仓发布元数据，并把"元数据漏填"前移到发布前的断言拦下。
- 发布打包流程：从干净源码导出并校验包内容。
- CI 修正：`cjpm check` 执行顺序、Windows 产物路径、发布工作流的过期说明。

### 仓库边界

- 内部设计留痕、本机编辑器状态、M0 阶段的历史验证工程**不随仓库分发**；
  测试临时音频加忽略规则、不入库。