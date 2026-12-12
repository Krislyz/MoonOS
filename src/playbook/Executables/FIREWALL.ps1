# Installs simplewall and loads the MoonOS preset. Runs as the signed-in user, elevated.
#
# The preset is deliberately permissive: outbound is open, so games and apps work without prompts. What it does:
#   - blocks inbound connections and shows a prompt for each new one
#   - blocks the Windows telemetry binaries, the Defender cloud service and Store background tasks
#   - turns on simplewall's built-in Microsoft telemetry blocklists
#
# An earlier strict preset (outbound blocked by default) broke every game and launcher, and a rule that listed
# service names blocked every SYSTEM process. Neither is repeated here.

$ErrorActionPreference = 'Stop'
$here  = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here 'USERENV.ps1')
if (Test-Path -LiteralPath (Join-Path $here 'moonos.abort')) { Write-Output 'MoonOS was stopped by PRECHECK.ps1; nothing to do.'; exit 0 }
$setup = Join-Path $here 'simplewall-3.8.7-setup.exe'
$exe   = Join-Path $env:ProgramFiles 'simplewall\simplewall.exe'
$cfg   = Join-Path $env:APPDATA 'Henry++\simplewall'

# SHA-256 of simplewall-3.8.7-setup.exe as published on the henrypp/simplewall v.3.8.7 release
$expected = '1864B3E2830C5FFADEFB01A25D0AEDBA36A9ACBDB8F257A722718B0B1D1AA144'

# The newest release on GitHub is installed, pre-releases included: simplewall itself offers its pre-releases
# to every user as a normal update, so installing the last "stable" one only means an update prompt on day one.
# The installer is not signed; it is checked against the SHA-256 GitHub lists for the release file.
# The bundled installer (3.8.7) is the fallback for when the download fails.
if (-not (Test-Path $exe)) {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        # Assigned first on purpose: Windows PowerShell hands the whole list down a pipeline as one object.
        $releases = Invoke-RestMethod 'https://api.github.com/repos/henrypp/simplewall/releases?per_page=5' -Headers @{ 'User-Agent' = 'MoonOS' }
        $release = $releases | Where-Object { -not $_.draft } | Select-Object -First 1
        $asset = $release.assets | Where-Object { $_.name -like 'simplewall-*-setup.exe' } | Select-Object -First 1
        if (-not $asset -or $asset.digest -notmatch '^sha256:[0-9a-f]{64}$') { throw 'no installer with a SHA-256 in the newest release' }
        $fresh = Join-Path $env:TEMP $asset.name
        & curl.exe -LSs --fail --connect-timeout 15 --retry 3 -o $fresh $asset.browser_download_url
        if ($LASTEXITCODE -ne 0) { throw 'download failed' }
        if (('sha256:' + (Get-FileHash $fresh -Algorithm SHA256).Hash) -ne $asset.digest) { throw 'the download does not match the SHA-256 on GitHub' }
        Write-Output "Installing simplewall $($release.tag_name) from GitHub"
        Start-Process -FilePath $fresh -ArgumentList '/S' -Wait
        Remove-Item -LiteralPath $fresh -Force -ErrorAction SilentlyContinue
    } catch { Write-Output "Newest simplewall from GitHub: $($_.Exception.Message). Using the bundled 3.8.7 instead." }
}
if (-not (Test-Path $exe)) {
    if ((Get-FileHash $setup -Algorithm SHA256).Hash -ne $expected) {
        Write-Output 'simplewall installer does not match the published hash; firewall preset skipped.'
        exit 1
    }
    Start-Process -FilePath $setup -ArgumentList '/S' -Wait
}
if (-not (Test-Path $exe)) {
    Write-Output 'simplewall did not install; firewall preset skipped.'
    exit 2
}

New-Item -ItemType Directory -Force -Path $cfg | Out-Null

