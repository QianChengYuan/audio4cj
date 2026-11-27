#!/usr/bin/env python3
"""musics 真实素材全曲评估 —— `docs/music-quality-benchmark.md` 的脚本实现。

【与基准文档的关系】
    文档第六章（执行流程）是本脚本的规格：指标定义、判据、verdict 规则
    以基准文档为准；本脚本不得私自放宽或收紧任何阈值。
    生效常量值会写进报告 meta.constants（可复现性，审查项 C1）。

【四个子命令】
    scan     扫描 musics/ → manifest.json + testdata/diag/dump.list（供本库导出）
    refs     ffprobe 元数据 + 参照解码（ffmpeg 各解码链 + 可选 libsndfile）
    analyze  对齐 → 残差/噪声底/频带/滑窗指标 → verdict → 报告（JSON + Markdown 摘要）
    all      scan → refs → analyze 串联（本库导出一步仍需手工执行，见基准文档第三章；
             --only 时 dump.list 同步收缩，避免"只想跑一条却导出全量"，审查项 D3）

【覆盖度占位（审查项 B5/B6）】
    六维度中 speed / resource / robustness 当前**未实现采集**，报告 meta.coverage
    显式标注 notMeasured / notImplemented —— summary 全 PASS 不代表六维度全绿。

【产物落点（全部在 gitignore 范围内）】
    eval_work/music/ours/*.f32le      本库导出（由 src/test/diag_dump_test.cj 写出）
    eval_work/music/refs/*.f32le      参照解码输出
    eval_work/music/reports/          music_eval.json + music_eval.md
                                      （--only 子集另存 *.partial.*，不覆盖全量，审查项 D2）
    testdata/diag/dump.list           导出清单（与 make_dataset.py 共用，会互相覆盖）

【为什么用 memmap 而不是一次性读入】
    最大 FLAC 曲目解出的 f32 PCM 数百 MB，两条 PCM 同时驻留会逼近
    "峰值 < 2 GB" 的人工观测线。np.memmap 让操作系统按页调度，
    分析全程只触碰中段窗口与逐块残差。
"""

from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import platform
import re
import shutil
import statistics
import subprocess
import sys
import time
from pathlib import Path

import numpy as np

# Windows 控制台默认 GBK：中文与 ⚠/×/− 等符号会直接 UnicodeEncodeError（实测）。
# 强制 UTF-8 并容错替换，使脚本在任何终端下都不会因输出编码而失败。
for _stream in (sys.stdout, sys.stderr):
    try:
        _stream.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

sys.path.insert(0, str(Path(__file__).resolve().parent))

from diag_common import (REPO, WORK, apply_lag, estimate_lag, ffmpeg_decode,
                         ffmpeg_probe, frame_rms, robust_threshold, sndfile_decode,
                         write_f32le)  # noqa: E402

# ---------------------------------------------------------------------------
# 路径与常量（判据来源见各常量注释；数值不得在本文件私自改动，
# 全部随报告 meta.constants 落盘以保可复现）
# ---------------------------------------------------------------------------

MUSIC_DIR = REPO / "musics"
WORK_MUSIC = WORK / "music"
OURS_MUSIC = WORK_MUSIC / "ours"
REFS_MUSIC = WORK_MUSIC / "refs"
REPORTS_MUSIC = WORK_MUSIC / "reports"
MANIFEST = WORK_MUSIC / "manifest.json"
DUMP_LIST = REPO / "testdata" / "diag" / "dump.list"
#: D6（资源占用）的独立设施产物：`scripts/diag/resource_probe.py` 写的报告。
#: 本报告**不复制**其数字（唯一真相来源在那边），只标注覆盖度与时间戳。
RESOURCE_PROBE_JSON = REPO / "eval_work" / "reports" / "resource_probe.json"

#: 无损残差容差 —— 与 src/test/golden_test.cj 的 GT_TOLERANCE 同口径（吸收 1 ULP）。
GT_TOLERANCE = 1e-6
#: MP3 长度容差（交错样本）—— 与 golden_test.cj 的编码器延迟+填充帧上限同口径。
MP3_MAX_LEN_DIFF = 9216
#: 无损素材的对齐判据：lag 必须为 0（无损链路无位移，非 0 即对齐异常）。
LOSSLESS_LAG_REQUIRED = 0
#: OUTLIER 判定的工程余量（dB）：残差超过"参照互比噪声底 + 该余量"才标记。
#: 基准文档第七章声明这是推测值，第一次 musics 实测后复核。
OUTLIER_MARGIN_DB = 6.0
#: 滑窗疑点阈值的 MAD 倍数（diag_common.robust_threshold 的 k）。
SLIDE_K = 6.0
#: 滑窗阈值下限：float32 在 1.0 量级的 1 LSB。低于它的"残差"只是量化噪声，
#: 不允许 MAD 塌缩到 0 后把 1 LSB 的抖动报成疑点（审查项 C6）。
SLIDE_LSB_FLOOR = 1.19e-7
#: 滑窗参数（交错样本）：win / hop。
SLIDE_WIN = 1024
SLIDE_HOP = 512
#: 频带分析窗口（秒）与频带边界（Hz）。加 Hann 窗抑制频谱泄漏（审查项 A6）。
BAND_WINDOW_SECONDS = 8.0
BAND_EDGES_HZ = [0, 2000, 4000, 8000, 11000, 16000]
#: 对齐搜索的最大位移（交错样本/帧）：MP3 填充上限 + 充分余量。
LAG_MAX = 16384
#: 对齐/频带分析用的中段窗口（秒）。
MID_WINDOW_SECONDS = 4.0
#: 逐块残差统计的块大小（**帧**，审查项 A4：按帧分块对任何声道数都整除，
#: 之前的"按交错样本分块 + reshape"在 3/5/6 声道下会 ValueError）。
CHUNK_FRAMES = 1 << 19
#: 无损频带异常的判定线（dB）：无损残差 bit-exact 时频带必然为 0，
#: 出现显著非零带说明比对链路本身有问题，防御性 FAIL（审查项 A6 判据落地）。
LOSSLESS_BAND_LIMIT_DB = 1.0

#: 主参照按格式分派（审查项 B1：文档第二章的 fffloat 只对 MP3 存在；
#: 其余格式的主参照是 ff（ffmpeg 默认解码器，与 golden 同源）。
MAIN_REF_BY_EXT = {"mp3": "fffloat"}
#: 各格式的 ffmpeg 参照解码链（tag → -c:a 参数；None = 默认解码器）。
#: .ogg 不在本表：musics 无 Vorbis 素材，按文档第二章该维度暂不进基准（审查项 C4）。
FF_DECODERS: dict[str, list[tuple[str, str | None]]] = {
    "mp3": [("fffloat", "mp3float"), ("fffixed", "mp3")],
    "flac": [("ff", "flac")],
    "wav": [("ff", None)],
}

#: .ogg 从扫描范围移出：文档第二章明确 Vorbis 在素材补齐前不进本基准，
#: 按 ext 解码链分派会在装了 FLAC/Opus 的 .ogg 上出错（审查项 C4）。
SCAN_EXTS = [".mp3", ".flac", ".wav"]


# ---------------------------------------------------------------------------
# 小工具
# ---------------------------------------------------------------------------


