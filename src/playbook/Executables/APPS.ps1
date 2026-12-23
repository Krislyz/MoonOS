# Installs one of: winget itself (Winget), the runtimes (Redists), the image viewer (ImageGlass), the MoonOS Store
# (Store; the exe ships in this folder, nothing is downloaded) - all four as the signed-in user, elevated - or the
# glass taskbar (TranslucentTB; NON-elevated, it lives in the user profile). MoonOS installs no other programs.
#
# winget installs each runtime when it is available: current version, installer checked against the hash in
# Microsoft's package list. Without winget, or when it fails, the direct download below is used instead.
#
# Every directly downloaded file comes from the vendor's own source over HTTPS and is checked before it runs: Authenticode
# publisher where the vendor signs, otherwise the SHA-256 the project publishes with the release.
#
# A failed install is tried again, three attempts in all. A failure after that changes nothing else: the reason
# is printed and the script exits 1.
#
#   -VerifyOnly   download and check the installer, then stop. Installs nothing.
#   -Attempt      set by this script when it starts itself again; not for the command line.

param(
    [Parameter(Mandatory)][ValidateSet('Winget', 'Redists', 'ImageGlass', 'Store', 'TranslucentTB')][string]$App,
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
    Write-Host "Downloading $Name"   # Write-Host: the function returns the path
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
    Write-Host "Running $(Split-Path $File -Leaf) (no output until it is done)"
    $p = Start-Process -FilePath $File -ArgumentList $Arguments -PassThru -WindowStyle Hidden
    if (-not $p.WaitForExit($Minutes * 60000)) { $p.Kill(); throw "Installer did not finish within $Minutes minutes." }
}
function Assert-Installed([string[]]$Candidates) {
    $found = $Candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $found) { throw "$App did not install (looked for $($Candidates -join ', '))." }
    Write-Output "Installed: $found"
}
$github = @{ 'User-Agent' = 'MoonOS' }
# One number per stage, for the status lines in custom.yml (see STAGE.ps1).
function Stage([int]$n) { if ($env:MOONOS_STAGE) { Add-Content -LiteralPath $env:MOONOS_STAGE -Value $n -ErrorAction SilentlyContinue } }

