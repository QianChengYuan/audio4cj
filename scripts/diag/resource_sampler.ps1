<#
.SYNOPSIS
  采样本库测试进程的 CPU 时间与内存峰值，输出一行 JSON。

.DESCRIPTION
  只为 `scripts/diag/resource_probe.py` 服务，不参与构建。

  【为什么采外部进程而不是进程内】
    仓颉是否提供 CPU/内存统计 API 尚未核实（见 docs/music-quality-benchmark.md D6），
    与其引入不确定依赖，不如让被测进程专注解码，由外部读操作系统的计数：
      · CPU 时间   = TotalProcessorTime（内核 + 用户，毫秒）
      · 内存峰值   = PeakWorkingSet64（进程生命周期内的物理内存峰值）
      · 工作集峰值 = 轮询期间观察到的 WorkingSet64 最大值（与上面互为校验）

  【采样窗口】
    进程名匹配到出现即开始记录，退出即结束。间隔默认 50ms：
    `Get-Process` 自身约几毫秒，对被测进程的干扰可忽略，但短素材下可能只拿到
    数个采样点 —— 因此仓颉侧的 stream/readall 模式会在打印后额外停留 250ms，
    专门给这里留窗口（见 diag_resource_probe_test.cj 的注释）。

  【已知误差】
    退出发生在两次轮询之间，最后一段 CPU 时间会漏计（≤ IntervalMs），
    故 CPU 占用率是**偏保守**的下界；报告里会注明。

.PARAMETER Name
  被测进程名（不含 .exe）。默认 audio4cj.test。

.PARAMETER IntervalMs
  采样间隔（毫秒）。

.PARAMETER WaitTimeoutSec
  等待被测进程出现的超时（秒）—— cjpm test 的项目检查可能要几秒。
#>
param(
    [string]$Name = "audio4cj.test",
    [int]$IntervalMs = 50,
    [int]$WaitTimeoutSec = 120
)

$ErrorActionPreference = "Stop"

$deadline = (Get-Date).AddSeconds($WaitTimeoutSec)
$seen = $false
$samples = 0
$cpuStart = 0.0
$cpuLast = 0.0
$wallStart = $null
$wallLast = $null
$wsMax = 0L
$peak = 0L

while ($true) {
    $p = Get-Process -Name $Name -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $p) {
        if (-not $seen) {
            $seen = $true
            $cpuStart = $p.TotalProcessorTime.TotalMilliseconds
            $wallStart = Get-Date
        }
        $samples++
        $cpuLast = $p.TotalProcessorTime.TotalMilliseconds
        $wallLast = Get-Date
        if ($p.WorkingSet64 -gt $wsMax) { $wsMax = $p.WorkingSet64 }
        if ($p.PeakWorkingSet64 -gt $peak) { $peak = $p.PeakWorkingSet64 }
    }
    elseif ($seen) {
        # 进程已退出：最后读到的就是终值（漏计 ≤ IntervalMs）
        break
    }
    elseif ((Get-Date) -gt $deadline) {
        break
    }
    Start-Sleep -Milliseconds $IntervalMs
}

$cpuMs = 0.0
$wallMs = 0.0
$cpuPercent = $null
if ($seen -and ($null -ne $wallStart) -and ($null -ne $wallLast)) {
    $cpuMs = [math]::Round($cpuLast - $cpuStart, 1)
    $wallMs = [math]::Round(($wallLast - $wallStart).TotalMilliseconds, 0)
    if ($wallMs -gt 0) {
        $cpuPercent = [math]::Round($cpuMs / $wallMs * 100.0, 2)
    }
}

[pscustomobject]@{
    # 单核百分比：100 = 占满一个逻辑核；多核机器上不会被归一化到总容量
    process          = $Name
    found            = $seen
    samples          = $samples
    cpuMs            = $cpuMs
    wallMs           = $wallMs
    cpuPercent       = $cpuPercent
    workingSetMaxMB  = [math]::Round($wsMax / 1MB, 1)
    peakWorkingSetMB = [math]::Round($peak / 1MB, 1)
} | ConvertTo-Json -Compress
