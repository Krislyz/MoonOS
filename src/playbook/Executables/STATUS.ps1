# A small always-on-top window that shows what MoonOS is doing right now, so a long step never looks stuck.
# AME Wizard itself only shows one status line per step; this window shows the lines the scripts print, as they
# print them, and how long ago the last one came.
#
#   -Launch   (first playbook action) copies this script to C:\Windows\MoonOS and starts the window from there, so
#             nothing keeps AME Wizard's working folder open. Returns at once.
#   -Done     (last playbook action) tells the window to close.
#   -Watch    set by -Launch: AME Wizard's working folder. The window also closes when that folder is gone, which
#             covers a cancelled run.
#   -Demo     shows the window for a few seconds with sample lines. For looking at it; reads no log.
#   -Dir      another folder than C:\Windows\MoonOS for the logs and the marker. For tests.
#
# The window reads two files and changes nothing: C:\Windows\MoonOS\precheck.log (PRECHECK.ps1) and
# C:\Windows\MoonOS\install.log (the transcript USERENV.ps1 starts in every other script).

param([switch]$Launch, [switch]$Done, [string]$Watch, [switch]$Demo, [string]$Dir = 'C:\Windows\MoonOS')

$marker = Join-Path $dir 'status.done'

if ($Done) { try { New-Item -ItemType Directory -Force -Path $dir | Out-Null; Set-Content -LiteralPath $marker -Value (Get-Date -Format o) } catch {}; exit 0 }
if ($Launch) {
    try {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        Remove-Item -LiteralPath $marker -Force -ErrorAction SilentlyContinue
        $copy = Join-Path $dir 'STATUS.ps1'
        Copy-Item -LiteralPath $PSCommandPath -Destination $copy -Force
        $here = Split-Path -Parent $PSCommandPath
        Start-Process -FilePath powershell.exe -WorkingDirectory $env:SystemRoot -WindowStyle Hidden `
            -ArgumentList "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$copy`" -Watch `"$here`" -Dir `"$dir`""
        Write-Output 'Status window started.'
    } catch { Write-Output "Status window not started: $($_.Exception.Message)" }
    exit 0
}

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()

