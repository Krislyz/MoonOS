# MoonOS

A quiet Windows 11. MoonOS is an AME Wizard playbook that switches off telemetry, closes Microsoft's background
connections, sets up a firewall that blocks only what phones home, and clears out the small annoyances.

It also takes Home and Pro down to what an LTSC install has: the preinstalled consumer apps, OneDrive and the
promoted Start menu pins go, and the edition is switched to IoT Enterprise so that every privacy policy is
honoured. **The switch deactivates Windows**; see "About the edition switch".

Registry, service and task changes are exported to `C:\Windows\MoonOS\backups` first, and `Revert-MoonOS.ps1` can
put them back. Removed apps are not restored by it; they come back from the Microsoft Store.

Everything MoonOS keeps on the PC lives in `C:\Windows\MoonOS`: its scripts, backups, logs, the connectivity
listener and the wallpaper. The one exception is the MoonOS Store, in `C:\Program Files\MoonOS`.

The settings come from the AtlasOS 0.5.0 playbook, minus the parts that caused trouble on a real machine and plus
the fixes that trouble led to. `MANIFEST.md` lists every change and where it came from.

## Build

```powershell
.\build.ps1
```

This writes `MoonOS.apbx` next to the script. It needs 7-Zip or NanaZip. Use `.\build.ps1 -Test` for a build
without the 7 day install age limit, for trying it again and again on a test VM.

The build also compiles the MoonOS Store from `src\store` with the C# compiler that ships with Windows; no SDK is needed.
The Store gets the playbook's version number. A release carries both `MoonOS.apbx` and `MoonOS Store.exe`; installed
Stores update themselves from the latter, so the version in `playbook.conf` must go up with every release.

## Install

1. Clean install Windows 11 24H2 or newer (build 26100.1742 at the lowest; there is no upper limit) with a local account. Any edition works: Home, Pro, Enterprise,
   IoT Enterprise and IoT Enterprise LTSC. MoonOS is built for IoT Enterprise, the current release and LTSC alike.
2. Install your drivers and run Windows Update until nothing is pending. MoonOS checks this itself. If updates are still outstanding it installs them, restarts the PC and asks you to run it again; while a restart is pending it refuses to start. Do this within a week: MoonOS refuses
   to run on an install that is more than 7 days old, so that nothing from earlier use is carried over. AME Wizard's requirements page asks for a fresh install as well: it wants one of at most 40 hours, and lets you click past that; the 7 days cannot be skipped.
3. Open AME Wizard, drag `MoonOS.apbx` onto it and follow the pages. It will ask you to turn off the Windows
   Security toggles first; Tamper Protection has to be off for the Defender settings to apply.
4. Reboot when it finishes, then turn Tamper Protection back on. MoonOS turns real-time protection back on
   itself, before it installs any program; Tamper Protection is the one switch Windows does not let a script set.

While MoonOS runs, AME Wizard's status line names the stage it is in: the Windows Update check, the restore point,
each group of settings, each download and each group of runtimes. A stage that does not apply (no updates missing,
Edge kept) passes by in a moment.

Everything the install steps print is also written to `C:\Windows\MoonOS\install.log`.

On Windows Home the edition switch takes two runs: the first one switches Home to Pro and restarts the PC, the
second one switches Pro to IoT Enterprise and applies everything else.

### About the edition switch

**Switching the edition deactivates Windows.** The switch installs Microsoft's generic key for the target edition and nothing more.
Afterwards Windows needs an IoT Enterprise licence; a Home or Pro licence does not carry over. MoonOS always
switches; there is no option to keep the edition. A PC that is already on IoT Enterprise or an LTSC edition is
left alone. IoT Enterprise LTSC cannot be reached by a key switch; it needs its own install media.

## Options

AME Wizard allows at most 4 options on a page (3 with a note line, 2 with two), so the browsers are spread over two pages.

