# Downloads and silently installs one app picked in the wizard. Runs as the signed-in user, elevated.
# Spotify, Discord and Discord Canary are the exception: they install into the user profile, so the playbook starts
# those NON-elevated, and their branches touch nothing outside the profile.
#
# winget installs the app when it is available: current version, installer checked against the hash in Microsoft's
# package list. Without winget, or when it fails, the direct download below is used instead.
#
# Every directly downloaded installer comes from the vendor's own source over HTTPS and is checked before it runs: Authenticode
# publisher where the vendor signs, otherwise the SHA-256 the project publishes with the release.
#
# A failed install is tried again, three attempts in all. A failure after that changes nothing else: the reason
# is printed and the script exits 1.
#
#   -VerifyOnly   download and check the installer, then stop. Installs nothing.
#   -Attempt      set by this script when it starts itself again; not for the command line.

param(
    [Parameter(Mandatory)][ValidateSet('Steam', 'EpicGames', 'Discord', 'DiscordCanary', 'NotepadPlusPlus', 'qBittorrent', 'Tailscale', 'Claude', 'ChatGPT', 'VLC', 'Spotify', 'NanaZip', 'WinRAR', 'TranslucentTB', 'Redists')][string]$App,
    [switch]$VerifyOnly,
    [int]$Attempt = 1
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here 'USERENV.ps1')
if (Test-Path -LiteralPath (Join-Path $here 'moonos.abort')) { Write-Output 'MoonOS was stopped by PRECHECK.ps1; nothing to do.'; exit 0 }
. (Join-Path $here 'WINGET.ps1')
$tmp  = Join-Path $env:TEMP ("moonos-app-" + [guid]::NewGuid())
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
    if (-not $found) { throw "$App did not install (looked for $($Candidates -join ', '))." }
    Write-Output "Installed: $found"
}
# Same check for packaged (MSIX) apps, which are provisioned for every user instead of landing in a fixed folder.
function Assert-Provisioned([string]$Name) {
    $pkg = Get-AppxProvisionedPackage -Online | Where-Object { $_.DisplayName -like $Name } | Select-Object -First 1
    if (-not $pkg) { throw "$App did not install (no provisioned package named $Name)." }
    Write-Output "Installed: $($pkg.PackageName)"
}
$github = @{ 'User-Agent' = 'MoonOS' }

