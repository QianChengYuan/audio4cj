package audio4cj_cli

import audio4cj.core.*
import audio4cj.facade.AudioFile
import audio4cj.meta.Tag
import audio4cj.pcm.{AudioBuffer, WavStreamWriter}
import std.collection.*
import std.env.getCommandLine
import std.convert.*
import std.fs.*
import std.time.*

/* ============================================================================
 * audio4cj 命令行工具
 *
 * 定位：**库的能力自证** —— 不引入任何新依赖，只用公开 API 把四件事做完：
 *   info    识别容器/编码/参数（证明探测层可用）
 *   tags    读写标签（证明元数据层可用）
 *   decode  解码成 WAV（证明解码链端到端可用，且演示流式写法）
 *   bench   测吞吐（证明性能可复现，不依赖测试框架）
 *
 * 设计取舍：
 *   - 只依赖公开 API：CLI 若用了 internal/protected，就不再能证明"用户照着
 *     README 也能做到同样的事"。
 *   - 退出码遵循 Unix 惯例：0 成功、1 运行期错误（文件坏了/不支持）、
 *     2 用法错误（参数写错）。脚本据此判断，不靠解析输出文本。
 *   - 错误信息只打印一行 `错误：...`，不打印仓颉栈 —— 对终端用户栈是噪音；
 *     需要栈时用 `--debug`（打印 e.toString()）。
 * ========================================================================== */
let CLI_NAME = "audio4cj"
let CLI_VERSION = "0.1.0"

/// 标准标签键全集（打印在用法与错误提示里，避免用户猜键名）。
let TAG_KEYS = "title / artist / album / albumartist / year / genre / track / tracktotal / " +
    "disc / disctotal / lyrics / comment / composer"

main(): Int64 {
    // 不用 `main(args: Array<String>)`：仓颉 1.2.0 的 Windows 运行时在把
    // 命令行（UTF-16）转成 String 时会对非 ASCII 参数抛
    // `IllegalArgumentException: Invalid unicode scalar value`（实测 6 行
    // 最小程序即可复现）。`std.env.getCommandLine()` 走另一条解码路径，
    // 中文文件名/中文标签值都正常，因此统一从它取参数。
    let raw = getCommandLine()
    let args = if (raw.size > 1) {
        raw[1..raw.size]
    } else {
        Array<String>(0, repeat: "")
    }
    if (args.size == 0) {
        usage()
        return 2
    }

    let cmd = args[0]
    let rest = if (args.size > 1) {
        args[1..args.size]
    } else {
        Array<String>(0, repeat: "")
    }

    match (cmd) {
        case "-h" | "--help" | "help" =>
            usage();
            0
        case "-v" | "--version" | "version" =>
            println("${CLI_NAME} ${CLI_VERSION}")
            0
        case "info" => cmdInfo(rest)
        case "tags" => cmdTags(rest)
        case "decode" => cmdDecode(rest)
        case "bench" => cmdBench(rest)
        case _ =>
            eprintln("错误：未知命令（${cmd}）")
            usage()
            2
    }
}

// ---------------------------------------------------------------------------
// 参数解析
// ---------------------------------------------------------------------------

/// 解析结果：位置参数 + 选项。
///
/// 选项语法：`--name=value`、`--name value`、`-n value`。
/// 同名选项可重复出现（`--set` 需要），取值列表按出现顺序保存。
class Parsed {
    let positionals: ArrayList<String> = ArrayList<String>()
    let options: HashMap<String, ArrayList<String>> = HashMap<String, ArrayList<String>>()

    func has(name: String): Bool {
        options.contains(name)
    }

    /// 取同名选项的**最后一个**值（布尔开关取 "true"）。
    func one(name: String): ?String {
        match (options.get(name)) {
            case Some(list) =>
                if (list.size > 0) {
                    Some(list[list.size - 1])
                } else {
                    None
                }
            case None => None
        }
    }

    /// 取同名选项的**全部**值（可重复选项用）。
    func all(name: String): ArrayList<String> {
        match (options.get(name)) {
            case Some(list) => list
            case None => ArrayList<String>()
        }
    }
}

