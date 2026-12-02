package audio4cj.format

import audio4cj.core.ClosedResourceException
import audio4cj.core.CorruptedFileException
import audio4cj.core.DecodeException
import audio4cj.pcm.f32SliceToBytes
import std.collection.ArrayList

/* ============================================================================
 * 纯仓颉 FLAC 解码内核（流式）
 *
 * 【本文件的职责】
 *   把 flac_frame.cj 的帧解码接到**字节源**与流式消费上，实现 FlacDecodeKernel。
 *   它负责：元数据解析、窗口回填、按请求帧数交付、seek。
 *   它**不含**任何 FLAC 算法 —— 算法全在 flac_frame.cj，且已与外部基准逐样本对齐。
 *
 * 【字节从哪里来：本文件不认识"文件"，只认识 ByteSource】
 *   "字节来自裸文件还是 Ogg 页体"是**容器**问题，不是解码问题，故抽到
 *   flac_source.cj（接口 + 裸文件实现）与 ogg_flac_source.cj（Ogg 实现）。
 *   于是同一份解码逻辑同时服务原生 FLAC 与 Ogg 封装的 FLAC，两者不再各写一套。
 *   本文件里出现的偏移一律是 **FLAC 字节流的偏移**（0 = "fLaC" 标记的第一个字节），
 *   该口径由源负责维持（见 flac_source.cj 的"虚拟偏移"说明）。
 *
 * 【内存与音频时长无关（库的核心承诺）】
 *   解码只用一块固定容量的窗口，容量由 STREAMINFO 推出（见 worstCaseFrameBytes），
 *   与文件大小、时长都无关。多数文件（4096 块 / 立体声 / 16 位）窗口约 25 KB。
 *   Ogg 源另需一块页缓存，同样**与时长无关**（Ogg 规范上限 65025 字节）。
 *
 * 【关键设计：窗口必须装得下"规范允许的最坏一帧"】
 *   FLAC 的帧长不写在流里（只能解完才知道），因此无法"按需只读一帧"。
 *   只要保证窗口容得下最坏一帧，**回填就永远只发生在帧边界**，
 *   位置记账随之变得不可能错位 —— 这是本实现刻意选择的约束，
 *   而不是为了避免扩容逻辑而做的妥协。
 *
 * 【为什么需要 pending 缓冲】
 *   `readF32Into(bytes, frames)` 的 frames 由调用方给（当前是 16384），
 *   不一定正好是帧边界的整数倍；而一帧一旦解码就必须整体消费（游标已推进）。
 *   因此把"本帧装不下"的尾部样本留在 pending 里，下次调用先交付它。
 *   这同时让 seek 到"帧中间"成为可能（见 seekToFrame）。
 *
 * 【此前 "本版明确未做" 的两项均已补齐】
 *   1. 帧头 CRC-8 与帧尾 CRC-16 的**校验**（见表 flac_crc.cj，在流式层调用）；
 *   2. SEEKTABLE 索引定位，含无该块时的"重开 + 向前解码"回退
 *      （见 seekToFrame 与 seekPointAtOrBefore）。
 *   两项都是为了"换内核之后检测能力与定位能力不下降"：初版正是拿它与第三方 C 库
 *   做逐样本、逐落点对照，才敢说"不下降"。第三方 C 库移除后这份对照改由
 *   **独立第三方解码器的 golden 基准**承担（见 src/test/golden_support_test.cj）。
 * ========================================================================== */

/// f32 样本的字节数。
private let PCM_BYTES_PER_SAMPLE: Int64 = 4

/// 判定"窗口已无可用数据"的最小剩余字节数。
///
/// 一个 FLAC 帧头最少也要约 5 字节（同步码 + 字段 + CRC-8），
/// 加帧尾 CRC-16 与至少一个样本，取 16 作为保守下限：
/// 剩余不足 16 字节便不可能再构成一帧。
private let FLAC_MIN_FRAME_BYTES: Int64 = 16

/// 窗口容量的下限（避免极短视频或异常 STREAMINFO 给出过小的窗口）。
private let FLAC_MIN_WINDOW_BYTES: Int64 = 8192

/// VORBIS_COMMENT（标签载体）块类型号，与 meta 层的约定一致（flac_meta.cj）。
protected let FLAC_BLOCK_VORBIS_COMMENT: Int64 = 4

/// PICTURE（封面）块类型号。
protected let FLAC_BLOCK_PICTURE: Int64 = 6

/// 单个标签块缓存的上限（字节）。
///
/// 块长度是文件里的 24 位字段、未经验证（理论最大 16 MB），按它直接分配
/// 会中招「声明长度远超实际」的畸形文件 —— 与 SEEKTABLE 截断防的是同一类
/// 问题。超限块跳过缓存、照旧 skip：封面/注释缺失只影响标签完整性，
/// 不影响解码正确性，截断比报错更合适。8 MB 已远超正常封面（几百 KB 量级）。
protected let FLAC_TAG_BLOCK_CACHE_LIMIT: Int64 = 8 * 1024 * 1024

/// 元数据扫描时顺带收集的标签块（VORBIS_COMMENT + 全部 PICTURE 块体）。
///
/// `vorbis` 为 None 表示块链中没有 VORBIS_COMMENT 块（或被上限挡下）；
/// `pics` 按出现顺序排列，交 meta 层的 `flacTagFromBlocks` 按既有优先级装配。
protected class FlacTagBlocks {
    protected let vorbis: ?Array<UInt8>
    protected let pics: ArrayList<Array<UInt8>>

