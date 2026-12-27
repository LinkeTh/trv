# Windows integration layer: wallpaper + live clock + NVIDIA GPU temperature

This directory adds a **Windows compatibility and self-healing wrapper** around upstream
[LinkeTh/trv](https://github.com/LinkeTh/trv). The upstream Rust source is unchanged; `trv.exe`
is still built from the Cargo project at the repository root. This layer provides PowerShell
supervision and watchdog scripts, a tested theme configuration, and a safe test image.

Validated on Windows 11 with a `HRBDFUN` TR-VISION HOME LCD (Android 8.1, 480x484) and an NVIDIA
GeForce RTX 5070 Ti: custom wallpaper, live seconds clock, live GPU temperature, continuous
display wakefulness, reconnect after transport loss, and logon auto-start.

## Behavior

- **Background**: a custom 480x484 PNG wallpaper. The verified wallpaper adds dark navy gradients
  at the top and bottom to provide contrast for bright text; other appropriately contrasting
  wallpapers work as well.
- **Top clock**: warm gold `#FFD54A`, 48 px, bold, `HH:mm:ss`, rendered by the display's
  `view_type=03` clock widget and ticking every second.
- **Bottom GPU temperature**: bright mint `#5CFFB0`, 38 px, bold, placed at the very bottom of
  the screen; the NVIDIA reading is rounded to an integer number of degrees Celsius.
- **Seven-second refresh**: the upstream `trv daemon` runs persistently with `--interval 7`,
  reads the sensor through `nvidia-smi`, and continuously sends `cmd15` metric frames. Measured
  intervals between temperature frames received by the display were about 7.3-7.45 seconds
  (the 7-second schedule plus sensor polling and send overhead).
- **Automatic time sync**: at each start, upstream `cmd36` aligns the display clock with the host.
  An observed drift of about 116 seconds was corrected to within 0-1 second.
- **No idle blanking**: metric frames refresh the display's last-contact timestamp, and the outer
  supervisor also sends a `cmd24` keep-awake probe every 5 seconds.

## Files

| File | Purpose |
|---|---|
| `run.ps1` | Supervisor: starts the persistent `trv daemon`, probes TCP every 5 seconds, records GPU temperature, rebuilds the ADB forward and re-pushes the theme after transport loss |
| `watchdog.ps1` | Independent watchdog: checks the supervisor process and heartbeat every 10 seconds, restarts it if it exits or the heartbeat is older than 120 seconds, and cleans up any orphaned metric daemon |
| `start.ps1` / `start.cmd` | Manual background start via the watchdog; idempotent when an instance is already running |
| `stop.ps1` / `stop.cmd` | Stops the watchdog first, then the supervisor and its `trv.exe` child |
| `run.cmd` | Runs `run.ps1` in the foreground to show logs (stop the background instance first) |
| `themes/test-card.toml` | Active theme: image + clock + `gpu_temp` metric (the filename is retained for launcher compatibility) |
| `assets/test-card.png` | Safe 480x484 test card and the only image asset tracked by this repository |

## From clone to running

### 1. Build the upstream Rust program

From the repository root (the parent of this directory):

```powershell
cargo build --release
New-Item -ItemType Directory -Force windows\bin | Out-Null
Copy-Item target\release\trv.exe windows\bin\trv.exe
```

### 2. Prepare ADB

`run.ps1` prefers `windows\bin\adb\adb.exe`. Copy these three files from Android SDK Platform Tools
or from the original TR-VISION HOME installation into that directory:

```text
windows\bin\adb\adb.exe
windows\bin\adb\AdbWinApi.dll
windows\bin\adb\AdbWinUsbApi.dll
```

You can also pass `-AdbPath <path>` at runtime. ADB binaries remain subject to their own license
and are not redistributed by this repository.

### 3. Prepare the wallpaper

Supply your own 480x484 PNG wallpaper and save it as `windows\assets\wallpaper.png`. For readable
gold clock text and mint temperature text, adding darker navy gradients at the top and bottom of
the wallpaper is recommended. The clock/temperature colors and positions can also be adjusted in
the theme.

Without a wallpaper, you can temporarily set `path` in `themes\test-card.toml` to
`assets/test-card.png`, remove the clock and GPU widgets, and display only the test card.

### 4. Deploy

The reference installation uses `C:\Program Files\trv`; runtime data is written to
`%LOCALAPPDATA%\trv-runtime`, so normal users can start and stop the service without administrator
rights. Copy the contents of `windows\` (including your prepared `bin\` and wallpaper) to the
installation directory. Updating scripts or themes in the installation directory requires
administrator rights.

To start automatically after the current user signs in, add a string value named
`TR-VISION-Rust-trv` under `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`:

```text
powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "C:\Program Files\trv\watchdog.ps1"
```

If the legacy TR-VISION HOME still launches through `WFanManager.exe -autostart`, it will claim
the display connection at logon. Disable its auto-start or uninstall the legacy desktop app first.
The `-StopLegacy` switch can terminate only a legacy process running at the same privilege level;
if it is elevated, exit it manually.

## Daily use

The examples below assume the installation directory is `C:\Program Files\trv`:

```powershell
# Start in the background (watchdog + supervisor + persistent metric trv.exe)
& 'C:\Program Files\trv\start.cmd'

# Stop all related processes; this only stops heartbeats/refresh and does not delete the device theme
& 'C:\Program Files\trv\stop.cmd'

# Foreground debugging: run stop.cmd first, then run this; Ctrl+C exits
powershell.exe -NoProfile -ExecutionPolicy Bypass -File 'C:\Program Files\trv\run.ps1' -StopLegacy -WaitForDeviceSeconds 90
```

To change the temperature refresh period, edit the default value of `-MetricIntervalSeconds` in
`run.ps1` (currently `7.0`) or pass it explicitly when invoking the script.
`-WakeIntervalSeconds` controls the outer liveness probe (default 5 seconds).

Runtime files live under `%LOCALAPPDATA%\trv-runtime`:

| File | Contents |
|---|---|
| `watchdog.log` | Watchdog starts, restarts, and metric-daemon cleanup events |
| `trv-worker.log` | Supervisor starts, GPU temperature changes, disconnects, and recoveries |
| `metric-daemon.out.log` / `.err.log` | Raw output from the persistent `trv daemon` |
| `keep-awake.last` / `keep-awake.pid` | Latest `cmd24` probe result and supervisor PID |
| `gpu-temp.last` / `metric-daemon.pid` | Latest sampled NVIDIA temperature and persistent `trv.exe` PID |

## Protocol and firmware compatibility notes

1. **Three widgets in three `0x3A` frames**: `trv` sends a 480x484 `view_type=04` image,
   a `view_type=03` clock, and a `view_type=02` GPU metric, one widget per frame. The first frame
   uses `theme_type=01` to clear and add; later frames use `theme_type=00` to append. Upstream
   inserts a per-frame delay to avoid coalescing multiple frames.
2. **Firmware multi-widget persistence bug**: after the three frames are sent, all widgets render
   together in memory. If the display-side app is immediately force-stopped or restarted, however,
   the firmware may persist only the last widget, leaving a clock on a black background. Normal
   operation therefore never restarts the display UI. Every six probes, the supervisor checks the
   display app PID; if it changed, it re-pushes every widget and restarts the metric stream.
3. **ADB forward is lost after sleep/resume**: after USB re-enumeration the old `tcp:22222`
   forward is cleared. After consecutive probe failures, the supervisor stops the disconnected
   metric child, runs `adb start-server`, waits for the device to return to `device` state, and
   restarts `trv daemon --adb-forward --wake` to sync time, push all three widgets, and resume the
   7-second metric stream.
4. **An offline display needs physical recovery**: when `adb devices` reports `offline`, software
   cannot repair the USB debugging session remotely. Reconnect the cooler's USB data cable or
   power-cycle it; the watchdog will then retry and restore the display automatically.
5. **Separate keep-awake and metric roles**: the persistent `trv daemon` supplies real temperature
   readings, while the outer `cmd24` probe acts as a fast health check. The watchdog monitors that
   outer heartbeat, so a crash of `trv.exe` also causes the whole chain to restart.

## Known limitations

- Validated only on Windows 10/11 with PowerShell 5.1. The system `nvidia-smi.exe` is required for
  the NVIDIA GPU temperature readout.
- Displays whole degrees Celsius only and does not support selecting among multiple GPUs.
  Discrete AMD/Intel GPUs are unverified.
- Temperature readings come from driver polling. A low 7-second rate is intended for persistent
  status display, not precision measurement or over-temperature protection.
- CPU temperature, fan speed, video themes, and the TUI have not been validated end-to-end on
  Windows.
- This repository does not contain third-party ADB binaries, build artifacts, or personal
  wallpapers; scripts or themes report a clear error when a required file is missing.

## License

Upstream `trv` is available under the MIT License; see [LICENSE](../LICENSE) at the repository root.
The Windows integration scripts in this directory are likewise provided under MIT, without warranty.