| Page | Option | Default | Notes |
|---|---|---|---|
| Power | Maximum performance power plan | on | For desktops. Costs battery life on a laptop: untick it there. |
| Power | Disable hibernation | on | Fast Startup is turned off either way. |
| Power | Disable Core Isolation | off | Turns off VBS, memory integrity, Credential Guard and LSA protection. |
| Updates | Block driver updates from Windows Update | off | Also blocks Wi-Fi and Bluetooth drivers. |
| Updates | Install Microsoft Store | on | For LTSC editions, which ship without it. |
| Updates | Install every language font | on | About 210 MB from Microsoft's CDN, a few seconds. See "Fonts". |
| Firewall and looks | Glass taskbar | on | Installs TranslucentTB, a small open-source tray program, preset to blurred glass with a navy tint. Dark mode and the MoonOS colours are always applied. |
| Firewall and looks | ImageGlass as the default image viewer | on | Open source. LTSC has no Photos app. Made the default for jpg, png, gif, bmp, webp, tif and ico; see "File defaults" in `MANIFEST.md`. |
| Network | Install simplewall with the MoonOS preset | on | Outbound open, inbound prompts, Windows telemetry blocked. |
| Edge | Remove Edge and keep WebView2, remove both, or keep both | remove Edge, keep WebView2 | Without WebView2, apps built on it stop working (Xbox app, Photos editor, Teams and others). A kept Edge is debloated by policy. A kept WebView2 fetches no experiments from Microsoft; DRM video in WebView2 apps keeps working. |
| Stream audio fix | Yes or no | yes | Known Windows bug: apps built on WebView2 can be silent when their window is streamed or recorded (Discord, OBS). The fix makes WebView2 play app sound from its main process, at the cost of its audio sandbox. No effect when WebView2 is removed. |
| Browser (two pages) | Waterfox, Firefox, Brave (debloated) on the first; LibreWolf, Ungoogled Chromium, Opera or none on the second, reached through "Another browser" | Waterfox | Downloaded from its maker and checked before it runs. If it cannot be installed, ungoogled Chromium with DuckDuckGo is installed instead. |
| winget | No question; always installed | | LTSC ships without it. Taken from the winget-cli GitHub release (bundle, dependencies, licence), SHA-256 and Microsoft signature checked. Skipped when winget already works. |
| Runtimes | No question; always installed | | Every Visual C++ runtime from 2005 to 2022 (32 and 64 bit), the .NET 10 desktop runtime and the DirectX June 2010 libraries, so games and apps do not stop to install them. Through winget where it exists, otherwise straight from Microsoft, signature checked. |
| Connectivity | Windows check, or private check | Windows | The private check answers the Windows connectivity probe locally, so nothing goes to Microsoft. Public Wi-Fi login pages then no longer open by themselves. |

## MoonOS Store

![MoonOS Store](branding/moonos-store.png)

MoonOS installs no programs for you. It leaves a small picker instead: **MoonOS Store** in the Start menu and on the desktop
(`C:\Program Files\MoonOS\MoonOS Store.exe`). Tick programs, press Install. It also updates and removes them.

- 142 programs in 16 categories, and a Recommended page with one good pick for each everyday need.
- The search looks through every category, whichever page is open.
- winget does the work: each installer comes from its maker and is checked against the hash in Microsoft's package
  list. Ungoogled Chromium comes from its GitHub release, checked by SHA-256, because winget's copy lags by weeks.
- It asks for administrator rights once per batch, and only when a picked program installs for all users.
  Per-user programs (Discord, Spotify, Telegram and the like) are installed without them.
- Installed and Updates pages show what is on the PC, from winget's own list; "Update all" does what it says.
- When an installer opens a window of its own and waits for an answer, the row says so. An uninstall counts as
  done only when the program is really gone, and it takes along what the program's own uninstaller leaves
  behind where the catalogue names it (Riot: Vanguard and the Riot Client).
- It keeps itself current. At start it looks at the MoonOS releases on GitHub; a newer Store is downloaded,
  checked against the SHA-256 GitHub lists, put in place and started. Under Program Files that asks for
  administrator rights once per update. The exe is not code signed: the update is as trustworthy as this
  repository's releases.
- Icons are built into the exe. The Store contacts nothing but winget's sources and GitHub (ungoogled Chromium,
  its own updates).
- A failed install says why in plain words; the full winget output is in `%LOCALAPPDATA%\MoonOS Store\store.log`.

It is one exe of about 500 KB and needs only the .NET Framework that Windows ships with. It also runs on a PC
without MoonOS, as long as winget is there.

To add a program, add a line to `src\store\catalog.txt` (the format is described at its top), run
`src\store\Get-Icons.ps1` to fetch its icon, and build. `src\store\build.ps1` builds the Store alone and runs its
self-test.

## What gets removed

Always, on every edition where it is present (LTSC has none of it):

- Preinstalled apps: Copilot, Widgets, Teams, Outlook, Office hub, OneNote, To Do, Clipchamp, Dev Home, Power
  Automate, News, Weather, Solitaire, Sticky Notes, People, Skype, Cortana, Get Help, Tips, Feedback Hub, Maps,
  Clock, Sound Recorder, Films & TV, Paint 3D, 3D Viewer, Mixed Reality Portal, Family, Phone Link, Whiteboard,
  Journal, the Xbox app, Game Bar and the other Xbox components, and the promoted third-party apps.
- OneDrive, unless someone already has files in a OneDrive folder.
- The Recall feature, where the PC has it.
- The promoted pins in the Start menu (not on LTSC, which has none).