    protected init(vorbis: ?Array<UInt8>, pics: ArrayList<Array<UInt8>>) {
        this.vorbis = vorbis
        this.pics = pics
    }
}

/// 规范允许的最坏一帧的字节数 —— 用于确定窗口容量。
///
/// 最坏情况：所有声道都用 VERBATIM（未压缩）存储，且 side 声道多一位。
///   maxBlockSize × channels × 每样本字节数 + 帧头尾余量
///
/// 取规范上限会让窗口偏大（8 声道 32 位下约 2.6 MB），但它**有界且与时长无关**，
/// 这正是本库的内存承诺；多数文件只有几十 KB。
private func worstCaseFrameBytes(info: FlacStreamInfo): Int64 {
    let bits = info.bitsPerSample + 1
    let bytesPerSample = (bits + 7) / 8
    let bytes = info.maxBlockSize * info.channels * bytesPerSample + 64
    if (bytes < FLAC_MIN_WINDOW_BYTES) {
        FLAC_MIN_WINDOW_BYTES
    } else {
        bytes
    }
}

/// 窗口容量 = 最坏一帧的字节数 × 4，且不低于 64 KiB。
///
/// 【为什么必须大于"最坏一帧"】
///   解码前要保证的不变式是「从游标起到窗口末端至少还有最坏一帧的空间」
///   （见 decodeNextFrame）。而每次回填都要把未消费数据前移到窗口头部，
///   回填越频繁、这份拷贝开销越大。窗口取 4 倍于最坏帧后，
///   平均每约 3 帧才回填一次（每帧摊到的拷贝量约为 1/4 个窗口），
///   而内存仍是有界的、与时长无关 —— 多数文件的窗口为 64 KiB。
private func windowBytes(info: FlacStreamInfo): Int64 {
    let byMultiple = worstCaseFrameBytes(info) * 4
    let preferred: Int64 = 64 * 1024
    if (byMultiple < preferred) {
        preferred
    } else {
        byMultiple
    }
}

/// 纯仓颉 FLAC 解码内核。
protected class PureFlacKernel <: FlacDecodeKernel {
    private let _path: String
    private let _info: FlacStreamInfo

    /// 固定容量窗口（与时长无关）。
    private let _window: Array<UInt8>

    /// 规范允许的最坏一帧的字节数。
    ///
    /// 它是窗口不变式的基准：**从游标起到窗口有效末端，必须至少有这么多字节**，
    /// 或者已到文件末尾。少了就会出现"帧起点在窗口内、终点在窗口外"，
    /// 而 decodeFrame 会读到窗口有效长度之外并报截断 —— 这正是本实现初版
    /// 的缺陷成因（详见 decodeNextFrame 的说明）。
    private let _worstFrameBytes: Int64

    /// 窗口上的位读取器（每次回填后重设位置与有效长度）。
    private let _reader: BitReader

    /// 归一化分母 2^(位深-1)，与主流解码器口径一致。
    private let _scale: Float32

    /// 窗口 [0, _valid) 为有效数据。
    private var _valid: Int64 = 0

    /// 窗口第 0 字节对应的文件偏移。
    private var _windowFileOffset: Int64 = 0

    /// 下一个待解帧的字节偏移（始终落在帧边界上）。
    private var _cursor: Int64 = 0

    /// 首个音频帧的字节偏移（seek 回退时用）。
    private let _firstFrameOffset: Int64

    /// SEEKTABLE 给出的定位点（按样本号升序；**可能为空** —— 该块是可选的）。
    ///
    /// 为空时 seek 退化为"重开 + 从头向前解码"，与接 SEEKTABLE 之前完全一致，
    /// 正确性不受影响：该块只影响 seek 要解码多少帧。
    private var _seekPoints: ArrayList<FlacSeekPoint>

    /// 自上次定位（打开文件或 seek）以来已解码的帧数。
    ///
    /// 【为什么需要这个计数】SEEKTABLE 的全部作用是**少解码几帧**，
    /// 而这从解码结果上完全看不出来（两条路径必须给出同样的音频）。
    /// 没有它，"接了 SEEKTABLE"与"接了但从未生效"在测试里无法区分。
    private var _framesSinceReposition: Int64 = 0

    /// 已交付（或已跳过）的样本数（每声道计时）。seek 与结束判断都用它。
    private var _deliveredFrames: Int64 = 0

    /// 源是否已被读到尽头（某次回填尝试过读、却一个字节都没补进来）。
    ///
    /// 【为什么必须记这一笔，而不是用"窗口剩余多少"代替】
    ///   长度不可知的流（流式编码的原生 FLAC，以及**所有** Ogg 封装的 FLAC ——
    ///   后者的 STREAMINFO 总样本数恒为 0）只能靠"没有数据了"判断结束。
    ///   而"窗口剩余不足一帧"这个信号在**首次回填之前**同样成立（剩余为 0），
    ///   拿它当结束判据会把"还没开始读"误判成"已经读完"。
    private var _sourceExhausted: Bool = false

    /// 字节来源（原生裸文件，或 Ogg 页体重建流）—— 本类不关心是哪一种。
    private var _source: ByteSource
    private var _closed: Bool = false

    /// pending：上一帧未能交付的交错 f32 样本，及其已读位置。
    private var _pending: Array<Float32> = Array<Float32>(0, repeat: 0.0)
    private var _pendingRead: Int64 = 0

