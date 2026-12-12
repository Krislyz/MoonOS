# Manifest

Every change MoonOS makes, grouped by section, with where it came from. Paths under `tweaks/` and `atlas/` are relative
to `src/playbook/Configuration/` in the AtlasOS repository; `.cmd`, `.ps1` and `.yaml` names are files under its
`src/playbook/Executables/` or `src/sxsc/`. Entries marked *Microsoft* come from the "Manage connections from Windows
operating system components to Microsoft services" and "Configure Windows diagnostic data" documents. Entries marked
MoonOS are fixes found while running this set on a real machine.

Sections 2 to 11 are applied by `Apply-MoonOS.ps1`. A few of its registry writes are refused even to an administrator, because the keys belong to TrustedInstaller (`DisableDiagnosticTracing`, `DisableWerReporting`, the Windows Search `RespectPowerModes` value, the settings banner provider, the `TrkWks` service). The script queues those in `ti-pending.json`, and `TI.ps1`, which the playbook runs as TrustedInstaller, applies them. On the first real install they were logged as done although they had failed. The firewall preset at the end is applied by `FIREWALL.ps1`.

## Precheck (`PRECHECK.ps1`, runs first)

| Change | Source |
|---|---|
| MoonOS stops, changing nothing, on a Windows build lower than 26100.1742 (the 24H2 and LTSC 2024 install media). There is no upper limit and no list of allowed builds | MoonOS |
| MoonOS stops, changing nothing, when Windows was installed more than 7 days ago (`InstallDate`). It writes `moonos.abort`, which makes every later script exit | MoonOS |
| MoonOS stops, changing nothing, while a Windows Update restart is pending. It then asks Windows Update online what is still to be installed and installs it (limit: two hours). When the updates need a restart, MoonOS restarts the PC after about two minutes and has to be run again; when the install fails, MoonOS stops and names the updates. Not counted: Defender definitions, feature upgrades, optional updates, drivers. If Windows Update cannot be asked within four minutes, MoonOS goes on | MoonOS. AME Wizard's own `NoPendingUpdates` requirement is not used: it never looks online, and it stopped a PC on which Windows Update had nothing to install |
| A restore point named "Before MoonOS" is created before the first change. System Protection is switched on for the system drive for it, and the 24-hour limit on restore points is lifted for that one call. If it cannot be created, MoonOS goes on and says so in its closing reminder | MoonOS |
| Optional: Pro and its relatives switched to IoT Enterprise by installing Microsoft's generic IoT Enterprise key (takes effect at once; needs the `IoTEnterprise` licence files, present on build 26100) | MoonOS |
| Optional: Home switched to Pro first, through the DISM set-edition call with Microsoft's generic Pro key, followed by a restart; the IoT Enterprise step happens on the next run | MoonOS; call worked out by massgrave.dev's edition changer |
| IoT Enterprise, IoT Enterprise LTSC and Enterprise LTSC are left alone. Windows is not activated by any of this | MoonOS |

## Section 2: Telemetry and diagnostic data

