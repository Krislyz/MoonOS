# Downloads and silently installs the browser picked in the wizard. Runs as the signed-in user, elevated.
#
# winget installs the browser when it is available: current version, installer checked against the hash in
# Microsoft's package list. Without winget, or when it fails, the direct download is used instead; that installer
# is checked before it runs: Authenticode publisher where the vendor signs, otherwise the SHA-256 the project
# publishes with the release.
#
# This runs BEFORE Apply-MoonOS.ps1 on purpose. If the download or install fails, "KeepEdge" is added to
# moonos.args, so Edge is not removed and the PC is not left without a browser.
#
#   -VerifyOnly   download and check the installer, then stop. Installs nothing.

param(
    [Parameter(Mandatory)][ValidateSet('LibreWolf', 'Waterfox', 'Firefox', 'Brave', 'Chromium', 'Opera')][string]$Browser,
    [switch]$VerifyOnly
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here 'USERENV.ps1')
if (Test-Path -LiteralPath (Join-Path $here 'moonos.abort')) { Write-Output 'MoonOS was stopped by PRECHECK.ps1; nothing to do.'; exit 0 }
. (Join-Path $here 'WINGET.ps1')
$tmp  = Join-Path $env:TEMP ("moonos-browser-" + [guid]::NewGuid())
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
$ua   = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)'

function Get-File([string]$Url, [string]$Name) {
    $path = Join-Path $tmp $Name
    & curl.exe -LSs --fail --connect-timeout 15 --retry 4 --retry-delay 2 -A $ua $Url -o $path
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path $path)) { throw "Download failed: $Url" }
    return $path
}
function Assert-Publisher([string]$File, [string]$Publisher) {
    $sig = Get-AuthenticodeSignature -FilePath $File
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch $Publisher) {
        throw "Signature check failed for $(Split-Path $File -Leaf): status $($sig.Status), signer '$($sig.SignerCertificate.Subject)'"
    }
    Write-Output "Signed by: $($sig.SignerCertificate.GetNameInfo('SimpleName', $false))"
}
function Assert-Hash([string]$File, [string]$Sha256) {
    $actual = (Get-FileHash -Path $File -Algorithm SHA256).Hash
    if (-not $Sha256 -or $actual -ne $Sha256.Trim().ToUpper()) { throw "SHA-256 mismatch for $(Split-Path $File -Leaf)" }
    Write-Output 'SHA-256 matches the published value.'
}
function Install([string]$File, [string]$Arguments, [int]$Minutes = 15) {
    $p = Start-Process -FilePath $File -ArgumentList $Arguments -PassThru -WindowStyle Hidden
    if (-not $p.WaitForExit($Minutes * 60000)) { $p.Kill(); throw "Installer did not finish within $Minutes minutes." }
}
function Assert-Installed([string[]]$Candidates) {
    $found = $Candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $found) { throw "$Browser did not install (looked for $($Candidates -join ', '))." }
    Write-Output "Installed: $found"
}
$github = @{ 'User-Agent' = 'MoonOS' }