    /// 交付用复用缓冲：interleave 的目的地，随后经 `f32SliceToBytes`
    /// 一趟转写字节视图。
    ///
    /// 【为什么复用而不是每帧新建】每帧 new 一个 blockSize*channels 的 f32
    /// 数组是输出链最大的一笔重复分配（4096 块立体声 32 KiB/帧），分配的
    /// 清零写也计入访存地板（flac_perf_micro_test 的 V2 记录）。容量只增
    /// 不减，上界 = maxBlockSize*channels*4 字节（8 声道 32 位下 128 KiB），
    /// 有界且与音频时长无关 —— 与字节窗口的内存承诺一致。
    private var _scratch: Array<Float32> = Array<Float32>(0, repeat: 0.0)

    /// 取容量 ≥ `n` 的复用缓冲（不足时扩容一次，之后原地复用）。
    private func scratchFor(n: Int64): Array<Float32> {
        if (_scratch.size < n) {
            _scratch = Array<Float32>(n, repeat: 0.0)
        }
        _scratch
    }

    /// 帧内整数工作缓冲池（见 flac_frame.cj 的 `FlacScratch`）。
    /// 原先每帧要新建 5~7 个 blockSize 级 Int64 数组，FLACPHASE 实测占整帧约 11.5%。
    private let _frameScratch = FlacScratch()

    /// 打开文件并解析元数据。数据损坏、容器不匹配或编码不受支持时抛异常。
    ///
    /// `oggWrapped` 由调用方（facade）传入 —— 容器已经探测过一次，
    /// 这里不重新识别：两个判断点一旦分歧，就会出现"按 A 判定的容器、
    /// 按 B 选的字节源"这种最难查的错。
    protected init(path: String, oggWrapped: Bool) {
        // 容器差异**只体现在这一处**：字节是裸文件本身，还是 Ogg 页体的重建流。
        // this(...) 委托必须是构造器首条语句，故源在委托表达式里构建。
        this(if (oggWrapped) {
            OggFlacByteSource(path)
        } else {
            FileByteSource(path)
        }, path)
    }

    /// 从**调用方提供的字节源**构造（openBytes 内存直通用）。
    ///
    /// 源的所有权移入内核：失败时关闭，成功后随内核生命周期关闭。
    /// `path` 仅用于错误信息与 `FlacFormatReader` 的路径标识
    /// （内存源时传 `<memory:flac>` / `<memory:ogg>` 这类可读标识）。
    protected init(source: ByteSource, path: String) {
        this._path = path
        let (info, firstFrameOffset, seekPoints, tags) = PureFlacKernel.readMetadataOrClose(source, true)

        this._info = info
        this._source = source
        this._firstFrameOffset = firstFrameOffset
        this._seekPoints = seekPoints
        this._tagBlocks = tags
        this._cursor = firstFrameOffset
        this._windowFileOffset = firstFrameOffset
        this._worstFrameBytes = worstCaseFrameBytes(info)
        this._window = Array<UInt8>(windowBytes(info), repeat: 0)
        this._reader = BitReader(this._window)
        this._scale = Float32(Int64(1) << (info.bitsPerSample - 1))

        // Ogg/FLAC 的 STREAMINFO 常把 total_samples 写成 0（ffmpeg 即如此），
        // 此时用末页 granule 补出总样本数；扫描后源已 reopen 到元数据起点，
        // 必须再跳过元数据区回到首帧，否则后续帧解码会从错误位置开始。
        if (info.totalSamples <= 0) {
            if (let Some(ogg) <- (source as OggFlacByteSource)) {
                let scanned = ogg.scanTotalSamples()
                if (scanned > 0) {
                    this._totalSamplesOverride = scanned
                    source.skip(firstFrameOffset)
                    this._cursor = firstFrameOffset
                    this._windowFileOffset = firstFrameOffset
                    this._valid = 0
                    this._sourceExhausted = false
                    this._deliveredFrames = 0
                }
            }
        }
    }

    /// Ogg/FLAC 用末页 granule 补出的总样本数；0 表示没有补（原生 FLAC 恒 0）。
    private var _totalSamplesOverride: Int64 = 0

    /// 元数据扫描时缓存的标签块（见 readMetadata 的 collectTags 说明）。
    /// metadata() 据此**零 I/O** 装配标签。
    private let _tagBlocks: ?FlacTagBlocks

    /// 缓存的标签块（构造时即收集，恒非 None —— init 路径总以 collectTags=true 扫描）。
    protected func cachedTagBlocks(): ?FlacTagBlocks {
        _tagBlocks
    }

    // ------------------------------------------------------------------
    // 元数据：流式解析（不把整个头部载入内存 —— 封面块可达 MB 级）
    // ------------------------------------------------------------------

    /// 解析元数据；失败时**先关闭源再抛出**。
    ///
    /// 构造失败的实例永远不会被使用者持有，也就没人能再调用 close()，
    /// 句柄会随之泄漏 —— 表现为该文件无法被删除或移动（FlacFormatReader.init
    /// 的注释记录了同一类现象）。把清理收在这里，init 因而保持一条直线。
    private static func readMetadataOrClose(source: ByteSource, collectTags: Bool): (FlacStreamInfo, Int64, ArrayList<FlacSeekPoint>, 
        ?FlacTagBlocks) {
        let parsed = try {
            PureFlacKernel.readMetadata(source, collectTags)
        } catch (e: Exception) {
            source.close()
            throw e
        }
        parsed
    }