Windows delivers some of these apps only after setup has finished, so a logon task removes the same list again for two weeks. If you reinstall one of them on purpose in that time, delete the task "MoonOS late app cleanup" in Task Scheduler first.

Kept: Microsoft Store, App Installer, Notepad, Paint, Photos, Calculator, Snipping Tool, Terminal, Media Player,
Camera and the media codecs.

## Fonts

Windows downloads the fonts for other languages on demand; MoonOS turns that service off, so it installs them up
front instead. Adding them as Windows capabilities is slow, and not because of the download: servicing takes about
a minute per pack. MoonOS therefore fetches Microsoft's 24 font packs from Microsoft's CDN, checks each against its
published SHA-256 and Microsoft's signature, and copies the font files into `C:\Windows\Fonts`. That takes seconds.
The list of download links comes from UUP dump; the files themselves come from Microsoft. Windows does not list
fonts installed this way under optional features. If the fast route fails, Windows Update is used, the slow way.

## What differs from Atlas

- The UAC prompt stays on the secure desktop. Atlas turns that off, and the prompt can then open behind other windows.
- Delivery Optimization is set to HTTP-only instead of being disabled. Store and MSIX installs stream through that
  service and fail with `0x80070422` without it.
- Time syncs with `time.cloudflare.com`.
- Driver updates are left on unless you ask otherwise. With them blocked, a MediaTek Bluetooth adapter sat on
  Microsoft's generic driver and never started.
- Defender's block-at-first-sight setting is not touched. Defender reports a change to it as a threat.
- On editions without Xbox Game Bar, its URL protocols point at a no-op, so starting a game no longer asks you to
  find an app for `ms-gamingoverlay`.
- The firewall preset is permissive on purpose. A default-deny preset broke every game and launcher.

## Undo

MoonOS creates a restore point named "Before MoonOS" before it changes anything. That is the coarse way back: it restores system files and the registry, but not removed Store apps or the edition. The finer way is the script below.

```powershell
Set-ExecutionPolicy -Scope Process Bypass
C:\Windows\MoonOS\scripts\Revert-MoonOS.ps1
```

Run it from an elevated PowerShell and reboot. It does not undo: simplewall (use its own uninstaller), the wallpaper
(pick another in Settings), the Game Bar presence writer registration, removed apps and OneDrive (reinstall them
from the Microsoft Store or their makers), Edge and WebView2 (`-ReinstallEdge` brings Edge back), the edition
switch (enter your own product key in Settings to go back), the MoonOS Store (delete `C:\Program Files\MoonOS`
and its Start menu and desktop shortcuts), and the block on Outlook, Dev Home and Teams being reinstalled by Windows Update. Fonts stay unless you pass `-RemoveFonts`.

## Layout

```
src/playbook/playbook.conf            name, description, option pages
src/playbook/playbook.png             256x256 icon shown in AME Wizard (placeholder for now)
src/playbook/Configuration/custom.yml what runs, in order
src/playbook/Executables/             PRECHECK.ps1 checks the install age and switches the edition;
                                      Apply-MoonOS.ps1 does the work; RUN.ps1 passes it the chosen options;
                                      BROWSER.ps1 installs the chosen browser (winget first, checked direct download as fallback);
                                      APPS.ps1 installs winget, the runtimes, ImageGlass, the MoonOS Store and the glass taskbar; WINGET.ps1 is their shared helper;
                                      ASSOC.ps1 makes a program the default for file types;
                                      STAGE.ps1 lets the status line follow a long script stage by stage;
                                      RemoveMSEdge\ holds the Edge and WebView2 removal scripts;
                                      WALLPAPER.ps1 sets moonos-wallpaper.png as the desktop background;
                                      FIREWALL.ps1 installs simplewall and writes the preset;
                                      DEFENDER.ps1 turns real-time protection back on before the programs are installed
src/store/                            the MoonOS Store: Store.cs (logic), Main.xaml (window), catalog.txt (programs),
                                      icons\ (built in), Get-Icons.ps1 (fetches missing icons), build.ps1
```

## Credits and licence

GPL-3.0, like the projects it builds on: [AtlasOS](https://github.com/Atlas-OS/Atlas) for the settings,
he3als's EdgeRemover for `RemoveEdge.ps1` (used only to reinstall Edge),
[Remove-MS-Edge](https://github.com/ShadowWhisperer/Remove-MS-Edge) by ShadowWhisperer for the Edge and WebView2
removal (CC0, bundled unmodified in `RemoveMSEdge`), massgrave.dev for the Home to Pro edition call, and
[simplewall](https://github.com/henrypp/simplewall) by Henry++, whose installer is bundled unmodified. MoonOS is
not affiliated with or supported by any of them.