| Change | Source |
|---|---|
| DiagTrack service disabled and stopped | `atlas/services.yml` |
| InventorySvc (Inventory and Compatibility Appraisal) disabled and stopped | `atlas/components.yml` removes the appraiser component; on LTSC the service stays registered and Automatic, so it is disabled instead |
| AllowTelemetry 0 in both policy locations and WOW6432Node, MaxTelemetryAllowed 0, device name excluded, event transcript off, autologger Start 0, ETL logs deleted | `tweaks/privacy/telemetry/disallow-data-collection.yml` |
| DisableOneSettingsDownloads, LimitDiagnosticLogCollection, LimitDumpCollection | *Microsoft* |
| DisableDiagnosticTracing | `tweaks/privacy/telemetry/disable-diagnostic-tracing.yml` |
| CEIP disabled (AppV and SQMClient) | `tweaks/privacy/telemetry/disable-ceip.yml` |
| NoGenTicket (KMS validation telemetry) | `tweaks/privacy/telemetry/disable-activation-telemetry.yml` |
| Ink, text, contacts harvesting, typing insights, TIPC off | `tweaks/privacy/telemetry/disable-input-telemetry.yml` |
| Physical-keyboard text suggestions, multilingual suggestions, autocorrect and touch-keyboard prediction off | user preference, not Atlas |
| Program Compatibility Assistant, inventory, AIT, UAR off; PcaSvc disabled | `tweaks/privacy/disable-pca.yml`, `atlas/services.yml` |
| PerfTrack scenario off | `tweaks/privacy/disable-perf-track.yml` |
| Experimentation off | `tweaks/privacy/disable-experimentation.yml` |
| Device Health Attestation off | `tweaks/privacy/disable-device-monitoring.yml` |
| Tasks disabled: PcaPatchDbTask, Compatibility Appraiser, StartupAppTask, UCPD velocity, DiskDiagnosticDataCollector, Consolidator, UsbCeip, UsageDataReporting; Ubpm maintenance entry removed | `tweaks/debloat/disable-scheduled-tasks.yml` |
| Tasks disabled: Device Information\Device and Device User, Siuf DmClient tasks, Autochk\Proxy, NetTrace, PI\Sqm-Tasks, WER QueueReporting | Stand-ins for components that `Atlas-NoTelemetry.yaml` deletes; on LTSC the components stay and their tasks are disabled instead |
| MSRT infection reporting and heartbeat off | `tweaks/qol/windows-update/disable-msrt-telemetry.yml` |
| POWERSHELL_TELEMETRY_OPTOUT and DOTNET_CLI_TELEMETRY_OPTOUT machine environment variables | `tweaks/qol/config-powershell.yml`, `tweaks/privacy/telemetry/disable-dotnet-cli-telemetry.yml` |
| NVIDIA control panel opt-out, Office telemetry off | `tweaks/privacy/apps/disable-nvidia-telemetry.yml`, `disable-office-telemetry.yml` |

## Section 3: Privacy

| Change | Source |
|---|---|
| Advertising ID off, sync provider notifications off | `tweaks/privacy/advertising/*` |
| Activity feed, upload, and publish off; app launch tracking off; NoInstrumentation | `tweaks/privacy/disable-activity-feed.yml`, `disallow-user-activity-upload.yml`, `disable-app-launch-tracking.yml`, `disable-user-tracking.yml` |
| Lock screen camera off, online speech off, speech model updates off, OOBE privacy experience off, RSoP logging off, tailored experiences off, language list fingerprinting opt-out | `tweaks/privacy/*` |
| Microsoft accounts blocked from being added (NoConnectedUser 1) | `tweaks/privacy/disallow-ms-accounts.yml` |
| App diagnostics, location, and account info capabilities denied | `tweaks/privacy/config-app-permissions.yml` |
| Windows Media Player online features and usage tracking off | `tweaks/privacy/config-windows-media-player.yml` |
| Settings sync disabled by policy and per group; finish-setup suggestions off; message cloud sync off | `tweaks/privacy/cloud/*` |
| Bing and cloud search off, search history off, web results off, search box suggestions off, taskbar search as icon | `tweaks/privacy/search-settings.yml`, `Disable Web Search (default).cmd` |
| Location service and Maps broker disabled; Find My Device off; location prompts off | `Disable Location (default).cmd` |
| Content Delivery Manager suggestions, preinstalled apps, Spotlight, welcome experience, tips, consumer features off; lock screen overlays off | `tweaks/debloat/config-content-delivery.yml`, `Disable Windows Spotlight (default).cmd`, `tweaks/qol/disable-tips.yml`, `tweaks/qol/appearance/atlas-theme.yml`, *Microsoft* |
| Feedback prompts off | `tweaks/qol/disable-windows-feedback.yml` |
| Online tips off | `tweaks/qol/disable-settings-tips.yml` |
| Recall, Copilot, Widgets, News and Interests policies off (inert on LTSC, kept for parity) | `tweaks/privacy/disable-recall-snap.yml`, `tweaks/qol/taskbar/disable-copilot.yml`, `Disable Widgets (default).cmd` |
| Windows Insider restricted and page hidden | `tweaks/qol/windows-update/disable-insider.yml` |

## Section 4: Outbound channel closure