    /// 解析元数据块链，返回 (STREAMINFO, 首帧字节偏移, SEEKTABLE 定位点, 标签块缓存)。
    /// 返回时**源的读取位置**恰好落在首帧起点。
    ///
    /// SEEKTABLE 是可选块：没有时返回空列表，seek 退化为从头解码（正确性不受影响）。
    ///
    /// `collectTags` 决定是否顺带缓存标签块（VORBIS_COMMENT / PICTURE 块体）：
    ///   - init 路径传 `true` —— 此时扫过块链，读块体的边际成本是零，
    ///     缓存下来后 `FlacFormatReader.metadata()` 即可零 I/O 工作，
    ///     内存直通（openBytes）也不再依赖文件路径；
    ///   - repositionTo / rewind 的重扫传 `false` —— 那两次只为校验 STREAMINFO
    ///     未变，缓存标签纯属浪费（封面块可达 MB 级）。
    ///
    /// 【缓存上限】块长度是文件里的 24 位字段、未经验证（与 SEEKTABLE 的处理
    /// 同一风险），故单块超过 `FLAC_TAG_BLOCK_CACHE_LIMIT` 时**跳过缓存**、
    /// 照旧 skip —— 超大封面宁可取不到，也不做无界分配。
    private static func readMetadata(source: ByteSource, collectTags: Bool): (FlacStreamInfo, Int64, ArrayList<FlacSeekPoint>, 
        ?FlacTagBlocks) {
        // 标记 + 首块头（复用经过测试的 parseStreamInfo，故按它期望的布局拼接）
        let prefix = source.readExact(FLAC_MARKER_SIZE + 4)
        let firstLen = (Int64(prefix[FLAC_MARKER_SIZE + 1]) << 16) | (Int64(prefix[FLAC_MARKER_SIZE + 2]) << 8) | Int64(prefix[FLAC_MARKER_SIZE +
                3])
        if (firstLen <= 0 || firstLen > 4096) {
            throw CorruptedFileException("FLAC 首块长度 ${firstLen} 异常")
        }
        let body = source.readExact(firstLen)

        let assembled = Array<UInt8>(FLAC_MARKER_SIZE + 4 + firstLen, repeat: 0)
        var i: Int64 = 0
        while (i < FLAC_MARKER_SIZE + 4) {
            assembled[i] = prefix[i]
            i += 1
        }
        i = 0
        while (i < firstLen) {
            assembled[FLAC_MARKER_SIZE + 4 + i] = body[i]
            i += 1
        }
        let info = parseStreamInfo(assembled)

        // 跳过其余元数据块；其中 SEEKTABLE（类型 3）要读出来供 seek 使用，
        // VORBIS_COMMENT（4）/ PICTURE（6）在 collectTags 时读体缓存
        var seekPoints = ArrayList<FlacSeekPoint>()
        var vorbis: ?Array<UInt8> = None
        let pics = ArrayList<Array<UInt8>>()
        var isLast = (Int64(prefix[FLAC_MARKER_SIZE]) & 0x80) != 0
        var offset = FLAC_MARKER_SIZE + 4 + firstLen
        var guard: Int64 = 0
        while (!isLast) {
            guard += 1
            if (guard > 1024) {
                throw CorruptedFileException("FLAC 元数据块数量异常（超过 1024 块）")
            }
            let h = source.readExact(4)
            isLast = (Int64(h[0]) & 0x80) != 0
            let blockType = Int64(h[0]) & 0x7F
            let len = (Int64(h[1]) << 16) | (Int64(h[2]) << 8) | Int64(h[3])

            if (blockType == FLAC_BLOCK_SEEKTABLE && len > 0) {
                // 【只读入上限内的部分】块长度是文件里的 24 位字段、未经验证，
                // 按它直接分配会中招（与「声明长度远超实际」那类健壮性用例
                // 防的是同一个问题）。
                // 且截断必须**对齐到 18 的整数倍**：否则解析器会看到"长度非整数倍"
                // 而判为损坏 —— 那是我们自己截断造成的，不该报成文件损坏。
                let capped = if (len > FLAC_SEEKTABLE_MAX_BYTES) {
                    FLAC_SEEKTABLE_MAX_BYTES
                } else {
                    len
                }
                let want = (capped / FLAC_SEEKPOINT_LENGTH) * FLAC_SEEKPOINT_LENGTH
                if (want > 0) {
                    seekPoints = parseSeekTable(source.readExact(want))
                }
                source.skip(len - want)
            } else if (collectTags && blockType == FLAC_BLOCK_VORBIS_COMMENT && len > 0 && vorbis.isNone() && len <=
                FLAC_TAG_BLOCK_CACHE_LIMIT) {
                vorbis = Some(source.readExact(len))
            } else if (collectTags && blockType == FLAC_BLOCK_PICTURE && len > 0 && len <= FLAC_TAG_BLOCK_CACHE_LIMIT) {
                pics.add(source.readExact(len))
            } else {
                source.skip(len)
            }
            offset += 4 + len
        }
        let tags: ?FlacTagBlocks = if (collectTags) {
            Some(FlacTagBlocks(vorbis, pics))
        } else {
            None
        }
        (info, offset, seekPoints, tags)
    }

    // ------------------------------------------------------------------
    // 窗口回填
    // ------------------------------------------------------------------

    /// 从游标到窗口有效末端的字节数。
    private func remainingFromCursor(): Int64 {
        _windowFileOffset + _valid - _cursor
    }

    /// 窗口内是否还有未消费的字节。
    private func hasBuffered(): Bool {
        remainingFromCursor() > 0
    }

