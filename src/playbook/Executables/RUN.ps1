# Runs Apply-MoonOS.ps1 with the switches the playbook's feature pages collected in moonos.args.
# Each line of that file is either "Name" (a switch) or "Name=Value".
#
# The scripts are copied to C:\Windows\MoonOS\scripts first and run from there: AME Wizard deletes its
# working folder when it finishes, and Revert-MoonOS.ps1 has to still exist afterwards.

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here 'USERENV.ps1')
if (Test-Path -LiteralPath (Join-Path $here 'moonos.abort')) { Write-Output 'MoonOS was stopped by PRECHECK.ps1; nothing to do.'; exit 0 }
$keep = 'C:\Windows\MoonOS\scripts'

New-Item -ItemType Directory -Force -Path $keep | Out-Null
foreach ($f in 'Apply-MoonOS.ps1', 'Revert-MoonOS.ps1', 'RemoveEdge.ps1', 'ncsi-listener.ps1', 'LATEAPPS.ps1') {
    Copy-Item -LiteralPath (Join-Path $here $f) -Destination $keep -Force
}
Copy-Item -LiteralPath (Join-Path $here 'RemoveMSEdge') -Destination $keep -Recurse -Force

$argsFile = Join-Path $here 'moonos.args'
if (-not (Test-Path $argsFile)) {
    # Without the choices, the script's own defaults would apply: maximum performance power plan, hibernation off,
    # every language font. Fall back to the gentle set instead.
    Write-Output 'moonos.args is missing; using the conservative defaults.'
    Set-Content -Path $argsFile -Value 'NoExplorerRestart', 'SkipPowerScheme', 'KeepHibernation', 'SkipFonts', 'KeepEdge' -Encoding ASCII
}

$params = @{}
foreach ($line in (Get-Content $argsFile)) {
    $name, $value = $line.Trim() -split '=', 2
    if ($name) { $params[$name] = if ($null -ne $value) { $value } else { $true } }
}

Write-Output ("Apply-MoonOS.ps1 " + (($params.GetEnumerator() | ForEach-Object { "-$($_.Key) $($_.Value)" }) -join ' '))
& (Join-Path $keep 'Apply-MoonOS.ps1') @params
exit 0