# A silent install makes no shortcuts (the installer skips them with /S), and simplewall starts minimized to the
# tray, so without this it looks as if nothing was installed.
try {
    $lnk = (New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\simplewall.lnk'))
    $lnk.TargetPath = $exe; $lnk.WorkingDirectory = Split-Path $exe; $lnk.Save()
} catch { Write-Output "simplewall is installed, but its Start menu shortcut could not be made: $($_.Exception.Message)" }

# An existing rule set belongs to the user. Only a first install gets the preset.
if (-not (Test-Path (Join-Path $cfg 'profile.xml'))) {
    $sys = Join-Path $env:SystemRoot 'System32'
    $telemetry = 'CompatTelRunner.exe', 'DeviceCensus.exe', 'wsqmcons.exe', 'wermgr.exe', 'WerFault.exe',
        'WerFaultSecure.exe', 'smartscreen.exe', 'SIHClient.exe', 'dmclient.exe', 'aitstatic.exe' |
        ForEach-Object { Join-Path $sys $_ }

    $rules = @(
        # only used when the local NCSI listener is installed; harmless otherwise
        '<item name="NCSI listener checks" rule="9.9.9.9:443;149.112.112.112:443;194.242.2.2:443;194.242.2.3:443" comment="Loopback NCSI probe reachability test" protocol="6" version="2" apps="{0}\WindowsPowerShell\v1.0\powershell.exe" is_enabled="true"/>' -f $sys
        '<item name="NTP diagnostics (w32tm)" rule="123" comment="w32tm /stripchart only" protocol="17" apps="{0}\w32tm.exe" is_enabled="true"/>' -f $sys
        '<item name="Block: Windows telemetry binaries" apps="{0}" is_block="true" is_enabled="true"/>' -f ($telemetry -join '|')
        '<item name="Block: Store background tasks" apps="{0}\backgroundTaskHost.exe" is_block="true" is_enabled="true"/>' -f $sys
    )

    # The Defender cloud service lives in a versioned platform folder. The rule goes stale when Defender updates its
    # platform; cloud protection is also off by preference (MAPSReporting 0), so this is a second line, not the only one.
    # The folder also holds entries that are not versions (a "CurrentVersion" link); only version-named ones are sorted.
    $platform = Get-ChildItem (Join-Path $env:ProgramData 'Microsoft\Windows Defender\Platform') -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^\d+(\.\d+){1,3}(-\d+)?$' } |
        Sort-Object { [version]($_.Name -replace '-.*$', '') } -Descending | Select-Object -First 1
    if ($platform -and (Test-Path (Join-Path $platform.FullName 'MpDefenderCoreService.exe'))) {
        $rules += '<item name="Block: Defender cloud service" apps="{0}\MpDefenderCoreService.exe" is_block="true" is_enabled="true"/>' -f $platform.FullName
    }

    $stamp = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $profileXml = @"
<?xml version="1.0" encoding="UTF-8"?>
<root version="6" type="3" timestamp="$stamp">
	<apps>
	</apps>
	<rules_custom>
		$($rules -join "`r`n`t`t")
	</rules_custom>
	<rules_config>
	</rules_config>
</root>
"@
    [IO.File]::WriteAllText((Join-Path $cfg 'profile.xml'), $profileXml, (New-Object Text.UTF8Encoding $false))

    $ini = @'
[simplewall]
IsExcludeInbound=true
IsExcludeStealth=false
WF_State=true
InstallBoottimeFilters=true
UseStealthMode=true
BlockOutboundConnections=false
BlockInboundConnections=true
AllowLoopbackConnections=true
AllowIPv6=true
BlocklistSpyState=2
BlocklistUpdateState=0
BlocklistExtraState=2
IsNotificationsEnabled=true
IsNotificationsSound=true
IsNotificationsFullscreenSilentMode=true
IsLogEnabled=true
IsLogUiEnabled=false
IsStartMinimized=true
IsCertificatesEnabled=true
IsNetworkResolutionsEnabled=false
IsEnableAppMonitor=false
IsKeepUnusedApps=true
IsUdpTrafficEnabled=false
ConfirmAllow=true
IsWUFixEnabled=false
IsNotificationsOnTray=false
'@
    [IO.File]::WriteAllText((Join-Path $cfg 'simplewall.ini'), ($ini -replace "`r?`n", "`r`n"), [Text.Encoding]::ASCII)
    Write-Output 'MoonOS firewall preset written.'
} else {
    Write-Output 'Existing simplewall profile found; preset not written.'
}

# simplewall needs elevation, and Windows skips Run entries that need it, so a plain autostart entry never fires.
# A logon task at the highest run level does.
$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$action    = New-ScheduledTaskAction -Execute $exe -Argument '-minimized'
$trigger   = New-ScheduledTaskTrigger -AtLogOn -User $user
$trigger.Delay = 'PT5S'
$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
$settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero)
Register-ScheduledTask -TaskName 'simplewall' -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null

# Install the filters now so the rules hold from the first boot, before the tray app has ever been opened.
$p = Start-Process -FilePath $exe -ArgumentList '-install', '-silent' -PassThru
if (-not $p.WaitForExit(60000)) { $p.Kill() }
Write-Output 'simplewall installed; filters enabled; starts at logon.'
exit 0