    /// 回填窗口：把未消费数据前移，再从**字节源**补足。
    ///
    /// 只在帧边界调用（一帧是原子解码的，游标不会停在帧中间）。
    /// 若已到文件末尾则补不进数据，`_valid` 保持为前移后的长度。
    private func pageIn(): Unit {
        let keep = _windowFileOffset + _valid - _cursor
        if (keep < 0) {
            throw CorruptedFileException("FLAC 窗口记账异常（游标越过窗口末端）")
        }

        // 前移未消费数据
        if (keep > 0 && _cursor > _windowFileOffset) {
            let from = _cursor - _windowFileOffset
            var i: Int64 = 0
            while (i < keep) {
                _window[i] = _window[from + i]
                i += 1
            }
        }
        _windowFileOffset = _cursor
        _valid = keep

        // 补足窗口。read 只能写入数组起始处，故经长度恰好为"所需字节数"的
        // 临时缓冲读取 —— 这样不会读过窗口末端而丢掉文件位置。
        var gained: Int64 = 0
        var attempts: Int64 = 0
        while (_valid < _window.size) {
            attempts += 1
            let need = _window.size - _valid
            let scratch = Array<UInt8>(need, repeat: 0)
            let got = _source.readSome(scratch)
            if (got <= 0) {
                break
            }
            var i: Int64 = 0
            while (i < got) {
                _window[_valid + i] = scratch[i]
                i += 1
            }
            _valid += got
            gained += got
        }

        // 尝试过读取却一个字节都没补进来 —— 源已到尽头（见 _sourceExhausted 说明）
        if (attempts > 0 && gained == 0) {
            _sourceExhausted = true
        }

        _reader.limitTo(_valid)
    }

    /// 是否已到达数据末尾。
    ///
    /// 两条判据，对应两类流：
    ///   有长度声明（绝大多数原生 FLAC）—— 已交付帧数达到声明值即结束；
    ///   无长度声明（流式编码的原生 FLAC、**所有** Ogg 封装的 FLAC）——
    ///     必须"**源已耗尽** 且 窗口剩余不足一帧"才算结束。
    ///
    /// 【那个"源已耗尽"不能省】历史版本只判"剩余不足一帧"，于是**首次回填
    ///   之前**（剩余为 0）就被判成已结束 —— 整条流解出 0 个样本且不报错。
    ///   它长期没暴露：原生素材都由两遍编码器写入了总样本数，而总样本数
    ///   恒为 0 的 Ogg-FLAC 此前走第三方 C 库，未经过这里。切到纯仓颉 Ogg 源
    ///   时它立刻显形，现由 oggWrappedMatchesFfi 用例钉住。
    private func atEnd(): Bool {
        if (_info.totalSamples > 0) {
            return _deliveredFrames >= _info.totalSamples
        }
        _sourceExhausted && remainingFromCursor() < FLAC_MIN_FRAME_BYTES
    }

    /// 解码下一帧（必要时先回填）。
    ///
    /// 【不变式：从游标起到窗口末端，至少要有"最坏一帧"的空间】
    ///
    /// 初版只判断"窗口里还有没有数据"，那是**不够的**。当时的推理是
    /// "窗口容得下最坏一帧，所以回填之后下一帧必然装得下" —— 但这只对
    /// **回填后的第一帧**成立：窗口被后续帧逐段消费后，游标会渐渐逼近窗口
    /// 末端，直到剩余空间装不下一帧；而此时 `hasBuffered()` 仍为真
    /// （游标确实在窗口内），于是根本不触发回填，decodeFrame 一路读到窗口
    /// 有效长度之外，报"FLAC 比特流截断（需 1 位，仅剩 0 位）"。
    ///
    /// 实测证据（diagnosticState 的输出）：
    ///   游标=19794  窗口起点=8286  有效长度=12352
    ///   => 游标在窗口内，但到窗口末端只剩 844 字节，而该帧约 1.1 KB。
    ///
    /// 修正后判据改为"剩余空间是否够一帧"，回填因此发生在真正需要的时候。
    /// 到文件末尾时补不进数据，此时剩余数据本身就是最后一帧（合法文件），
    /// 或文件确实被截断（由 decodeFrame 报错，语义正确）。
    private func decodeNextFrame(): ?FlacFrame {
        if (remainingFromCursor() < _worstFrameBytes) {
            pageIn()
            if (!hasBuffered()) {
                return None
            }
        }
        let startInWindow = _cursor - _windowFileOffset
        _reader.seekToBit(startInWindow * 8)
        let tFrame0 = flacPhaseNow()
        let frame = decodeFrame(_reader, _info, scratch: _frameScratch)
        if (MP3_PHASE.enabled) {
            FLAC_PHASE.frameNs += (flacPhaseNow() - tFrame0)
            flacPhaseFrameDone()
        }

        let tCrc0 = if (MP3_PHASE.enabled) {
            flacPhaseNow()
        } else {
            0
        }
        verifyFrameCrc(startInWindow, frame.headerEndByte, frame.frameEndByte)
        if (MP3_PHASE.enabled) {
            flacPhaseAddCrc(flacPhaseNow() - tCrc0)
        }
        _framesSinceReposition += 1

        // 游标推进到帧尾（帧体在 CRC-16 前已按规范字节对齐，这里再向上取整保险）
        let endBit = _reader.bitPosition()
        _cursor = _windowFileOffset + (endBit + 7) / 8
        frame
    }

