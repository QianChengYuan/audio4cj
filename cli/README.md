# audio4cj CLI

仓库自带的命令行示例工具：**探测/解码/标签/吞吐**四件事，只用 `audio4cj` 的公开 API，
可以当作库的最短用法样板，也可以直接拿去批处理音频文件。

```text
audio4cj 0.1.0 —— 音频解码/元数据命令行工具
用法：
  audio4cj info <文件>                      容器/编码/参数/时长
  audio4cj tags <文件>                      读取标签
  audio4cj tags <文件> --set 键=值 ...      写入标签（可重复 --set）
  audio4cj decode <文件> [-o 输出] [--bits N] [--float] [--seconds S]
                                              解码为 WAV（默认 16-bit）
  audio4cj bench <文件>                     测量解码吞吐（× 实时）
退出码：0 成功 / 1 运行期错误 / 2 用法错误
```

## 构建与运行

CLI 是**独立模块**（`cli/cjpm.toml`，`audio4cj = { path = ".." }`）。库根工程的
`output-type` 是 `static`，而一个 `cjpm` 工程只允许一种输出类型，所以 CLI 不能塞在库里。

```sh
cd cli
cjpm build
./audio4cj.sh info ../testdata/mp3/mp3_mix_128k_20s.mp3   # Linux/macOS
.\\audio4cj.cmd info ..\\testdata\\mp3\\mp3_mix_128k_20s.mp3  # Windows
```

`cjpm` 的 executable 产物固定叫 `main`（Windows 下 `main.exe`，位于
`cli/target/release/bin/`），`audio4cj.sh` / `audio4cj.cmd` 只是把它包装成命令名。

## 命令

### info —— 看一个文件是什么

```sh
audio4cj info song.flac
```

打印容器、编码、MIME、采样率、声道、位深、时长、总帧数（未知时显示「未知」）、
比特率/VBR（MP3 才有）以及 MP4 的轨道表。

### tags —— 读/写标签

```sh
audio4cj tags song.mp3
audio4cj tags song.mp3 --set title="标题" --set artist="歌手" --set track=3 --set tracktotal=12
```

支持的键：`title artist album albumartist year genre track tracktotal disc disctotal lyrics comment composer`。
**未知键直接报错**（退出码 2），不做静默丢弃——库的 `writeTags()` 只写标准字段，
`Tag.extra` 里的兜底键不会落盘，所以 CLI 不假装支持它们。

写标签是「先整体校验、再落盘」：键名/数字/取值全部合法后才调用 `writeTags()`，
避免写了三个字段才发现第四个拼错、留下半套标签。数字字段（`track`/`tracktotal`/
`disc`/`disctotal`）必须是整数。

### decode —— 解码成 WAV

```sh
audio4cj decode song.mp3                        # 生成 song.wav（16-bit）
audio4cj decode song.mp3 -o out.wav --bits 24   # 24-bit 整型
audio4cj decode song.mp3 --float                # 32-bit float（自动 32 位）
audio4cj decode song.mp3 --seconds 10           # 只解前 10 秒
```

默认输出名是把输入扩展名换成 `.wav`（同目录）。WAV 走 `WavStreamWriter` 流式写盘：
支持 8/16/24/32 位整型与 32 位浮点，超过 4 GiB 会报错并提示用 `--seconds` 截断。
中途失败（数据损坏、磁盘满）会 `abort()` 并删掉半截文件。

### bench —— 测吞吐

```sh
audio4cj bench song.mp3
```

全量解码一遍，打印帧数、块数、音频时长、耗时与「× 实时」。
注意这是单次冷跑（含进程启动与首次解码），比库内 `Mp3ThroughputTest` 的
best-of-3 稳态数字低一些，属正常。

## 两个平台细节（都踩过）

1. **非 ASCII 命令行参数**：仓颉 1.2.0 的 Windows 运行时在把 UTF-16 命令行转成
   `Array<String>` 时会抛 `IllegalArgumentException: Invalid unicode scalar value`
   （6 行最小程序即可复现：`main(args: Array<String>)` 收「中文测试」直接崩）。
   因此本 CLI 的入口是 `main()` + `std.env.getCommandLine()`，中文文件名/中文标签值都正常。
   如果以后要写别的仓颉 CLI，建议照抄这个入口写法。
2. **产物名**：`cjpm build` 的 executable 固定输出 `main`/`main.exe`，模块名不参与命名；
   需要友好命令名就加一层启动脚本。

## 不做什么

- 不做编码（库里的 FLAC 编码器/`encode()` 是另一个接口），CLI 保持只读+转 WAV。
- 不做批量/递归扫目录——用 shell 拼 `for` 更直接，示例工具不重造 shell。
- 不引入任何第三方依赖：只 import `audio4cj.*` 与 `std.*`。
