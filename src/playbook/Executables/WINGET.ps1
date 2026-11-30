# Shared by BROWSER.ps1, APPS.ps1 and FIREWALL.ps1 (dot-sourced).
#
# winget is the first choice for every install: it fetches the current version, checks the installer against the
# hash in Microsoft's package list, and knows each installer's silent switches. Each caller keeps its own direct
# download as the fallback, for when winget is missing (LTSC without the Store) or fails.

function Install-WithWinget {
    # Returns $true when the package is installed afterwards. Messages go to the host, not the pipeline, so the
    # return value stays a clean boolean.
    param([Parameter(Mandatory)][string]$Id, [string]$Source = 'winget', [int]$Minutes = 20)
    $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
    if (-not $winget) { Write-Host 'winget is not available on this PC; using the direct download instead.'; return $false }
    Write-Host "winget install $Id"
    # --no-upgrade: a package that is already there is left as it is instead of being upgraded.
    $arguments = "install --id $Id --exact --source $Source --silent --no-upgrade --accept-package-agreements --accept-source-agreements --disable-interactivity"
    $p = Start-Process -FilePath $winget.Source -ArgumentList $arguments -PassThru -WindowStyle Hidden
    $null = $p.Handle
    if (-not $p.WaitForExit($Minutes * 60000)) {
        $p.Kill()
        Write-Host "winget did not finish within $Minutes minutes; using the direct download instead."
        return $false
    }
    # 0 = installed. 0x8A150061 = already installed. 0x8A15002B = already installed, nothing newer to offer.
    if ($p.ExitCode -in 0, -1978335135, -1978335189) { Write-Host "winget: $Id is installed."; return $true }
    Write-Host ('winget failed with exit code 0x{0:X8}; using the direct download instead.' -f $p.ExitCode)
    return $false
}