| Change | Source |
|---|---|
| Windows Update notify-only (AUOptions 2) | `Disable Automatic Updates (default).cmd` |
| No auto reboot with logged-on users; no power management wake for updates | `tweaks/qol/windows-update/disable-auto-reboot.yml` |
| Update nag switches off | `tweaks/qol/windows-update/disable-nagging.yml` |
| Feature updates pinned to the installed version | `tweaks/qol/windows-update/disable-feature-updates.yml` |
| Delivery Optimization download mode 0 (no peer-to-peer); DoSvc left at Manual, not disabled, because MSIX and Store app installs including Claude Desktop updates stream through it and fail with 0x80070422 otherwise | `tweaks/qol/windows-update/disable-delivery-optimization.yml`, *Microsoft* |
| Store auto-updates off, Store app archiving off | `tweaks/qol/disable-store-auto-updates.yml`, `Disable Store App Archiving (default).cmd` |
| Optional: drivers excluded from Windows Update, driver searching off, device metadata off | `Disable Drivers from Windows Update.reg` |
| Windows Error Reporting policies off, service disabled, service registration deleted (optional keep) | `tweaks/privacy/disable-win-error-reporting.yml`, `atlas/services.yml`; deletion mirrors the observed effect of `Atlas-NoTelemetry.yaml` removing the Feedback-Service component that hosts `wersvc.dll` |
| NTP peer set to `time.cloudflare.com` | `tweaks/misc/config-time.yml`; `nts.netnod.se` and `ntp.se` were unreachable in testing, and Windows cannot speak NTS anyway |
| NCSI: Listener mode points the web probe at localhost and the DNS probe at Quad9; Passive mode disables active probing | `ncsi-listener.ps1`, *Microsoft* NCSI reference |
| Device metadata retrieval off | *Microsoft* |
| Font providers off | *Microsoft* |
| Disk health model downloads off | *Microsoft* |
| Offline maps downloads and untriggered traffic off | *Microsoft* |
| Cross-device clipboard sync and cloud clipboard upload off; local clipboard history (Win+V) left on | *Microsoft* |
| App URI handlers off | *Microsoft* |
| Connected Devices Platform off | *Microsoft* |
| Teredo disabled | *Microsoft* |

## Section 5: Defender local-only

| Change | Source |
|---|---|
| MAPSReporting 0, SubmitSamplesConsent 2 (never), PUA block on. Block-at-first-sight is left alone: Defender reports changes to it as `VirTool:Win32/DefenderTamperingRestore`, and it is inert with cloud protection off | `Set-MpPreference` |
| Real-time protection turned back on (`DisableRealtimeMonitoring` false) once the settings are applied, before the runtimes, the browser and the apps are downloaded. AME Wizard has the user switch it off to start | MoonOS, `DEFENDER.ps1` |
| SmartScreen off for Explorer and policy; Store app SmartScreen off | `Atlas-Defender-Remover.yaml` registry keys, applied without removing components |
| Enhanced Phishing Protection off | *Microsoft* WTDS policies |
| Family options, Device performance and health, Account protection pages hidden | `tweaks/debloat/hide-unused-security-pages.yml` |
| Security Health tray removed from startup | `Remove Security Tray from Startup (default).cmd` |

Not replicated: hiding the App and browser control page (`Hide App and Browser Control (default).cmd`).

## Section 6: Performance

| Change | Source |
|---|---|
| MMCSS SystemResponsiveness 10 | `tweaks/performance/config-mmcss.yml` |
| Win32PrioritySeparation 0x26 | `tweaks/performance/system/win32-priority-separation.yml` |
| Fault Tolerant Heap reset and disabled | `tweaks/performance/disable-fth.yml` |
| Background apps off | `tweaks/performance/disable-background-apps.yml` |
| NTFS last access off, 8.3 names off | `tweaks/performance/system/optimize-ntfs.yml` |
| SleepStudy, processor power, and user mode power diagnostic logs off; AnalyzeSystem task disabled | `tweaks/performance/disable-sleep-study.yml` |
| Automatic maintenance may not wake the machine | `tweaks/performance/config-automatic-maintenance.yml` |
| Search indexer respects power modes | `tweaks/performance/respect-power-modes-search.yml` |
| Automatic folder type discovery off | `Disable Automatic Folder Discovery (default).cmd` |
| Boot menu timeout 10, legacy boot menu | `tweaks/qol/bcdedit-tweaks.yml` |
| Reserved storage off | `tweaks/debloat/disable-reserved-storage.yml` |
| OneSyncSvc, TrkWks, diagnostics hub, GpuEnergyDrv disabled | `atlas/services.yml` |
| Shutdown timeouts 2000 ms, startup delay 0 | `tweaks/qol/startup-shutdown/*` |
| Storage Sense configured, SilentCleanup task enabled | `tweaks/debloat/config-storage-sense.yml` |
| PowerShell assemblies precompiled with ngen | `NGEN.ps1` via `tweaks/scripts/script-ngen.yml` |