func parseArgs(args: Array<String>): Parsed {
    let p = Parsed()
    var i = 0
    while (i < args.size) {
        let a = args[i]
        var isOption = false
        var body = ""

        if (a.startsWith("--") && a.size > 2) {
            isOption = true
            body = a[2..a.size]
        } else if (a.startsWith("-") && a.size > 1 && !a.startsWith("--")) {
            isOption = true
            body = a[1..a.size]
        }

        if (isOption) {
            var name = body
            var value = "true"
            match (body.indexOf("=")) {
                case Some(eq) =>
                    name = body[0..eq]
                    value = body[eq + 1..body.size]
                case None =>
                    // `--name value`：仅当下一个 token 不像新选项时才把它当作值，
                    // 否则 `--paused --verbose` 会把 `--verbose` 吞成值。
                    if (i + 1 < args.size && !args[i + 1].startsWith("-")) {
                        value = args[i + 1]
                        i += 1
                    }
            }
            // 短选项归一化为长名，避免命令里同时判断两种写法。
            name = match (name) {
                case "o" => "out"
                case _ => name
            }
            match (p.options.get(name)) {
                case Some(list) => list.add(value)
                case None =>
                    let list = ArrayList<String>()
                    list.add(value)
                    p.options[name] = list
            }
        } else {
            p.positionals.add(a)
        }
        i += 1
    }
    p
}

// ---------------------------------------------------------------------------
// info
// ---------------------------------------------------------------------------

func cmdInfo(args: Array<String>): Int64 {
    let p = parseArgs(args)
    if (p.positionals.size != 1) {
        eprintln("用法：${CLI_NAME} info <音频文件>")
        return 2
    }

    let path = p.positionals[0]
    try {
        try (f = AudioFile.open(path)) {
            let info = f.info()
            let fmt = f.format()
            let tracks = f.tracks()

            println("文件        ${path}")
            let codecText = if (fmt.codec.isEmpty()) {
                fmt.container
            } else {
                "${fmt.container}（${fmt.codec}）"
            }
            println("容器/编码   ${codecText}")
            println("MIME        ${fmt.mimeType}")
            println("采样率      ${info.sampleRate} Hz")
            println("声道        ${info.channels}")
            println("位深        ${info.bitDepth} bit")
            let durNote = if (info.durationEstimated) {
                "（估计值）"
            } else {
                ""
            }
            println("时长        ${fmtDuration(info.durationMs)}${durNote}")
            let framesText = if (info.totalFrames < 0) {
                "未知"
            } else {
                "${info.totalFrames}"
            }
            println("总帧数      ${framesText}")
            if (info.bitrateKbps > 0) {
                let vbr = if (info.isVbr) {
                    "（VBR）"
                } else {
                    ""
                }
                println("比特率      ${info.bitrateKbps} kbps${vbr}")
            }
            if (!info.mpegVersion.isEmpty()) {
                println("MPEG        ${info.mpegVersion} Layer ${info.layer} / ${info.channelMode}")
            }
            for (t in tracks) {
                println("轨道 ${t.index}     ${t.codecId}  ${t.sampleRate} Hz  ${t.channels} ch")
            }
        }
    } catch (e: Audio4CjException) {
        eprintln("错误：${e.message}")
        return 1
    } catch (e: Exception) {
        eprintln("错误：${e}")
        return 1
    }
    0
}

// ---------------------------------------------------------------------------
// tags
// ---------------------------------------------------------------------------

func cmdTags(args: Array<String>): Int64 {
    let p = parseArgs(args)
    if (p.positionals.size != 1) {
        eprintln("用法：${CLI_NAME} tags <音频文件> [--set 键=值 ...]")
        return 2
    }

    let path = p.positionals[0]
    let sets = p.all("set")

    if (sets.size == 0) {
        return tagsRead(path)
    }
    tagsWrite(path, sets)
}

func tagsRead(path: String): Int64 {
    try {
        let t = AudioFile.readTags(path)
        var printed = false

        printed = showField("标题", t.title) || printed
        printed = showField("艺术家", t.artist) || printed
        printed = showField("专辑", t.album) || printed
        printed = showField("专辑艺术家", t.albumArtist) || printed
        printed = showField("年份", t.year) || printed
        printed = showField("流派", t.genre) || printed
        printed = showNum("音轨", t.track, t.trackTotal) || printed
        printed = showNum("碟号", t.disc, t.discTotal) || printed
        printed = showField("作曲", t.composer) || printed
        printed = showField("歌词", t.lyrics) || printed
        printed = showField("注释", t.comment) || printed

        match (t.coverArt) {
            case Some(data) =>
                let mime = t.coverMime ?? "未知类型"
                println("封面        ${data.size} 字节（${mime}）")
                printed = true
            case None => ()
        }

        for ((k, v) in t.extra) {
            println("${k}        ${v}")
            printed = true
        }

        if (!printed) {
            println("（无标签）")
        }
    } catch (e: Audio4CjException) {
        eprintln("错误：${e.message}")
        return 1
    }
    0
}