    /// 校验刚解出的一帧的帧头 CRC-8 与帧尾 CRC-16。
    ///
    /// 【为什么在流式层做，而不是帧解码器里】
    ///   重算 CRC 需要帧的**原始字节**，而帧解码器只持有位读取器。
    ///   这里是唯一同时握有窗口字节、帧起点偏移与位读取器位置的地方 ——
    ///   这也是 flac_frame.cj 里那句"将在流式内核中接入"所指向的落点。
    ///
    /// 【为什么两个都校验】
    ///   帧头 CRC-8 覆盖 `[帧起点, CRC 字节之前)`；帧尾 CRC-16 覆盖**整帧**
    ///   （含帧头及其 CRC-8）。参考实现两者都校验，补齐后才算检测能力不下降：
    ///   损坏的文件必须在此明确抛错，而不是产出听起来"差不多"的样本。
    ///
    /// 【越界即异常】帧尾超出窗口有效长度说明解析位置已经错了，
    ///   此时若照常算 CRC 会读到窗口尾部的**上一轮残留字节**（见 BitReader
    ///   对 _bitLimit 的说明），算出个看似合理的值反而更难查。
    private func verifyFrameCrc(frameStartByte: Int64, headerEndByte: Int64, frameEndByte: Int64): Unit {
        let where_ = "文件偏移 ${_windowFileOffset + frameStartByte} 处"

        if (headerEndByte > _valid || frameEndByte > _valid) {
            throw CorruptedFileException(
                "FLAC 帧超出窗口有效长度（${where_}：帧头止于 ${headerEndByte}、帧尾止于 ${frameEndByte}，有效 ${_valid}）")
        }

        // ---- 帧头 CRC-8：CRC 字节紧跟在被覆盖区间之后 ----
        let crc8Expected = crc8Of(_window, frameStartByte, headerEndByte - 1)
        let crc8Actual = _window[headerEndByte - 1]
        if (crc8Expected != crc8Actual) {
            throw CorruptedFileException(
                "FLAC 帧头 CRC-8 校验失败（${where_}：计算 ${crc8Expected}，文件记录 ${crc8Actual}）")
        }

        // ---- 帧尾 CRC-16：大端两字节，紧跟在被覆盖区间之后 ----
        let crc16Expected = crc16Of(_window, frameStartByte, frameEndByte - 2)
        let crc16Actual = (UInt16(_window[frameEndByte - 2]) << 8) | UInt16(_window[frameEndByte - 1])
        if (crc16Expected != crc16Actual) {
            throw CorruptedFileException(
                "FLAC 帧尾 CRC-16 校验失败（${where_}：计算 ${crc16Expected}，文件记录 ${crc16Actual}）")
        }
    }

    // ------------------------------------------------------------------
    // FlacDecodeKernel 实现
    // ------------------------------------------------------------------

    public func sampleRate(): Int64 {
        _info.sampleRate
    }

    public func channels(): Int64 {
        _info.channels
    }

    public func bitsPerSample(): Int64 {
        _info.bitsPerSample
    }

    /// 总帧数；**0 表示不可知**（与内核接口约定一致）。
    public func totalFrames(): Int64 {
        if (_info.totalSamples > 0) {
            _info.totalSamples
        } else {
            _totalSamplesOverride
        }
    }

    /// 数据是否"声明了总长却提前耗尽"。
    ///
    /// `decodeNextFrame()` 返回 None 有两种含义：正常到达流末尾，或文件被截断
    /// （STREAMINFO 声明了 totalSamples，或 Ogg-FLAC 末页 granule 给出了总长，
    /// 但实际数据先读完）。按契约 None 只能表示正常结束，截断必须抛异常，
    /// 否则 readAll()/readFrames() 会把"少了一半的文件"当作正常解码结果返回。
    private func isTruncated(): Bool {
        let declared = if (_info.totalSamples > 0) {
            _info.totalSamples
        } else {
            _totalSamplesOverride
        }
        declared > 0 && _deliveredFrames < declared
    }

    public func readF32Into(bytes: Array<UInt8>, frames: Int64): Int64 {
        checkOpen()
        if (frames <= 0 || bytes.size < PCM_BYTES_PER_SAMPLE) {
            return 0
        }
        let channels = _info.channels
        let capacityFrames = bytes.size / (channels * PCM_BYTES_PER_SAMPLE)
        let want = if (frames < capacityFrames) {
            frames
        } else {
            capacityFrames
        }
        if (want <= 0) {
            throw DecodeException("PCM 缓冲区过小（${bytes.size} 字节）")
        }

        var produced: Int64 = 0
        var byteOffset: Int64 = 0

        // 1) 先交付 pending（上一帧的尾部）—— 直接从 pending 区间写字节视图，
        //    不再复制出 slice 数组（输出链减趟）
        if (_pendingRead < _pending.size) {
            let available = (_pending.size - _pendingRead) / channels
            var take = want
            if (take > available) {
                take = available
            }
            f32SliceToBytes(_pending, _pendingRead, take * channels, bytes, byteOffset)
            byteOffset += take * channels * PCM_BYTES_PER_SAMPLE
            _pendingRead += take * channels
            produced += take
            if (_pendingRead >= _pending.size) {
                _pending = Array<Float32>(0, repeat: 0.0)
                _pendingRead = 0
            }
        }

        // 2) 逐帧解码
        while (produced < want && !atEnd()) {
            let frame = match (decodeNextFrame()) {
                case Some(f) => f
                case None =>
                    // 声明了总长却先读到 EOF = 文件被截断，不能当正常结束
                    if (isTruncated()) {
                        let declared = if (_info.totalSamples > 0) {
                            _info.totalSamples
                        } else {
                            _totalSamplesOverride
                        }
                        throw CorruptedFileException(
                            "FLAC 数据提前结束：声明 ${declared} 帧，仅解出 ${_deliveredFrames} 帧")
                    }
                    break
            }

            let total = frame.blockSize * channels
            let startSample: Int64 = 0
            let needFrames = want - produced
            if (needFrames >= frame.blockSize) {
                // 整帧交付：interleave 进复用缓冲，一趟转写字节视图
                // （此前是 新建 chunk → f32ToBytes 新建字节数组 → 逐字节拷贝，
                //   共 4 趟访存 + 2 次分配；现为 2 趟 + 0 次）
                let chunk = scratchFor(total)
                interleave(frame, chunk, startSample, frame.blockSize)
                f32SliceToBytes(chunk, 0, total, bytes, byteOffset)
                byteOffset += total * PCM_BYTES_PER_SAMPLE
                produced += frame.blockSize
                _deliveredFrames += frame.blockSize
            } else {
                // 只交付前 needFrames 帧，其余留 pending（复用同一 scratch）
                let headLen = needFrames * channels
                let head = scratchFor(headLen)
                interleave(frame, head, 0, needFrames)
                f32SliceToBytes(head, 0, headLen, bytes, byteOffset)
                byteOffset += headLen * PCM_BYTES_PER_SAMPLE
                produced += needFrames

                let rest = frame.blockSize - needFrames
                _pending = Array<Float32>(rest * channels, repeat: 0.0)
                interleave(frame, _pending, needFrames, rest)
                _pendingRead = 0
                _deliveredFrames += frame.blockSize
            }
        }

        produced
    }