try {
    # ChatGPT is not in this list: it only exists in the Microsoft Store, and its branch below handles that.
    # Discord and Discord Canary are not in it either: winget installs them silently, see their branch below.
    $wingetIds = @{
        Steam = 'Valve.Steam'; EpicGames = 'EpicGames.EpicGamesLauncher'
        NotepadPlusPlus = 'Notepad++.Notepad++'; qBittorrent = 'qBittorrent.qBittorrent'; Tailscale = 'Tailscale.Tailscale'; Claude = 'Anthropic.Claude'
        VLC = 'VideoLAN.VLC'; Spotify = 'Spotify.Spotify'; NanaZip = 'M2Team.NanaZip'; WinRAR = 'RARLab.WinRAR'
    }
    $viaWinget = -not $VerifyOnly -and $wingetIds.ContainsKey($App) -and (Install-WithWinget $wingetIds[$App])
    if ($viaWinget) { Write-Output "$App installed with winget." } else { Write-Output "Downloading $App..." }
    # The direct route. Skipped entirely when winget has already done the job.
    switch ($(if ($viaWinget) { 'done' } else { $App })) {
        'Steam' {
            $f = Get-File 'https://cdn.cloudflare.steamstatic.com/client/installer/SteamSetup.exe' 'SteamSetup.exe'
            Assert-Publisher $f 'CN=Valve Corp\.'
            if (-not $VerifyOnly) { Install $f '/S'; Assert-Installed "${env:ProgramFiles(x86)}\Steam\steam.exe" }
        }
        'EpicGames' {
            $f = Get-File 'https://launcher-public-service-prod06.ol.epicgames.com/launcher/api/installer/download/EpicGamesLauncherInstaller.msi' 'EpicGamesLauncherInstaller.msi'
            Assert-Publisher $f 'CN="?Epic Games,? Inc\.'
            if (-not $VerifyOnly) {
                # With /qn the MSI skips its own "launch when finished" step.
                Install 'msiexec.exe' "/i `"$f`" /qn /norestart"
                $exe = 'Epic Games\Launcher\Portal\Binaries\Win64\EpicGamesLauncher.exe'
                Assert-Installed "$env:ProgramFiles\$exe", "${env:ProgramFiles(x86)}\$exe"
            }
        }
        { $_ -in 'Discord', 'DiscordCanary' } {
            # Per-user (Squirrel) install under %LOCALAPPDATA%\Discord or \DiscordCanary.
            # The installer runs WITHOUT its silent switch (-s), and winget is not used because it passes -s too.
            # After a silent install Discord stopped at every start with "A fatal Javascript error occured:
            # (InconsistentInstallerState) Attempt to install host that is currently running" (seen on the test
            # VM; the Chocolatey Discord package and Akati OS report the same from the silent installer).
            # The normal installer shows a small Discord window and opens Discord when it is done. Discord is
            # left running: its first start downloads the rest of the app.
            $channel = if ($App -eq 'Discord') { 'stable' } else { 'canary' }
            $f = Get-File "https://discord.com/api/downloads/distributions/app/installers/latest?channel=$channel&platform=win&arch=x64" "${App}Setup.exe"
            Assert-Publisher $f 'CN=Discord Inc\.'
            if (-not $VerifyOnly) {
                # Not killed on a timeout: an installer that stays open next to the running app is not a failure.
                [void](Start-Process -FilePath $f -PassThru).WaitForExit(600000)
                Assert-Installed "$env:LOCALAPPDATA\$App\Update.exe"
            }
        }
        'NotepadPlusPlus' {
            $rel = Invoke-RestMethod 'https://api.github.com/repos/notepad-plus-plus/notepad-plus-plus/releases/latest' -Headers $github
            $asset = $rel.assets | Where-Object { $_.name -like 'npp.*.Installer.x64.exe' } | Select-Object -First 1
            if (-not $asset) { throw 'No x64 installer in the latest Notepad++ release.' }
            $f = Get-File $asset.browser_download_url $asset.name
            Assert-Hash $f ($asset.digest -replace '^sha256:', '')
            Assert-Publisher $f 'CN="NOTEPAD\+\+"'
            if (-not $VerifyOnly) { Install $f '/S'; Assert-Installed "$env:ProgramFiles\Notepad++\notepad++.exe" }
        }
        'qBittorrent' {
            # The installer is not Authenticode-signed, and its PGP signature cannot be checked with what a clean
            # Windows ships. The strongest check the project offers is used instead: the file comes from SourceForge
            # (the project's official download host), and its SHA-256 must match the one qbittorrent.org publishes
            # on a separate server. The normal build is taken, not the lt12/lt20 (older libtorrent) one.
            $page = (& curl.exe -LSs --fail -A $ua 'https://www.qbittorrent.org/download') -join "`n"
            $link = [regex]::Match($page, 'qbittorrent-win32/qbittorrent-([\d.]+)/qbittorrent_\1_x64_setup\.exe/download')
            if (-not $link.Success) { throw 'Could not read the latest qBittorrent version.' }
            $ver = $link.Groups[1].Value
            $sum = [regex]::Match($page.Substring($link.Index), "<td>$([regex]::Escape($ver))</td>\s*<td[^>]*>\s*<code>([0-9a-fA-F]{64})</code>").Groups[1].Value
            $name = "qbittorrent_${ver}_x64_setup.exe"
            $ua = 'MoonOS'   # SourceForge hands a browser an HTML countdown page instead of the file
            $f = Get-File "https://downloads.sourceforge.net/project/qbittorrent/qbittorrent-win32/qbittorrent-$ver/$name" $name
            Assert-Hash $f $sum
            if (-not $VerifyOnly) { Install $f '/S'; Assert-Installed "$env:ProgramFiles\qBittorrent\qbittorrent.exe" }
        }
        'Tailscale' {
            $root = 'https://pkgs.tailscale.com/stable/'
            $name = (Invoke-RestMethod "${root}?mode=json").MSIs.amd64
            if (-not $name) { throw 'Could not read the latest Tailscale version.' }
            $f = Get-File "$root$name" $name
            Assert-Publisher $f 'CN=Tailscale Inc\.'
            # TS_NOLAUNCH: any non-empty value keeps the installer from starting the Tailscale GUI.
            if (-not $VerifyOnly) { Install 'msiexec.exe' "/i `"$f`" /qn /norestart TS_NOLAUNCH=true"; Assert-Installed "$env:ProgramFiles\Tailscale\tailscale-ipn.exe" }
        }
        'Claude' {
            # Anthropic's documented route for a silent install is the MSIX, provisioned for all users. It appears
            # in the Start menu at the next sign-in. Cowork also needs the Virtual Machine Platform feature, which
            # is deliberately left alone here.
            $f = Get-File 'https://claude.ai/api/desktop/win32/x64/msix/latest/redirect' 'Claude.msix'
            Assert-Publisher $f 'CN="Anthropic, PBC"'
            if (-not $VerifyOnly) {
                Add-AppxProvisionedPackage -Online -PackagePath $f -SkipLicense -Regions 'all' | Out-Null
                Assert-Provisioned 'Claude'
            }
        }
        'ChatGPT' {
            # Microsoft Store only, so there is no file to download and check here: the Store delivers and verifies
            # the package itself. 9PLM9XGG6VKS is OpenAI's current "ChatGPT" listing (package OpenAI.Codex); the
            # older app, 9NT1R1C2HH7J, is now listed as "ChatGPT Classic".
            $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
            if (-not $winget) { throw 'ChatGPT is only published in the Microsoft Store, and this PC has no winget to install it from there.' }
            if ($VerifyOnly) { Write-Output 'winget is present; ChatGPT would be installed from the Microsoft Store. Nothing installed.' }
            else {
                Install $winget.Source 'install --id 9PLM9XGG6VKS --source msstore --accept-package-agreements --accept-source-agreements --silent --disable-interactivity'
                $pkg = Get-AppxPackage -Name 'OpenAI.*' | Select-Object -First 1
                if (-not $pkg) { throw 'ChatGPT did not install from the Microsoft Store.' }
                Write-Output "Installed: $($pkg.PackageFullName)"
            }
        }
        'VLC' {
            # get.videolan.org sends the download to one of VideoLAN's mirrors, so the signature is what counts.
            $ua = 'MoonOS'   # a browser gets an HTML "your download will start" page instead of the file
            $root = 'https://get.videolan.org/vlc/last/win64/'
            $name = [regex]::Match((& curl.exe -LSs --fail -A $ua $root) -join "`n", 'href="(vlc-[\d.]+-win64\.exe)"').Groups[1].Value
            if (-not $name) { throw 'Could not read the latest VLC version.' }
            $f = Get-File "$root$name" $name
            Assert-Publisher $f 'CN=VideoLAN,'
            if (-not $VerifyOnly) { Install $f '/L=1033 /S'; Assert-Installed "$env:ProgramFiles\VideoLAN\VLC\vlc.exe" }
        }
        'Spotify' {
            # Runs NON-elevated (Spotify's installer refuses an administrator context). This is the full offline x64
            # installer, not the small SpotifySetup.exe stub; everything lands under %APPDATA%\Spotify.
            $f = Get-File 'https://download.scdn.co/SpotifyFullSetupX64.exe' 'SpotifyFullSetupX64.exe'
            Assert-Publisher $f 'CN=Spotify AB,'
            if (-not $VerifyOnly) { Install $f '/silent'; Assert-Installed "$env:APPDATA\Spotify\Spotify.exe" }
        }
        'NanaZip' {
            # Same approach as AtlasOS: the Store bundle plus its offline licence, provisioned for all users.
            $rel = Invoke-RestMethod 'https://api.github.com/repos/M2Team/NanaZip/releases/latest' -Headers $github
            $bundle = $rel.assets | Where-Object { $_.name -like 'NanaZip_*.msixbundle' } | Select-Object -First 1
            $licence = $rel.assets | Where-Object { $_.name -like 'NanaZip_*.xml' } | Select-Object -First 1
            if (-not $bundle -or -not $licence) { throw 'No bundle and licence in the latest NanaZip release.' }
            $f = Get-File $bundle.browser_download_url $bundle.name
            Assert-Hash $f ($bundle.digest -replace '^sha256:', '')
            Assert-Publisher $f 'CN=E310A153-74A9-4D81-800B-857A8D58408A'   # M2-Team's Microsoft Store publisher ID
            $lic = Get-File $licence.browser_download_url $licence.name
            Assert-Hash $lic ($licence.digest -replace '^sha256:', '')
            if (-not $VerifyOnly) {
                Add-AppxProvisionedPackage -Online -PackagePath $f -LicensePath $lic | Out-Null
                Assert-Provisioned '*NanaZip*'
            }
        }
        'Redists' {
            # The runtimes games and apps expect to find, so nothing has to stop and install one later:
            # every Visual C++ runtime from 2005 on (both bitnesses), the .NET 10 desktop runtime, and the old
            # DirectX 9-11 helper libraries from June 2010 (d3dx9, xinput1_3, XAudio2_7; Windows ships none of them).
            # A fresh Windows has none of these. The portable TranslucentTB will not even start without the 2015-2022
            # one ("MSVCP140.dll was not found" on the first real install).
            # winget installs each one where it can. Otherwise the installer comes straight from Microsoft and must
            # carry Microsoft's signature before it runs. One that fails is reported and the rest still go on.
            # The 2005 and 2008 runtimes are out of support; only old games load them.
            $q = '/install /quiet /norestart'
            $ms = 'https://download.microsoft.com/download'
            $redists = @(
                @{ Name = 'Visual C++ 2015-2022 x64'; Id = 'Microsoft.VCRedist.2015+.x64'; Url = 'https://aka.ms/vs/17/release/vc_redist.x64.exe'; Args = $q }
                @{ Name = 'Visual C++ 2015-2022 x86'; Id = 'Microsoft.VCRedist.2015+.x86'; Url = 'https://aka.ms/vs/17/release/vc_redist.x86.exe'; Args = $q }
                @{ Name = 'Visual C++ 2013 x64'; Id = 'Microsoft.VCRedist.2013.x64'; Url = 'https://aka.ms/highdpimfc2013x64enu'; Args = $q }
                @{ Name = 'Visual C++ 2013 x86'; Id = 'Microsoft.VCRedist.2013.x86'; Url = 'https://aka.ms/highdpimfc2013x86enu'; Args = $q }
                @{ Name = 'Visual C++ 2012 x64'; Id = 'Microsoft.VCRedist.2012.x64'; Url = "$ms/1/6/B/16B06F60-3B20-4FF2-B699-5E9B7962F9AE/VSU_4/vcredist_x64.exe"; Args = $q }
                @{ Name = 'Visual C++ 2012 x86'; Id = 'Microsoft.VCRedist.2012.x86'; Url = "$ms/1/6/B/16B06F60-3B20-4FF2-B699-5E9B7962F9AE/VSU_4/vcredist_x86.exe"; Args = $q }
                @{ Name = 'Visual C++ 2010 x64'; Id = 'Microsoft.VCRedist.2010.x64'; Url = "$ms/1/6/5/165255E7-1014-4D0A-B094-B6A430A6BFFC/vcredist_x64.exe"; Args = '/q /norestart' }
                @{ Name = 'Visual C++ 2010 x86'; Id = 'Microsoft.VCRedist.2010.x86'; Url = "$ms/1/6/5/165255E7-1014-4D0A-B094-B6A430A6BFFC/vcredist_x86.exe"; Args = '/q /norestart' }
                @{ Name = 'Visual C++ 2008 x64'; Id = 'Microsoft.VCRedist.2008.x64'; Url = "$ms/5/D/8/5D8C65CB-C849-4025-8E95-C3966CAFD8AE/vcredist_x64.exe"; Args = '/q' }
                @{ Name = 'Visual C++ 2008 x86'; Id = 'Microsoft.VCRedist.2008.x86'; Url = "$ms/5/D/8/5D8C65CB-C849-4025-8E95-C3966CAFD8AE/vcredist_x86.exe"; Args = '/q' }
                @{ Name = 'Visual C++ 2005 x64'; Id = 'Microsoft.VCRedist.2005.x64'; Url = "$ms/8/B/4/8B42259F-5D70-43F4-AC2E-4B208FD8D66A/vcredist_x64.EXE"; Args = '/Q' }
                @{ Name = 'Visual C++ 2005 x86'; Id = 'Microsoft.VCRedist.2005.x86'; Url = "$ms/8/B/4/8B42259F-5D70-43F4-AC2E-4B208FD8D66A/vcredist_x86.EXE"; Args = '/Q' }
                @{ Name = '.NET 10 desktop runtime'; Id = 'Microsoft.DotNet.DesktopRuntime.10'; Url = 'https://aka.ms/dotnet/10.0/windowsdesktop-runtime-win-x64.exe'; Args = $q }
                # Not in winget (its Microsoft.DirectX is a different, Store-app library). This file only unpacks
                # itself; the installer inside it is run afterwards.
                @{ Name = 'DirectX June 2010 libraries'; Id = ''; Url = "$ms/8/4/A/84A35BF1-DAFE-4AE8-82AF-AD2AE20B6B14/directx_Jun2010_redist.exe"; Args = '' }
            )
            $n = 0; $bad = @()
            foreach ($r in $redists) {
                $n++
                if (-not $VerifyOnly -and $r.Id -and (Install-WithWinget $r.Id -Minutes 10)) { continue }
                try {
                    $f = Get-File $r.Url ('{0:00}-{1}.exe' -f $n, ($r.Name -replace '[^A-Za-z0-9]+', '-'))
                    Assert-Publisher $f 'O=Microsoft Corporation'
                    if ($VerifyOnly) { continue }
                    $run = $f; $runArgs = $r.Args
                    if (-not $r.Args) {
                        $dx = Join-Path $tmp 'dx'
                        Install $f "/Q /T:`"$dx`""
                        $run = Join-Path $dx 'DXSETUP.exe'; $runArgs = '/silent'
                        if (-not (Test-Path -LiteralPath $run)) { throw 'DXSETUP.exe is not in the unpacked files' }
                    }
                    $p = Start-Process -FilePath $run -ArgumentList $runArgs -PassThru -WindowStyle Hidden
                    if (-not $p.WaitForExit(600000)) { $p.Kill(); throw 'the installer did not finish within 10 minutes' }
                    # 3010 = done, restart needed. 1638 and 5100 = a newer version is already there.
                    if ($p.ExitCode -notin 0, 3010, 1638, 5100) { throw "the installer ended with code $($p.ExitCode)" }
                    Write-Output "$($r.Name) installed."
                } catch { $bad += $r.Name; Write-Output "$($r.Name) was not installed: $($_.Exception.Message)" }
            }
            if ($bad) { throw "$($bad.Count) of $($redists.Count) runtimes failed: $($bad -join ', ')" }
            if ($VerifyOnly) { Write-Output "All $($redists.Count) runtime installers downloaded and verified. Nothing installed."; $f = $null }
        }
        'TranslucentTB' {
            # The glass taskbar. Windows has no setting for it, so this small open-source tray program does it.
            # The portable build from the project's GitHub releases is used, checked against the SHA-256 GitHub
            # lists: it keeps its settings next to itself and starts from a plain shortcut. (The Store build needs
            # its start-up switch flipped by hand.) Runs NON-elevated: everything lands in the user's profile.
            $rel = Invoke-RestMethod 'https://api.github.com/repos/TranslucentTB/TranslucentTB/releases/latest' -Headers $github
            $asset = $rel.assets | Where-Object { $_.name -eq 'TranslucentTB-portable-x64.zip' } | Select-Object -First 1
            if (-not $asset) { throw 'No portable x64 build in the latest TranslucentTB release.' }
            $f = Get-File $asset.browser_download_url $asset.name
            Assert-Hash $f ($asset.digest -replace '^sha256:', '')
            if (-not $VerifyOnly) {
                $dir = Join-Path $env:LOCALAPPDATA 'Programs\TranslucentTB'
                Get-Process -Name 'TranslucentTB' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
                Expand-Archive -Path $f -DestinationPath $dir -Force
                $exe = Get-ChildItem -LiteralPath $dir -Recurse -Filter 'TranslucentTB.exe' | Select-Object -First 1
                if (-not $exe) { throw 'TranslucentTB.exe is not in the downloaded archive.' }
                # MoonOS look: blurred glass with a light tint of the wallpaper's navy. An existing file is the user's.
                $settings = Join-Path $exe.DirectoryName 'settings.json'
                if (-not (Test-Path -LiteralPath $settings)) {
                    Set-Content -LiteralPath $settings -Encoding ASCII -Value '{ "desktop_appearance": { "accent": "acrylic", "color": "#0E1A4266", "show_peek": false, "show_line": false } }'
                }
                $startup = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup\TranslucentTB.lnk'
                $lnk = (New-Object -ComObject WScript.Shell).CreateShortcut($startup)
                $lnk.TargetPath = $exe.FullName; $lnk.WorkingDirectory = $exe.DirectoryName; $lnk.Save()
                Assert-Installed $exe.FullName
                Write-Output 'TranslucentTB starts at the next sign-in.'
            }
        }        'WinRAR' {
            # Stock trial install: no licence key, no patching, nothing suppressed. Betas (730b2) and language
            # builds (723d) do not match the pattern, so this is always the newest stable English build.
            $root = 'https://www.rarlab.com'
            $ver = [regex]::Matches((& curl.exe -LSs --fail -A $ua "$root/download.htm") -join "`n", 'href="/rar/winrar-x64-(\d+)\.exe"') |
                ForEach-Object { [int]$_.Groups[1].Value } | Sort-Object -Descending | Select-Object -First 1
            if (-not $ver) { throw 'Could not read the latest WinRAR version.' }
            $f = Get-File "$root/rar/winrar-x64-$ver.exe" "winrar-x64-$ver.exe"
            Assert-Publisher $f 'CN=win\.rar GmbH,'
            if (-not $VerifyOnly) { Install $f '/S'; Assert-Installed "$env:ProgramFiles\WinRAR\WinRAR.exe" }
        }
    }
    if ($VerifyOnly -and $f) { Write-Output "$App installer downloaded and verified ($([math]::Round((Get-Item $f).Length / 1MB)) MB). Nothing installed." }
    $code = 0
} catch {
    Write-Output "$App was not installed (attempt $Attempt of 3): $($_.Exception.Message)"
    $code = 1
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
if ($code -ne 0 -and -not $VerifyOnly -and $Attempt -lt 3) {
    Write-Output "Trying $App again in 20 seconds."
    Start-Sleep -Seconds 20
    try { Stop-Transcript | Out-Null } catch {}   # the next attempt writes to install.log itself
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -App $App -Attempt ($Attempt + 1)
    exit $LASTEXITCODE
}
exit $code