def _run(cmd: list[str]) -> str:
    p = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace")
    if p.returncode != 0:
        raise RuntimeError(f"命令失败（{p.returncode}）：{' '.join(cmd)}\n{p.stderr[-2000:]}")
    return p.stdout


def _ffmpeg_version() -> str:
    try:
        return _run(["ffmpeg", "-hide_banner", "-version"]).splitlines()[0].strip()
    except Exception as e:                                     # noqa: BLE001
        return f"未知（{type(e).__name__}）"


def _sndfile_available() -> bool:
    try:
        import soundfile  # noqa: F401
        return True
    except ImportError:
        return False


def _toolchain_meta() -> dict:
    """工具链与构建档位的**双轨记账**（口径纪律，2026-11-27）。

    【为什么必须拆字段】旧版把 `cjpm.toml` 的 `cjc-version` 直接写进 `meta.sdk`，
    而那是**门槛判定的声明下限**，不是本次实测用的编译器。读者会把
    `"sdk": "1.1.0"` 读成"这份报告跑在 1.1.0 上"，于是开发机（1.2.0）量出的数字
    被当成门槛口径引用 —— 同一份代码跨 SDK 实测可差约 1.6 倍。现在拆开：

      · `declaredMinSdk`       —— `cjpm.toml` 的 `cjc-version`，供**判定**（红线基准）；
      · `declaredBuildProfile` —— `cjpm.toml` 的 `compile-option` 原文，供**复现**；
      · `actualToolchain`      —— `cjc --version` 原文，供**复现**；
      · `actualToolchainPath`  —— `cjc` 在 PATH 上的实际位置（多 SDK 机器上区分来源）。

    【这两个字段堵不住的洞】它们都只是**声明**：`-O2` 是否真的在构建里生效，
    只能看构建日志。历史教训是"没设 `-O` 却按优化档位解读数字"（评估文档里
    38 倍那次），所以这里只记原文、**不推断是否生效**。
    """
    meta = {
        "declaredMinSdk": "未知",
        "declaredBuildProfile": "未知",
        "actualToolchain": "未知",
        "actualToolchainPath": None,
    }
    try:
        text = (REPO / "cjpm.toml").read_text(encoding="utf-8")
        m = re.search(r'cjc-version\s*=\s*"([^"]+)"', text)
        if m:
            meta["declaredMinSdk"] = m.group(1)
        m = re.search(r'compile-option\s*=\s*"([^"]+)"', text)
        if m:
            meta["declaredBuildProfile"] = m.group(1)
    except OSError:
        pass
    try:
        text = _run(["cjc", "--version"]).strip()
        meta["actualToolchain"] = " / ".join(line.strip() for line in text.splitlines() if line.strip())
    except Exception as e:                                     # noqa: BLE001
        meta["actualToolchain"] = f"未知（{type(e).__name__}）"
    meta["actualToolchainPath"] = shutil.which("cjc")
    return meta


def _sha256(path: Path) -> str:
    """流式 sha256：素材最大有数百 MB，不能整读（审查项 C2）。"""
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def _load_manifest() -> dict:
    if not MANIFEST.exists():
        raise SystemExit(f"manifest 不存在（{MANIFEST}）：先跑 scan 子命令")
    return json.loads(MANIFEST.read_text(encoding="utf-8"))


def _save_manifest(data: dict) -> None:
    MANIFEST.parent.mkdir(parents=True, exist_ok=True)
    MANIFEST.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")


def _iter_tracks(data: dict, only: str | None):
    for tr in data["tracks"]:
        if only and only.lower() not in tr["file"].lower():
            continue
        yield tr