    public func seekToFrame(index: Int64): Bool {
        checkOpen()
        if (index < 0) {
            return false
        }
        if (_info.totalSamples > 0 && index >= _info.totalSamples) {
            return false
        }

        _framesSinceReposition = 0
        // pending 里可能是"上一帧的尾部"或"上次 seek 留下的帧中间数据"。
        // 任何 seek 都必须丢弃它并按目标重建；否则在走 SEEKTABLE 重定位的
        // 分支上（原实现只在"向前不重开"分支清）会把旧 pending 当作新位置的
        // 数据交付，造成静默错位。
        _pending = Array<Float32>(0, repeat: 0.0)
        _pendingRead = 0

        // 定位策略：能用 SEEKTABLE 就用它。
        //
        // 定位点记的是"该帧第一个样本号"与"相对**首帧**的字节偏移"，
        // 因此落点是 文件偏移 = 首帧偏移 + 点偏移、样本位置 = 点的样本号；
        // 之后仍要逐帧前进到目标（目标通常落在定位点之后）。
        //
        // 【只在确实能少解码时才用】否则"向前 seek一小段"反而会白白重开文件：
        //   - 目标在当前样本位置**之前**：本来就必须重开（窗口只前向回填，
        //     文件流也不支持后退），此时用最近的定位点比回到首帧划算；
        //   - 定位点在当前样本位置**之后**：它比我们更接近目标，跳过去更省。
        let point = seekPointAtOrBefore(index)
        var repositioned = false
        if (let Some(p) <- point) {
            if (p.sampleNumber > _deliveredFrames || index < _deliveredFrames) {
                if (!repositionTo(p.streamOffset, p.sampleNumber)) {
                    return false
                }
                repositioned = true
            }
        }

        if (!repositioned) {
            if (index < _deliveredFrames) {
                // 回退需要重开文件：窗口只前向回填，文件流也不支持后退
                if (!rewind()) {
                    return false
                }
            }
        }

        // 逐帧前进到目标：目标可能落在帧中间，此时把该帧的尾部留作 pending。
        // 用显式条件变量而不是 `while (true)`：后者会让函数末端的可达性
        // 依赖编译器的推断，实测在本 SDK 上会报 mismatched types。
        var positioned = false
        while (!positioned) {
            let frameStart = _deliveredFrames
            let frame = match (decodeNextFrame()) {
                case Some(f) => f
                case None =>
                    if (isTruncated()) {
                        throw CorruptedFileException("FLAC 定位途中数据提前结束（目标帧 ${index} 超出实际数据）")
                    }
                    return false
            }
            let frameEnd = frameStart + frame.blockSize
            if (index < frameEnd) {
                let skip = index - frameStart
                if (skip == 0) {
                    // 正好落在帧边界：整帧留作 pending，下次调用原样交付
                    _pending = Array<Float32>(frame.blockSize * _info.channels, repeat: 0.0)
                    interleave(frame, _pending, 0, frame.blockSize)
                } else {
                    // 落在帧中间：丢掉前 skip 个样本，其余留作 pending
                    let rest = frame.blockSize - skip
                    _pending = Array<Float32>(rest * _info.channels, repeat: 0.0)
                    interleave(frame, _pending, skip, rest)
                }
                _pendingRead = 0
                // _deliveredFrames 的口径是"内核已产出的样本末端"，而不是
                // "下一次交付的起点"。pending 已包含 [index, frameEnd) 的全部样本，
                // 因此这里必须记 frameEnd（原实现记 index，后续整帧交付会少加
                // rest 个样本 → 再次 seek 时按错误位置前进、静默丢/重样本）。
                _deliveredFrames = frameEnd
                positioned = true
            } else {
                _deliveredFrames = frameEnd
            }
        }
        true
    }

    public func close(): Unit {
        if (!_closed) {
            _closed = true
            _source.close()
        }
    }

    public func isClosed(): Bool {
        _closed
    }

