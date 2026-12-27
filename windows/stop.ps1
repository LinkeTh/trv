$ErrorActionPreference = "Stop"
$runtimeRoot = $env:LOCALAPPDATA
if ([string]::IsNullOrWhiteSpace($runtimeRoot)) { $runtimeRoot = $env:TEMP }
if ([string]::IsNullOrWhiteSpace($runtimeRoot)) {
    throw "Neither LOCALAPPDATA nor TEMP is available for runtime files."
}
$runtime = Join-Path $runtimeRoot "trv-runtime"

# Stop the watchdog first, otherwise it would immediately restart the worker.
foreach ($item in @(
    @{ Name = "watchdog"; File = "watchdog.pid" },
    @{ Name = "worker"; File = "keep-awake.pid" }
)) {
    $pidFile = Join-Path $runtime $item.File
    if (-not (Test-Path -LiteralPath $pidFile -PathType Leaf)) {
        Write-Host ("{0} is not running (no PID file)." -f $item.Name)
        continue
    }
    $recorded = ((Get-Content -LiteralPath $pidFile -ReadCount 1 | Select-Object -First 1) + "").Trim()
    $targetPid = 0
    if ([int]::TryParse($recorded, [ref]$targetPid) -and $targetPid -gt 0) {
        $process = Get-Process -Id $targetPid -ErrorAction SilentlyContinue
        if ($null -ne $process -and $process.ProcessName -match '^(pwsh|powershell)$') {
            Stop-Process -Id $targetPid -Force
            Write-Host ("Stopped {0} PID {1}." -f $item.Name, $targetPid)
        }
        else {
            Write-Host ("No matching {0} process for PID {1}; cleaning stale PID file." -f $item.Name, $targetPid)
        }
    }
    Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
}

# The worker's finally block normally stops its persistent trv.exe child, but
# force-terminating PowerShell can skip it. Clean up the tracked metric daemon.
$metricPidFile = Join-Path $runtime "metric-daemon.pid"
if (Test-Path -LiteralPath $metricPidFile -PathType Leaf) {
    $recordedMetric = ((Get-Content -LiteralPath $metricPidFile -ReadCount 1 | Select-Object -First 1) + "").Trim()
    $metricPid = 0
    if ([int]::TryParse($recordedMetric, [ref]$metricPid) -and $metricPid -gt 0) {
        $metricProcess = Get-Process -Id $metricPid -ErrorAction SilentlyContinue
        if ($null -ne $metricProcess -and $metricProcess.ProcessName -eq "trv") {
            Stop-Process -Id $metricPid -Force
            Write-Host ("Stopped metric daemon PID {0}." -f $metricPid)
        }
    }
    Remove-Item -LiteralPath $metricPidFile -Force -ErrorAction SilentlyContinue
}
Write-Host "Keep-awake stopped. The image remains on the LCD until the device sleeps."