$navy = [Drawing.Color]::FromArgb(14, 26, 66)
$form = New-Object Windows.Forms.Form
$form.Text = 'MoonOS'
$form.FormBorderStyle = 'FixedToolWindow'
$form.TopMost = $true
$form.ShowInTaskbar = $false
$form.StartPosition = 'Manual'
$form.ClientSize = New-Object Drawing.Size 500, 194
$form.BackColor = $navy
$form.ForeColor = [Drawing.Color]::White
$area = [Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$form.Location = New-Object Drawing.Point ($area.Right - $form.Width - 16), ($area.Bottom - $form.Height - 16)

$head = New-Object Windows.Forms.Label
$head.SetBounds(14, 10, 472, 40)
$head.Font = New-Object Drawing.Font 'Segoe UI', 10.5, ([Drawing.FontStyle]::Bold)
$head.AutoEllipsis = $true
$head.Text = 'MoonOS is starting'

$sub = New-Object Windows.Forms.Label
$sub.SetBounds(14, 52, 472, 32)
$sub.Font = New-Object Drawing.Font 'Segoe UI', 8.5
$sub.ForeColor = [Drawing.Color]::FromArgb(170, 185, 230)

$bar = New-Object Windows.Forms.ProgressBar
$bar.SetBounds(14, 90, 472, 6)
$bar.Style = 'Marquee'
$bar.MarqueeAnimationSpeed = 25

$list = New-Object Windows.Forms.Label
$list.SetBounds(14, 104, 472, 84)
$list.Font = New-Object Drawing.Font 'Consolas', 8.25
$list.ForeColor = [Drawing.Color]::FromArgb(150, 165, 210)
$list.AutoEllipsis = $true
$form.Controls.AddRange(@($head, $sub, $bar, $list))

# One entry per log file: where reading stopped, and the unfinished line carried over to the next read.
# Reading starts at the current end of each file, so lines from an earlier run are not shown.
$logs = foreach ($name in 'precheck.log', 'install.log') {
    $path = Join-Path $dir $name
    @{ Path = $path; Pos = $(if (Test-Path -LiteralPath $path) { (Get-Item -LiteralPath $path).Length } else { 0 }); Rest = ''; Utf16 = $false }
}
$noise  = '^(\*{5,}|Windows PowerShell transcript|Transcript started|Start time:|End time:|Username:|RunAs User:|Configuration Name:|Machine:|Host Application:|Process ID:|PS\w+:|BuildVersion:|CLRVersion:|WSManStackVersion:|SerializationVersion:|Running as )'
$recent = New-Object Collections.Generic.List[string]
$started = Get-Date
$lastLine = Get-Date

function Read-NewLines($log) {
    if (-not (Test-Path -LiteralPath $log.Path)) { return @() }
    try {
        $fs = [IO.File]::Open($log.Path, 'Open', 'Read', 'ReadWrite,Delete')
        try {
            if ($fs.Length -lt $log.Pos) { $log.Pos = 0; $log.Rest = '' }          # the file was replaced
            if ($fs.Length -eq $log.Pos) { return @() }
            if ($fs.Length -ge 2) { $b = New-Object byte[] 2; [void]$fs.Read($b, 0, 2); $log.Utf16 = ($b[0] -eq 0xFF -and $b[1] -eq 0xFE) }
            [void]$fs.Seek($log.Pos, 'Begin')
            $buf = New-Object byte[] ($fs.Length - $log.Pos)
            $n = $fs.Read($buf, 0, $buf.Length); $log.Pos += $n
        } finally { $fs.Close() }
        $enc = if ($log.Utf16) { [Text.Encoding]::Unicode } else { [Text.Encoding]::UTF8 }
        $text = $log.Rest + $enc.GetString($buf, 0, $n)
        $parts = $text -split "`r?`n"
        $log.Rest = $parts[-1]
        if ($parts.Count -lt 2) { return @() }
        return @($parts[0..($parts.Count - 2)])
    } catch { return @() }
}
function Add-Line([string]$line) {
    # Drop the time stamps the scripts put in front, and the transcript's own header lines.
    $line = ($line -replace "^\uFEFF", '' -replace '^\[[\d\- :]+\]\s*(\[\w+\]\s*)?', '' -replace '^=+\s*', '').Trim()
    if (-not $line -or $line -match $noise) { return }
    $recent.Add($line); while ($recent.Count -gt 6) { $recent.RemoveAt(0) }
    $script:lastLine = Get-Date
    $head.Text = $line
    $list.Text = ($recent | Select-Object -First ($recent.Count - 1) | Select-Object -Last 5) -join "`n"
}

$sample = @('Checking this PC and Windows Update', 'Windows Update: nothing left to install.', '======== Telemetry and diagnostic data', 'Installing Winget...',
          'Downloading Microsoft.DesktopAppInstaller_8wekyb3d8bbwe.msixbundle', 'SHA-256 matches the published value.', 'Installing Visual C++ 2015-2022 x64 (1 of 14)')
$tick = 0
$timer = New-Object Windows.Forms.Timer
$timer.Interval = 500
$timer.Add_Tick({
    $script:tick++
    if ($Demo) {
        if ($tick % 2 -eq 0 -and ($tick / 2) -le $sample.Count) { Add-Line $sample[$tick / 2 - 1] }
        if ($tick -gt 24) { $form.Close() }
    } else {
        foreach ($log in $logs) { foreach ($l in (Read-NewLines $log)) { Add-Line $l } }
        $over = (Test-Path -LiteralPath $marker) -or ($Watch -and -not (Test-Path -LiteralPath $Watch)) -or ((Get-Date) - $started).TotalHours -gt 6
        if ($over) { $form.Close() }
    }
    $quiet = [int]((Get-Date) - $lastLine).TotalSeconds
    $ran = (Get-Date) - $started
    $sub.Text = 'Running for {0}:{1:00}.  ' -f [int][math]::Floor($ran.TotalMinutes), $ran.Seconds
    $sub.Text += if ($quiet -lt 10) { 'Working.' } else { ('Still working. Last message {0}:{1:00} ago.' -f [int][math]::Floor($quiet / 60), ($quiet % 60)) + [Environment]::NewLine + 'Downloads and installers print nothing while they run.' }
})
$form.Add_Shown({ $timer.Start() })
[void]$form.ShowDialog()
$timer.Dispose(); $form.Dispose()