    /// 【仅供诊断】窗口与游标的当前状态。
    ///
    /// 返回 (游标, 窗口起点, 有效长度, 首帧偏移, 已交付样本数)。
    ///
    /// 为什么要暴露这些内部量：`readF32Into` 抛出的"比特流截断"只给一个位偏移，
    /// 无法区分三种完全不同的成因 ——
    ///   (a) 帧跨越了窗口末端（"窗口容得下最坏一帧"这一前提被违反）；
    ///   (b) 游标记账错（少消费了字节，导致下一帧从数据中间开始）；
    ///   (c) 结束判定错（声明的总样本数与实际帧数之和不等，多解了一帧）。
    /// 有了这四个数就能直接判定，而不必靠猜。
    protected func diagnosticState(): (Int64, Int64, Int64, Int64, Int64) {
        (_cursor, _windowFileOffset, _valid, _firstFrameOffset, _deliveredFrames)
    }

    /// 解析到的 SEEKTABLE 定位点数（0 = 该文件没有这个可选块）。
    protected func seekPointCount(): Int64 {
        _seekPoints.size
    }

    /// 自上次 seek 以来已解码的帧数。
    ///
    /// 供测试证明 SEEKTABLE **确实被用上**：定位点命中时这个数应远小于
    /// "从头解码到目标"所需的帧数，而解码结果两者必须完全一致。
    protected func framesSinceReposition(): Int64 {
        _framesSinceReposition
    }

    // ------------------------------------------------------------------
    // 内部辅助
    // ------------------------------------------------------------------

    /// 找出样本号 ≤ `index` 的最后一个定位点（表为空、或没有这样的点则为 None）。
    ///
    /// 定位点在解析时已校验为按样本号升序，故用二分查找。
    private func seekPointAtOrBefore(index: Int64): ?FlacSeekPoint {
        var lo: Int64 = 0
        var hi: Int64 = _seekPoints.size
        while (lo < hi) {
            let mid = (lo + hi) / 2
            if (_seekPoints[mid].sampleNumber <= index) {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        if (lo == 0) {
            return None
        }
        Some(_seekPoints[lo - 1])
    }

    /// 重开文件、跳到"首帧偏移 + 定位点偏移"处，并把样本位置设为该点的样本号。
    ///
    /// 【为什么是重开而不是移动文件指针】与 rewind 同理：窗口只前向回填，
    /// 文件流也不支持后退，而定位点可能落在当前读取位置之前。
    ///
    /// 【为什么还要把文件跳过相应字节】重开后文件位置在**首帧**，
    /// 而游标要指向定位点。若只改游标不动文件位置，下次回填就会从首帧读数据、
    /// 却按定位点记账 —— 结果是静默的错位音频（本文件其它地方踩过同类坑）。
    private func repositionTo(offsetFromFirstFrame: Int64, sampleNumber: Int64): Bool {
        _source.reopen()
        let (info, firstFrameOffset, seekPoints, _) = PureFlacKernel.readMetadata(_source, false)
        if (info.totalSamples != _info.totalSamples || info.sampleRate != _info.sampleRate ||
            info.channels != _info.channels || info.bitsPerSample != _info.bitsPerSample ||
            info.maxBlockSize != _info.maxBlockSize) {
            return false // 文件在两次打开之间被替换
        }

        _source.skip(offsetFromFirstFrame)
        _seekPoints = seekPoints
        _deliveredFrames = sampleNumber
        _cursor = firstFrameOffset + offsetFromFirstFrame
        _windowFileOffset = _cursor
        _valid = 0
        _sourceExhausted = false // 换了读取位置，"已耗尽"必须重新判定
        _pending = Array<Float32>(0, repeat: 0.0)
        _pendingRead = 0
        _reader.limitTo(0)
        true
    }

    /// 重开文件并回到首帧（同时清空窗口与 pending 状态）。
    private func rewind(): Bool {
        _source.reopen()
        let (info, firstFrameOffset, seekPoints, _) = PureFlacKernel.readMetadata(_source, false)
        if (info.totalSamples != _info.totalSamples || info.sampleRate != _info.sampleRate || info.channels != _info
            .channels) {
            return false // 文件在两次打开之间被替换
        }
        _seekPoints = seekPoints
        _windowFileOffset = firstFrameOffset
        _cursor = firstFrameOffset
        _valid = 0
        _sourceExhausted = false // 换了读取位置，"已耗尽"必须重新判定
        _deliveredFrames = 0
        _pending = Array<Float32>(0, repeat: 0.0)
        _pendingRead = 0
        _reader.limitTo(0)
        true
    }

    /// 把帧内 [start, start+count) 的样本按声道交错写入 out，并完成 f32 归一化。
    ///
    /// 归一化口径与主流解码器一致：sample / 2^(位深-1)。
    /// 注意 FLAC 的 8 位样本是**有符号**的（与 WAV 的无符号 8 位不同），
    /// 因此这里不能复用 pcmToF32。
    private func interleave(frame: FlacFrame, out: Array<Float32>, start: Int64, count: Int64): Unit {
        let channels = _info.channels
        var i: Int64 = 0
        while (i < count) {
            var ch: Int64 = 0
            while (ch < channels) {
                out[i * channels + ch] = Float32(frame.samples[ch][start + i]) / _scale
                ch += 1
            }
            i += 1
        }
    }

    private func checkOpen(): Unit {
        if (_closed) {
            throw ClosedResourceException("对已关闭的纯仓颉 FLAC 内核执行操作")
        }
    }
}
