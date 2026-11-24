#!/usr/bin/env python3
"""资源占用采样：补上 `docs/music-quality-benchmark.md` D6 里 `notMeasured` 的 CPU / 内存。

【为什么单独立一条，而不是塞进 bench】

    `cjpm bench` 量的是"解码一趟要多久"（CPU 时间口径），回答不了这两个问题：

      1. **播放场景下 CPU 占多少** —— 本库是同步、调用方驱动的，全速解码时占用率恒为
         100%，只有配上 1× 播放节奏，"CPU 时间 / 墙钟"才是使用者真正感知的那个数。
      2. **峰值内存** —— 仓颉侧是否提供进程内统计 API 尚未核实（见
         `src/test/long_run_test.cj` 的诚实说明），所以改为从操作系统读数。

【两侧分工】

    仓颉侧（`src/test/diag_resource_probe_test.cj`）只负责**制造负载**并打印
    `RESPROBE ...` 行（采样率 / 帧数 / 音频时长 / 墙钟）；本脚本负责：
      · 每次只写一条清单，让被测算例只跑一个 (文件, 模式) —— 否则 readAll 的峰值
        会污染 stream 的结论；
      · 启动 `scripts/diag/resource_sampler.ps1` 采 `audio4cj.test` 的
        `TotalProcessorTime` 与 `PeakWorkingSet64`；
      · 汇总成 JSON + Markdown。

【三种模式与它们能回答什么】

    stream   全速流式解码（输出丢弃）—— 流式路径的峰值内存、纯解码 CPU 时间；
    readall  `readAll()` 整段驻留 —— 与 stream 对照，峰值应随文件长度增长；
    pace     1× 节奏消费 —— **CPU 占用率**（= cpuMs / wallMs，单核百分比）。

    只有 pace 的 cpuPercent 有意义：stream/readall 结束前有 250ms 采样停留窗口，
    会把占用率摊薄，报告里标 `cpuPercentValid: false`。

【已知误差】

    · 采样器 50ms 一次，进程退出的最后一段 CPU 会漏计 → cpuPercent 偏保守；
    · `cjpm test` 每次都要做增量检查（数秒），这段时间不计入采样（只采被测进程），
      报告里的 wallMs 也来自采样器，不是整个 `cjpm test` 的墙钟；
    · 需要 PowerShell（Windows 自带 `powershell`，Linux/macOS 需安装 `pwsh`）。

【用法】

    python scripts/diag/resource_probe.py                    # 默认两份仓库内素材
    python scripts/diag/resource_probe.py --file musics/x.flac --modes stream,pace
    python scripts/diag/resource_probe.py --out eval_work/reports/resource_probe
"""

from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
DIAG = REPO / "testdata" / "diag"
LIST = DIAG / "resource.list"
SAMPLER = Path(__file__).resolve().parent / "resource_sampler.ps1"
DEFAULT_OUT = REPO / "eval_work" / "reports" / "resource_probe"
DEFAULT_FILES = [
    "testdata/flac/flac_s16_44100_stereo.flac",
    "testdata/mp3/mp3_mix_128k_20s.mp3",
]
ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
RESPROBE = re.compile(r"RESPROBE\s+kind=(\w+)\s+file=(\S+)\s+(.*)")


def _kv(text: str) -> dict:
    out = {}
    for tok in text.split():
        if "=" in tok:
            k, v = tok.split("=", 1)
            out[k] = v
    return out


def _pwsh_cmd() -> list[str]:
    exe = shutil.which("pwsh") or shutil.which("powershell")
    if not exe:
        raise SystemExit("需要 PowerShell：Windows 用内置 powershell，其它平台请安装 pwsh")
    return [exe, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(SAMPLER)]