func tagsWrite(path: String, sets: ArrayList<String>): Int64 {
    // 先整体校验、再落盘：部分容器写入不可回滚，不能"写了三个字段才发现
    // 第四个键拼错"，留下半套标签。
    let ops = ArrayList<(String, String)>()
    for (kv in sets) {
        let eq = match (kv.indexOf("=")) {
            case Some(i) => i
            case None =>
                eprintln("错误：--set 需要 键=值 形式，收到（${kv}）")
                return 2
        }
        let key = kv[0..eq]
        let value = kv[eq + 1..kv.size]
        if (!isKnownTagKey(key)) {
            eprintln("错误：不支持的标签键（${key}）")
            eprintln("      可用键：${TAG_KEYS}")
            return 2
        }
        if (isNumericTagKey(key) && !isInteger(value)) {
            eprintln("错误：字段（${key}）需要整数，收到（${value}）")
            return 2
        }
        ops.add((key, value))
    }

    try {
        let t = AudioFile.readTags(path)
        for ((key, value) in ops) {
            applyTagField(t, key, value)
        }

        AudioFile.writeTags(path, t)
        println("已写入 ${ops.size} 个字段：${path}")
    } catch (e: Audio4CjException) {
        eprintln("错误：${e.message}")
        return 1
    } catch (e: Exception) {
        eprintln("错误：${e}")
        return 1
    }
    0
}

func isKnownTagKey(key: String): Bool {
    match (key) {
        case "title" | "artist" | "album" | "albumartist" | "album-artist" | "year" | "genre" | "track" | "tracktotal"
            | "track-total" | "disc" | "disctotal" | "disc-total" | "lyrics" | "comment" | "composer" => true
        case _ => false
    }
}

func isNumericTagKey(key: String): Bool {
    match (key) {
        case "track" | "tracktotal" | "track-total" | "disc" | "disctotal" | "disc-total" => true
        case _ => false
    }
}

func isInteger(value: String): Bool {
    try {
        Int64.parse(value)
        true
    } catch (e: Exception) {
        false
    }
}

/// 把校验过的键值写进 Tag（数字字段此时保证可解析）。
func applyTagField(t: Tag, key: String, value: String): Unit {
    match (key) {
        case "title" => t.title = value
        case "artist" => t.artist = value
        case "album" => t.album = value
        case "albumartist" | "album-artist" => t.albumArtist = value
        case "year" => t.year = value
        case "genre" => t.genre = value
        case "track" => t.track = Int64.parse(value)
        case "tracktotal" | "track-total" => t.trackTotal = Int64.parse(value)
        case "disc" => t.disc = Int64.parse(value)
        case "disctotal" | "disc-total" => t.discTotal = Int64.parse(value)
        case "lyrics" => t.lyrics = value
        case "comment" => t.comment = value
        case "composer" => t.composer = value
        case _ => () // 校验阶段已拦截未知键
    }
}

/// 数字字段解析（供 decode 的 --bits 使用）：非法数字直接报错。
func parseNum(field: String, value: String): ?Int64 {
    try {
        Some(Int64.parse(value))
    } catch (e: Exception) {
        eprintln("错误：字段（${field}）需要整数，收到（${value}）")
        None
    }
}

func showField(label: String, v: ?String): Bool {
    match (v) {
        case Some(s) =>
            println("${label}        ${s}")
            true
        case None => false
    }
}

func showNum(label: String, v: ?Int64, total: ?Int64): Bool {
    match (v) {
        case Some(n) =>
            let suffix = match (total) {
                case Some(t) => "/${t}"
                case None => ""
            }
            println("${label}        ${n}${suffix}")
            true
        case None => false
    }
}

// ---------------------------------------------------------------------------
// decode
// ---------------------------------------------------------------------------