Not replicated: `disable-paging.yml` (Atlas has it commented out as placebo), timer resolution forcing (opt-in in the Atlas folder).

## Section 7: Network hardening

| Change | Source |
|---|---|
| SMB client, SMB server, LLDP, and Link-Layer Topology bindings disabled on all adapters; NetBIOS over TCP/IP off; NetBT driver disabled; network profile Public; File and Printer Sharing and Network Discovery firewall rules disabled | `DisableFileSharing.ps1`, `atlas/services.yml` |
| Network navigation pane hidden in Explorer | `Disable Network Navigation Pane (default).cmd` |
| SMB bandwidth throttling off | `tweaks/networking/shares/disable-smb-bandwidth-throttling.yml` |
| Null session access restricted, anonymous enumeration restricted, anonymous SAM enumeration blocked | `tweaks/networking/shares/restrict-anonymous-*.yml`, `tweaks/security/block-anonymous-enum-sam.yml` |
| Remote Assistance off and its firewall group disabled | `tweaks/security/disable-remote-assistance.yml` |
| Windows Platform Binary Table execution off | `tweaks/qol/system/disable-wpbt.yml` |
| Network Location Wizard off | `tweaks/qol/shell/disable-network-location-wizard.yml` |
| Adapter keywords AutoDisableGigabit, ApCompatMode, SipsEnabled, ReduceSpeedOnPowerDown, DMACoalescing set to 0 where present | `Reset Network to Atlas Default.cmd` |

Not replicated: LLMNR disable (commented out in `tweaks.yml` for compatibility).

## Section 8: Isolation-reducing tweaks (skip with `-SkipIsolationTweaks`)

| Change | Source |
|---|---|
| SvcHostSplitDisable 1 on every non-Xbox service | `tweaks/performance/system/disable-service-host-split.yml` |
| User Choice Protection Driver disabled | `atlas/services.yml` |
| UAC stays on the secure desktop (PromptOnSecureDesktop 1, ConsentPromptBehaviorAdmin 2). Atlas turns the secure desktop off; with it off the prompt can open behind other windows | MoonOS, replaces `tweaks/qol/security/disable-uac-secure-desktop.yml` |
| Crash dumps off, auto reboot off, parameters displayed, storage device dumps off | `tweaks/qol/system/crash-control-qol.yml` |
| PnP devices disabled: AMD PSP, SMBus controllers, HPET, Intel ME interface, kernel debug adapter, system timer, speaker, and the rest of the Atlas list | `DISABLEPNP.ps1` via `tweaks/scripts/script-devices.yml` |

## Section 9: Power

| Change | Source |
|---|---|
| Fast Startup off | `tweaks/scripts/script-power.yml` |
| Hibernation off unless `-KeepHibernation` | `Disable Hibernation (default).cmd` |
| CPU idle states enabled | `Enable Idle (default).cmd` |
| Atlas Power Scheme (Ultimate Performance derived): NVMe idle 0, NOPPME off, USB selective suspend off, USB 3 link power off, throttle states off, display never dims or turns off, performance check interval 200 ms | `DisablePowerSaving.ps1` |
| ACPI Processor Aggregator and WMI-for-ACPI devices disabled | `DisablePowerSaving.ps1` |
| Adapter EEE, green ethernet, ULP, uAPSD, and power management keywords set to 0 | `DisablePowerSaving.ps1` |
| Device idle, selective suspend, and wake values under Enum set to 0 with originals renamed to `*-OLD`; MSPower_DeviceEnable off for all devices | `DisablePowerSaving.ps1` |
| Storage D3 in Modern Standby off, NVMe idle power mode off, power throttling off | `DisablePowerSaving.ps1` |

With `-SkipPowerScheme` the Balanced plan is activated instead, which is Atlas's default when the option is unchecked.

## Section 10: Quality of life (skip with `-SkipQol`)

