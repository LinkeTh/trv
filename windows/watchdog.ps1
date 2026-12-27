[CmdletBinding()]
param(
    [int]$CheckIntervalSeconds = 10,
    [int]$StaleAfterSeconds = 120
)

$ErrorActionPreference = "Continue"
$root = $PSScriptRoot
$runtimeRoot = $env:LOCALAPPDATA
if ([string]::IsNullOrWhiteSpace($runtimeRoot)) { $runtimeRoot = $env:TEMP }
$runtime = Join-Path $runtimeRoot "trv-runtime"
New-Item -ItemType Directory -Force -Path $runtime | Out-Null
$watchdogPidFile = Join-Path $runtime "watchdog.pid"
$watchdogLog = Join-Path $runtime "watchdog.log"
$workerPidFile = Join-Path $runtime "keep-awake.pid"
$heartbeatFile = Join-Path $runtime "keep-awake.last"

function Write-WatchdogLog {
    param([string]$Message)
    try {
        $line = "{0} [{1}] {2}" -f (Get-Date).ToString("yyyy-MM-dd HH:mm:ss"), $PID, $Message
        Add-Content -LiteralPath $watchdogLog -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    }
    catch { }
}

function Stop-TrackedMetricDaemon {
    $metricPidFile = Join-Path $runtime "metric-daemon.pid"
    if (-not (Test-Path -LiteralPath $metricPidFile)) { return }
    $metricText = ((Get-Content -LiteralPath $metricPidFile -ErrorAction SilentlyContinue | Select-Object -First 1) + "").Trim()
    $metricId = 0
    if ([int]::TryParse($metricText, [ref]$metricId) -and $metricId -gt 0) {
        $metricProcess = Get-Process -Id $metricId -ErrorAction SilentlyContinue
        if ($null -ne $metricProcess -and $metricProcess.ProcessName -eq "trv") {
            try {
                Stop-Process -Id $metricId -Force -ErrorAction SilentlyContinue
                Write-WatchdogLog "stopped orphan metric daemon pid=$metricId"
            }
            catch { }
        }
    }
    Remove-Item -LiteralPath $metricPidFile -Force -ErrorAction SilentlyContinue
}

# Single instance per user.
if (Test-Path -LiteralPath $watchdogPidFile) {
    $previous = 0
    [void][int]::TryParse(((Get-Content -LiteralPath $watchdogPidFile -ErrorAction SilentlyContinue | Select-Object -First 1) + "").Trim(), [ref]$previous)
    if ($previous -gt 0 -and $previous -ne $PID) {
        $prior = Get-Process -Id $previous -ErrorAction SilentlyContinue
        if ($null -ne $prior -and $prior.ProcessName -match '^(powershell|pwsh)$') {
            Write-WatchdogLog "another watchdog is already running pid=$previous; exiting pid=$PID"
            exit 0
        }
    }
}

try {
    if ((Test-Path -LiteralPath $watchdogLog) -and ((Get-Item -LiteralPath $watchdogLog).Length -gt 2MB)) {
        Move-Item -LiteralPath $watchdogLog -Destination ($watchdogLog + ".old") -Force -ErrorAction SilentlyContinue
    }
}
catch { }

Set-Content -LiteralPath $watchdogPidFile -Value $PID -Encoding Ascii
Write-WatchdogLog "watchdog started root=$root check=${CheckIntervalSeconds}s stale=${StaleAfterSeconds}s"

$worker = $null
$lastSpawnTime = [datetime]::MinValue
try {
    while ($true) {
        try {
            $workerId = 0
            $storedWorkerPid = ((Get-Content -LiteralPath $workerPidFile -ErrorAction SilentlyContinue | Select-Object -First 1) + "").Trim()
            if ($storedWorkerPid -match '^\d+$') { $workerId = [int]$storedWorkerPid }
            $externalWorker = $null
            if ($workerId -gt 0 -and $workerId -ne $PID) {
                $externalWorker = Get-Process -Id $workerId -ErrorAction SilentlyContinue
                if ($null -ne $externalWorker -and $externalWorker.ProcessName -notmatch '^(powershell|pwsh)$') {
                    $externalWorker = $null
                }
            }

            $childAlive = $false
            if ($null -ne $worker) {
                try { $childAlive = -not $worker.HasExited } catch { $childAlive = $false }
            }
            $externalAlive = ($null -ne $externalWorker)

            $heartbeatAge = 999999.0
            $heartbeatText = Get-Content -LiteralPath $heartbeatFile -Raw -ErrorAction SilentlyContinue
            if ($heartbeatText -match '^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})') {
                try {
                    $heartbeatTime = [datetime]::ParseExact($Matches[1], "yyyy-MM-dd HH:mm:ss", [System.Globalization.CultureInfo]::InvariantCulture)
                    $heartbeatAge = ((Get-Date) - $heartbeatTime).TotalSeconds
                }
                catch { }
            }

            $needsStart = $false
            $reason = ""
            if (-not $childAlive -and -not $externalAlive) {
                $needsStart = $true
                $reason = "worker process is not running"
            }
            elseif ($heartbeatAge -gt $StaleAfterSeconds) {
                # A freshly spawned worker needs time for USB wait, sync and push.
                $startingGrace = $childAlive -and (((Get-Date) - $lastSpawnTime).TotalSeconds -lt ($StaleAfterSeconds + 45))
                if (-not $startingGrace) {
                    $needsStart = $true
                    $reason = "heartbeat is stale (${heartbeatAge}s old)"
                    Write-WatchdogLog "stopping stale worker(s): childPid=$($worker.Id) externalPid=$workerId"
                    if ($childAlive) { try { $worker.Kill() } catch { } }
                    if ($externalAlive) { try { Stop-Process -Id $workerId -Force -ErrorAction SilentlyContinue } catch { } }
                    Stop-TrackedMetricDaemon
                }
            }

            if ($needsStart) {
                if ($childAlive) { try { $worker.Kill() } catch { } }
                Stop-TrackedMetricDaemon
                $workerOut = Join-Path $runtime "worker.out.log"
                $workerErr = Join-Path $runtime "worker.err.log"
                $workerScript = Join-Path $root "run.ps1"
                $arguments = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden", "-File", "`"$workerScript`"", "-StopLegacy", "-WaitForDeviceSeconds", "90")
                $worker = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList $arguments -WorkingDirectory $root -WindowStyle Hidden -RedirectStandardOutput $workerOut -RedirectStandardError $workerErr -PassThru
                $lastSpawnTime = Get-Date
                Write-WatchdogLog "started worker pid=$($worker.Id) reason=[$reason]"
            }
        }
        catch {
            Write-WatchdogLog ("watchdog loop error: " + $_.Exception.Message)
        }
        Start-Sleep -Seconds $CheckIntervalSeconds
    }
}
finally {
    Write-WatchdogLog "watchdog exiting pid=$PID"
    try {
        $recordedWatchdog = ((Get-Content -LiteralPath $watchdogPidFile -ErrorAction SilentlyContinue | Select-Object -First 1) + "").Trim()
        if ($recordedWatchdog -eq "$PID") { Remove-Item -LiteralPath $watchdogPidFile -Force -ErrorAction SilentlyContinue }
    }
    catch { }
}
