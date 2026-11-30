<#
.SYNOPSIS
    Loopback replacement for the Windows connectivity probe (NCSI).

.DESCRIPTION
    Windows decides whether it is "online" by fetching http://www.msftconnecttest.com/connecttest.txt and
    comparing the body to "Microsoft Connect Test". Apply-MoonOS.ps1 points that probe at
    http://localhost/connecttest.txt instead. This listener answers it, but only after confirming real
    reachability itself: a TCP connect to Quad9's and Mullvad's DNS-over-HTTPS endpoints on port 443.
    Nothing is sent to Microsoft. If none of the check targets answer, the listener replies 503 and
    Windows shows the "no internet" state, which is the honest answer.

    Runs as SYSTEM from the scheduled task "MoonOS NCSI Listener". Results are cached for
    CacheSeconds so repeated probes do not hammer the check targets.

.PARAMETER Port
    Loopback port to listen on. Must match ActiveWebProbeHost in the NCSI registry key. Default 80.

.PARAMETER CacheSeconds
    How long a reachability verdict is reused. Default 20.
#>
param(
    [int]$Port = 80,
    [int]$CacheSeconds = 20
)

$ErrorActionPreference = 'Continue'
$logDir = 'C:\Windows\MoonOS\ncsi'
$logFile = Join-Path $logDir 'listener.log'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null

function Log([string]$m) {
    try {
        if ((Get-Item $logFile -ErrorAction SilentlyContinue).Length -gt 512KB) { Remove-Item $logFile -Force -ErrorAction SilentlyContinue }
        Add-Content -LiteralPath $logFile -Value ('[{0}] {1}' -f (Get-Date -Format 's'), $m) -Encoding UTF8
    } catch { }
}

# Check targets: Quad9 primary and secondary, Mullvad primary and secondary. Port 443 is their DoH endpoint.
$targets = @(
    @{ Host = '9.9.9.9';         Port = 443; Name = 'Quad9' },
    @{ Host = '149.112.112.112'; Port = 443; Name = 'Quad9 secondary' },
    @{ Host = '194.242.2.2';     Port = 443; Name = 'Mullvad' },
    @{ Host = '194.242.2.3';     Port = 443; Name = 'Mullvad adblock' }
)

function Test-Reachable {
    foreach ($t in $targets) {
        $client = New-Object System.Net.Sockets.TcpClient
        try {
            $ar = $client.BeginConnect($t.Host, $t.Port, $null, $null)
            if ($ar.AsyncWaitHandle.WaitOne(1500, $false) -and $client.Connected) {
                $client.Close()
                return $t.Name
            }
        } catch { }
        finally { try { $client.Close() } catch { } }
    }
    return $null
}

$script:lastCheck = [DateTime]::MinValue
$script:lastVerdict = $null

function Get-Verdict {
    if (((Get-Date) - $script:lastCheck).TotalSeconds -lt $CacheSeconds) { return $script:lastVerdict }
    $script:lastVerdict = Test-Reachable
    $script:lastCheck = Get-Date
    return $script:lastVerdict
}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://localhost:$Port/")
try {
    $listener.Start()
} catch {
    Log "Failed to bind localhost:$Port : $($_.Exception.Message)"
    exit 1
}
Log "Listening on localhost:$Port"

$body = [Text.Encoding]::ASCII.GetBytes('Microsoft Connect Test')
while ($listener.IsListening) {
    try {
        $ctx = $listener.GetContext()
        $req = $ctx.Request
        $res = $ctx.Response
        $via = Get-Verdict
        if ($via) {
            $res.StatusCode = 200
            $res.ContentType = 'text/plain'
            $res.ContentLength64 = $body.Length
            $res.OutputStream.Write($body, 0, $body.Length)
        } else {
            $res.StatusCode = 503
            $res.ContentLength64 = 0
        }
        $res.OutputStream.Close()
        Log ('{0} {1} -> {2}' -f $req.HttpMethod, $req.RawUrl, $(if ($via) { "200 via $via" } else { '503 unreachable' }))
    } catch {
        Log "Request error: $($_.Exception.Message)"
        Start-Sleep -Milliseconds 200
    }
}
