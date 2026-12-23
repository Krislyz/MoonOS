# Packs src\playbook into MoonOS.apbx, the archive AME Wizard opens.
# An .apbx is a zip encrypted with the fixed password "malte"; that is AME's convention, not a secret.
#
#   .\build.ps1            builds MoonOS.apbx next to this script
#   .\build.ps1 -Test      also lifts the install age limits (the 7 days of PRECHECK.ps1 and AME Wizard's own
#                          FreshInstall requirement), for trying it again and again on a test VM

param([switch]$Test)

$ErrorActionPreference = 'Stop'
$root     = Split-Path -Parent $MyInvocation.MyCommand.Path
$playbook = Join-Path $root 'src\playbook'
$out      = Join-Path $root 'MoonOS.apbx'

$7z = (Get-Command 7z, 7zz -ErrorAction SilentlyContinue | Select-Object -First 1).Source
if (-not $7z) { $7z = Join-Path $env:ProgramFiles '7-Zip\7z.exe' }
if (-not (Test-Path $7z)) { throw '7-Zip or NanaZip is required.' }

# The MoonOS Store is compiled from src\store into the playbook's Executables folder (in-box C# compiler, no SDK).
& (Join-Path $root 'src\store\build.ps1')

foreach ($need in 'playbook.conf', 'playbook.png', 'Configuration\custom.yml', 'Executables\Apply-MoonOS.ps1', 'Executables\simplewall-3.8.7-setup.exe', 'Executables\moonos-wallpaper.png', 'Executables\BROWSER.ps1', 'Executables\APPS.ps1', 'Executables\MoonOS Store.exe', 'Executables\WINGET.ps1','Executables\PRECHECK.ps1','Executables\RemoveMSEdge\Edge.bat', 'Executables\RemoveMSEdge\Both.bat', 'Executables\RemoveMSEdge\setup.x64.exe', 'Executables\RemoveMSEdge\System.Data.SQLite.x64.dll') {
    if (-not (Test-Path (Join-Path $playbook $need))) { throw "Missing $need" }
}

$stage = Join-Path ([IO.Path]::GetTempPath()) ("moonos-" + [guid]::NewGuid())
Copy-Item $playbook $stage -Recurse
try {
    Remove-Item (Join-Path $stage 'Executables\moonos.args') -ErrorAction SilentlyContinue
    if ($Test) {
        $yml = Join-Path $stage 'Configuration\custom.yml'
        $text = [IO.File]::ReadAllText($yml)
        if ($text -notmatch 'PRECHECK\.ps1') { throw 'custom.yml no longer calls PRECHECK.ps1; -Test has nothing to change.' }
        [IO.File]::WriteAllText($yml, $text.Replace('PRECHECK.ps1', 'PRECHECK.ps1 -MaxAgeDays 99999'))
        $conf = Join-Path $stage 'playbook.conf'
        $text = [IO.File]::ReadAllText($conf)
        $fresh = '<Requirement>FreshInstall</Requirement>'
        if (-not $text.Contains($fresh)) { throw 'playbook.conf no longer has the FreshInstall requirement; -Test has nothing to remove.' }
        [IO.File]::WriteAllText($conf, $text.Replace($fresh, ''))
    }
    if (Test-Path $out) { Remove-Item $out -Force }
    Push-Location $stage
    try { & $7z a -tzip -pmalte -mx5 -y $out * | Out-Null } finally { Pop-Location }
    if ($LASTEXITCODE -ne 0) { throw "7z failed with exit code $LASTEXITCODE" }
} finally {
    Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "Built $out ($([math]::Round((Get-Item $out).Length / 1MB, 1)) MB)"