function Set-BravePolicy {
    # Debloat by policy, written before Brave is installed so the features are off from the very first launch.
    $pol = 'HKLM:\SOFTWARE\Policies\BraveSoftware\Brave'
    New-Item -Path $pol -Force | Out-Null
    $off = @{
        BraveRewardsDisabled = 1; BraveWalletDisabled = 1; BraveVPNDisabled = 1; BraveNewsDisabled = 1; BraveTalkDisabled = 1; TorDisabled = 1
        BraveAIChatEnabled = 0; BraveLocalAIEnabled = 0; BravePlaylistEnabled = 0; EmailAliasesEnabled = 0
        BraveP3AEnabled = 0; BraveStatsPingEnabled = 0; BraveWebDiscoveryEnabled = 0
    }
    foreach ($k in $off.Keys) { Set-ItemProperty -Path $pol -Name $k -Value $off[$k] -Type DWord }
}
function Add-LibreWolfUpdater {
    # LibreWolf does not update itself. LibreWolf-WinUpdater does, from a logon task. Its failure must not
    # undo a browser that installed fine.
    try {
        $rel = Invoke-RestMethod 'https://codeberg.org/api/v1/repos/ltguillaume/librewolf-winupdater/releases?draft=false&pre-release=false&page=1&limit=1'
        $zipUrl = ($rel.assets | Where-Object { $_.name -like '*.zip' } | Select-Object -First 1).browser_download_url
        $z = Get-File $zipUrl 'winupdater.zip'
        $zsum = (Get-Content (Get-File "$zipUrl.sha256" 'winupdater.zip.sha256') -Raw) -split '\s+' | Select-Object -First 1
        Assert-Hash $z $zsum
        $dir = "$env:ProgramFiles\LibreWolf\LibreWolf-WinUpdater"
        Expand-Archive -Path $z -DestinationPath $dir -Force
        $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $action = New-ScheduledTaskAction -Execute "$dir\LibreWolf-WinUpdater.exe" -Argument '/Scheduled'
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -RunOnlyIfNetworkAvailable
        $every7h = New-ScheduledTaskTrigger -Once -At (Get-Date -Minute 0 -Second 0).AddHours(1) -RepetitionInterval (New-TimeSpan -Hours 7)
        $atLogon = New-ScheduledTaskTrigger -AtLogOn -User $user; $atLogon.Delay = 'PT1M'
        Register-ScheduledTask -TaskName 'LibreWolf WinUpdater' -Action $action -Settings $settings -Trigger $every7h, $atLogon -User $user -RunLevel Highest -Force | Out-Null
        Write-Output 'LibreWolf-WinUpdater installed; it checks for updates at logon and every 7 hours.'
    } catch { Write-Output "LibreWolf installed, but its updater could not be set up: $($_.Exception.Message)" }
}

