# 发布打包

## 一句话

打包范围由 `cjpm.toml` 的 `[package].include` 白名单声明；
执行 `python scripts/release_bundle.py` 产出**并校验**制品。

## 打包范围：cjpm.toml 的 include 白名单

cjpm 官方支持在 `[package]` 下配置 `include`（指定打包范围）与 `exclude`（指定打包排除范围）。
两者均为字符串数组，**匹配规则遵循 gitignore 格式**
（见 [制品包发布 · 仓颉中心仓](https://pkgdocs.cangjie-lang.cn/docs/zh/1.0.0/central-repo/source_zh_cn/client/upload.html)）。

本项目**只用 `include` 白名单**，理由是两个方向的失效后果不对称：

| 用错方向 | 后果 |
|---|---|
| `exclude`（黑名单）漏一项 | **多打包** ⇒ 危险（可能把不该发布的内容发布出去） |
| `include`（白名单）漏一项 | 少打包 ⇒ 安全（fail-closed） |

最典型的场景：将来新增一个顶层目录时，白名单不会自动把它发布出去。

### 实测踩到的两个坑

**一、规则必须用前导斜杠锚定到仓库根目录。**

规则遵循 gitignore 语义，而 gitignore 中**不带斜杠**的规则会在**任意层级**生效。
实测：规则写成 `"src"` 时，`tools/cjbind/cjbind/cjbind/src/` 与 `m0-poc/src/`
被一并捞进了制品包（共 112 项）—— 只因它们的目录名也叫 `src`。
写成 `"/src"` 即只匹配根下的 `src`。

**二、官方另有两类与配置无关的默认规则。**

- 默认**必打包**：根目录的 `cjpm.toml`、`README.md`、`README_zh.md`
- 默认**不打包**：根目录的 `cjpm.lock`、`cangjie-repo.toml`、编译产物目录、
  构建脚本产物目录、**所有二进制文件**

最后一条解释了为什么 `tools/Releases/` 下的二进制从来进不了包（`libs/` 这个 C 产物目录本身已随依赖移除）——
这不是本项目的配置所致，而是 cjpm 的固有行为。

## 为什么还需要一个脚本

`.gitignore` 管不住 `cjpm bundle`（它打包文件系统而非 git 索引），因此打包范围
必须在 `cjpm.toml` 里**显式声明一次**；而 `scripts/release_bundle.py` 负责
**断言这次声明真的生效了**：

1. 检查工作区干净 —— `include` 按路径生效，范围内的**未跟踪**文件同样会被打包，
   所以脚本会明确指出「有哪些改动落在打包范围内」；
2. **在仓库内**执行 `cjpm bundle`（默认还会跑 `cjpm test` 与 `cjlint`）；
3. 校验产包内容（必需的必须有、禁止的必须没有）与**元数据完整性**
   （`authors` / `tag` / `category` 等不得漏填，见下节），任一不满足即退出码非 0；
4. 收拢制品到 `target/release-artifacts/`。

> **为什么刻意不做「干净导出」**：本项目一度用 `git archive` 导出到临时目录再打包，
> 但那会**绕开待验证的机制** —— 临时目录里 `开发文档/`、`tools/` 本来就不存在，
> 等于只验证了「导出目录很干净」这件理所当然的事。改在仓库内打包后，
> 每次发布都在真实目录结构上检验 include 白名单 —— 上面那个
> 「不带斜杠的规则在任意层级生效」的坑正是这样才被发现的。

## 用法

```bash
python scripts/release_bundle.py                 # 发布（要求工作区干净）
python scripts/release_bundle.py --allow-dirty   # 开发期自测（会列出范围内的未跟踪文件）
python scripts/release_bundle.py --skip-tests    # 跳过包内的 cjpm test
```

退出码 0 = 制品已生成且内容校验通过；非 0 = 任一步失败或校验不通过。

CI 中由 [`.github/workflows/release.yml`](../.github/workflows/release.yml) 触发
（手动 `workflow_dispatch`，或推 `v*` 标签）。

> **素材生成脚本不随包**（`scripts/gen_testdata.sh` / `.ps1`）：它们服务于**仓库侧**的
> 全量测试（`testdata/` 已入库，需要重建时才跑）。包内的功能验证走另一条路 ——
> **自足用例**：输入在仓颉里现场构造，不需要素材，也不需要任何外部工具（见「测试素材」一节）。

## 包内容契约

脚本内有两张表（`REQUIRED` / `FORBIDDEN`），任一不满足即判失败并退出码非 0。
它们与 `cjpm.toml` 的 include 白名单**互为验证**：`include` 决定「打什么」，
这两张表断言「打出来的对不对」—— 例如白名单误放依赖素材的用例，内容检查会直接报警。

包内容以脚本本次输出为准。历史对照（条目数的每次变化都是「包里有什么」的快照）：
未配置打包范围时 **736 条目 / 896 KB**；配置打包范围后 **118 条目**；C 依赖整体移除后
**112 条目**；把依赖语料的用例、`scripts/` 与两份内部工程文档移出包后 **96 条目**；
**0.1.4 再把会写盘的用例移出包**后为 **93 条目**。0.3.0 已于 2026-10-22 上架，具体条目数
与体积以 `release_bundle.py` 的本次输出为准。

> 体积为什么只给近似值：`docs/` 本身也在包里，**任何文档编辑都会改变包体积**，
> 写精确数字反而追不上自己。条目数相对稳定，体积不是。

### 必须包含

| 条目 | 说明 |
|---|---|
| `cjpm.toml` | 模块定义（含 include 白名单） |
| `src/` | 库源码，**含 `src/test/` 的自足子集** —— 包内用例不依赖任何外部素材（见「测试素材」一节） |
| `docs/`、`README.md`、`LICENSE`、`LICENSES.md`、`NOTICE` | 文档与许可证 |

> **这里曾列出 `build.cj` 与 third-party 下的 6 个 C 文件**（薄封装 + 三个单头文件库
> + LICENSE + README.md）。它们存在的唯一目的是让消费者现场编译 C 库。C 依赖整体移除后，
> 制品里不再有任何 C 代码 —— 这一边少了条目，而"绝不包含"那一边**反过来把
> `third-party/` 与 `libs/` 断言为禁止项**：白名单漏项是安全的，而"把 C 加回来"
> 必须是一次显式动作。

### 绝不包含

| 条目 | 原因 |
|---|---|
| `开发文档/` | 内部设计留痕 |
| `.vscode/` | 本机路径与用户名 |
| `.codebuddy/` | 本机助手工作数据 |
| `.github/`、`tools/`、`m0-poc/`、`musics/` | 消费者不需要 |
| `scripts/` | 开发者脚本（打包 / 素材生成 / 发布）一律不进包 |
| `config/` | cjlint 规则集：只服务于仓库侧 CI，消费者不需要 |
| `testdata/` | **测试素材不随包分发**（`cjpm bundle` 不打包二进制，机制上做不到；详见下节） |
| `docs/release.md`、`docs/codec-expansion-assessment.md` | 内部工程文档（发布流程、编解码扩展评估）：留在仓库，不发往制品页 |
| `src/test/` 下依赖语料的用例文件 | 判据：源码去掉注释后引用 `testdata/` / `musics/`，或调用 `gsSkipIfNoFixtures`。它们需要测试素材或 ffmpeg 基准；**没有登记进 `include` 白名单**，故不进包（随包只会变成跑不起来的死用例，见下节）。例如 `probe_matrix_test` / `golden_test` / `mp3_decode_test` |
| `src/test/` 下**会写盘**的用例文件 + 1 个写盘助手 | 判据：运行时通过 `src/test/test_scratch.cj` 的 `testTmpPath` 写出临时素材（落到 `target/test-tmp/`），或直接写 `target/` 下的产物。它们隐含「工作目录可写」这个环境要求，对消费者与制品审阅者都无必要；同样**未登记进白名单**。例如 `async_frame_stream_test` / `flac_tag_write_test` / `wav_endtoend_test` / `test_scratch`（助手） |
| `third-party/`、`libs/` | **C 依赖遗留**：前者曾是 dr_libs 与 C 薄封装的所在地，后者曾是各平台的库产物目录。整体移除后不应再出现（防御性断言） |
| `target/` | 构建产物 |

> 历史沿革：`third-party/dr_libs/tests/`（dr_libs 的测试与其自带的随机输入测试）也曾
> 被单独剔除 —— "专门让程序出问题"的代码，放进制品包对审阅者只有负面意义。
>
> **`src/test/` 的取舍走过三次弯路，记在这里**：先是整个 `src/test/` 不随包（"包里连
> 可运行的验证都没有"）；随后改成整包带上测试源码 + 素材生成脚本，但包内没有
> `testdata/`，于是**守卫静默跳过 —— 包内报"206 通过"而其中 42 条一行都没执行**（假绿）。
> 第三条路是"包内只带自足用例"（输入现场构造、运行时落盘），依赖语料的用例留在仓库。
> 现行做法是第四条路，判据从"要不要素材"收紧为**"要不要素材 + 会不会写盘"**：包内只留
> **纯内存、零副作用**的用例（当前为 18 个文件，清单见 `cjpm.toml`），因为写盘用例额外要求「工作目录可写」，而这个
> 环境要求对消费者与制品审阅者都是纯负担 —— 落盘构造整段容器的强验证留在仓库侧。
> 2026-10-09 补充：一度想写成"`include` 整个 `/src/test` + `exclude` 若干具体文件"的
> 等价形式，实测该组合会让 `cjpm bundle` 在**打包阶段 OOM**（`--skip-lint` 同样触发，
> 整目录排除则不触发），故最终定为**逐文件白名单**：纯内存用例在 `include` 里逐个登记，
> 新增用例默认**不**进包，要随包必须显式登记（fail-closed）。
> **2026-10-16 更正**：那次 OOM 的**根因不是 include 写法，而是默认堆只有 256MB**
> （见下节"打包阶段 OOM 已定位"）——逐文件白名单仍然保留（fail-closed 的价值独立于
> 这个 bug），但"整目录 include 会 OOM"这条因果判断作废：它至多是"文件更多、更容易
> 撞上 256MB 上限"的阈值效应。

## 打包阶段 OOM 已定位：默认堆 256MB，`cjHeapSize=4GB` 即通过（2026-10-16）

**现象**：`cjpm bundle` 过了 lint 之后在打包阶段直接
`An exception has occurred: Out of memory`，堆统计里
`allHeapSize 268435456`（= 256MB，`objFragRate 0.99`、`unitCapacity 0.008`——
不是内存真的用满，而是堆上限本身太小）。

**根因与修法**：`cjpm` 内嵌的 lint / 打包阶段走仓颉运行时默认堆，256MB 对
本库（2.4 万条目的 GBK 表 + 当时 43 个测试文件 + `cjpm bundle` 默认还要跑一遍
`cjpm test`）不够用。设环境变量即可：

```bash
cjHeapSize=4GB python scripts/release_bundle.py    # 脚本内已默认注入，无需手动设
```

**两个坑**：① 该变量**必须带单位**，写 `cjHeapSize=4096` 只会得到
`Unsupported cjHeapSize parameter. The unit must be added when configuring with
positive integer value, it supports 'KB', 'MB', 'GB'.`（然后静默回落到默认值）；
② 只对 `cjpm bundle` / `cjlint` 这类"工具自身"生效，不影响被编译产物的运行时堆。
`scripts/release_bundle.py` 的 `run()` 已用 `child_env.setdefault("cjHeapSize", "4GB")`
注入，手工跑 `cjpm bundle` 时才需要自己带上。

**顺带记牢**：`cjpm bundle` 默认**还会跑 `cjpm test` 与 `cjlint`**，所以它的产物
日志里会混着测试进度条与 lint 告警；排障时按 `cjpm bundle --skip-test --skip-lint`
分段跑更快。

## GBK 表触发的 `G.OTH.02` 误报：已做**结构性**消除（2026-10-16）

**现象**：`cjpm bundle` 的 lint 阶段报 **48 条**
`error: G.OTH.02: AA527302 is sensitive information is hard-coded in the program`，
**全部落在 `src/meta/gbk_table.cj`**，报错收尾是
`error: code specifications with level 'MANDATORY' are violated` —— 该文件由
`3de6fc6`（v0.1.6 的"GBK 嗅探"）引入，**即发布门禁自那时起就是红的**。

**成因**：`config/structural_rule_G_OTH_02.json` 的 `RegexSet` 用
`\b([a-zA-Z]{0,1}00[1-9]\d{5,6})|\b([a-zA-Z]{0,1}30\d{6})|\b([a-zA-Z]{2}[1-9]\d{5,7})|([a-zA-Z]*kf[1-9]\d{4,9})`
拦"硬编码证件号"，而 CP936 表条目形如 `AA52` + `7302`（GBK 码 + Unicode 码位）
连写后恰好命中 `[a-zA-Z]{2}[1-9]\d{5,7}`。**规则本身没错，是数据与它偶然同形。**

**为什么不用注释豁免**：`// cjlint-ignore -start !G.OTH.02` 确实能过本地门禁
（实测 `cjlint -f src/ -c .` 归零），但**中心仓侧的外部扫描器未必认这条注释**，
而当时"安全问题"正是上架被拒的口径 —— 拿注释去赌对方实现，风险不对等。
（**2026-10-17 更新**：本库已获放行并成功上架 `0.1.8`。但**不能反推**成前几次被拒
就是这条误报 —— 结构性消除、打包 OOM 修复与平台放行三件事同时发生，平台未说明原因。）
改做**结构性消除**：表内每条目改成 `AA52.7302.`（10 字符：GBK 4 + `.` +
Unicode 4 + `.`），源码里任何连续十六进制串都 ≤4 字符，**任何按 8 位证件号
设计的正则都不可能再命中**；运行时字符串与解码逻辑同步改为步长 10
（`GBK_TABLE_ENTRIES = GBK_TABLE_HEX.size / 10`，`gbkLookup` 取
`[mid*10, mid*10+4)` 与 `[mid*10+5, mid*10+9)`）。

**踩过的坑（别再走一遍）**：
- **把长串切成 4 字符字面量用 `+` 连接 → `cjlint` 直接段错误**（exit 139，
  约 6000 个字面量的一条 `+` 链把它压垮）；15 万字符的表配 `+` 链最多撑到
  原先的 750 个字面量。分隔符方案不增加字面量个数，所以安全。
- **单条 `+` 链还会压垮 `cjc` 本身**（2026-10-22）：表扩到 958 个 250 字符
  字面量后，macOS arm64 + SDK 1.1.0 编译 `audio4cj.meta` 直接失败
  （`return code 4`，没有编译器诊断）；WSL 用 `ulimit -s 1024` 可复现
  `Internal Compiler Error: Interrupt signal (11)`。现在每 50 行合成一个
  `private let GBK_TABLE_HEX_N`，最后用 20 个块常量组合；实测 1MB / 512KB /
  256KB 栈下均可编译，321 个测试全通过。
- 报错列号相隔恰好 8（`261:6` / `261:14` / `261:22`），说明 cjlint 是**按单个
  字符串字面量**扫描的 —— 这既解释了成因，也是"切碎字面量"这条思路的来源。
- **注释里也不能出现那个 8 位串**：修完数据后仍报 1 条，命中位置正是文件头
  注释里举的反例。文档里提到它时务必写成 `AA52.7302` 这种带分隔符的形式。
- 生成器 `tools_gen_gbk.ps1` 已同步改为 `'{0:X2}{1:X2}.{2:X4}.'`、每行 25 条目、
  每 50 行一块，重新生成不会再退回旧格式；输出写到 `target/gbk_data.txt`，
  可直接替换 `gbk_table.cj` 的数据段。

## 测试素材不随包分发，包内验证靠"纯内存用例"（随包使用者的必读项）

**结论**：制品包内**含 `src/test/` 的纯内存子集**（**18 个测试文件**：
不读素材、不写任何文件；当前清单见 `cjpm.toml` 的 `include` 白名单），
**不含 `testdata/`**，也**不含**素材生成脚本与任何会写盘的用例。

**成因（平台行为，改不了）**：`cjpm bundle` **不打包二进制文件**。实测把 `/testdata`
加进 `[package].include` 后重新打包：产物几乎不变，包里只多出 `MANIFEST.tsv` 与
`GOLDEN.tsv` 两个**文本**文件，**当时 61 个音频素材一条都没进去**；且 `cjpm bundle --help`
只有 `--skip-test` / `--skip-lint` / `-V`，**没有任何纳入二进制的开关**。

**因此包内的可验证性是这样成立的**：

| 项 | 实情 |
|---|---|
| 包内 `cjpm test` | 当前登记 **18 个纯内存测试文件**（清单见 `cjpm.toml`），**不需要任何外部工具、不需要素材、不需要联网，也不要求工作目录可写**。历史实测（2026-10-09，0.1.4 制品）：当时 14 个文件 / 81 个用例，解包到干净目录直接 `cjpm test`，81/81 通过、0 跳过 —— 有跳过就说明混进了依赖语料或不可跑的用例；当前包内用例数以包内 `cjpm test` 实测为准 |
| 输入从哪来 | 全部在内存里构造：`AudioBuffer` 位深转换、`Tag` 模型（ID3v1/v2、Vorbis comment、WAV LIST/INFO）、位读取器（FLAC 位序）、探测魔数判定表。**不含**任何落盘素材 |
| 判据从哪来 | 契约式断言：异常类型与消息、字段映射、边界取值、探测结果与注册表一致性 |
| 负向用例 | "长度字段越界必须安全停下""构造非法参数必须抛库内异常"等（**纯内存**，不落盘）。落盘构造整段容器再校验的负向用例（"改坏一个字节必须报错"：FLAC 帧 CRC-16、Ogg 页 CRC-32）留在仓库侧 |
| 未随包的那部分 | 依赖语料的用例、以及会写盘的用例都留在仓库，由仓库侧 `cjpm test` 全量运行（2026-12-04 实测 **402 个用例**；包内为其中 18 个纯内存文件对应的用例）。仓库侧另有 ffmpeg golden 逐样本比对、素材识别矩阵与基准比对、自足端到端（WAV/FLAC/Ogg/MP4 现场构造后落盘再读回） |
| 用例写出的中间产物 | 仓库侧用例就地构造的 `a4cj_*` 音频统一落在 **`target/test-tmp/`**（见 `src/test/test_scratch.cj`；该文件本身不随包）：不再堆在仓库根目录，该目录随 `cjpm clean` 一并清除 |

> **本机跑全量测试的一个坑（2026-12-02 实测）**：`cjpm test` 若报
> `Exception: Too many attempts to create a temporary file`（栈顶是 `std.unittest` 的
> `TempDirectory::createTempFile`），不是本库用例的问题，而是 `%TEMP%` 下残留过多候选
> 文件、框架创建临时文件反复失败。把 `TEMP`/`TMP` 指向空目录再跑即可：
> `$env:TEMP=(Resolve-Path target/utemp).Path; $env:TMP=$env:TEMP; cjpm test`。
> 发布门禁以这一跑为准（2026-12-02 实测 350/350，`SKIPPED = 0`）。
| 重建仓库素材 | `bash scripts/gen_testdata.sh`（或 `.ps1`）用 ffmpeg 就地重建 `testdata/`（当前 67 个文件，约 6.6 MB，2026-10-21 实测；全部由合成信号编码而来，不含第三方版权内容）；素材已入库，通常不需要重建 |
| 需要什么前置 | 包内测试：**无**。仓库侧重建素材：ffmpeg / ffprobe（需含 aac / libvorbis / libopus / flac / libmp3lame 编码器；libspeex 可选） |

> **体积与条目对照**：仓库内 `testdata/` 约 6.6 MB（67 文件，2026-10-21 实测）；
> 制品包的条目数与体积以 `release_bundle.py` 输出为准 —— **不含**素材与生成脚本，
> 测试源码只带 18 个纯内存用例文件（清单见 `cjpm.toml`；`src/test/test_scratch.cj`
> 等会写盘的文件不随包）。
>
> **为什么仍以白名单为主**：两者失效方向不对称 —— `exclude` 漏一项 = 多打包 = 危险；
> `include` 漏一项 = 少打包 = 安全。因此主线仍是 `include` 白名单（理由见
> `scripts/release_bundle.py` 文件头）；自足测试子集**也走白名单**（逐文件登记，
> 见上条历史沿革），`exclude` 只留目录级项（内部文档、`config/`、本机状态目录等）。

## 消费者侧的要求（已实测）

发布包是**纯源码，且不含任何 C 代码**。消费者拿到后：

1. **构建期** —— **无额外要求**：只需 SDK 自带的 `cjpm`，**不需要 C 编译器**，
   也不需要预先准备任何库产物。（实测：`cjpm build` / `cjpm check` / `cjpm test`
   全部通过，且构建输出中 C 编译器痕迹为 **0 行**；包内 C 相关条目为 **0 条**。）
2. **运行期** —— **无额外要求**：纯仓颉实现，不加载任何动态库，
   也没有静态链接进去的第三方代码。

> 此前版本在这里列的是两条实打实的要求：消费者**需要该平台的 C 工具链**
> （Linux / macOS 用 clang + ar，Windows 用 MinGW 的 gcc + ar），
> 且**必须先 `build` 再 `check`**。两者都源于 `[ffi.c]` 指向的静态库不在包内这一事实。
> C 依赖移除后，`[ffi.c]`、`build.cj` 与那条约束**一并消失**。
>
> 顺带说明当时的判断为什么是"无法靠配置消除"：二进制进不了包；把库引用改由
> `link-option` 承担**不会传递到消费者的最终链接**（实测消费者链接报 undefined symbol），
> 而 `[ffi.c]` 是唯一能把 C 库依赖传给消费者的机制。这个结论当年成立，
> 也正是它把"去掉 C 依赖"推成了唯一出路。

## 发布元数据（仓颉中心仓）

`[package]` 下与发布相关的元数据，本项目的取值与依据：

| 字段 | 本项目取值 | 必填 | 说明 |
|---|---|---|---|
| `authors` | `["yuan_1992"]` | 否 | 制品页展示的作者 ID 列表 |
| `license` | `["Apache-2.0"]` | 否 | 官方要求取值遵循 [SPDX Identifier](https://spdx.org/licenses/) 规范 |
| `repository` | GitCode 仓库 url | 否 | 制品代码仓。以 GitCode 为对外主仓；CI 仍跑在 GitHub，**本字段不参与构建** |
| `homepage` | 同 `repository` | 否 | 制品主页 |
| `documentation` | `.../blob/main/README.md` | 否 | 制品文档页。用**网页视图** `/blob/` 而非纯文本 `/raw/`（两者均实测返回 200） |
| `tag` | `["audio", "flac", "mp3", "wav", "decoder"]` | 否 | 制品标签，**上限 5 项**（见下） |
| `category` | `["Audio and Video"]` | 否 | 必须取自官方枚举，此处为规范写法（见下） |

`organization` 留空即「无组织模块」（官方语义），本项目即如此。
`name` / `version` / `cjc-version` / `output-type` / `description` 为必填项，见官方字段表。

### 官方约束（来源说明）

官方文档给出了字段清单与必填性，但**未给出** `tag` / `category` 的取值约束 ——
[制品包发布](https://pkgdocs.cangjie-lang.cn/docs/zh/1.0.0/central-repo/source_zh_cn/client/upload.html)
与[中心仓元数据规格](https://pkgdocs.cangjie-lang.cn/docs/zh/1.0.0/central-repo/source_zh_cn/appendix/meta_data.html)
两页均未提及数量上限、字符长度或枚举白名单。以下三条因此来自 **cjpm 自身**：

1. **`tag` 上限 5 项** —— cjpm 内含校验文案 `Error: size of field 'tag' cannot be over ...`；
   相邻工程 `winsound4cj` 实测报错为 `...cannot be over 5`。
   本项目列表**恰好 5 项，不可再增**。
2. **`category` 必须取自官方枚举** —— cjpm 内置该枚举（二进制中可见符号
   `cjpm.config.CATEGORY_SET`），并同样有长度校验
   （`Error: size of field 'category' cannot be over ...`）。
3. **`category` 会被归一化** —— 实测写入小写 `audio and video` 被接受，但生成的
   `target/meta-data.json` 中为规范写法 `Audio and Video`；故 `cjpm.toml` 直接写规范形式。

> **枚举提取方法的局限（务必知悉）**：`Audio and Video` 是从 `cjpm.exe` 的字符串池里
> 提取出的候选，与 `video`、`algorithm`、`animation`、`character encoding`、
> `image processing`、`database framework`、`database driver`、`network`、`security`、
> `logging`、`developer tools`、`scientific computing` 等约二十余项同处一个聚集区。
> 该字符串池中**同时混有 cjpm 的选项名与字段名**，因此不能据此宣称拿到了完整枚举。
>
> 可靠兜底是 `cjpm bundle` —— 它按官方枚举校验，取值非法会在**打包阶段**直接失败
> （fail-fast），而不是等到上传。所以本项目**不把枚举抄进脚本**：
> 那会制造第二份真相，枚举一变就漂移。

### 元数据在何时被校验

| 时机 | 校验者 | 内容 |
|---|---|---|
| 打包 | `cjpm bundle` | 官方规则：字段长度上限、`category` 枚举合法性 |
| 打包后 | `scripts/release_bundle.py` | 项目策略：**是否漏填**（非空断言），**不**重复官方枚举 |

生成物是 `target/meta-data.json`，随制品上传、供仓库端入库检查。

### 为什么"漏填"必须由脚本拦下

`authors` / `tag` / `category` / `license` / `description` 在 cjpm 里**全是可选项** ——
漏填**不会**导致打包失败。但后果是制品页缺作者、缺标签、检索不到，
而且这个后果**要到发布之后才会被发现**，那时版本号已被占用
（中心仓不接受同版本重复发布）。

因此发布脚本对这几项做非空断言：让"忘了填"在本地就被拦下，而不是在发布之后。

## 发布到仓颉中心仓

`cjpm publish` 需要先在 SDK 的 `tools/config/cangjie-repo.toml` 配置仓库地址与个人 token。

本流程只负责产出**制品**（`.cjp`）；实际 `publish` 由维护者执行 —— 它是不可逆操作，
故刻意不放进 CI。

## 分支清理留档

删除远端/本地分支前，把"为什么可以删"的证据留在这里，避免日后争论"当年是不是
丢了个优化"。本节属内部工程文档，不随包分发（见 `release_bundle.py` 的 FORBIDDEN 表）。

### `mp3-perf-opt`（2026-11-27 判定，删除）

- 分叉点 `57185ae`（很早的公共祖先），分支头 `4d0451d`（2026-10-09）。
- `git cherry -v main github/mp3-perf-opt`：**1 个未吸收**（`+`），其余均已吸收。
- 人工看 diff 后确认这 1 个提交**不含任何性能优化**，只是诊断打印间隔：
  `src/format/mp3_decode.cj` 的 PHASE 从「每 100 帧一行、单位 ms」改为
  「每 10000 帧一行、单位 us」，并补了"100 帧会把热身段与稳态混在一张表里"的注释。
- **内容已在 main 中**：`mp3_decode.cj:206` 现在就是
  `println("PHASE 分段计时已开启（每 10000 帧一行，单位 us）")`。
  即 `git cherry` 的 `+` 只是 patch 形态差异（上下文/注释变了），不是漏掉的改动。
- 结论：删除无损失。`git cherry` 是 patch 近似等价判断，因此此处保留了人工核对的
  结论 —— 这条流程以后照办：**`+` 不等于"必须合并"，但必须人工看一眼 diff**。

### `flac-perf-diag`（2026-11-27 删除）

`git cherry` 显示已完全并入 `main`，本地与 `github` / `origin` 三处同步删除。