| Change | Source |
|---|---|
| Visual effects preset, wallpaper quality 100, blue tooltips, themes do not change pointers or icons | `tweaks/qol/visual-effects.yml`, `best-wallpaper-quality.yml`, `appearance/*` |
| Start: most used and recently added hidden, personalized sites hidden, recommendations off, account notifications off, more pins | `tweaks/qol/config-start-menu.yml`, `shell/no-recommendations-start-menu.yml`, `shell/show-more-pins.yml` |
| Pen workspace suggestions off, mouse acceleration off, spell checking and text prediction off, touch feedback off, USB issue notifications off, Settings value banner off, no audio ducking in calls, hidden audio devices hidden, dynamic lighting off, cross-device resume off | `tweaks/qol/*` |
| Ease of access: self-scan and self-voice off, accessibility hotkey flags 0, keyboard layout hotkeys off, Narrator Win+Enter off, Win+Volume accessibility launch off, warning sounds off | `tweaks/qol/ease-of-access/*` |
| Taskbar: Command Prompt on Win+X, desktop peek off, tablet mode never, Chat off, End task in context menu, Meet Now hidden, Task View hidden, aligned left, Mail and Copilot pins off | `tweaks/qol/taskbar/*` |
| Explorer: enthusiast transfer dialog, no invalid shortcut search, no check boxes, full context menu above 15 items, recent and frequent items hidden, 4096 icon cache, 20 ms hover, no internet open-with, open to This PC, no shortcut suffix, hidden and system files shown, extensions shown, compact mode, no Office files in Home, long paths, Gallery hidden, removable drives only in This PC, shortcut arrow default, classic search box | `tweaks/qol/explorer/*`, `Disable Gallery (default).cmd`, `Default Windows (default).cmd` |
| Context menus: New .bat, .ps1, .reg added; Cast to device, Extract, Include in library, New bitmap, New RTF, Paint 3D, Share, Troubleshooting compatibility, Previous versions, Print removed; Windows 10 context menu restored | `tweaks/qol/explorer/add-context-menus/*`, `remove-context-menus/*`, `Remove Extract (default).cmd`, `Disable Printing.cmd /justcontext`, `tweaks/qol/shell/restore-old-context-menu.yml` |
| Shell: Alt-Tab open windows only, Aero Shake off, low disk warning off, menu delay 0, nearby sharing off, AutoPlay off, Cast and Nearby Share unpinned from quick settings | `tweaks/qol/shell/*` |
| All Tasks (God Mode) in Control Panel; `.pow` file association | `tweaks/qol/show-all-tasks-control-panel.yml`, `tweaks/qol/explorer/import-power-plan.yml` |
| Send To: Documents, Mail recipient, Fax recipient, Bluetooth hidden | `DebloatSendToContextMenu.ps1` as called from `tweaks/qol/explorer/debloat-send-to.yml` |
| Settings pages hidden: recovery, maps, feedback, activity history, search permissions, sync, mobile devices, workplace, family, device usage, home, Find My Device | `tweaks/qol/set-hidden-settings-pages.yml`, minus the privacy pages Atlas also hides |
| Verbose startup and shutdown messages | `tweaks/qol/startup-shutdown/enable-verbose-messages.yml` (commented out in Atlas, enabled here because it costs nothing) |

Not replicated: Atlas theme and wallpaper, Start pins layout, taskbar pins script, desktop shortcuts, OEM information, Atlas folder, Music and Videos pinned to Home, MeasureSleep, `merge-as-trustedinstaller` (needs RunAsTI from the Atlas folder).

## Section 10a: Look

| Change | Source |
|---|---|
| Dark mode for apps and for Windows; transparency effects on | MoonOS |
| Accent colour `#3E5FBF` with a full shade palette down to the wallpaper's navy; Start and taskbar take the accent shade, title bars stay neutral | MoonOS, colours from the MoonOS mark and wallpaper |
| Optional (default on): TranslucentTB, portable build from its GitHub releases (SHA-256 checked), in the user profile with a start-up shortcut and a preset: acrylic glass with a light navy tint (`#0E1A4266`) | MoonOS. Windows has no setting for a glass taskbar |
| `UseOLEDTaskbarTransparency` 1 and `ForceEffectMode` 2 for a more see-through taskbar | MoonOS. Undocumented switches; a build that ignores them keeps the normal taskbar |

## Runtimes (playbook step, `APPS.ps1 -App Redists`)

Always installed, before any app. Runtimes, the browser and the apps are the last steps of the playbook: every setting is applied, the firewall is installed and Explorer has been restarted before the first of them starts. An install that fails is tried again, three attempts in all.