try {
    # winget first: current version, installer checked against the hash in Microsoft's package list. The direct
    # download below is the fallback for when winget is missing (LTSC without the Store) or fails.
    $wingetIds = @{
        LibreWolf = 'LibreWolf.LibreWolf'; Waterfox = 'Waterfox.Waterfox'; Firefox = 'Mozilla.Firefox'
        Brave = 'Brave.Brave'; Chromium = 'eloston.ungoogled-chromium'; Opera = 'Opera.Opera'
    }
    $viaWinget = $false
    if (-not $VerifyOnly) {
        if ($Browser -eq 'Brave') { Set-BravePolicy }
        $viaWinget = Install-WithWinget $wingetIds[$Browser]
    }
    if ($viaWinget) {
        Write-Output "$Browser installed with winget."
        if ($Browser -eq 'LibreWolf') { Add-LibreWolfUpdater }
    } else { Write-Output "Downloading $Browser..." }
    # The direct route. Skipped entirely when winget has already done the job.
    switch ($(if ($viaWinget) { 'done' } else { $Browser })) {
        'Firefox' {
            $f = Get-File 'https://download.mozilla.org/?product=firefox-latest-ssl&os=win64&lang=en-US' 'firefox-setup.exe'
            Assert-Publisher $f 'Mozilla Corporation'
            if (-not $VerifyOnly) { Install $f '/S'; Assert-Installed "$env:ProgramFiles\Mozilla Firefox\firefox.exe" }
        }
        'Waterfox' {
            $ver = (Invoke-RestMethod 'https://api.github.com/repos/BrowserWorks/Waterfox/releases/latest' -Headers $github).tag_name
            if (-not $ver) { throw 'Could not read the latest Waterfox version.' }
            $f = Get-File "https://cdn.waterfox.com/waterfox/releases/$ver/WINNT_x86_64/Waterfox%20Setup%20$ver.exe" 'waterfox-setup.exe'
            Assert-Publisher $f 'BrowserWorks'
            if (-not $VerifyOnly) { Install $f '/S'; Assert-Installed "$env:ProgramFiles\Waterfox\waterfox.exe" }
        }
        'LibreWolf' {
            $base = 'https://gitlab.com/api/v4/projects/44042130'
            $ver = (Invoke-RestMethod "$base/releases")[0].name
            if (-not $ver) { throw 'Could not read the latest LibreWolf version.' }
            $name = "librewolf-$ver-windows-x86_64-setup.exe"
            $f = Get-File "$base/packages/generic/librewolf/$ver/$name" $name
            $sum = (Get-Content (Get-File "$base/packages/generic/librewolf/$ver/$name.sha256sum" "$name.sha256sum") -Raw) -split '\s+' | Select-Object -First 1
            Assert-Hash $f $sum
            if (-not $VerifyOnly) {
                Install $f '/S'; Assert-Installed "$env:ProgramFiles\LibreWolf\librewolf.exe"
                Add-LibreWolfUpdater
            }
        }
        'Brave' {
            $f = Get-File 'https://laptop-updates.brave.com/latest/winx64' 'BraveBrowserSetup.exe'
            Assert-Publisher $f 'Brave Software'
            if (-not $VerifyOnly) {
                # The debloat policies were written above, before winget was tried.
                # The stub hands over to Brave's updater and returns early; wait for the updater to finish too.
                Install $f '/silent /install'
                $deadline = (Get-Date).AddMinutes(15)
                while ((Get-Process -Name 'BraveBrowserSetup', 'BraveSetup', 'BraveUpdateSetup' -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
                Get-Process -Name 'brave' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
                Assert-Installed "$env:ProgramFiles\BraveSoftware\Brave-Browser\Application\brave.exe", "${env:ProgramFiles(x86)}\BraveSoftware\Brave-Browser\Application\brave.exe", "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\Application\brave.exe"
            }
        }
        'Chromium' {
            $rel = Invoke-RestMethod 'https://api.github.com/repos/ungoogled-software/ungoogled-chromium-windows/releases/latest' -Headers $github
            $asset = $rel.assets | Where-Object { $_.name -like '*_installer_x64.exe' } | Select-Object -First 1
            if (-not $asset) { throw 'No x64 installer in the latest ungoogled-chromium release.' }
            $f = Get-File $asset.browser_download_url $asset.name
            Assert-Hash $f ($asset.digest -replace '^sha256:', '')
            if (-not $VerifyOnly) { Install $f '--system-level --do-not-launch-chrome'; Assert-Installed "$env:ProgramFiles\Chromium\Application\chrome.exe" }
        }
        'Opera' {
            # Opera's small web installer is tagged per download and carries no signature, so the full installer
            # from Opera's release archive is used: it is signed and published with a checksum.
            $root = 'https://get.geo.opera.com/pub/opera/desktop/'
            $ver = [regex]::Matches((& curl.exe -LSs --fail -A $ua $root) -join "`n", 'href="(\d+\.\d+\.\d+\.\d+)/"') |
                ForEach-Object { [version]$_.Groups[1].Value } | Sort-Object -Descending | Select-Object -First 1
            if (-not $ver) { throw 'Could not read the latest Opera version.' }
            $name = "Opera_${ver}_Setup_x64.exe"
            $f = Get-File "$root$ver/win/$name" $name
            $sum = (Get-Content (Get-File "$root$ver/win/$name.sha256sum" "$name.sha256sum") -Raw) -split '\s+' | Select-Object -First 1
            Assert-Hash $f $sum
            Assert-Publisher $f 'Opera Norway'
            if (-not $VerifyOnly) {
                Install $f '/install /silent /allusers=1 /launchopera=0 /setdefaultbrowser=0'
                Assert-Installed "$env:ProgramFiles\Opera\opera.exe", "$env:ProgramFiles\Opera\launcher.exe", "$env:LOCALAPPDATA\Programs\Opera\opera.exe", "$env:LOCALAPPDATA\Programs\Opera\launcher.exe"
            }
        }
    }
    if ($VerifyOnly) { Write-Output "$Browser installer downloaded and verified ($([math]::Round((Get-Item $f).Length / 1MB)) MB). Nothing installed." }
    $code = 0
} catch {
    Write-Output "$Browser was not installed: $($_.Exception.Message)"
    if (-not $VerifyOnly) {
        Add-Content -Path (Join-Path $here 'moonos.args') -Value 'KeepEdge' -Encoding ASCII
        Write-Output 'Microsoft Edge will be kept so this PC still has a browser.'
    }
    $code = 1
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
exit $code
