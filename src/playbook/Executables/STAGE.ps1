# Lets AME Wizard show what a long script is doing right now.
#
# AME Wizard shows one status line per playbook action, and a script cannot change it. So a long script is started
# in the background and writes a number to a stage file each time it enters a new stage. The playbook then has one
# status line per stage, each followed by a call of this script that returns when that stage is over.
#
#   -Name x -Start 'SCRIPT.ps1 -Arg'   start the script in the background and return at once
#   -Name x -Until 3                   return when the script has reached stage 3 or a later one, or has ended
#   -Name x                            return when the script has ended
#   -Name x -Run 'SCRIPT.ps1 -Arg'     what -Start starts; not for the playbook
#
# A script marks a stage with:   if ($env:MOONOS_STAGE) { Add-Content -LiteralPath $env:MOONOS_STAGE -Value 3 }
#
# The stage file, C:\Windows\MoonOS\stage-<Name>.txt, one item per line:
#   run SCRIPT.ps1 -Arg    written by -Start
#   pid 1234               written by -Start: the background process
#   1, 2, 3...             written by the script
#   end                    written by -Run when the script is done
#
# If the background process is gone and it never reached a stage and never ended (it did not start, or something
# stopped it before it did anything), the script is run here, in the foreground. The status detail is then lost,
# nothing else. A script that dies after its first stage is NOT run again: it may have changed things already.
#
# When PRECHECK.ps1 has written moonos.abort (MoonOS must not go on), a wait ends with exit code 3. custom.yml halts
# the playbook on that, so AME Wizard stops there instead of walking through every later stage.

param([Parameter(Mandatory)][string]$Name, [string]$Start, [string]$Run, [int]$Until = [int]::MaxValue, [string]$Dir = 'C:\Windows\MoonOS')

$file = Join-Path $Dir "stage-$Name.txt"
$env:MOONOS_STAGE = $file

function Invoke-Script([string]$Line) {
    $parts = @($Line -split ' ')
    $rest = @($parts | Select-Object -Skip 1)   # an array even for one argument: a splatted string goes in letter by letter
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot $parts[0]) @rest
    Add-Content -LiteralPath $file -Value 'end' -Encoding ASCII
}

function Leave([string]$Text) {
    Write-Output $Text
    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'moonos.abort')) { Write-Output 'MoonOS was stopped by PRECHECK.ps1.'; exit 3 }
    exit 0
}

if ($Run) { Invoke-Script $Run; exit 0 }

if ($Start) {
    New-Item -ItemType Directory -Force -Path $Dir | Out-Null
    Set-Content -LiteralPath $file -Value "run $Start" -Encoding ASCII
    try {
        $p = Start-Process -FilePath powershell.exe -PassThru -WindowStyle Hidden -WorkingDirectory $PSScriptRoot `
            -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Name $Name -Dir `"$Dir`" -Run `"$Start`""
        Add-Content -LiteralPath $file -Value "pid $($p.Id)" -Encoding ASCII
        Write-Output "$Start started in the background (process $($p.Id))."
    } catch { Write-Output "$Start could not be started in the background: $($_.Exception.Message)" }
    exit 0
}

while ($true) {
    # Nothing while the file is being written; the next round reads it.
    $lines = try { @(Get-Content -LiteralPath $file -ErrorAction Stop) } catch { @() }
    if ($lines) {
        $stages = @($lines | Where-Object { $_ -match '^\d+$' } | ForEach-Object { [int]$_ })
        if ($lines -contains 'end') { Leave "$Name has ended." }
        if ($stages -and ($stages | Measure-Object -Maximum).Maximum -ge $Until) { Leave "$Name reached stage $Until." }
        $procId = ($lines | Where-Object { $_ -match '^pid \d+$' } | Select-Object -First 1) -replace '\D'
        $alive = $procId -and (Get-Process -Id $procId -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -eq 'powershell' })
        if (-not $alive) {
            # It may have ended between the read above and this check: look once more before deciding.
            Start-Sleep -Milliseconds 300
            if ((Get-Content -LiteralPath $file -ErrorAction SilentlyContinue) -contains 'end') { Leave "$Name has ended." }
            if ($stages) { Leave "$Name stopped after stage $(($stages | Measure-Object -Maximum).Maximum) without finishing. See C:\Windows\MoonOS\install.log." }
            $line = ($lines | Where-Object { $_ -like 'run *' } | Select-Object -First 1) -replace '^run '
            Write-Output "$Name is not running in the background; running $line here instead."
            Invoke-Script $line
            Leave "$Name has ended."
        }
    } elseif (-not (Test-Path -LiteralPath $file)) { Write-Output "No stage file for $Name; nothing to wait for."; exit 0 }
    Start-Sleep -Milliseconds 400
}