| Change | Source |
|---|---|
| Visual C++ runtimes 2005, 2008, 2010, 2012, 2013 and 2015-2022, x86 and x64 each. winget first; otherwise Microsoft's own installer, which must carry Microsoft's signature | MoonOS. A fresh Windows has none; the portable TranslucentTB failed with "MSVCP140.dll was not found" on the first real install. 2005 and 2008 are out of support and only old games load them |
| .NET 10 desktop runtime (x64), same two routes | MoonOS |
| DirectX June 2010 libraries (d3dx9, xinput1_3, XAudio2_7 and the like): `directx_Jun2010_redist.exe` from Microsoft, signature checked, unpacked, then `DXSETUP.exe /silent` | MoonOS. Not in winget; its `Microsoft.DirectX` is a different library |

## Section 10b: Consumer apps and leftovers

Finds nothing to do on LTSC. On the other editions it brings Windows down to what LTSC has, plus the Store and the
everyday tools.

| Change | Source |
|---|---|
| Preinstalled apps removed for all users and deprovisioned: Copilot, Widgets (Web Experience Pack), Start Experiences, Bing News/Weather/Search/Finance/Sports, Teams, Outlook, Mail and Calendar, Office hub, OneNote, To Do, Power Automate, Dev Home, Clipchamp, Solitaire, Sticky Notes, People, Skype, Cortana, Get Help, Tips, Feedback Hub, Maps, Clock, Sound Recorder, Films & TV, Paint 3D, 3D Viewer, Mixed Reality Portal, Family, Phone Link, Whiteboard, Journal, Microsoft 365 companions, Wallet, Messaging, the Xbox app, Game Bar, Xbox overlays, Xbox TCUI, Xbox identity provider, Edge Game Assist, Spotify, Disney+, LinkedIn, King games, Facebook apps, TikTok, Prime Video | `atlas/appx.yml`, extended with what LTSC does not ship |
| Logon task "MoonOS late app cleanup" (`LATEAPPS.ps1`): for two weeks it removes the same list of apps again at each logon, then deletes itself | MoonOS. On the first real install Copilot was not on the PC when this section ran and arrived afterwards |
| OneDrive uninstalled, its Run entry and environment variable removed, its Explorer pin hidden; skipped when a OneDrive folder holds files | `ONED.cmd` |
| Recall optional feature disabled where present | MoonOS; the policy in section 3 already forbids snapshots |
| Start menu pins set to Settings, File Explorer, Terminal, Store, Calculator, Notepad, Paint and Windows Security; the signed-in user's pinned layout reset. Not on LTSC | `tweaks/qol/config-start-menu.yml`, `STARTMENU.ps1` |
| Outlook and Dev Home no longer reinstalled by Windows Update; Teams chat auto-install off (applied by the playbook as TrustedInstaller) | `tweaks/qol/windows-update/disable-auto-updates.yml`, `atlas/appx.yml` |

## Section 11: Optional

