# Fetches an icon for every program in catalog.txt that has none yet and saves it as icons\<name>.png (64 px).
# Run it after adding a program; commit the new PNG. The Store itself never downloads icons: they are built in,
# and a program without one shows its first letter.
#
#   .\Get-Icons.ps1            fetch the missing ones
#   .\Get-Icons.ps1 -Force     fetch all of them again
#
# Sources, in this order: $override below, the dashboard-icons set (one consistent style), UniGetUI's icon index.

param([switch]$Force, [int]$Size = 64)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Add-Type -AssemblyName PresentationCore, WindowsBase

$dir   = Split-Path -Parent $MyInvocation.MyCommand.Path
$icons = Join-Path $dir 'icons'
$tmp   = Join-Path ([IO.Path]::GetTempPath()) ("moonos-icons-" + [guid]::NewGuid())
$web   = @{ UseBasicParsing = $true; UserAgent = 'MoonOS-Store-icons'; TimeoutSec = 30 }
$dash  = 'https://cdn.jsdelivr.net/gh/homarr-labs/dashboard-icons'

# Icon file name (see Get-Slug) -> URL, for programs the two indexes miss or get wrong.
$override = @{
    'claude'                 = "$dash/png/claude-ai.png"
    'githubcli'              = "$dash/png/github-light.png"
    'epicgameslauncher'      = "$dash/png/epic-games-light.png"
    'heroicgameslauncher'    = 'https://raw.githubusercontent.com/Heroic-Games-Launcher/HeroicGamesLauncher/main/public/icon.png'
    'ungoogledchromium'      = "$dash/png/chromium.png"
    'torbrowser'             = "$dash/png/tor.png"
    'prusaslicer'            = "$dash/png/prusa-slicer.png"
    'megasync'               = "$dash/png/mega-nz.png"
    # The Store is dark: these take the white variant, or a coloured icon, instead of a black one.
    'unityhub'               = "$dash/png/unity-dark.png"
    'ollama'                 = "$dash/png/ollama-dark.png"
    'riotclient'             = 'https://www.riotgames.com/assets/img/meta/87021767499a895b42bbe1e6a9edaf27/apple-touch-icon-precomposed-180x180.png'
    'sidequest'              = 'https://raw.githubusercontent.com/SideQuestVR/SideQuest/master/build/icons/256x256.png'
    'rustup'                 = "$dash/png/rust-dark.png"
    'tailscale'              = "$dash/png/tailscale-light.png"
    'libreoffice'            = 'https://upload.wikimedia.org/wikipedia/commons/thumb/4/48/LibreOffice_7.5_Main_Icon.svg/250px-LibreOffice_7.5_Main_Icon.svg.png'
    # The indexes have a wrong picture for these two.
    'internxtdrive'          = 'https://internxt.com/favicon.ico'
    'msiafterburner'         = 'https://www.msi.com/favicon.ico'
    'obsstudio'              = 'https://obsproject.com/assets/images/new_icon_small-r.png'
    'shotcut'                = 'https://raw.githubusercontent.com/mltframework/shotcut/master/icons/shotcut-logo-64.png'
    'sharex'                 = 'https://raw.githubusercontent.com/ShareX/ShareX/develop/ShareX/Resources/ShareX_Icon.ico', 'https://getsharex.com/img/ShareX_Logo.png'
    'simplewall'             = 'https://raw.githubusercontent.com/henrypp/simplewall/master/src/res/100.ico'
    'lmstudio'               = 'https://lmstudio.ai/favicon.ico'
    'cursor'                 = 'https://cursor.com/apple-touch-icon.png', 'https://cursor.com/favicon.ico'
    'parsec'                 = 'https://parsec.app/favicon.ico'
    'windhawk'               = 'https://windhawk.net/favicon.ico'
    'crystaldiskinfo'        = 'https://raw.githubusercontent.com/hiyohiyo/CrystalDiskInfo/master/Priscilla/res/DiskInfo.ico', 'https://crystalmark.info/favicon.ico'
    'displaydriveruninstaller' = 'https://www.wagnardsoft.com/favicon.ico'
}

function Get-Slug([string]$Name) { ($Name.ToLower() -replace '[^a-z0-9]', '') }

