$ErrorActionPreference = "Stop"
$root = $PSScriptRoot
$runtimeRoot = $env:LOCALAPPDATA
if ([string]::IsNullOrWhiteSpace($runtimeRoot)) { $runtimeRoot = $env:TEMP }
$runtime = Join-Path $runtimeRoot "trv-runtime"
New-Item -ItemType Directory -Force -Path $runtime | Out-Null
$watchdog = Join-Path $root "watchdog.ps1"
if (-not (Test-Path -LiteralPath $watchdog -PathType Leaf)) {
    throw "Missing $watchdog"
}
$pidFile = Join-Path $runtime "watchdog.pid"
if (Test-Path -LiteralPath $pidFile) {
    $text = ((Get-Content -LiteralPath $pidFile -ErrorAction SilentlyContinue | Select-Object -First 1) + "").Trim()
    $existingId = 0
    if ([int]::TryParse($text, [ref]$existingId) -and $existingId -gt 0) {
        $existing = Get-Process -Id $existingId -ErrorAction SilentlyContinue
        if ($null -ne $existing -and $existing.ProcessName -match '^(powershell|pwsh)$') {
            Write-Host "TR-VISION Rust trv is already running (watchdog PID $existingId)."
            Write-Host "Use stop.cmd first if you want a clean restart."
            exit 0
        }
    }
}
$ps = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$started = Start-Process -FilePath $ps -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden", "-File", "`"$watchdog`"") -WindowStyle Hidden -PassThru
Start-Sleep -Seconds 2
$active = Get-Process -Id $started.Id -ErrorAction SilentlyContinue
if ($null -eq $active) {
    throw "Watchdog started but exited immediately. Check $runtime\watchdog.log"
}
Write-Host "TR-VISION Rust trv started in background (watchdog PID $($started.Id))."
Write-Host "It will push the wallpaper + clock + GPU theme, sync time and keep the LCD awake."
Write-Host "Logs: $runtime\watchdog.log and $runtime\trv-worker.log"