func cmdDecode(args: Array<String>): Int64 {
    let p = parseArgs(args)
    if (p.positionals.size != 1) {
        eprintln("用法：${CLI_NAME} decode <输入文件> [-o 输出.wav] [--bits 8|16|24|32] " +
            "[--float] [--seconds 秒数]")
        return 2
    }

    let inPath = p.positionals[0]
    let outPath = p.one("out") ?? defaultOutPath(inPath)
    let floatFormat = p.has("float")
    let bits = match (p.one("bits")) {
        case Some(s) =>
            let n = match (parseNum("bits", s)) {
                case Some(v) => v
                case None => return 2
            }
            n
        case None =>
            // --float 不给 --bits 时按 32 位浮点；给了就按用户说的来并校验。
            if (floatFormat) {
                32
            } else {
                16
            }
    }
    if (floatFormat && bits != 32) {
        eprintln("错误：--float 只支持 32 位浮点（收到 --bits ${bits}）")
        return 2
    }
    if (!(bits == 8 || bits == 16 || bits == 24 || bits == 32)) {
        eprintln("错误：--bits 只支持 8 / 16 / 24 / 32（收到 ${bits}）")
        return 2
    }
    let seconds = match (p.one("seconds")) {
        case Some(s) =>
            let v = match (parseFloat("seconds", s)) {
                case Some(f) => f
                case None => return 2
            }
            v
        case None => -1.0
    }
    if (seconds == 0.0) {
        eprintln("错误：--seconds 必须大于 0")
        return 2
    }

    try {
        try (f = AudioFile.open(inPath)) {
            let info = f.info()
            let writer = WavStreamWriter(
                outPath,
                info.sampleRate,
                info.channels,
                bitsPerSample: bits,
                floatFormat: floatFormat
            )

            var frames: Int64 = 0
            var chunks: Int64 = 0
            let limit = if (seconds > 0.0) {
                Int64(seconds * Float64(info.sampleRate))
            } else {
                -1
            }
            let t0 = MonoTime.now()

            // 失败清理放在 catch 而不是 finally：`finally` 里的 `if (!ok)` 会让
            // 编译器认为「正常路径已经置过 ok」而给出 unreachable 警告，且
            // catch 版更直接——只有异常才需要补清理。
            try {
                let s = f.stream()
                while (let Some(buf) <- s.next()) {
                    if (limit > 0 && frames + buf.frameCount >= limit) {
                        let keep = limit - frames
                        if (keep > 0) {
                            writer.write(truncateBuffer(buf, keep))
                            frames += keep
                            chunks += 1
                        }
                        break
                    }
                    writer.write(buf)
                    frames += buf.frameCount
                    chunks += 1
                }

                if (!writer.finalize()) {
                    throw Audio4CjException("WAV 收尾失败（可能写超 4 GiB：请改用更短的 --seconds）")
                }
            } catch (e: Exception) {
                // 中途失败（文件损坏/磁盘满）：删掉半截 WAV，不留垃圾文件。
                writer.abort()
                removeIfExists(outPath)
                throw e
            }

            let dt = Float64((MonoTime.now() - t0).toNanoseconds()) / 1.0e9
            let bytesPerSample = if (floatFormat) {
                4
            } else {
                bits / 8
            }
            let wavBytes = 44 + frames * info.channels * bytesPerSample
            let floatNote = if (floatFormat) {
                " float"
            } else {
                ""
            }
            println("已解码写盘")
            println("  输入      ${inPath}")
            println("  输出      ${outPath}")
            println("  参数      ${info.sampleRate} Hz / ${info.channels} ch / ${bits} bit${floatNote}")
            println("  帧数      ${frames}（${chunks} 块）")
            println("  音频时长  ${fmtDuration(frames * 1000 / info.sampleRate)}")
            println("  文件大小  ${fmtBytes(wavBytes)}")
            println("  耗时      ${dt.format(".3")} s（${throughput(frames, info.sampleRate, dt)}）")
        }
    } catch (e: Audio4CjException) {
        eprintln("错误：${e.message}")
        return 1
    } catch (e: Exception) {
        eprintln("错误：${e}")
        return 1
    }
    0
}

// ---------------------------------------------------------------------------
// bench
// ---------------------------------------------------------------------------

func cmdBench(args: Array<String>): Int64 {
    let p = parseArgs(args)
    if (p.positionals.size != 1) {
        eprintln("用法：${CLI_NAME} bench <音频文件>")
        return 2
    }

    let path = p.positionals[0]
    try {
        try (f = AudioFile.open(path)) {
            let info = f.info()
            let s = f.stream()

            let t0 = MonoTime.now()
            var frames: Int64 = 0
            var chunks: Int64 = 0
            while (let Some(buf) <- s.next()) {
                frames += buf.frameCount
                chunks += 1
            }
            let dt = Float64((MonoTime.now() - t0).toNanoseconds()) / 1.0e9

            println("文件      ${path}")
            println("解码      ${frames} 帧 / ${chunks} 块")
            println("音频时长  ${fmtDuration(frames * 1000 / info.sampleRate)}")
            println("耗时      ${dt.format(".3")} s")
            println("吞吐      ${throughput(frames, info.sampleRate, dt)}")
        }
    } catch (e: Audio4CjException) {
        eprintln("错误：${e.message}")
        return 1
    } catch (e: Exception) {
        eprintln("错误：${e}")
        return 1
    }
    0
}