| Change | Source |
|---|---|
| `-DisableCoreIsolation`: HVCI, kernel shadow stacks, Credential Guard, LSA protection, VBS off | `ConfigVBS.ps1 -DisableAllVBS` |
| Edge removed unless `-KeepEdge`; with `-RemoveWebView` the WebView2 runtime too | ShadowWhisperer/Remove-MS-Edge, `Edge.bat` or `Both.bat` (main branch, commit 7914673, 2026-10-30), bundled with its `setup.x64.exe` and `System.Data.SQLite.x64.dll` so nothing is downloaded; run with `-auto` and input from NUL. Replaces the he3als remover, which downloaded an unverified exe and waited for a key press |
| With `-KeepEdge`: 46 policies under `HKLM\SOFTWARE\Policies\Microsoft\Edge` (first run and import off; promotions, recommendations, shopping, Rewards, Collections, wallet, sidebar, Copilot and other AI features off; no feed or sponsored tiles on the new tab page; diagnostic data, feedback, text prediction and navigation error lookups off; startup boost and background running off) and no Edge desktop shortcut from the updater | MoonOS; every name checked against Microsoft's Edge browser policy reference |
| After an Edge-only removal: WebView2's registration (`EdgeUpdate\ClientState\{F3017226-...}`, value `EBWebView`) saved before and restored after; the Edge updater reinstalled with Microsoft's WebView2 installer (signature checked) | MoonOS. `Edge.bat` deletes the whole `EdgeUpdate` key and the updater. On the first real install every WebView2 app then failed with "no webview2 found" |
| Whenever WebView2 stays: `ExperimentationAndConfigurationServiceControl` 0 under `HKLM\SOFTWARE\Policies\Microsoft\Edge\WebView2`, so the runtime fetches no experiments or settings from Microsoft. Component updates are left on: the runtime gets its Widevine DRM module that way | MoonOS; Microsoft Edge WebView2 policy reference. It is the only WebView2 policy about outbound data. Tested on a fresh profile with this value and the audio flags set: Widevine was offered after 15 s. Browser flags such as `RendererAppContainer` are not set: Microsoft marks them as not for production |
| With `-WebViewAudioFix` (the "stream audio fix" page, default yes), when WebView2 stays: `--disable-features=AudioServiceOutOfProcess,AudioServiceSandbox` for every WebView2 app, through the `*` value under `HKLM\SOFTWARE\Policies\Microsoft\Edge\WebView2\AdditionalBrowserArguments`. The runtime then plays sound from its main process instead of a separate sandboxed audio process, so a stream or recording of the app's window can pick it up | MoonOS, from the Netflix and capstream viewers on the reference PC. Measured: the separate audio process disappears and the flags merge with the app's own. Costs the audio sandbox; Microsoft treats such flags as unsupported |
| Font files of all `Language.Fonts.*` packs copied into `C:\Windows\Fonts` and registered, unless `-SkipFonts`. Packs come from Microsoft's CDN (link list from UUP dump), checked by SHA-256 and Microsoft's signature. Packs that route cannot handle are added as capabilities through Windows Update | Replacement for font streaming, *Microsoft*. MoonOS: capability servicing took about a minute per pack, the direct route takes seconds |
| `-InstallStore`: `wsreset -i` | Microsoft Store on LTSC |
| Only when Xbox Game Bar is not installed: `ms-gamebar`, `ms-gamebarservices`, `ms-gamingoverlay` URL protocols pointed at a no-op (user and machine classes); Game DVR off; Game Bar startup panel, Nexus and auto game mode values off; `AllowGameDVR` policy 0 together with the `BcastDVRUserService` template disabled (the policy alone hangs that service); the Game Bar presence writer registration removed by the playbook | Editions without Game Bar otherwise show "You will need a new app to open this ms-gamingoverlay link" on every game launch |

## Deliberately not replicated from Atlas

| Atlas item | Why |
|---|---|
| `Z-Atlas-NoTelemetry-Package` and `Z-Atlas-NoDefender-Package` | Component-store surgery. Atlas's own script says the telemetry package is not needed on Enterprise editions. |
| `atlas/appx.yml` | LTSC has none of those apps. |
| Smart App Control disable | Not present on Enterprise. |
| `Hide App and Browser Control` | Keeps SmartScreen and Exploit Protection visible so you can verify their state. |
| Hiding the privacy Settings pages | Keeps the diagnostic data page visible for the same reason. |
| Mitigations disable option | Windows defaults kept, which is Atlas's own default. |
| Automatic updates toggle to fully off | Notify-only is Atlas's default and keeps security updates one click away. |
| `CLEANUP.ps1` restore point deletion | Restore points are left alone. |

## Firewall preset (optional, on by default)

| Change | Source |
|---|---|
| simplewall 3.8.7 installed silently; installer checked against the SHA-256 published on its release | MoonOS |
| Outbound open, inbound blocked with a prompt per new connection, stealth mode on, boot-time filters on | MoonOS. A default-deny outbound preset broke every game and launcher in testing |
| simplewall's built-in Microsoft telemetry blocklists on (spy and extra); the Windows Update blocklist off | MoonOS |
| Blocked: CompatTelRunner, DeviceCensus, wsqmcons, wermgr, WerFault, WerFaultSecure, smartscreen, SIHClient, dmclient, aitstatic | MoonOS |
| Blocked: Defender cloud service (`MpDefenderCoreService.exe` in the current platform folder) and Store background tasks (`backgroundTaskHost.exe`) | MoonOS |
| Allowed: the NCSI listener's reachability checks and `w32tm` on UDP 123 | MoonOS |
| Starts at logon through a scheduled task at the highest run level | MoonOS. Windows skips Run entries that need elevation |

An existing simplewall profile is never overwritten.

## Wallpaper

| Change | Source |
|---|---|
| `moonos.png` (3840x2160) copied to `C:\Windows\MoonOS\wallpaper` and set as the desktop wallpaper, fill mode, for the signed-in user and the Default profile | MoonOS, `WALLPAPER.ps1` |

## Browser (one choice, or none)