def _run_mode(src: Path, mode: str, timeout: float) -> dict:
    """跑一个 (文件, 模式)，返回该次采样结果。"""
    DIAG.mkdir(parents=True, exist_ok=True)
    LIST.write_text(f"{src.as_posix()}|{mode}\n", encoding="utf-8")

    sampler = subprocess.Popen(_pwsh_cmd(), stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, text=True)
    t0 = time.time()
    proc = subprocess.run(
        ["cjpm", "test", "--filter", "DiagResourceProbe.probeResource", "--show-all-output"],
        cwd=str(REPO), capture_output=True, text=True, encoding="utf-8", errors="replace",
    )
    test_sec = round(time.time() - t0, 2)

    try:
        s_out, s_err = sampler.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        sampler.kill()
        s_out, s_err = sampler.communicate()

    text = ANSI.sub("", proc.stdout + proc.stderr)
    probe = None
    for line in text.splitlines():
        m = RESPROBE.search(line)
        if m and m.group(1) == mode:
            probe = {"kind": m.group(1), "file": m.group(2), **_kv(m.group(3))}
            break

    sample = {}
    for line in ANSI.sub("", s_out).splitlines():
        line = line.strip()
        if line.startswith("{"):
            try:
                sample = json.loads(line)
            except json.JSONDecodeError:
                pass

    if probe is None:
        return {"file": src.as_posix(), "mode": mode, "ok": False,
                "testSeconds": test_sec,
                "reason": "没有拿到 RESPROBE 行（清单未生效或用例被跳过）",
                "stderrTail": ANSI.sub("", s_err)[-400:]}

    frames = int(probe.get("frames", 0))
    sr = int(probe.get("sr", 0)) if probe.get("sr") else 0
    audio_ms = int(probe.get("audioMs", 0)) if probe.get("audioMs") else (
        (frames * 1000 // sr) if sr else 0)
    audio_sec = audio_ms / 1000.0 if audio_ms else 0.0

    cpu_ms = float(sample.get("cpuMs", 0.0))
    wall_ms = float(sample.get("wallMs", 0.0))
    result = {
        "file": src.as_posix(),
        "mode": mode,
        "ok": True,
        "frames": frames,
        "sampleRate": sr or None,
        "audioMs": audio_ms,
        "decodeWallUs": int(probe.get("wallUs", 0)),
        "cpuMs": cpu_ms,
        "sampleWallMs": wall_ms,
        "cpuPercent": sample.get("cpuPercent"),
        # 只有 pace 的墙钟 ≈ 音频时长，占用率才有意义
        "cpuPercentValid": mode == "pace",
        # 素材短时（<15 秒）CPU 时间只有十几个系统 tick，且一次 open/首帧初始化的固定
        # 成本会被摊到很短的音频上，占用率系统性偏高
        "lowResolution": audio_ms > 0 and audio_ms < 15000,
        "cpuMsPerAudioSec": (round(cpu_ms / audio_sec, 2) if audio_sec > 0 else None),
        "peakWorkingSetMB": sample.get("peakWorkingSetMB"),
        "workingSetMaxMB": sample.get("workingSetMaxMB"),
        "samplerSamples": sample.get("samples"),
        "testSeconds": test_sec,
    }
    if mode == "readall":
        result["samples"] = int(probe.get("samples", 0))
    if result["cpuPercent"] is None:
        result["cpuPercentValid"] = False
    return result


def _apply_baseline(r: dict, base_ms: float | None) -> None:
    """把进程启动 + 测试框架的 CPU（noop 基线）从该次采样里扣掉。"""
    r["cpuMsNet"] = None
    r["cpuPercentNet"] = None
    r["cpuMsPerAudioSecNet"] = None
    if not r.get("ok") or base_ms is None:
        return
    net = max(0.0, float(r.get("cpuMs") or 0.0) - base_ms)
    r["cpuMsNet"] = round(net, 1)
    wall = float(r.get("sampleWallMs") or 0.0)
    if wall > 0:
        r["cpuPercentNet"] = round(net / wall * 100.0, 2)
    audio = (r.get("audioMs") or 0) / 1000.0
    if audio > 0:
        r["cpuMsPerAudioSecNet"] = round(net / audio, 2)


def _write_md(path: Path, results: list[dict], meta: dict) -> None:
    lines = [
        "# 资源占用采样（CPU / 内存）",
        "",
        f"- 日期：{meta['date']}",
        f"- 采样器：`scripts/diag/resource_sampler.ps1`（间隔 50 ms，读 `PeakWorkingSet64`）",
        f"- CPU 百分点为**单核百分比**（100 = 占满 1 个逻辑核）",
        "- `cpuPercent` 只在 `pace` 模式有效：其它模式结束前有 250 ms 采样停留窗口，会把占用率摊薄",
        "",
        "| 文件 | 模式 | 音频秒 | 解码墙钟 ms | CPU 净 ms | CPU 净占用 % | 峰值内存 MB |",
        "|---|---|---|---|---|---|---|",
    ]
    for r in results:
        if not r.get("ok"):
            lines.append(f"| `{r['file']}` | {r['mode']} | — | — | — | — | 采样失败：{r.get('reason', '')} |")
            continue
        audio_sec = (r.get("audioMs") or 0) / 1000.0
        # 只有 pace 的负载长到超过系统 tick（15.6 ms），其它模式的 CPU 时间是量化噪声
        show_cpu = r.get("mode") == "pace"
        net_ms = r.get("cpuMsNet") if show_cpu else None
        net_pct = r.get("cpuPercentNet")
        cpu_pct = "—" if (not r.get("cpuPercentValid") or net_pct is None) else f"{net_pct:.2f}"
        if cpu_pct != "—" and r.get("lowResolution"):
            cpu_pct += "（低分辨率）"
        lines.append(
            f"| `{r['file']}` | {r['mode']} | {audio_sec:.2f} | "
            f"{r.get('decodeWallUs', 0) / 1000:.2f} | "
            f"{'—' if net_ms is None else f'{net_ms:.1f}'} | {cpu_pct} | "
            f"{r.get('peakWorkingSetMB') if r.get('peakWorkingSetMB') is not None else '—'} |"
        )
    lines += [
        "",
        "## 口径与已知误差",
        "",
        "- `CPU ms` 来自进程 `TotalProcessorTime` 的增量，采样间隔 50 ms，进程退出前最后一段会漏计 → 占用率偏保守。",
        "- `decodeWallUs` 由仓颉侧在**解码循环前后**取时，不含测试框架与进程启动。",
        "- `CPU 净 ms` = 该模式 cpuMs − `noop` 基线（基线扣掉进程启动与测试框架初始化）。",
        "- **非 `pace` 模式不报 CPU**：1 秒素材的解码只值几个 tick，而 Windows 的进程 CPU 时间粒度约 15.6 ms，"
        "量化误差比信号还大。要 CPU 数据就把 `--modes pace` 的负载跑够（见下条）。",
        "- `pace` **只播一遍**（反复重开文件会把 open 成本乘进 CPU 时间）；素材短于 15 秒时标 `低分辨率`。",
        "- 即便扣掉 noop 基线，`pace` 仍含一次 open/首帧缓冲分配的固定成本，素材越短高估越多；"
        "要拿可比的播放占用率，请用 ≥60 秒素材（如 `--file musics/某首歌.mp3`）。",
        "- `峰值内存` 取 `PeakWorkingSet64`（进程生命周期峰值）；`workingSetMax` 是轮询观察值，用于交叉校验。",
        "- `stream` 的峰值内存应与文件长度无关；`readall` 的峰值随文件增长属预期行为。",
    ]
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description="采样本库解码时的 CPU 占用与峰值内存")
    ap.add_argument("--file", action="append", default=None,
                    help="被测素材（可重复）；缺省用 testdata 下两份短素材")
    ap.add_argument("--modes", default="stream,readall,pace",
                    help="逗号分隔：stream / readall / pace")
    ap.add_argument("--timeout", type=float, default=600.0,
                    help="单次采样的总超时（秒），含 cjpm 增量检查")
    ap.add_argument("--out", default=str(DEFAULT_OUT), help="报告输出前缀（写 .json/.md）")
    args = ap.parse_args(argv)

    files = [Path(f) for f in (args.file or DEFAULT_FILES)]
    modes = [m.strip() for m in args.modes.split(",") if m.strip()]
    bad = [m for m in modes if m not in ("stream", "readall", "pace")]
    if bad:
        raise SystemExit(f"未知模式：{bad}")

    # 备份既有清单，结束后还原（清单属于本地诊断状态，不留在仓库里）
    backup = LIST.read_text(encoding="utf-8") if LIST.exists() else None

    meta = {
        "date": time.strftime("%Y-%m-%d"),
        "sampler": "scripts/diag/resource_sampler.ps1",
        "intervalMs": 50,
        "baselineMode": "noop",
        "modes": modes,
        "files": [f.as_posix() for f in files],
        "notes": [
            "cpuPercent 为单核百分比，仅 pace 模式有效",
            "CPU 时间漏计 ≤ 采样间隔（50 ms），占用率偏保守",
            "峰值内存取 PeakWorkingSet64",
        ],
    }

    results: list[dict] = []
    try:
        for f in files:
            if not f.exists():
                results.append({"file": f.as_posix(), "mode": "-", "ok": False,
                                "reason": "源文件不存在"})
                continue

            # 先跑 noop 基线：把进程启动与测试框架初始化的 CPU 从各模式里扣掉
            base = _run_mode(f, "noop", args.timeout)
            base_ms = float(base.get("cpuMs") or 0.0) if base.get("ok") else None
            if base_ms is None:
                print(f"[基线] {f} 失败：{base.get('reason')}（净值为空）", flush=True)
            else:
                print(f"[基线] {f}  noop cpuMs={base_ms:.1f}", flush=True)

            for m in modes:
                print(f"[采样] {f}  mode={m} ...", flush=True)
                results.append(_run_mode(f, m, args.timeout))
                r = results[-1]
                if r.get("ok"):
                    _apply_baseline(r, base_ms)
                    print(f"    frames={r['frames']} cpuMs={r['cpuMs']} "
                          f"netMs={r.get('cpuMsNet')} peakMB={r['peakWorkingSetMB']} "
                          f"cpu%={r.get('cpuPercentNet')}", flush=True)
                else:
                    print(f"    失败：{r.get('reason')}", flush=True)
    finally:
        if backup is None:
            LIST.unlink(missing_ok=True)
        else:
            LIST.write_text(backup, encoding="utf-8")

    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    payload = {"meta": meta, "results": results}
    out.with_suffix(".json").write_text(
        json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
    _write_md(out.with_suffix(".md"), results, meta)
    print(f"\n报告：{out.with_suffix('.json')}\n      {out.with_suffix('.md')}")
    return 0 if all(r.get("ok") or r.get("mode") == "-" for r in results) else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
