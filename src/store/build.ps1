# Builds "MoonOS Store.exe" into the playbook's Executables folder and runs its self-test.
# Needs nothing installed: it uses the C# compiler that is part of Windows (.NET Framework 4.x).
#
#   .\build.ps1                        build and test
#   .\build.ps1 -Preview pic.png       also keep the picture of the window the self-test draws
#   .\build.ps1 -Version 0.0.1         another version than the playbook's, for trying the Store's self-update

param(
    [string]$Out = (Join-Path $PSScriptRoot '..\playbook\Executables\MoonOS Store.exe'),
    [string]$Preview,
    [string]$Version
)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$fw   = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319'
$csc  = Join-Path $fw 'csc.exe'
if (-not (Test-Path $csc)) { throw "The .NET Framework compiler is missing: $csc" }
$Out = [IO.Path]::GetFullPath($Out)
# The Store carries the playbook's version; its self-update compares that with the releases on GitHub.
if (-not $Version) { $Version = ([xml](Get-Content (Join-Path $here '..\playbook\playbook.conf') -Raw)).Playbook.Version }
if ($Version -notmatch '^\d+(\.\d+){1,3}$') { throw "Not a version number: $Version" }

$work = Join-Path ([IO.Path]::GetTempPath()) ("moonos-store-" + [guid]::NewGuid())
New-Item -ItemType Directory $work | Out-Null
try {
    $lines = @(
        '/nologo', '/target:winexe', '/optimize+', '/platform:anycpu', '/warnaserror+',
        "/out:`"$Out`"",
        "/win32manifest:`"$here\app.manifest`"",
        "/win32icon:`"$here\store.ico`"",
        "/r:`"$fw\WPF\PresentationFramework.dll`"", "/r:`"$fw\WPF\PresentationCore.dll`"", "/r:`"$fw\WPF\WindowsBase.dll`"",
        "/r:`"$fw\System.Xaml.dll`"", "/r:`"$fw\System.Web.Extensions.dll`"",
        "/resource:`"$here\catalog.txt`",catalog.txt",
        "/resource:`"$here\Main.xaml`",Main.xaml",
        "/resource:`"$here\..\..\branding\moonos-icon-256.png`",icon.png"
    )
    foreach ($icon in Get-ChildItem (Join-Path $here 'icons') -Filter '*.png') { $lines += "/resource:`"$($icon.FullName)`",icons.$($icon.Name)" }
    $stamp = Join-Path $work 'version.cs'
    Set-Content $stamp "[assembly: System.Reflection.AssemblyVersion(`"$Version`")]" -Encoding ASCII
    $lines += "`"$here\Store.cs`"", "`"$stamp`""
    $rsp = Join-Path $work 'store.rsp'
    [IO.File]::WriteAllLines($rsp, $lines)

    & $csc "@$rsp"
    if ($LASTEXITCODE -ne 0) { throw "The compiler failed with exit code $LASTEXITCODE" }

    $test = Start-Process -FilePath $Out -ArgumentList '--selftest', "`"$work`"" -Wait -PassThru
    $report = Join-Path $work 'selftest.txt'
    if (Test-Path $report) { Get-Content $report | Write-Host }
    if ($test.ExitCode -ne 0) { throw "The Store's self-test failed (exit code $($test.ExitCode))." }
    if ($Preview) { Copy-Item (Join-Path $work 'store.png') $Preview -Force }
} finally {
    Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "Built $Out $Version ($([math]::Round((Get-Item $Out).Length / 1KB)) KB)"