def _read_pcm(path: Path, channels: int) -> np.memmap:
    """读 f32le 为 (帧, 声道) 的 memmap；尾部不完整样本截掉。"""
    n = path.stat().st_size // 4
    n -= n % channels
    return np.memmap(path, dtype="<f4", mode="r", shape=(n // channels, channels))


def _rel_db(res_sum_sq: float, sig_sum_sq: float) -> float | None:
    """20·log10(残差RMS/信号RMS)，两路等长时即 10·log10(平方和之比)。

    返回 None 表示逐位相同（低于可测）—— 哨兵值绝不参与算术比较（审查项 A1/C8），
    报告里另以 bitExact: true 表达。
    """
    if res_sum_sq <= 0.0:
        return None
    if sig_sum_sq <= 0.0:
        return 999.0
    return float(10.0 * np.log10(res_sum_sq / sig_sum_sq))


def _mid_window_pair(a: np.memmap, b: np.memmap, seconds: float,
                     sr: int) -> tuple[np.ndarray, np.ndarray]:
    """取**同一起点**的中段窗口。

    【为什么不能各取各的中点 —— 2026-11-04 实测踩坑】
        MP3 两路帧数天然不同（参照裁剪 gapless，本库完整帧序列）。
        各自以自己中点取窗时，窗口起点错位 ≈ 长度差的一半，
        estimate_lag 把这个错位叠加进返回值，全曲 apply_lag 用错 lag，
        残差被假高到 +3 dB（残差≈信号，看似"解码全错"）。
        同起点窗口下，真实位移（编码器延迟，数千帧内）远小于 4 s 窗，
        相关唯一且锐利（实测白狐：同起点 lag=2257 残差 −38 dB，
        错位窗口给出的 lag=840 残差 +3 dB）。
    """
    w = min(len(a), len(b), int(seconds * sr))
    s = max(0, (min(len(a), len(b)) - w) // 2)
    return (np.asarray(a[s:s + w], dtype=np.float64),
            np.asarray(b[s:s + w], dtype=np.float64))


def _today() -> str:
    return datetime.date.today().isoformat()


# ---------------------------------------------------------------------------
# scan
# ---------------------------------------------------------------------------


def cmd_scan(only: str | None = None) -> None:
    if not MUSIC_DIR.is_dir():
        raise SystemExit(f"素材目录不存在：{MUSIC_DIR}（审查项 D5：给友好提示而非堆栈）")
    files = sorted(p for p in MUSIC_DIR.iterdir()
                   if p.is_file() and p.suffix.lower() in SCAN_EXTS)
    if not files:
        raise SystemExit(f"musics/ 下没有可评估素材（{MUSIC_DIR}）")

    # 重跑 scan 不得丢掉 refs 阶段已回填的参照信息（按文件名继承；
    # 素材是否被重编码由 analyze 按 sha256 校验，见审查项 C2）
    old_refs: dict[str, dict] = {}
    if MANIFEST.exists():
        try:
            old_refs = {tr["name"]: tr.get("refs", {})
                        for tr in json.loads(MANIFEST.read_text(encoding="utf-8"))["tracks"]}
        except (OSError, KeyError, ValueError):
            old_refs = {}

    tracks = []
    for p in files:
        try:
            probe = ffmpeg_probe(p)
        except Exception as e:                                 # noqa: BLE001
            print(f"  ffprobe 失败（{p.name}）：{type(e).__name__} {e}")
            continue
        tracks.append({
            "name": p.name,
            "file": f"musics/{p.name}",
            "ext": p.suffix.lower().lstrip("."),
            "probe": probe,
            "sizeBytes": p.stat().st_size,
            "sha256": _sha256(p),
            "refs": old_refs.get(p.name, {}),   # refs 阶段回填；scan 重跑时继承
        })

    _save_manifest({
        "meta": {
            "createdAt": datetime.datetime.now().isoformat(timespec="seconds"),
            "ffmpeg": _ffmpeg_version(),
            "sndfile": "available" if _sndfile_available() else "unavailable",
        },
        "tracks": tracks,
    })

    # 导出清单（dump.list 是与 diag_dump_test.cj 的契约格式：<源>|<目标>）。
    # all --only 时同步收缩到子集（审查项 D3：否则"只跑一条"会导出全量）。
    _write_dump_list(tracks, only)

    print(f"scan 完成：{len(tracks)} 条素材 → {MANIFEST}")
    print(f"导出清单 → {DUMP_LIST}"
          + (f"（--only 收缩到关键字「{only}」的子集）" if only else ""))
    print("下一步（本库导出，需手工执行）：")
    print("  cjpm test --filter DiagDumpTest.dumpDecodedPcmForDiagnosis --show-all-output")
    print("  （--filter 必须带类名：只写方法名的写法实测会全量 SKIPPED）")


def _write_dump_list(tracks: list, only: str | None = None) -> None:
    """生成导出清单（scan 与 perf 共用；perf 结束后用全量恢复）。"""
    DUMP_LIST.parent.mkdir(parents=True, exist_ok=True)
    OURS_MUSIC.mkdir(parents=True, exist_ok=True)
    lines = [
        f"# 由 scripts/diag/music_eval.py 生成（{_today()}）：musics/ 曲目 → 本库导出。",
        "# 消费者：cjpm test --filter DiagDumpTest.dumpDecodedPcmForDiagnosis --show-all-output",
        "# 注意：make_dataset.py 生成的诊断清单会覆盖本文件，需要时重跑 scan 即可。",
    ]
    for tr in tracks:
        if only and only.lower() not in tr["file"].lower():
            continue
        dst = f"eval_work/music/ours/{tr['name']}.f32le"
        lines.append(f"{tr['file']}|{dst}")
    DUMP_LIST.write_text("\n".join(lines) + "\n", encoding="utf-8")


# ---------------------------------------------------------------------------
# refs
# ---------------------------------------------------------------------------


def cmd_refs(only: str | None, use_sndfile: bool) -> None:
    data = _load_manifest()
    sndfile_ok = _sndfile_available()
    if use_sndfile and not sndfile_ok:
        data.setdefault("meta", {})["sndfile"] = "unavailable"
        _save_manifest(data)
        print("sndfile 不可用：整体跳过 libsndfile 参照（可选依赖，meta 已标注）")
    count = 0
    for tr in _iter_tracks(data, only):
        src = REPO / tr["file"]
        if not src.exists():
            print(f"  跳过（源不存在）：{tr['file']}")
            continue
        ch, sr = tr["probe"]["channels"], tr["probe"]["sampleRate"]
        sha = tr.get("sha256") or _sha256(src)

        for tag, dec in FF_DECODERS.get(tr["ext"], []):
            dst = REFS_MUSIC / f"{tr['name']}.{tag}.f32le"
            # 素材未变且已有参照时复用（审查项 C2：以 sha256 为失效依据）
            if dst.exists() and tr["refs"].get(tag, {}).get("sourceSha256") == sha:
                count += 1
                continue
            try:
                ffmpeg_decode(src, dst, decoder=dec)
                frames = dst.stat().st_size // 4 // ch          # 尾部不完整样本截掉（C3）
                tr["refs"][tag] = {"file": str(dst.relative_to(REPO)).replace("\\", "/"),
                                   "samples": frames * ch, "frames": frames,
                                   "sourceSha256": sha}
                count += 1
            except Exception as e:                             # noqa: BLE001
                print(f"  ffmpeg 解码失败（{tr['name']} × {tag}）：{type(e).__name__} {e}")
                # 不覆盖既有成功参照（审查项 C5）
                if "file" not in tr["refs"].get(tag, {}):
                    tr["refs"][tag] = {"error": f"{type(e).__name__}: {e}"}

        if use_sndfile and sndfile_ok:
            dst = REFS_MUSIC / f"{tr['name']}.sndfile.f32le"
            if dst.exists() and tr["refs"].get("sndfile", {}).get("sourceSha256") == sha:
                count += 1
            else:
                try:
                    arr, sr2 = sndfile_decode(src)
                    if sr2 != sr or arr.shape[1] != ch:
                        print(f"  sndfile 参数不一致（{tr['name']}）："
                              f"{sr2} Hz / {arr.shape[1]} ch，跳过")
                        if "file" not in tr["refs"].get("sndfile", {}):
                            tr["refs"]["sndfile"] = {
                                "error": f"参数不一致 {sr2} Hz / {arr.shape[1]} ch"}
                    else:
                        write_f32le(dst, arr)
                        tr["refs"]["sndfile"] = {
                            "file": str(dst.relative_to(REPO)).replace("\\", "/"),
                            "samples": int(len(arr) * ch), "frames": int(len(arr)),
                            "sourceSha256": sha}
                        count += 1
                except Exception as e:                         # noqa: BLE001
                    print(f"  sndfile 解码失败（{tr['name']}）：{type(e).__name__} {e}")
                    if "file" not in tr["refs"].get("sndfile", {}):
                        tr["refs"]["sndfile"] = {"error": f"{type(e).__name__}: {e}"}
        _save_manifest(data)
    print(f"refs 完成：{count} 条参照可用 → {REFS_MUSIC}")


# ---------------------------------------------------------------------------
# perf（基准文档 D4：解码速度；审查项 B6 的 speed 维度落地）
# ---------------------------------------------------------------------------


#: 本库导出计时的运行超时（秒）：最坏情形按"基线 + 全曲解码 + 数百 MB 写盘"留足余量。
PERF_TIMEOUT_S = 1800


def _run_capture(cmd: list[str]) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8",
                          errors="replace", cwd=REPO, timeout=PERF_TIMEOUT_S)


def _cjpm_export_once(lines: list[str]) -> tuple[float, int]:
    """按给定清单跑一次导出用例，返回（墙钟秒，解出总帧数）。

    口径（基准文档 D4）：墙钟包含 cjpm 启动 + 框架开销 + 解码 + 写 f32le 的 IO；
    cjpm 启动与框架开销由空清单基线扣除，**写盘 IO 保留**（报告注明，对本库不利
    的口径 —— 有利口径见 cjpm bench，那是唯一可信门槛口径，本命令只做横向对照）。
    """
    DUMP_LIST.write_text("\n".join(lines) + "\n", encoding="utf-8")
    t0 = time.perf_counter()
    p = _run_capture(["cjpm", "test", "--filter",
                      "DiagDumpTest.dumpDecodedPcmForDiagnosis", "--show-all-output"])
    wall = time.perf_counter() - t0
    if p.returncode != 0:
        raise RuntimeError(f"cjpm test 失败：{(p.stderr or p.stdout)[-1500:]}")
    frames = sum(int(m) for m in re.findall(r"解出 (\d+) 帧", p.stdout or ""))
    return wall, frames


def _bench_ffmpeg(path: Path, decoder: str | None, startup: float,
                  repeats: int) -> dict:
    """ffmpeg 解码计时（方法复用 scripts/diag/bench_decode.py）：utime + 扣启动墙钟。"""
    cmd = ["ffmpeg", "-hide_banner", "-nostats", "-benchmark", "-y"]
    if decoder:
        cmd += ["-c:a", decoder]
    cmd += ["-i", str(path), "-f", "null", "-"]
    utimes: list[float] = []
    walls: list[float] = []
    rtimes: list[float] = []
    for i in range(repeats + 1):                       # 第 1 次预热
        t0 = time.perf_counter()
        p = _run_capture(cmd)
        dt = time.perf_counter() - t0
        if i == 0 or p.returncode != 0:
            continue
        m = re.search(r"utime=([0-9.]+)", p.stderr or "")
        if m:
            utimes.append(float(m.group(1)))
        m = re.search(r"rtime=([0-9.]+)", p.stderr or "")
        if m:
            rtimes.append(float(m.group(1)))
        walls.append(dt)
    return {
        "cpuSeconds": round(statistics.median(utimes), 4) if utimes else None,
        "wallMinusStartupS": round(statistics.median(walls) - startup, 4) if walls else None,
        # ffmpeg 自报 rtime（其内部口径，**已排除自身启动**）：与"墙钟 − 启动基线"
        # 互为校验。2026-11-26 实测：启动基线采样不当会让后者变成负数，
        # 而 rtime 始终为正，是最稳的旁证。
        "rtimeS": round(statistics.median(rtimes), 4) if rtimes else None,
        "repeats": repeats,
    }


def _bench_sndfile(path: Path, repeats: int) -> dict | None:
    """libsndfile 进程内解码计时（无启动成本）。"""
    try:
        import soundfile as sf
    except ImportError:
        return None
    ts: list[float] = []
    for i in range(repeats + 1):
        t0 = time.perf_counter()
        sf.read(str(path), dtype="float32", always_2d=True)
        dt = time.perf_counter() - t0
        if i:
            ts.append(dt)
    return {"wallS": round(statistics.median(ts), 4), "repeats": repeats}


def cmd_perf(only: str | None, repeats: int, use_sndfile: bool) -> None:
    data = _load_manifest()
    targets = list(_iter_tracks(data, only))
    if not targets:
        raise SystemExit("没有匹配的素材")

    def _line(tr: dict) -> str:
        return f"{tr['file']}|eval_work/music/ours/{tr['name']}.f32le"

    # 1) 预热一次（触发 cjpm 增量编译），不计时
    print("  预热（触发编译，不计时）...")
    _cjpm_export_once(["# warmup", _line(targets[0])])

    # 2) 空清单基线：cjpm 启动 + 测试框架开销（要逐项扣除的常量）。
    #    实测本机基线 ~30 s，占单条墙钟 90%+：基线抖动会主导净耗时误差，
    #    故取 3 次中位数，并在逐条结果里标 baselineShare（>0.5 即低置信）
    base_walls = []
    for _ in range(3):
        w, _ = _cjpm_export_once(["# baseline（空清单，仅框架开销）"])
        base_walls.append(w)
    baseline = statistics.median(base_walls)
    print(f"  空清单基线：{baseline:.2f} s（3 次：{', '.join(f'{w:.2f}' for w in base_walls)}）")

    # 3) 参照侧的 ffmpeg 启动基线（bench_decode.py 同方法，但这里取 3 次**最小值**）
    #    【为什么必须取 min】耗时噪声是单边的（只会被拖慢）。只采一次时，冷启动实测可达
    #    0.9 s，比 300 秒素材的解码墙钟（~0.44 s）还大，扣完变负数 —— 2026-11-26 实际
    #    跑出过 `ffmpeg -491.4×` 这种荒谬倍速。min 是对启动成本最稳的估计（同吞吐门槛
    #    best-of-N 的既定口径）。
    ff_startup = 0.0
    try:
        starts: list[float] = []
        for _ in range(3):
            t0 = time.perf_counter()
            _run_capture(["ffmpeg", "-hide_banner", "-version"])
            starts.append(time.perf_counter() - t0)
        ff_startup = min(starts)
        print(f"  ffmpeg 启动基线：{ff_startup * 1000:.1f} ms（3 次取 min："
              + ", ".join(f"{s * 1000:.0f}" for s in starts) + "）")
    except Exception:                                      # noqa: BLE001
        pass

    # 4) 逐曲目：本库单条计时 + 参照计时
    for tr in targets:
        src = REPO / tr["file"]
        if not src.exists():
            continue
        dur = tr["probe"]["duration"]
        perf: dict = {"method": ("单条清单 cjpm test 墙钟 − 空清单基线；"
                                 "含写 f32le 的 IO（对本库不利的口径）"),
                      "realtimeBasis": "解码净耗时 = 墙钟 − 基线；×实时 = 素材时长 ÷ 净耗时"}

        print(f"  计时（本库）{tr['name']} ...")
        # 【同一进程内重复解码】清单里重复 N 行 ⇒ 一次 `cjpm test` 里连续解 N 次。
        # 目的：净耗时（墙钟 − 30 s 基线）本来就只占墙钟几个百分点，单次噪声足以吞掉它；
        # 重复 N 次把信号放大 N 倍，而墙钟噪声不随之放大。代价是写 f32le 的 IO 也放大 N 倍
        # （该 IO 本身就在"对本库不利"的口径里，故按每份折算即可）。
        lines = ["# perf"]
        for _ in range(max(repeats, 1)):
            lines.append(_line(tr))
        wall, frames = _cjpm_export_once(lines)
        reps = max(repeats, 1)
        net_ours = (wall - baseline) / reps
        ours: dict = {"wallS": round(wall, 3), "baselineS": round(baseline, 3),
                      "frames": frames, "includesIoWrite": True,
                      "inProcessRepeats": reps,
                      "baselineShare": round(baseline / wall, 2)}
        # 净耗时守卫：空清单基线（~30 s）与单条墙钟同量级，抖动足以把差值吞掉甚至变负。
        # 旧写法 `max(wall - baseline, 1e-6)` 会把负差值变成 1 µs，算出天文倍速。
        # 判据：总差值 ≤ 0，或折算到每次的净耗时 ≤ 0.05 s ⇒ **不报倍速**，只标 confidence。
        net_total = wall - baseline
        if net_total <= 0 or net_ours <= 0.05:
            ours["netS"] = None
            ours["realtimeX"] = None
            ours["confidence"] = ("invalid：净耗时 ≤ 0.05 s 或 ≤ 墙钟 2%，"
                                  "基线抖动已吞掉信号，本口径给不出倍速")
        else:
            ours["netS"] = round(net_ours, 3)
            ours["realtimeX"] = round(dur / net_ours, 1)
            if baseline / wall > 0.5:
                ours["confidence"] = ("low：基线占墙钟 "
                                      f"{baseline / wall:.0%}，净耗时误差被基线抖动主导")
        perf["ours"] = ours

        for tag, dec in FF_DECODERS.get(tr["ext"], []):
            st = _bench_ffmpeg(src, dec, ff_startup, repeats)
            ff_net = st.get("wallMinusStartupS")
            # 扣启动后不为正 ⇒ 口径失效（素材太短或启动基线偏大）：**不写负倍速**，
            # 改报 null 并打标记，让报告里出现的是"未测得"而不是一个荒谬数字。
            if ff_net is not None and ff_net > 0:
                st["realtimeX"] = round(dur / ff_net, 1)
            else:
                st["realtimeX"] = None
                st["startupDominated"] = True
            perf[tag] = st
        if use_sndfile:
            st = _bench_sndfile(src, repeats)
            if st:
                st["realtimeX"] = round(dur / st["wallS"], 1)
            perf["sndfile"] = st

        # 横向比值：参照净耗时 ÷ 本库净耗时（>1 = 本库慢于参照）。本库净耗时不可用时不写。
        ff_net_best = next((perf[t]["wallMinusStartupS"]
                            for t in ("fffloat", "ff") if t in perf
                            and perf[t].get("wallMinusStartupS")), None)
        if ff_net_best is not None and ff_net_best > 0 and ours.get("netS"):
            perf["oursVsFF"] = round(ff_net_best / ours["netS"], 2)   # >1 = 本库慢
        tr["perf"] = perf
        _save_manifest(data)
        ours_x = ours.get("realtimeX")
        ff_x = next((perf[t]["realtimeX"] for t in ("fffloat", "ff") if t in perf), None)
        print(f"    → 本库 {ours_x if ours_x is not None else '未测得'}× 实时"
              f"，ffmpeg {ff_x if ff_x is not None else '未测得'}×")

    # 5) 恢复全量导出清单
    _write_dump_list(data["tracks"], only=None)
    data.setdefault("meta", {})["speedMeasured"] = _today()
    _save_manifest(data)
    print("perf 完成：结果写入 manifest（analyze 会带出），dump.list 已恢复全量")


# ---------------------------------------------------------------------------
# analyze
# ---------------------------------------------------------------------------


def _pair_stats(a: np.memmap, b: np.memmap, lag: int, channels: int,
                want_slide: bool) -> dict:
    """对齐后**按帧分块**统计两路 PCM（审查项 A4/A5/C7）。

    分母口径：残差是"相对参照 b 的偏离"，信号能量只取 b（两侧之和会压低约 3 dB）；
    逐声道统计用 b 的对应声道能量作分母，"单侧是否更差"才可直接比。
    """
    xa, ya = apply_lag(a, b, lag)
    n_frames = min(len(xa), len(ya))
    res_ss = sig_ss = 0.0
    ch_res_ss = [0.0] * channels
    ch_sig_ss = [0.0] * channels
    max_abs = 0.0
    peak_a = 0.0
    peak_b = 0.0
    win_vals: list[np.ndarray] = []
    win_pos: list[np.ndarray] = []
    for i in range(0, n_frames, CHUNK_FRAMES):
        j = min(i + CHUNK_FRAMES, n_frames)
        av = np.asarray(xa[i:j], dtype=np.float64)
        bv = np.asarray(ya[i:j], dtype=np.float64)
        res = av - bv
        res_ss += float(np.dot(res.ravel(), res.ravel()))
        sig_ss += float(np.dot(bv.ravel(), bv.ravel()))
        r2 = res * res
        s2 = bv * bv
        for c in range(channels):
            ch_res_ss[c] += float(r2[:, c].sum())
            ch_sig_ss[c] += float(s2[:, c].sum())
        if res.size:
            max_abs = max(max_abs, float(np.abs(res).max()))
            peak_a = max(peak_a, float(np.abs(av).max()))
            peak_b = max(peak_b, float(np.abs(bv).max()))
        if want_slide:
            vals, pos = frame_rms(res.ravel(), SLIDE_WIN, SLIDE_HOP)
            if vals.size:
                win_vals.append(vals)
                win_pos.append(pos + i * channels)
    out: dict = {
        "frames": n_frames,
        "residualSumSq": res_ss,
        "signalSumSq": sig_ss,
        "maxAbsDiff": max_abs,
        # 峰值差在对齐口径内逐块累计（审查项 A5：不再整曲实例化、不再绕过 apply_lag）
        "peakA": peak_a,
        "peakB": peak_b,
        "peakDiff": abs(peak_a - peak_b),
        "perChannelResidualDb": [_rel_db(ch_res_ss[c], ch_sig_ss[c])
                                 for c in range(channels)],
    }
    if want_slide and win_vals:
        vals = np.concatenate(win_vals)
        pos = np.concatenate(win_pos)
        # 阈值下限：MAD 在近零残差上会塌缩到 0，把 1 LSB 量化噪声报成疑点（审查项 C6）
        thr = max(robust_threshold(vals, SLIDE_K), SLIDE_LSB_FLOOR)
        k = int(np.argmax(vals))
        out["slide"] = {
            "maxWinRms": float(vals[k]),
            # 位置以交错样本下标记录，换算 ms 需要采样率，由调用方回填；
            # 全零残差时位置无意义，置 None（审查项 C6）
            "atMs": None,
            "exceedCount": int((vals > thr).sum()),
            "threshold": float(thr),
            "_maxPosInterleaved": int(pos[k]),
        }
    return out


def _band_db(a: np.memmap, b: np.memmap, lag: int, sr: int, channels: int) -> dict:
    """对齐后中段窗口的分频带能量比（ours − ref，dB）—— 基准文档 D2。

    Hann 加窗抑制泄漏（审查项 A6）；两侧切**同一段**（按对齐后等长的 ya 定位）；
    双侧都静音的频带返回 None（+1e-30 会把"都没能量"伪装成"完全一致"）。
    """
    xa, ya = apply_lag(a, b, lag)
    w = min(len(ya), int(BAND_WINDOW_SECONDS * sr))
    if w < 1024:
        return {}
    start = max(0, (len(ya) - w) // 2)
    win = np.hanning(w)
    edges = [e for e in BAND_EDGES_HZ if e < sr // 2] + [sr // 2]
    eo = np.zeros(len(edges) - 1)
    er = np.zeros(len(edges) - 1)
    for c in range(channels):
        so = np.abs(np.fft.rfft(np.asarray(xa[start:start + w, c], dtype=np.float64) * win)) ** 2
        sr_ = np.abs(np.fft.rfft(np.asarray(ya[start:start + w, c], dtype=np.float64) * win)) ** 2
        freqs = np.fft.rfftfreq(w, d=1.0 / sr)
        idx = np.digitize(freqs, edges) - 1
        for k in range(len(edges) - 1):
            m = idx == k
            eo[k] += float(so[m].sum())
            er[k] += float(sr_[m].sum())
    out = {}
    for k in range(len(edges) - 1):
        lo, hi = edges[k] // 1000, edges[k + 1] // 1000
        if er[k] <= 0.0 and eo[k] <= 0.0:
            out[f"{lo}-{hi}k"] = None
        else:
            out[f"{lo}-{hi}k"] = float(10.0 * np.log10((eo[k] + 1e-30) / (er[k] + 1e-30)))
    return out


def _estimate_lag_mid(a: np.memmap, b: np.memmap, sr: int) -> int:
    """同起点中段窗口估计 a 相对 b 的位移（位移全曲恒定，见基准文档 D1）。"""
    am, bm = _mid_window_pair(a, b, MID_WINDOW_SECONDS, sr)
    return estimate_lag(am, bm, max_lag=LAG_MAX, sr_hint=sr, seg_seconds=0.5)


def _analyze_one(tr: dict) -> dict:
    res: dict = {"name": tr["name"], "file": tr["file"], "codec": tr["probe"]["codec"],
                 "sampleRate": tr["probe"]["sampleRate"], "channels": tr["probe"]["channels"],
                 "durationProbe": tr["probe"]["duration"], "verdict": "PENDING"}
    sr, ch = res["sampleRate"], res["channels"]
    ext = tr["ext"]
    # 有损/无损以 ffprobe 的实际子编码为准（.ogg 已不进基准，见 SCAN_EXTS）
    lossless = ext == "wav" or tr["probe"]["codec"] == "flac"

    ours_path = OURS_MUSIC / f"{tr['name']}.f32le"
    if not ours_path.exists():
        res["verdictReason"] = "本库导出缺失（导出没跑 / --filter 漏类名 / dump.list 被覆盖）"
        return res
    res["exportOk"] = True        # 文件在 = open + 完整 stream 成功（异常会中途失败）

    # 陈旧导出检测（审查项 D1）：ours 比源素材旧，可能是上一轮的 PCM
    src = REPO / tr["file"]
    if src.exists() and ours_path.stat().st_mtime < src.stat().st_mtime:
        res["oursStale"] = True

    raw_samples = ours_path.stat().st_size // 4
    if raw_samples % ch != 0:
        res["verdict"] = "FAIL"
        res["verdictReason"] = (f"样本数 {raw_samples} 非声道数 {ch} 的整数倍，"
                                "声道数不匹配")
        return res
    ours = _read_pcm(ours_path, ch)
    res["oursFrames"] = int(len(ours))
    res["perf"] = tr.get("perf")        # perf 子命令的结果透传进报告（倍速列）

    # —— 元数据交叉（基准文档 D3）——
    # f32le 无头：本库实际 AudioInfo 只在导出用例的日志里打印、未落盘，
    # 脚本侧无法与 ffprobe 比对 —— 诚实置 None + notMeasured（审查项 A2），
    # 绝不写死 True。durationErrorMs 由帧数可得，照常报告。
    res["info"] = {
        "srMatch": None,
        "chMatch": None,
        "notMeasured": "本库 AudioInfo 未落盘，采样率/声道比对待导出用例落盘后启用",
        "durationErrorMs": round((len(ours) / sr - tr["probe"]["duration"]) * 1000.0, 2),
    }

    # —— 可用参照（sha256 失效校验，审查项 C2）——
    refs: dict[str, dict] = {}
    dropped: list[str] = []
    for tag, info in tr.get("refs", {}).items():
        if "file" not in info:
            continue
        if info.get("sourceSha256") and tr.get("sha256") \
                and info["sourceSha256"] != tr["sha256"]:
            dropped.append(tag)
            continue
        refs[tag] = info
    if dropped:
        res["refsDropped"] = dropped
    if not refs:
        res["verdictReason"] = "参照缺失或已因素材变更失效（重跑 refs）"
        return res

    # —— 对齐 + 各参照残差 ——
    main_tag = MAIN_REF_BY_EXT.get(ext, "ff")
    if main_tag not in refs:
        main_tag = sorted(refs)[0]
    main_ref = _read_pcm(REPO / refs[main_tag]["file"], ch)
    lag = _estimate_lag_mid(ours, main_ref, sr)
    res["lag"] = lag
    res["mainRef"] = main_tag

    ours_vs: dict[str, dict] = {}
    for tag in sorted(refs):
        ref = main_ref if tag == main_tag else _read_pcm(REPO / refs[tag]["file"], ch)
        rlag = lag if tag == main_tag else _estimate_lag_mid(ours, ref, sr)
        st = _pair_stats(ours, ref, rlag, ch, want_slide=(tag == main_tag))
        st["lag"] = rlag
        st["residualRmsDb"] = _rel_db(st.pop("residualSumSq"), st["signalSumSq"])
        st["bitExact"] = st["residualRmsDb"] is None
        if st.get("slide") is not None and st["slide"].get("_maxPosInterleaved") is not None:
            if st["maxAbsDiff"] > 0:
                st["slide"]["atMs"] = round(
                    st["slide"].pop("_maxPosInterleaved") * 1000.0 / sr / ch, 1)
            else:
                st["slide"]["atMs"] = None
                st["slide"].pop("_maxPosInterleaved", None)
        ours_vs[tag] = st
    res["oursVsRefs"] = ours_vs
    m = ours_vs[main_tag]

    # —— 噪声底：参照两两互比（基准文档第二章仲裁规则）——
    tags = sorted(refs)
    pair_dbs: list[float] = []
    noise_pairs = {}
    for i in range(len(tags)):
        for j in range(i + 1, len(tags)):
            ra = _read_pcm(REPO / refs[tags[i]]["file"], ch)
            rb = _read_pcm(REPO / refs[tags[j]]["file"], ch)
            rlag = _estimate_lag_mid(ra, rb, sr)
            st = _pair_stats(ra, rb, rlag, ch, want_slide=False)
            db = _rel_db(st["residualSumSq"], st["signalSumSq"])
            noise_pairs[f"{tags[i]}×{tags[j]}"] = {
                "lag": rlag,
                "residualRmsDb": db,
                "bitExact": db is None,
            }
            if db is not None:
                pair_dbs.append(db)
    n_pairs = len(noise_pairs)
    res["noiseFloorPairs"] = noise_pairs
    res["noiseFloorPairsCount"] = n_pairs
    if pair_dbs:
        res["noiseFloorDb"] = round(max(pair_dbs), 2)
    else:
        res["noiseFloorDb"] = None
    # 样本量标注（审查项 B2）：≥3 条参照才有 ≥3 对互比，1 对的"噪声底"仅作参考
    if n_pairs < 2:
        res["noiseFloorNote"] = (f"参照互比仅 {n_pairs} 对（需 ≥3 条参照才有 ≥3 对），"
                                 "样本量不足，噪声底仅作参考")

    # —— 频带（重点 8–16k）——
    res["bandDb"] = _band_db(ours, main_ref, lag, sr, ch)
    finite = {k: v for k, v in res["bandDb"].items() if v is not None}
    res["worstBand"] = (max(finite, key=lambda k: abs(finite[k])) if finite else None)
    res["peakDiff"] = round(m["peakDiff"], 6)
    res["lengthDiffFrames"] = int(len(ours) - refs[main_tag]["frames"])

    res["verdict"], res["verdictReason"] = _verdict(tr, res, lossless, m)
    return res


def _verdict(tr: dict, res: dict, lossless: bool, m: dict) -> tuple[str, str]:
    # 时长判据（2026-11-04 口径修正，见基准文档 D3）：ffprobe duration 是 gapless
    # 裁剪后的值，本库输出完整帧序列（编码器延迟+填充），durationErrorMs 系统性
    # 偏长属合法差异 —— 只报告不判定；**判据 = 对裁剪后参照的长度差**（下方）。
    limit = 0 if lossless else MP3_MAX_LEN_DIFF
    if abs(res["lengthDiffFrames"]) * res["channels"] > limit:
        return "FAIL", (f"长度差 {res['lengthDiffFrames']} 帧超限"
                        f"（≤{limit // max(res['channels'], 1)} 帧）")
    # 频带判据落地（审查项 A6）：无损链路残差 bit-exact 时频带必为 0/None，
    # 出现显著非零带说明比对链路异常，防御性 FAIL
    if lossless:
        if res["lag"] != LOSSLESS_LAG_REQUIRED:
            return "FAIL", f"无损素材 lag={res['lag']}，对齐异常"
        if m["maxAbsDiff"] > GT_TOLERANCE:
            return "FAIL", f"maxAbsDiff={m['maxAbsDiff']:.3g} 超容差 {GT_TOLERANCE}"
        bad = {k: v for k, v in res["bandDb"].items()
               if v is not None and abs(v) > LOSSLESS_BAND_LIMIT_DB}
        if bad:
            return "FAIL", f"无损但频带能量异常：{bad}"
        return "PASS", "无损：lag=0、长度差 0、残差在容差内、频带无异常"
    # 有损：残差口径的哨兵 None 意为 bit-exact，直接视为一致（审查项 A1：
    # 绝不让"噪声底不可测"退化成 -993 dB 的阈值去冤枉正常残差）
    if m["bitExact"]:
        return "within-noise", "与主参照逐位相同"
    if res["noiseFloorDb"] is None:
        return "PENDING", "噪声底不可测（参照互比全部逐位相同），需人工复核"
    if m["residualRmsDb"] <= res["noiseFloorDb"] + OUTLIER_MARGIN_DB:
        return "within-noise", (f"残差 {m['residualRmsDb']:.2f} dB ≤ "
                                f"噪声底 {res['noiseFloorDb']:.2f} dB + {OUTLIER_MARGIN_DB}")
    return "OUTLIER", (f"残差 {m['residualRmsDb']:.2f} dB 显著高于噪声底 "
                       f"{res['noiseFloorDb']:.2f} dB"
                       + (f"，最差频带 {res['worstBand']}" if res.get("worstBand") else ""))


def _resource_probe_meta() -> tuple[str, dict]:
    """D6（资源占用）的覆盖度：由独立设施 `resource_probe.py` 的产物决定。

    **不复制数字**（唯一真相来源在 `eval_work/reports/`），只标注"有没有量过"与出处：
    - 无产物 → `notMeasured`；
    - 有产物 → `partial`：数字落在独立报告里，且现有采样素材偏短（Windows 进程 CPU 时间粒度
      约 15.6 ms，短素材已被标 `lowResolution`），因此不并入本报告，也不写成 `measured`。
    """
    rel = RESOURCE_PROBE_JSON.relative_to(REPO).as_posix()
    if not RESOURCE_PROBE_JSON.exists():
        return "notMeasured", {"report": rel, "present": False}
    try:
        data = json.loads(RESOURCE_PROBE_JSON.read_text(encoding="utf-8"))
    except Exception as e:                                     # noqa: BLE001
        return "notMeasured", {"report": rel, "error": f"{type(e).__name__}: {e}"}
    rows = data.get("results") or []
    meta = data.get("meta") or {}
    info = {
        "report": rel,
        "present": bool(rows),
        "date": meta.get("date"),
        "modes": meta.get("modes"),
        "files": len(meta.get("files") or []),
        "rows": len(rows),
        "lowResolution": any(bool(r.get("lowResolution")) for r in rows),
    }
    return ("partial" if rows else "notMeasured"), info


def cmd_analyze(only: str | None) -> None:
    data = _load_manifest()
    toolchain = _toolchain_meta()
    all_tracks = data["tracks"]
    results = []
    for tr in _iter_tracks(data, only):
        print(f"  分析 {tr['name']} ...")
        try:
            results.append(_analyze_one(tr))
        except Exception as e:                                 # noqa: BLE001
            results.append({"name": tr["name"], "file": tr["file"],
                            "verdict": "FAIL", "verdictReason": f"{type(e).__name__}: {e}"})
        r = results[-1]
        stale = "（陈旧导出）" if r.get("oursStale") else ""
        print(f"    → {r.get('verdict')}（{r.get('verdictReason', '')}）{stale}")

    # summary 分两个口径（审查项 B3）：verdict 总计 + 按格式细分
    by_verdict: dict[str, int] = {}
    by_format: dict[str, dict[str, int]] = {}
    for r in results:
        by_verdict[r["verdict"]] = by_verdict.get(r["verdict"], 0) + 1
        ext = next((t["ext"] for t in all_tracks if t["name"] == r["name"]), "?")
        by_format.setdefault(ext, {})
        by_format[ext][r["verdict"]] = by_format[ext].get(r["verdict"], 0) + 1

    partial = bool(only) and len(results) < len(all_tracks)
    res_cov, res_info = _resource_probe_meta()
    # speed 的覆盖度必须看**实际有多少条带可用 perf 结果**：
    #   ① 只跑过 `perf --only` 时 `meta.speedMeasured` 也会被写上 —— 直接当 measured
    #      会把子集说成全量；
    #   ② 即使跑满全量，只要有一条是 `confidence`（低置信/无效），这个维度也只能算
    #      partial —— 口径本身给不出可引用数字时，标 measured 是在骗读者。
    perf_ours = [t["perf"]["ours"] for t in all_tracks if (t.get("perf") or {}).get("ours")]
    usable = [e for e in perf_ours if e.get("realtimeX") is not None]
    if not perf_ours:
        speed_cov = "notMeasured"
    elif len(perf_ours) < len(all_tracks) or not usable \
            or any(e.get("confidence") for e in usable):
        speed_cov = "partial"
    else:
        speed_cov = "measured"
    report = {
        "meta": {
            "generatedAt": datetime.datetime.now().isoformat(timespec="seconds"),
            # 工具链双轨：declared* 供判定、actual* 供复现（语义见 _toolchain_meta）。
            # 旧字段 `sdk`/`buildProfile` 已拆掉 —— 它们把"声明下限"写成了"实测档位"。
            **toolchain,
            "python": platform.python_version(),
            "ffmpeg": data.get("meta", {}).get("ffmpeg"),
            "sndfile": data.get("meta", {}).get("sndfile", "unknown"),
            "numpy": np.__version__,
            "platform": platform.platform(),
            "pcmFormat": "f32le-interleaved",
            "constants": {
                "GT_TOLERANCE": GT_TOLERANCE,
                "MP3_MAX_LEN_DIFF": MP3_MAX_LEN_DIFF,
                "OUTLIER_MARGIN_DB": OUTLIER_MARGIN_DB,
                "SLIDE_K": SLIDE_K,
                "SLIDE_LSB_FLOOR": SLIDE_LSB_FLOOR,
                "SLIDE_WIN": SLIDE_WIN,
                "SLIDE_HOP": SLIDE_HOP,
                "BAND_EDGES_HZ": BAND_EDGES_HZ,
                "LAG_MAX": LAG_MAX,
                "LOSSLESS_BAND_LIMIT_DB": LOSSLESS_BAND_LIMIT_DB,
            },
            "spec": "docs/music-quality-benchmark.md",
            # 覆盖度（审查项 B5/B6）：summary 全 PASS 不代表六维度全绿。
            # speed 由 `music_eval.py perf` 是否跑过决定；resource 由独立设施产物决定；
            # robustness 需要 D5 的真实素材变体，尚未实现。
            "coverage": {
                "accuracy": "measured",
                "fidelity": "measured",
                "compatibility": "partial",   # AudioInfo 字段比对未落地（notMeasured）
                "speed": speed_cov,
                "robustness": "notImplemented",
                "resource": res_cov,
            },
            # D6 的出处（数字不复制，见 docs 的 D6 与"唯一真相来源"约定）
            "resourceProbe": res_info,
            "partial": partial,
            "total": len(all_tracks),
            "evaluated": len(results),
        },
        "summary": {"byVerdict": by_verdict, "byFormat": by_format},
        "tracks": results,
    }
    REPORTS_MUSIC.mkdir(parents=True, exist_ok=True)
    stem = "music_eval.partial" if partial else "music_eval"
    jpath = REPORTS_MUSIC / f"{stem}.json"
    jpath.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
    _write_md(report, REPORTS_MUSIC / f"{stem}.md")
    scope = f"（partial：{len(results)}/{len(all_tracks)}）" if partial else ""
    print(f"analyze 完成：{by_verdict} → {jpath}{scope}")


def _write_md(report: dict, path: Path) -> None:
    meta, summary = report["meta"], report["summary"]
    cov = meta.get("coverage", {})
    cov_txt = "、".join(f"{k}={v}" for k, v in cov.items())
    # 覆盖度提示**按实际值生成**：原先这里是硬编码的"speed/resource/robustness 未采集"，
    # 跑过 `perf`（speed=measured）之后仍会这么写 —— 那是让文档与数据打架的写法。
    missing = [k for k, v in cov.items() if v not in ("measured", "partial")]
    cov_hint = ("（" + "、".join(f"{k}={cov[k]}" for k in missing) + " 未采集，见 meta.coverage）"
                if missing else "（六维度均已采集或已标注口径，见 meta.coverage）")
    lines = [
        "# musics 全曲评估摘要（自动生成）",
        "",
        f"- 生成时间：{meta['generatedAt']}",
        f"- 声明下限 SDK：{meta.get('declaredMinSdk')}（门槛判定口径，**不是**本次实测的工具链）"
        f"　声明档位：`{meta.get('declaredBuildProfile')}`",
        f"- 实测工具链：{meta.get('actualToolchain')}"
        f"（`{meta.get('actualToolchainPath')}`）　Python：{meta.get('python')}",
        f"- 依据：`docs/music-quality-benchmark.md`；ffmpeg：{meta.get('ffmpeg', '?')}",
        f"- 范围：{'partial（%s/%s 条）' % (meta.get('evaluated'), meta.get('total')) if meta.get('partial') else '全量'}",
        f"- 维度覆盖：{cov_txt}{cov_hint}",
        f"- 汇总：byVerdict={json.dumps(summary.get('byVerdict', {}), ensure_ascii=False)}　"
        f"byFormat={json.dumps(summary.get('byFormat', {}), ensure_ascii=False)}",
        "",
        "| 曲目 | 格式 | 时长(s) | lag | 长度差(帧) | 残差 dB | 噪声底 dB | 最差频带 | 倍速 本库/ffmpeg | verdict | 备注 |",
        "|---|---|---|---|---|---|---|---|---|---|---|",
    ]
    for t in report["tracks"]:
        m = (t.get("oursVsRefs") or {}).get(t.get("mainRef", ""), {})
        rdb = m.get("residualRmsDb")
        rdb_txt = "bit-exact" if m.get("bitExact") else (f"{rdb:.2f}" if rdb is not None else "-")
        ndb = t.get("noiseFloorDb")
        band = t.get("worstBand")
        band_txt = (f"{band} {t['bandDb'][band]:+.1f} dB") if band and t.get("bandDb") else "-"
        perf = t.get("perf") or {}
        ours_x = (perf.get("ours") or {}).get("realtimeX")
        ff_x = next((perf[t]["realtimeX"] for t in ("fffloat", "ff") if t in perf), None)
        perf_txt = (f"{ours_x if ours_x is not None else '-'} / {ff_x if ff_x is not None else '-'}"
                    if perf else "-")
        notes = [t.get("verdictReason", "")]
        if t.get("oursStale"):
            notes.append("⚠陈旧导出")
        # 倍速低置信/无效必须与数字同框出现：否则表格里的"倍速"会被当成结论引用。
        perf_conf = (perf.get("ours") or {}).get("confidence")
        if perf_conf:
            notes.append("⚠倍速" + ("低置信" if str(perf_conf).startswith("low") else "不可用"))
        if t.get("refsDropped"):
            notes.append(f"参照失效:{','.join(t['refsDropped'])}")
        if t.get("noiseFloorNote"):
            notes.append("⚠" + t["noiseFloorNote"])
        lines.append(
            f"| {t['name']} | {t.get('codec', '?')} | {t.get('durationProbe', '-')} "
            f"| {t.get('lag', '-')} | {t.get('lengthDiffFrames', '-')} | {rdb_txt} "
            f"| {ndb if ndb is not None else '-'} | {band_txt} | {perf_txt} "
            f"| **{t['verdict']}** | {'；'.join(n for n in notes if n)} |")
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


# ---------------------------------------------------------------------------
# 入口
# ---------------------------------------------------------------------------


def main() -> None:
    ap = argparse.ArgumentParser(description=(__doc__ or "musics 全曲评估").splitlines()[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("scan", help="扫描 musics/ → manifest + 导出清单")
    p_refs = sub.add_parser("refs", help="参照解码 + 元数据")
    p_refs.add_argument("--only", help="只处理文件名含该关键字的素材")
    p_refs.add_argument("--no-sndfile", action="store_true", help="跳过 libsndfile 参照")
    p_ana = sub.add_parser("analyze", help="对齐 + 指标 + verdict + 报告")
    p_ana.add_argument("--only", help="只处理文件名含该关键字的素材（partial 报告另存，不覆盖全量）")
    p_all = sub.add_parser("all", help="scan → refs → analyze（导出仍需手工执行）")
    p_all.add_argument("--only", help="只处理文件名含该关键字的素材（dump.list 同步收缩）")
    p_all.add_argument("--no-sndfile", action="store_true", help="跳过 libsndfile 参照")
    p_perf = sub.add_parser("perf", help="解码性能对比（本库扣基线计时 vs ffmpeg/libsndfile）")
    p_perf.add_argument("--only", help="只处理文件名含该关键字的素材")
    p_perf.add_argument("--repeats", type=int, default=3, help="参照侧计时重复次数（默认 3）")
    p_perf.add_argument("--no-sndfile", action="store_true", help="跳过 libsndfile 参照计时")
    args = ap.parse_args()

    if args.cmd == "scan":
        cmd_scan()
    elif args.cmd == "refs":
        cmd_refs(args.only, use_sndfile=not args.no_sndfile)
    elif args.cmd == "perf":
        cmd_perf(args.only, args.repeats, use_sndfile=not args.no_sndfile)
    elif args.cmd == "analyze":
        cmd_analyze(args.only)
    elif args.cmd == "all":
        cmd_scan(args.only)
        cmd_refs(args.only, use_sndfile=not args.no_sndfile)
        # 陈旧/缺失导出预警（审查项 D1）：all 不执行导出，别拿上一轮 PCM 静默比对新参照
        missing = [tr["name"] for tr in _iter_tracks(_load_manifest(), args.only)
                   if not (OURS_MUSIC / f"{tr['name']}.f32le").exists()]
        if missing:
            print(f"⚠ 有 {len(missing)} 条素材缺本库导出（将记为 PENDING）,"
                  f"例如：{missing[:3]}")
            print("  先跑：cjpm test --filter DiagDumpTest.dumpDecodedPcmForDiagnosis"
                  " --show-all-output")
        cmd_analyze(args.only)


if __name__ == "__main__":
    main()
