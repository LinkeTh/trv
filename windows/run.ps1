[CmdletBinding()]
param(
    [string]$AdbPath = "",
    [string]$Serial = "HRBDFUN",
    [int]$Port = 22222,
    [int]$WakeIntervalSeconds = 5,
    [double]$MetricIntervalSeconds = 7.0,
    [switch]$StopLegacy,
    [switch]$ResetOverlay,
    [switch]$NoKeepAwake,
    [int]$StartupDelaySeconds = 0,
    [int]$WaitForDeviceSeconds = 0
)

$ErrorActionPreference = "Stop"
$root = $PSScriptRoot
$runtimeRoot = $env:LOCALAPPDATA
if ([string]::IsNullOrWhiteSpace($runtimeRoot)) { $runtimeRoot = $env:TEMP }
if ([string]::IsNullOrWhiteSpace($runtimeRoot)) { throw "Neither LOCALAPPDATA nor TEMP is available for runtime files." }
$runtime = Join-Path $runtimeRoot "trv-runtime"
New-Item -ItemType Directory -Force -Path $runtime | Out-Null
$runLog = Join-Path $runtime "trv-worker.log"
$pidFile = Join-Path $runtime "keep-awake.pid"
$heartbeatFile = Join-Path $runtime "keep-awake.last"
$metricPidFile = Join-Path $runtime "metric-daemon.pid"
$metricOut = Join-Path $runtime "metric-daemon.out.log"
$metricErr = Join-Path $runtime "metric-daemon.err.log"
$gpuStatusFile = Join-Path $runtime "gpu-temp.last"
$script:MetricProcess = $null

function Write-RunLog {
    param([string]$Message)
    try {
        $line = "{0} [{1}] {2}" -f (Get-Date).ToString("yyyy-MM-dd HH:mm:ss"), $PID, $Message
        Add-Content -LiteralPath $runLog -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    }
    catch { }
}

if ([string]::IsNullOrWhiteSpace($AdbPath)) {
    $bundled = Join-Path $root "bin\adb\adb.exe"
    if (Test-Path -LiteralPath $bundled -PathType Leaf) { $AdbPath = $bundled }
    else {
        $legacyBundled = "C:\Program Files (x86)\horiemtech\TR-VISION HOME\ADB\adb.exe"
        if (Test-Path -LiteralPath $legacyBundled -PathType Leaf) { $AdbPath = $legacyBundled }
        else {
            $fromPath = Get-Command adb.exe -ErrorAction SilentlyContinue
            if ($null -eq $fromPath) { throw "adb.exe not found. Pass -AdbPath or add adb to PATH." }
            $AdbPath = $fromPath.Source
        }
    }
}
$AdbPath = (Resolve-Path -LiteralPath $AdbPath).Path
$env:PATH = "$(Split-Path -Parent $AdbPath);$env:PATH"
if (-not (Test-Path -LiteralPath $AdbPath -PathType Leaf)) { throw "adb.exe not found at $AdbPath" }
$trv = Join-Path $root "bin\trv.exe"
$theme = Join-Path $root "themes\test-card.toml"
if (-not (Test-Path -LiteralPath $trv -PathType Leaf)) { throw "Missing $trv" }
if (-not (Test-Path -LiteralPath $theme -PathType Leaf)) { throw "Missing $theme" }
if (-not (Test-Path -LiteralPath (Join-Path $root "assets\wallpaper.png") -PathType Leaf)) { throw "Missing assets\wallpaper.png" }

function Test-AdbDevice {
    $old = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $state = (& $AdbPath -s $Serial get-state 2>$null | Out-String).Trim()
        return ($LASTEXITCODE -eq 0 -and $state -eq "device")
    }
    catch { return $false }
    finally { $ErrorActionPreference = $old }
}