Runs with the other programs, after the runtimes; Edge has been removed by then. So a failed install does not end there: it is tried three times, then ungoogled Chromium is installed instead (three attempts too), and if that fails as well the logon task `MoonOS browser retry` repeats the whole thing at every sign-in until a browser is installed, then removes itself (log: `C:\Windows\MoonOS\browser-retry.log`).

winget installs the browser when it is available (current version, installer checked against the hash in Microsoft's package list). The table is the fallback, used when winget is missing or fails.

| Browser | Source | Checked by | Silent switches |
|---|---|---|---|
| LibreWolf | GitLab release package, latest | SHA-256 published with the release | `/S`; LibreWolf-WinUpdater added from Codeberg (checksum verified), task at logon and every 7 hours, because LibreWolf does not update itself |
| Waterfox | `cdn.waterfox.com`, version from the GitHub release tag | Authenticode, BrowserWorks Ltd | `/S` |
| Firefox | `download.mozilla.org`, latest, en-US | Authenticode, Mozilla Corporation | `/S` |
| Brave | `laptop-updates.brave.com` | Authenticode, Brave Software, Inc. | `/silent /install` |
| Ungoogled Chromium | GitHub release, latest x64 installer | SHA-256 from the release | `--system-level --do-not-launch-chrome`; it has no updater. DuckDuckGo is preset as its search engine through an `initial_preferences` file next to `chrome.exe` (ungoogled Chromium's own default is "No Search"); the user can change it |
| Opera | `get.geo.opera.com` release archive, latest x64 full installer | published SHA-256 and Authenticode, Opera Norway AS | `/install /silent /allusers=1 /launchopera=0 /setdefaultbrowser=0`. The small web installer is not used: it is unsigned |

Brave is debloated by policy under `HKLM\SOFTWARE\Policies\BraveSoftware\Brave`, written before it first starts:
Rewards, Wallet, VPN, News, Talk and Tor windows disabled; Leo AI chat, local AI, Playlist and Email Aliases off;
P3A analytics, the usage ping and Web Discovery off. Policy names are taken from Brave's own policy definitions.

## Apps (each optional, all off by default)

Run after the apply step by `APPS.ps1`. A failed install is logged and skipped.

winget installs each app when it is available. The table is the fallback, used when winget is missing or fails. Discord, Discord Canary and Spotify install into the user profile and are run without elevation; they are left running if their installer starts them. simplewall is fetched from its GitHub releases, newest first and pre-releases included (it offers those to every user as a normal update anyway), checked against the SHA-256 GitHub lists; the bundled 3.8.7 installer is the fallback.

| App | Source | Checked by | Install |
|---|---|---|---|
| Steam | `cdn.cloudflare.steamstatic.com` | Authenticode, Valve Corp. | `/S` |
| Epic Games Launcher | Epic's launcher download service (MSI) | Authenticode, Epic Games Inc. | `msiexec /qn /norestart` |
| Discord, Discord Canary | `discord.com` download API, stable or canary channel | Authenticode, Discord Inc. | none: the normal installer, not the silent one, and not winget (which installs silently too). A silent install left Discord failing at every start with "Attempt to install host that is currently running". A small Discord window shows during the install; per-user; Discord is left running |
| Spotify | `download.scdn.co`, full x64 installer | Authenticode, Spotify AB | `/silent`; run without elevation because its installer refuses an administrator context |
| Notepad++ | GitHub release, latest x64 installer | SHA-256 from the release and Authenticode, Notepad++ | `/S` |
| qBittorrent | SourceForge, the project's download host | SHA-256 published on qbittorrent.org. The installer is not signed, and its PGP signature cannot be checked with what Windows ships | `/S` |
| VLC | `get.videolan.org`, latest win64 | Authenticode, VideoLAN | `/L=1033 /S` |
| NanaZip | GitHub release: Store bundle and offline licence | SHA-256 from the release and the bundle's Store signature | provisioned for all users |
| WinRAR | `rarlab.com`, newest stable English x64 | Authenticode, win.rar GmbH | `/S`. Stock trial: no licence key, nothing patched or suppressed |
| Tailscale | `pkgs.tailscale.com/stable` (MSI) | Authenticode, Tailscale Inc. | `msiexec /qn /norestart TS_NOLAUNCH=true` |
| Claude | `claude.ai` desktop MSIX | Authenticode, Anthropic, PBC | provisioned for all users |
| ChatGPT | Microsoft Store listing `9PLM9XGG6VKS`, through winget | the Store | fails with a clear message when winget is missing |