try {
    Write-Output "Installing $App..."
    switch ($App) {
        'Winget' {
            # winget itself, before anything is installed through it. LTSC ships without it, and the Store option
            # (wsreset -i) only brings it some time later. It comes from the winget-cli GitHub release, in the way
            # Microsoft documents for Windows without the Store: the bundle, its dependency packages, the licence file.
            $have = Get-Command winget.exe -ErrorAction SilentlyContinue
            $works = $false
            if ($have -and -not $VerifyOnly) { try { $version = & $have.Source --version; $works = $LASTEXITCODE -eq 0 } catch {} }
            if ($works) { Write-Output "winget $version is already on this PC." }
            else {
                Stage 2
                $rel = Invoke-RestMethod 'https://api.github.com/repos/microsoft/winget-cli/releases/latest' -Headers $github
                $got = @{}
                foreach ($pattern in '*.msixbundle', 'DesktopAppInstaller_Dependencies.zip', '*_License1.xml') {
                    $asset = $rel.assets | Where-Object { $_.name -like $pattern } | Select-Object -First 1
                    if (-not $asset) { throw "No $pattern in the latest winget release." }
                    $got[$pattern] = Get-File $asset.browser_download_url $asset.name
                    Assert-Hash $got[$pattern] ($asset.digest -replace '^sha256:', '')
                }
                $f = $got['*.msixbundle']
                Assert-Publisher $f 'O=Microsoft Corporation'
                $depDir = Join-Path $tmp 'deps'
                Expand-Archive -Path $got['DesktopAppInstaller_Dependencies.zip'] -DestinationPath $depDir -Force
                $deps = @(Get-ChildItem -LiteralPath $depDir -Recurse -File | Where-Object { $_.Directory.Name -eq 'x64' } | ForEach-Object FullName)
                if (-not $deps) { throw 'No x64 dependency packages in the winget release.' }
                foreach ($d in $deps) { Assert-Publisher $d 'O=Microsoft Corporation' }
                if (-not $VerifyOnly) {
                    Stage 3
                    # For the signed-in user now, so the steps after this one can use it...
                    try { Add-AppxPackage -Path $f -DependencyPath $deps -ForceApplicationShutdown }
                    catch { Write-Output "winget could not be registered for this user directly: $($_.Exception.Message)" }
                    # ...and for every account, with the licence.
                    try { Add-AppxProvisionedPackage -Online -PackagePath $f -DependencyPackagePath $deps -LicensePath $got['*_License1.xml'] | Out-Null }
                    catch { Write-Output "winget could not be provisioned for other accounts: $($_.Exception.Message)" }
                    Assert-Installed "$env:LOCALAPPDATA\Microsoft\WindowsApps\winget.exe"
                }
            }
        }
        'ImageGlass' {
            # The image viewer. LTSC has no Photos app, and ImageGlass is open source (GPL-3.0). winget installs its
            # MSIX package; the same package from the project's GitHub release is the fallback.
            $viaWinget = -not $VerifyOnly -and (Install-WithWinget 'DuongDieuPhap.ImageGlass')
            if (-not $viaWinget) {
                $rel = Invoke-RestMethod 'https://api.github.com/repos/d2phap/ImageGlass/releases/latest' -Headers $github
                $asset = $rel.assets | Where-Object { $_.name -like 'ImageGlass_*_win-x64.msix' } | Select-Object -First 1
                if (-not $asset) { throw 'No x64 MSIX package in the latest ImageGlass release.' }
                $f = Get-File $asset.browser_download_url $asset.name
                Assert-Hash $f ($asset.digest -replace '^sha256:', '')
                Assert-Publisher $f 'CN=Duong Dieu Phap,'
                if (-not $VerifyOnly) { Add-AppxPackage -Path $f }
            }
            if (-not $VerifyOnly) {
                # The package's app execution alias: a fixed path that survives updates (the package folder is versioned).
                $alias = "$env:LOCALAPPDATA\Microsoft\WindowsApps\ImageGlass.exe"
                Assert-Installed $alias
                # ImageGlass registers no file types itself, so it gets a ProgId here, and that becomes the default
                # for the common image types. See ASSOC.ps1 for how, and for what happens if Windows refuses.
                $progId = 'MoonOS.ImageGlass'
                $class = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey("Software\Classes\$progId")
                $class.CreateSubKey('DefaultIcon').SetValue('', '%SystemRoot%\System32\imageres.dll,-72', 'ExpandString')
                $open = $class.CreateSubKey('shell\open')
                $open.SetValue('FriendlyAppName', 'ImageGlass')
                $open.CreateSubKey('command').SetValue('', ('"{0}" "%1"' -f $alias))
                $class.Close()
                . (Join-Path $here 'ASSOC.ps1')
                Set-FileDefault -ProgId $progId -Extension '.jpg', '.jpeg', '.jpe', '.jfif', '.png', '.gif', '.bmp', '.dib', '.webp', '.tif', '.tiff', '.ico'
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
                Stage $n   # custom.yml groups these: 1-2, 3-6, 7-12, 13, 14
                Write-Host "$($r.Name) ($n of $($redists.Count))"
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
        'Store' {
            # The MoonOS Store (src\store in the repository): one exe, built with the playbook. It goes under
            # Program Files, where only administrators can change it - it asks for administrator rights itself
            # when it installs a program - with a Start menu and a desktop shortcut for every account.
            $src = Join-Path $here 'MoonOS Store.exe'
            if (-not (Test-Path -LiteralPath $src)) { throw 'MoonOS Store.exe is not in the playbook.' }
            if ($VerifyOnly) { Write-Output 'MoonOS Store.exe is in the playbook. Nothing installed.' }
            else {
                $dir = Join-Path $env:ProgramFiles 'MoonOS'
                New-Item -ItemType Directory -Force -Path $dir | Out-Null
                Get-Process -Name 'MoonOS Store' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
                Copy-Item -LiteralPath $src -Destination $dir -Force
                $exe = Join-Path $dir 'MoonOS Store.exe'
                # Start menu and desktop, both the all-users ones (the desktop one is where Waterfox puts its own).
                foreach ($place in 'CommonPrograms', 'CommonDesktopDirectory') {
                    $lnk = (New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path ([Environment]::GetFolderPath($place)) 'MoonOS Store.lnk'))
                    $lnk.TargetPath = $exe; $lnk.WorkingDirectory = $dir; $lnk.Description = 'Install, update and remove programs'; $lnk.Save()
                }
                Assert-Installed $exe
            }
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