function Stop-MetricDaemon {
    if ($null -ne $script:MetricProcess) {
        try {
            if (-not $script:MetricProcess.HasExited) {
                Stop-Process -Id $script:MetricProcess.Id -Force -ErrorAction SilentlyContinue
            }
        }
        catch { }
        $script:MetricProcess = $null
    }
    if (Test-Path -LiteralPath $metricPidFile) {
        $text = ((Get-Content -LiteralPath $metricPidFile -ErrorAction SilentlyContinue | Select-Object -First 1) + "").Trim()
        $trackedId = 0
        if ([int]::TryParse($text, [ref]$trackedId) -and $trackedId -gt 0) {
            $tracked = Get-Process -Id $trackedId -ErrorAction SilentlyContinue
            if ($null -ne $tracked -and $tracked.ProcessName -eq "trv") {
                try { Stop-Process -Id $trackedId -Force -ErrorAction SilentlyContinue } catch { }
            }
        }
        Remove-Item -LiteralPath $metricPidFile -Force -ErrorAction SilentlyContinue
    }
}

function Start-MetricDaemon {
    Stop-MetricDaemon
    $trvArgs = @(
        "daemon", "--theme", "`"$theme`"", "--host", "127.0.0.1", "--port", "$Port",
        "--interval", $MetricIntervalSeconds.ToString([System.Globalization.CultureInfo]::InvariantCulture),
        "--adb-forward", "--wake", "--recv-timeout-ms", "3000", "--log-level", "info"
    )
    $process = Start-Process -FilePath $trv -ArgumentList $trvArgs -WorkingDirectory $root -WindowStyle Hidden -RedirectStandardOutput $metricOut -RedirectStandardError $metricErr -PassThru
    Set-Content -LiteralPath $metricPidFile -Value $process.Id -Encoding Ascii
    $script:MetricProcess = $process
    Write-RunLog "started persistent metric daemon pid=$($process.Id)"
    return $process
}

function Wait-MetricReady {
    param([System.Diagnostics.Process]$Process, [int]$TimeoutSeconds = 20)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        try { if ($Process.HasExited) { return $false } } catch { return $false }
        $text = Get-Content -LiteralPath $metricOut -Raw -ErrorAction SilentlyContinue
        if ($text -match "cmd3A theme frames sent OK" -and $text -match "metric sources:.*GpuTemp") {
            # At info level cmd15 sends are not logged; allow the first cycle to run.
            Start-Sleep -Milliseconds 1800
            try { if ($Process.HasExited) { return $false } } catch { return $false }
            return $true
        }
        Start-Sleep -Milliseconds 250
    }
    return $false
}

function Update-GpuStatus {
    try {
        $smi = Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue
        if ($null -ne $smi) {
            $raw = (& $smi.Source --query-gpu=temperature.gpu --format=csv,noheader,nounits 2>$null | Select-Object -First 1)
            $celsius = 0.0
            if ($null -ne $raw -and [double]::TryParse(([string]$raw).Trim(), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$celsius)) {
                Set-Content -LiteralPath $gpuStatusFile -Value ("{0} GPU_TEMP_C={1:F2} source=nvidia-smi" -f (Get-Date).ToString("yyyy-MM-dd HH:mm:ss"), $celsius) -Encoding Ascii
                return $celsius
            }
        }
        $tail = Get-Content -LiteralPath $metricOut -Tail 100 -ErrorAction SilentlyContinue
        $hit = $tail | Where-Object { $_ -match "cmd15 values=\{ShowId\(13\): ([0-9.]+)\}" } | Select-Object -Last 1
        if ($hit -and $hit -match "cmd15 values=\{ShowId\(13\): ([0-9.]+)\}") {
            $celsius = [double]$Matches[1]
            Set-Content -LiteralPath $gpuStatusFile -Value ("{0} GPU_TEMP_C={1:F2} source=trv-log" -f (Get-Date).ToString("yyyy-MM-dd HH:mm:ss"), $celsius) -Encoding Ascii
            return $celsius
        }
    }
    catch { }
    return $null
}

function Restart-DisplaySession {
    param([string]$Reason)
    Write-RunLog "RECOVERY start: $Reason"
    Write-Host ((Get-Date).ToString("HH:mm:ss") + " recovery: " + $Reason)
    Stop-MetricDaemon
    $old = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    & $AdbPath start-server 2>$null | Out-Null
    $ErrorActionPreference = $old
    $deadline = (Get-Date).AddSeconds(45)
    while (-not (Test-AdbDevice)) {
        if ((Get-Date) -ge $deadline) {
            Write-RunLog "RECOVERY failed: ADB device $Serial offline for 45s"
            return $false
        }
        Start-Sleep -Seconds 1
    }
    $process = Start-MetricDaemon
    if (-not (Wait-MetricReady -Process $process -TimeoutSeconds 20)) {
        Write-RunLog "RECOVERY failed: metric daemon did not become ready (exited=$($process.HasExited))"
        Stop-MetricDaemon
        return $false
    }
    $gpu = Update-GpuStatus
    Write-RunLog "RECOVERY success: ADB forward + time sync + wallpaper/clock/GPU theme + cmd15 stream restored; GPU=$gpu C"
    return $true
}

Write-RunLog "worker starting root=$root adb=$AdbPath mode=persistent-metrics metricInterval=${MetricIntervalSeconds}s"
if ($StartupDelaySeconds -gt 0) { Start-Sleep -Seconds $StartupDelaySeconds }

$legacy = Get-Process -Name "WFanManager" -ErrorAction SilentlyContinue
if ($null -ne $legacy) {
    if ($StopLegacy) {
        Write-Host "Stopping legacy WFanManager process(es)..."
        try { $legacy | Stop-Process -Force -ErrorAction Stop; Write-RunLog "stopped legacy WFanManager" }
        catch { $message = "Could not stop legacy WFanManager: $($_.Exception.Message)"; Write-RunLog $message; throw $message }
        Start-Sleep -Milliseconds 500
    }
    else { throw "TR-VISION HOME (WFanManager) is still running and owns the device connection." }
}

if ($WaitForDeviceSeconds -gt 0) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    & $AdbPath start-server 2>$null | Out-Null
    $ErrorActionPreference = $old
    $deadline = (Get-Date).AddSeconds($WaitForDeviceSeconds)
    while (-not (Test-AdbDevice)) {
        if ((Get-Date) -ge $deadline) {
            $message = "ADB device $Serial did not become ready within $WaitForDeviceSeconds seconds."
            Write-RunLog $message
            throw $message
        }
        Start-Sleep -Seconds 2
    }
}

if ($ResetOverlay) { Write-RunLog "ResetOverlay ignored: incompatible with multi-widget GPU theme persistence" }

$process = Start-MetricDaemon
if (-not (Wait-MetricReady -Process $process -TimeoutSeconds 20)) {
    Write-RunLog "initial metric daemon failed to become ready; exiting for watchdog retry"
    Stop-MetricDaemon
    throw "trv metric daemon did not become ready"
}
$gpu = Update-GpuStatus
Write-RunLog "initial theme and GPU metric stream ready; GPU=$gpu C"
$old = $ErrorActionPreference
$ErrorActionPreference = "Continue"
& $AdbPath -s $Serial shell am broadcast -a "mmi.turn.on.screen" 2>$null | Out-Null
$ErrorActionPreference = $old

if ($NoKeepAwake) {
    Stop-MetricDaemon
    Write-Host "GPU theme pushed once; persistent metrics stopped."
    exit 0
}

Set-Content -LiteralPath $pidFile -Value $PID -Encoding Ascii
Write-RunLog "worker ready pid=$PID; persistent trv pid=$($process.Id); supervisor probe=${WakeIntervalSeconds}s"
Write-Host "GPU temperature stream is live. trv daemon PID=$($process.Id); supervisor PID=$PID"

$wakeFrame = [byte[]]@(0xAA, 0xF5, 0x00, 0x03, 0x00, 0x24, 0x01, 0x00)
$beat = 0
$failures = 0
$lastRecovery = [datetime]::MinValue
$lastDevicePid = ""
$lastLoggedCelsius = -999.0
try {
    while ($true) {
        $beat++
        $sleepAfterBeat = $true
        try {
            $ErrorActionPreference = "Continue"
            $childAlive = $false
            if ($null -ne $script:MetricProcess) { try { $childAlive = -not $script:MetricProcess.HasExited } catch { $childAlive = $false } }
            if (-not $childAlive) {
                Write-RunLog "metric daemon is not running; restarting display session"
                $lastRecovery = Get-Date
                if (Restart-DisplaySession "metric-daemon-exited") { $failures = 0; $lastDevicePid = ""; $sleepAfterBeat = $false }
                if ($sleepAfterBeat) { Start-Sleep -Seconds 2 }
                continue
            }

            $ok = $false
            $reply = ""
            $errorText = ""
            $tcp = $null
            try {
                $tcp = New-Object System.Net.Sockets.TcpClient
                $connect = $tcp.BeginConnect("127.0.0.1", $Port, $null, $null)
                if (-not $connect.AsyncWaitHandle.WaitOne(1500)) { throw "connect timeout" }
                $tcp.EndConnect($connect)
                $tcp.NoDelay = $true
                $stream = $tcp.GetStream()
                $stream.ReadTimeout = 500
                $stream.WriteTimeout = 1000
                $stream.Write($wakeFrame, 0, $wakeFrame.Length)
                $stream.Flush()
                $buffer = New-Object byte[] 64
                try { $count = $stream.Read($buffer, 0, $buffer.Length); if ($count -gt 0) { $reply = [BitConverter]::ToString($buffer, 0, $count) } } catch { }
                $ok = $true
            }
            catch { $errorText = $_.Exception.Message }
            finally { if ($null -ne $tcp) { try { $tcp.Close() } catch { } } }

            $stamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
            if ($ok) {
                if ($failures -gt 0) { Write-RunLog "link probe recovered beat=$beat after $failures failure(s)" }
                Set-Content -LiteralPath $heartbeatFile -Value "$stamp OK beat=$beat reply=$reply" -Encoding Ascii
                $failures = 0
                $gpu = Update-GpuStatus
                if ($null -ne $gpu -and [math]::Abs($gpu - $lastLoggedCelsius) -ge 1.0) {
                    Write-RunLog ("GPU temperature now {0:F2} C (cmd15 ShowId(13)=0D)" -f $gpu)
                    $lastLoggedCelsius = $gpu
                }
                if (($beat % 6) -eq 0) {
                    try {
                        $pidOut = (& $AdbPath -s $Serial shell pidof com.hr.cpuinfoshow 2>$null | Out-String).Trim()
                        if ($pidOut -match '^\d+$') {
                            if ([string]::IsNullOrEmpty($lastDevicePid)) { $lastDevicePid = $pidOut }
                            elseif ($pidOut -ne $lastDevicePid) {
                                Write-RunLog "device UI restarted pid $lastDevicePid -> $pidOut; rebuilding theme and metrics"
                                $lastRecovery = Get-Date
                                if (Restart-DisplaySession "device-ui-restarted pid=$pidOut") { $lastDevicePid = $pidOut; $sleepAfterBeat = $false }
                            }
                        }
                    }
                    catch { Write-RunLog ("device pid check error: " + $_.Exception.Message) }
                }
            }
            else {
                $failures++
                Set-Content -LiteralPath $heartbeatFile -Value "$stamp FAILED beat=$beat" -Encoding Ascii
                if ([string]::IsNullOrWhiteSpace($errorText)) { $errorText = "no reply from forwarded device port" }
                Write-RunLog "link probe failed beat=$beat failures=$failures error=$errorText"
                $cooldown = ((Get-Date) - $lastRecovery).TotalSeconds
                if ($failures -ge 2 -and $cooldown -ge 20) {
                    $lastRecovery = Get-Date
                    if (Restart-DisplaySession "link probe failed ($errorText)") { $failures = 0; $lastDevicePid = ""; $sleepAfterBeat = $false }
                }
            }
        }
        catch {
            $failures++
            Write-RunLog ("supervisor iteration error: " + $_.Exception.Message)
            try { Set-Content -LiteralPath $heartbeatFile -Value ("{0} FAILED beat={1}" -f (Get-Date).ToString("yyyy-MM-dd HH:mm:ss"), $beat) -Encoding Ascii } catch { }
        }
        if ($sleepAfterBeat) { Start-Sleep -Seconds $WakeIntervalSeconds }
    }
}
finally {
    Write-RunLog "worker exiting pid=$PID; stopping metric daemon"
    Stop-MetricDaemon
    try {
        if (Test-Path -LiteralPath $pidFile) {
            $recorded = (Get-Content -LiteralPath $pidFile -ErrorAction SilentlyContinue | Select-Object -First 1)
            if ($recorded -eq "$PID") { Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue }
        }
    }
    catch { }
}