function Save-Icon([string]$File, [string]$Out) {
    $fs = [IO.File]::OpenRead($File)
    try {
        $decoder = [Windows.Media.Imaging.BitmapDecoder]::Create($fs, 'PreservePixelFormat', 'OnLoad')
        $src = $decoder.Frames | Sort-Object PixelWidth -Descending | Select-Object -First 1
    } finally { $fs.Dispose() }
    $scale = $Size / [Math]::Max($src.PixelWidth, $src.PixelHeight)
    $w = $src.PixelWidth * $scale; $h = $src.PixelHeight * $scale
    $visual = New-Object Windows.Media.DrawingVisual
    [Windows.Media.RenderOptions]::SetBitmapScalingMode($visual, 'HighQuality')
    $dc = $visual.RenderOpen()
    $dc.DrawImage($src, (New-Object Windows.Rect (($Size - $w) / 2), (($Size - $h) / 2), $w, $h))
    $dc.Close()
    $bitmap = New-Object Windows.Media.Imaging.RenderTargetBitmap $Size, $Size, 96, 96, ([Windows.Media.PixelFormats]::Pbgra32)
    $bitmap.Render($visual)
    $encoder = New-Object Windows.Media.Imaging.PngBitmapEncoder
    $encoder.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
    $o = [IO.File]::Create($Out)
    try { $encoder.Save($o) } finally { $o.Dispose() }
}

New-Item -ItemType Directory -Force $icons, $tmp | Out-Null
try {
    $dashNames = @{}
    foreach ($n in (Invoke-RestMethod "$dash/tree.json" @web).png) { $dashNames[($n -replace '\.png$', '')] = $true }
    # Not ConvertFrom-Json: this index has keys that differ only in case, which PowerShell 5.1 refuses.
    Add-Type -AssemblyName System.Web.Extensions
    $json = New-Object Web.Script.Serialization.JavaScriptSerializer
    $json.MaxJsonLength = 64MB
    $index = (Invoke-WebRequest 'https://raw.githubusercontent.com/marticliment/UniGetUI/main/WebBasedData/screenshot-database-v2.json' @web).Content
    $uniget = $json.DeserializeObject($index)['icons_and_screenshots']

    $missing = @()
    foreach ($line in Get-Content (Join-Path $dir 'catalog.txt') -Encoding UTF8) {
        if (-not $line.Trim() -or $line[0] -in '#', '[') { continue }
        $f = $line.Split('|') | ForEach-Object { $_.Trim() }
        $name = $f[0]; $slug = Get-Slug $name
        $out = Join-Path $icons "$slug.png"
        if ((Test-Path $out) -and -not $Force) { continue }

        # The first winget id of the entry, without its publisher: "OBSProject.OBSStudio" -> "obsstudio".
        $first = (($f[2].Split(';')[0].Split('=')[-1]).Split('&')[0]).Trim() -replace '[~^]', ''
        $tail = if ($first.Contains(':')) { '' } else { ($first.Split('.') | Select-Object -Skip 1) -join '.' }
        $tail = $tail.ToLower()
        $kebab = ($name.ToLower() -replace '[^a-z0-9+]+', '-').Trim('-')

        $urls = @()
        if ($override[$slug]) { $urls += @($override[$slug]) }
        foreach ($c in $kebab, $slug, ($tail -replace '\.', '-'), $tail) {
            if ($c -and $dashNames[$c]) { $urls += "$dash/png/$c.png"; break }
        }
        foreach ($c in $tail, ($tail -replace '\.', '-'), ($tail -replace '\.', ''), $slug, $kebab, $name.ToLower()) {
            if (-not $c) { continue }
            if ($uniget.ContainsKey($c) -and $uniget[$c]['icon']) { $urls += $uniget[$c]['icon']; break }
        }

        $done = $false
        foreach ($url in $urls) {
            $raw = Join-Path $tmp $slug
            # Wikimedia only serves thumbnails in a few fixed widths now; 250 is one of them.
            if ($url -like 'https://upload.wikimedia.org/*/thumb/*') { $url = $url -replace '/\d+px-', '/250px-' }
            try {
                Invoke-WebRequest $url -OutFile $raw @web
                Save-Icon $raw $out
                Write-Host "ok    $name  <-  $url"
                $done = $true; break
            } catch { Write-Host "fail  $name  <-  $url  ($($_.Exception.Message))" }
        }
        if (-not $done) { $missing += $name }
    }
    if ($missing) { Write-Host "No icon (the tile shows a letter): $($missing -join ', ')" }
} finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