// ---------------------------------------------------------------------------
// 工具函数
// ---------------------------------------------------------------------------

/// 默认输出名：把输入扩展名换成 `.wav`（放在同目录，便于直接对比试听）。
func defaultOutPath(inPath: String): String {
    // 找最后一个路径分隔符，确保 `dir.v2/song` 这类路径不会把目录里的点
    // 当成扩展名分隔符（否则输出会写到 `dir.wav/song`）。
    var sep: Int64 = -1
    match (inPath.lastIndexOf("\\")) {
        case Some(v) => sep = v
        case None => ()
    }
    match (inPath.lastIndexOf("/")) {
        case Some(v) =>
            if (v > sep) {
                sep = v
            }
        case None => ()
    }

    let cutoff = match (inPath.lastIndexOf(".")) {
        case Some(d) =>
            if (d > sep) {
                d
            } else {
                -1
            }
        case None => -1
    }

    let base = if (cutoff >= 0) {
        inPath[0..cutoff]
    } else {
        inPath
    }
    "${base}.wav"
}

/// 取前 `keepFrames` 帧做成新缓冲（仅在 `--seconds` 截断最后一块时使用）。
func truncateBuffer(buf: AudioBuffer, keepFrames: Int64): AudioBuffer {
    let ch = buf.channels
    let n = keepFrames * ch
    let src = buf.samples
    let out = Array<Float32>(n, repeat: 0.0)
    for (i in 0..n) {
        out[i] = src[i]
    }
    AudioBuffer(buf.sampleRate, ch, out)
}

func parseFloat(field: String, value: String): ?Float64 {
    try {
        Some(Float64.parse(value))
    } catch (e: Exception) {
        eprintln("错误：字段 `${field}` 需要数值，收到 `\${value}`")
        None
    }
}

func throughput(frames: Int64, sampleRate: Int64, seconds: Float64): String {
    if (seconds <= 0.0 || sampleRate <= 0) {
        return "n/a"
    }
    let audioSeconds = Float64(frames) / Float64(sampleRate)
    "${(audioSeconds / seconds).format(".1")}× 实时"
}

func fmtDuration(ms: Int64): String {
    let safe = if (ms < 0) {
        0
    } else {
        ms
    }
    let totalSec = safe / 1000
    let h = totalSec / 3600
    let m = (totalSec % 3600) / 60
    let s = totalSec % 60
    let msec = safe % 1000
    if (h > 0) {
        "${h}:${pad2(m)}:${pad2(s)}.${pad3(msec)}"
    } else {
        "${m}:${pad2(s)}.${pad3(msec)}"
    }
}

func pad2(v: Int64): String {
    if (v < 10) {
        "0${v}"
    } else {
        "${v}"
    }
}

func pad3(v: Int64): String {
    if (v < 10) {
        "00${v}"
    } else if (v < 100) {
        "0${v}"
    } else {
        "${v}"
    }
}

func fmtBytes(bytes: Int64): String {
    let f = Float64(bytes)
    if (bytes >= 1024 * 1024 * 1024) {
        "${(f / 1073741824.0).format(".2")} GiB"
    } else if (bytes >= 1024 * 1024) {
        "${(f / 1048576.0).format(".2")} MiB"
    } else if (bytes >= 1024) {
        "${(f / 1024.0).format(".1")} KiB"
    } else {
        "${bytes} B"
    }
}

func removeIfExists(path: String): Unit {
    try {
        if (exists(Path(path))) {
            remove(Path(path))
        }
    } catch (e: Exception) {
        ()
    }
}

func usage(): Unit {
    println("${CLI_NAME} ${CLI_VERSION} —— 音频解码/元数据命令行工具")
    println("")
    println("用法：")
    println("  ${CLI_NAME} info <文件>                      容器/编码/参数/时长")
    println("  ${CLI_NAME} tags <文件>                      读取标签")
    println("  ${CLI_NAME} tags <文件> --set 键=值 ...      写入标签（可重复 --set）")
    println("  ${CLI_NAME} decode <文件> [-o 输出] [--bits N] [--float] [--seconds S]")
    println("                                              解码为 WAV（默认 16-bit）")
    println("  ${CLI_NAME} bench <文件>                     测量解码吞吐（× 实时）")
    println("")
    println("标签键：title artist album albumartist year genre track tracktotal")
    println("        disc disctotal lyrics comment composer")
    println("        （不支持的键直接报错；库的 writeTags 只写标准字段）")
    println("")
    println("退出码：0 成功 / 1 运行期错误 / 2 用法错误")
}
