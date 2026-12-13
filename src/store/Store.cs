// MoonOS Store: pick programs from a built-in catalogue; winget installs, updates and removes them.
//
// One exe, three ways to start it:
//   (no arguments)            the window
//   --worker <pipe> <jobs>    the elevated helper the window starts once per batch; it reports back over the pipe
//   --update                  replaces this exe with the newest one from the MoonOS releases on GitHub (see SelfUpdate)
//   --selftest <folder>       checks the catalogue and the parsers, draws the window into store.png; build.ps1 runs it
//
// Written in C# 5 on purpose: build.ps1 compiles it with the compiler that ships inside Windows, nothing to install.
// The window layout is Main.xaml, loaded at run time. The catalogue format is described in catalog.txt.

using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.IO.Pipes;
using System.Linq;
using System.Net;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Markup;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;

[assembly: AssemblyTitle("MoonOS Store")]
[assembly: AssemblyProduct("MoonOS")]
// AssemblyVersion comes from build.ps1: it is the playbook's version, and SelfUpdate compares it with the releases.
[assembly: System.Runtime.Versioning.TargetFramework(".NETFramework,Version=v4.8", FrameworkDisplayName = ".NET Framework 4.8")]

namespace MoonOS.Store
{
    static class Theme
    {
        public static readonly Brush Text = Make("#F2F5FC"), Muted = Make("#9BA6C4"), Accent = Make("#7FA4F5"),
            Good = Make("#7EE2A8"), Warn = Make("#FFC66B"), Bad = Make("#FF8A8A");
        public static readonly Brush[] Letters = { Make("#3E5FBF"), Make("#2F7F86"), Make("#7A52B3"), Make("#A8553A"), Make("#3F7A4E"), Make("#A04A78") };

        public static Brush Make(string hex)
        {
            var b = new SolidColorBrush((Color)ColorConverter.ConvertFromString(hex));
            b.Freeze();
            return b;
        }
    }

    class Notifier : INotifyPropertyChanged
    {
        public event PropertyChangedEventHandler PropertyChanged;
        protected void Changed(string name) { if (PropertyChanged != null) PropertyChanged(this, new PropertyChangedEventArgs(name)); }
    }

    // One thing to install: a winget package, a Microsoft Store package, ungoogled Chromium, or a Steam app.
    sealed class Target
    {
        public string Token;        // as written in the catalogue, with its suffixes; this is what the helper is handed
        public string Kind;         // winget | store | gh | steam | arp
        public string Id;
        public bool User, Interactive;

        // Per-user installers and Store packages run as the signed-in user; machine-wide installers go to the helper.
        public bool Elevated { get { return ((Kind == "winget" || Kind == "arp") && !User) || Kind == "gh"; } }

        public static Target Parse(string token)
        {
            var t = new Target { Token = token };
            string s = token;
            while (s.EndsWith("~") || s.EndsWith("^"))
            {
                if (s.EndsWith("~")) t.User = true; else t.Interactive = true;
                s = s.Substring(0, s.Length - 1);
            }
            // A leftover that no package covers, named the way winget lists it: ARP\Machine\X64\Riot Vanguard.
            if (s.StartsWith("ARP\\"))
            {
                if (!Regex.IsMatch(s, @"^ARP\\(Machine|User)\\X(64|86)\\[A-Za-z0-9{][A-Za-z0-9 .+_{}-]*$")) throw new FormatException("Bad target: " + token);
                t.Kind = "arp"; t.Id = s; t.User = s.StartsWith("ARP\\User\\");
                return t;
            }
            int colon = s.IndexOf(':');
            t.Kind = colon > 0 ? s.Substring(0, colon) : "winget";
            t.Id = s.Substring(colon + 1);
            // The id ends up on a command line, so it is held to the characters package ids really use.
            if (Array.IndexOf(new[] { "winget", "store", "gh", "steam" }, t.Kind) < 0 || !Regex.IsMatch(t.Id, @"^[A-Za-z0-9][A-Za-z0-9.+_-]*$"))
                throw new FormatException("Bad target: " + token);
            return t;
        }
    }

    sealed class Choice
    {
        public string Label;
        public List<Target> Targets = new List<Target>();
    }

    // What is on the PC right now, read once per refresh.
    sealed class Snapshot
    {
        public bool WingetOk = true;
        public Dictionary<string, string> Installed = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        public Dictionary<string, string> Upgrades = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        public string Chromium, ChromiumLatest;
        public HashSet<string> Arp = new HashSet<string>(StringComparer.OrdinalIgnoreCase);     // ids of the rows no package matched

        public bool Has(Target t) { return t.Kind == "gh" ? Chromium != null : Installed.ContainsKey(t.Id); }

        public static Snapshot Read(List<Entry> all)
        {
            var s = new Snapshot();
            Func<Target, bool> known = t => t.Kind == "winget" || t.Kind == "store";
            var ids = new HashSet<string>(all.SelectMany(e => e.AllTargets).Where(known).Select(t => t.Id), StringComparer.OrdinalIgnoreCase);
            var lines = new List<string>();
            s.WingetOk = Winget.Run("list --accept-source-agreements --disable-interactivity", l => { lock (lines) lines.Add(l); }) != Winget.Missing;
            Winget.ParseList(lines, ids, s.Installed, s.Upgrades);

            // In the full list winget leaves some programs unmatched (qBittorrent shows up as "ARP\...\qBittorrent"),
            // yet finds them when asked by id. So a catalogue program whose name stands on an unmatched row is asked for.
            List<string> loose = Winget.LooseNames(lines);
            foreach (string line in lines)
            {
                Match m = Regex.Match(line, @"\s(ARP\\.+?)(\s{2,}|$)");
                if (m.Success) s.Arp.Add(m.Groups[1].Value);
            }
            var asks = new List<string>();
            foreach (Entry e in all.Where(e => !e.AllTargets.Any(s.Has)))
            {
                // The row may carry the package's own name instead of the catalogue's: Kleopatra is "Gpg4win (5.1.1)".
                var names = new List<string> { e.Name };
                names.AddRange(e.AllTargets.Where(known).Select(t => t.Id.Substring(t.Id.LastIndexOf('.') + 1)));
                if (!loose.Any(n => names.Any(m => n.Equals(m, StringComparison.OrdinalIgnoreCase) || n.StartsWith(m + " ", StringComparison.OrdinalIgnoreCase)))) continue;
                // One question per publisher, not per target: Riot Client has a target per game and region, and
                // "RiotGames." without an exact match answers for all of them at once.
                List<Target> ts = e.AllTargets.Where(known).ToList();
                IEnumerable<string> one = ts.Count == 1 || ts.Any(t => t.Id.IndexOf('.') < 0)
                    ? ts.Select(t => "\"" + t.Id + "\" -e")
                    : ts.Select(t => "\"" + t.Id.Substring(0, t.Id.IndexOf('.') + 1) + "\"").Distinct();
                asks.AddRange(one);
            }
            // Side by side: each question takes winget a second or more.
            Parallel.ForEach(asks.Distinct(), ask =>
            {
                var rows = new List<string>();
                Winget.Run("list --id " + ask + " --accept-source-agreements --disable-interactivity", l => { lock (rows) rows.Add(l); });
                lock (s) Winget.ParseList(rows, ids, s.Installed, s.Upgrades);
            });

            s.Chromium = MoonOS.Store.Chromium.InstalledVersion();
            if (s.Chromium != null)
                try { s.ChromiumLatest = MoonOS.Store.Chromium.LatestVersion(); } catch (Exception) { }   // offline: no update shown
            return s;
        }
    }

    sealed class Entry : Notifier
    {
        public static bool ShowCategory;

        public string Name { get; set; }
        public string Blurb { get; set; }
        public string Category { get; set; }
        public bool Recommended;
        public List<Choice> Choices = new List<Choice>();
        public ImageSource Icon { get; set; }
        public Brush LetterBrush { get; set; }

        public List<Target> InstalledTargets = new List<Target>(), UpdateTargets = new List<Target>();
        public string InstalledVersion, AvailableVersion;
        public Choice Chosen;       // what a selected tile will install; null means "update what is there"
        bool selected;

        public string Slug { get { return Regex.Replace(Name.ToLowerInvariant(), "[^a-z0-9]", ""); } }
        public string Letter { get { return Name.First(char.IsLetterOrDigit).ToString().ToUpperInvariant(); } }
        public Visibility LetterVisibility { get { return Icon == null ? Visibility.Visible : Visibility.Collapsed; } }
        // Removed together with the program, after it: what its uninstaller leaves behind (catalog.txt, "extras=").
        public List<Target> Extras = new List<Target>(), InstalledExtras = new List<Target>();
        public bool Installed { get { return InstalledTargets.Count > 0 || InstalledExtras.Count > 0; } }
        public bool HasUpdate { get { return UpdateTargets.Count > 0; } }
        public IEnumerable<Target> AllTargets { get { return Choices.SelectMany(c => c.Targets).GroupBy(t => t.Token).Select(g => g.First()); } }

        public bool Selected
        {
            get { return selected; }
            set { selected = value; Changed("Selected"); Refresh(); }
        }

        public string Sub
        {
            get
            {
                if (selected && Chosen != null && Choices.Count > 1) return "Selected: " + Chosen.Label;
                if (HasUpdate) return string.IsNullOrEmpty(InstalledVersion) ? "Update to " + AvailableVersion : "Update " + InstalledVersion + " \u2192 " + AvailableVersion;
                if (Installed) return string.IsNullOrEmpty(InstalledVersion) ? "Installed" : "Installed \u00B7 " + InstalledVersion;
                return ShowCategory ? Category + " \u00B7 " + Blurb : Blurb;
            }
        }

        public Brush SubBrush
        {
            get
            {
                if (selected && Chosen != null && Choices.Count > 1) return Theme.Accent;
                return HasUpdate ? Theme.Warn : Installed ? Theme.Good : Theme.Muted;
            }
        }

        public void Refresh() { Changed("Sub"); Changed("SubBrush"); }

        public bool Matches(string s)
        {
            return new[] { Name, Blurb, Category }.Concat(AllTargets.Select(t => t.Id)).Any(x => x.IndexOf(s, StringComparison.OrdinalIgnoreCase) >= 0);
        }

        public void LoadIcon()
        {
            LetterBrush = Theme.Letters[(Name.Length + Name[0]) % Theme.Letters.Length];
            using (Stream s = Program.Res("icons." + Slug + ".png"))
            {
                if (s == null) return;
                var b = new BitmapImage();
                b.BeginInit(); b.CacheOption = BitmapCacheOption.OnLoad; b.StreamSource = s; b.EndInit(); b.Freeze();
                Icon = b;
            }
        }

        public void Apply(Snapshot s)
        {
            InstalledTargets.Clear(); UpdateTargets.Clear(); InstalledVersion = AvailableVersion = null;
            InstalledExtras = Extras.Where(x => s.Arp.Contains(x.Id)).ToList();
            foreach (Target t in AllTargets)
            {
                string v;
                if (t.Kind == "gh")
                {
                    if (s.Chromium == null) continue;
                    InstalledTargets.Add(t); InstalledVersion = s.Chromium;
                    if (Chromium.IsNewer(s.ChromiumLatest, s.Chromium)) { UpdateTargets.Add(t); AvailableVersion = s.ChromiumLatest; }
                }
                else if (s.Installed.TryGetValue(t.Id, out v))
                {
                    InstalledTargets.Add(t);
                    if (InstalledVersion == null) InstalledVersion = v;
                    if (s.Upgrades.TryGetValue(t.Id, out v)) { UpdateTargets.Add(t); if (AvailableVersion == null) AvailableVersion = v; }
                }
            }
            Refresh();
        }
    }

    static class Catalog
    {
        public static List<Entry> Load()
        {
            var list = new List<Entry>();
            string category = null;
            int n = 0;
            using (var r = new StreamReader(Program.Res("catalog.txt"), Encoding.UTF8))
            {
                string line;
                while ((line = r.ReadLine()) != null)
                {
                    n++;
                    line = line.Trim();
                    if (line.Length == 0 || line[0] == '#') continue;
                    if (line[0] == '[') { category = line.Trim('[', ']'); continue; }
                    try
                    {
                        string[] f = line.Split('|').Select(x => x.Trim()).ToArray();
                        if (category == null || f.Length < 3 || f[0].Length == 0) throw new FormatException("Expected: Name | What it is | Targets");
                        var e = new Entry { Name = f[0], Blurb = f[1], Category = category };
                        foreach (string flag in f.Length > 3 ? f[3].Split(',').Select(x => x.Trim()) : new string[0])
                        {
                            if (flag == "rec") e.Recommended = true;
                            else if (flag.StartsWith("extras=")) e.Extras.AddRange(flag.Substring(7).Split(';').Select(x => Target.Parse(x.Trim())));
                            else throw new FormatException("Unknown flag: " + flag);
                        }
                        if (e.Extras.Any(x => x.Kind != "arp")) throw new FormatException("extras must be ARP\\ ids");
                        foreach (string c in f[2].Split(';'))
                        {
                            int eq = c.IndexOf('=');
                            var choice = new Choice { Label = eq < 0 ? e.Name : c.Substring(0, eq).Trim() };
                            foreach (string t in c.Substring(eq + 1).Split('&')) choice.Targets.Add(Target.Parse(t.Trim()));
                            e.Choices.Add(choice);
                        }
                        list.Add(e);
                    }
                    catch (Exception ex) { throw new FormatException("catalog.txt line " + n + ": " + ex.Message); }
                }
            }
            return list;
        }
    }

    static class Winget
    {
        public const int Missing = int.MinValue;

        // Runs winget hidden and hands every line it prints to "line". Returns its exit code, or Missing.
        public static int Run(string args, Action<string> line)
        {
            var psi = new ProcessStartInfo("winget.exe", args)
            {
                UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true,
                StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8
            };
            Process p;
            try { p = Process.Start(psi); }
            catch (Win32Exception)
            {
                psi.FileName = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), @"Microsoft\WindowsApps\winget.exe");
                try { p = Process.Start(psi); } catch (Win32Exception) { return Missing; }
            }
            using (p)
            {
                // Progress bars and spinners are redrawn many times a second; only lines with words are kept.
                DataReceivedEventHandler h = (s, e) =>
                {
                    if (line != null && e.Data != null && e.Data.Any(char.IsLetter) && e.Data.IndexOf('\u2588') < 0 && e.Data.IndexOf('\u2592') < 0) line(e.Data.Trim());
                };
                p.OutputDataReceived += h; p.ErrorDataReceived += h;
                p.BeginOutputReadLine(); p.BeginErrorReadLine();
                p.WaitForExit();
                return p.ExitCode;
            }
        }

        // Rows of "winget list" look like "Name with spaces   Vendor.Id   1.0   1.1   winget"; the "1.1" is there only
        // when an update exists. Column widths and the header language vary, so a row is found by a catalogue id
        // standing on its own, and what follows it is counted: version and source, or version, update and source.
        public static void ParseList(IEnumerable<string> lines, ICollection<string> ids, Dictionary<string, string> installed, Dictionary<string, string> upgrades)
        {
            foreach (string line in lines)
            {
                string[] t = line.Split(new[] { ' ', '\t' }, StringSplitOptions.RemoveEmptyEntries);
                for (int i = 1; i + 1 < t.Length; i++)
                {
                    if (!ids.Contains(t[i])) continue;
                    bool bound = t[i + 1] == "<" || t[i + 1] == ">";    // "< 4.0.3": winget only knows a bound
                    int v = bound ? i + 2 : i + 1;
                    if (v >= t.Length) break;
                    installed[t[i]] = bound || t[v] == "Unknown" ? "" : t[v];
                    // "Unknown" (Riot's games): winget cannot compare, and its upgrade command skips them too.
                if (t.Length - v == 3 && t[v] != "Unknown") upgrades[t[i]] = t[v + 1];
                    break;
                }
            }
        }

        // The names on the rows winget could not match to a package: their id column starts with ARP\ or MSIX\.
        public static List<string> LooseNames(IEnumerable<string> lines)
        {
            var names = new List<string>();
            foreach (string line in lines)
            {
                int at = line.IndexOf(" ARP\\", StringComparison.Ordinal);
                if (at < 0) at = line.IndexOf(" MSIX\\", StringComparison.Ordinal);
                if (at > 0) names.Add(Regex.Replace(line.Substring(0, at).Trim(), @"\s+", " "));
            }
            return names;
        }
    }

    // Ungoogled Chromium comes from the project's GitHub release: winget's package lags it by weeks, and an old
    // browser is an unpatched one. Same steps as BROWSER.ps1 in the playbook.
    static class Chromium
    {
        const string Api = "https://api.github.com/repos/ungoogled-software/ungoogled-chromium-windows/releases/latest";
        const string Preset = "{\"default_search_provider_data\":{\"template_url_data\":{\"short_name\":\"DuckDuckGo\",\"keyword\":\"duckduckgo.com\",\"url\":\"https://duckduckgo.com/?q={searchTerms}\",\"suggestions_url\":\"https://duckduckgo.com/ac/?q={searchTerms}&type=list\",\"favicon_url\":\"https://duckduckgo.com/favicon.ico\",\"prepopulate_id\":92,\"safe_for_autoreplace\":true}}}";

        static string Dir { get { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), @"Chromium\Application"); } }
        static string Exe { get { return Path.Combine(Dir, "chrome.exe"); } }

        public static WebClient Web()
        {
            var w = new WebClient();
            w.Headers[HttpRequestHeader.UserAgent] = "MoonOS-Store";
            return w;
        }

        static Dictionary<string, object> Latest()
        {
            using (var w = Web()) return (Dictionary<string, object>)new JavaScriptSerializer().DeserializeObject(w.DownloadString(Api));
        }

        public static string InstalledVersion() { return File.Exists(Exe) ? FileVersionInfo.GetVersionInfo(Exe).ProductVersion : null; }
        public static string LatestVersion() { return ((string)Latest()["tag_name"]).Split('-')[0]; }   // "159.0.8154.58-1.1"

        public static bool IsNewer(string latest, string installed)
        {
            Version a, b;
            return Version.TryParse(latest, out a) && Version.TryParse(installed, out b) && a > b;
        }

        public static int Install(Action<string> log)
        {
            var asset = ((object[])Latest()["assets"]).Cast<Dictionary<string, object>>().FirstOrDefault(x => ((string)x["name"]).EndsWith("_installer_x64.exe"));
            if (asset == null) { log("No x64 installer in the latest ungoogled-chromium release."); return 1; }
            object digest;
            asset.TryGetValue("digest", out digest);

            // This runs elevated. C:\Windows\Temp, not the user's own temp folder: what an elevated process creates
            // there cannot be swapped by a program running as the same user without rights.
            string dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "Temp", "MoonOSStore-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(dir);
            string file = Path.Combine(dir, "ungoogled-chromium-installer.exe");
            try
            {
                log("Downloading " + asset["browser_download_url"]);
                using (var w = Web()) w.DownloadFile((string)asset["browser_download_url"], file);
                // Held open without write sharing from the hash check until the installer has finished.
                using (var held = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.Read))
                {
                    string actual;
                    using (var sha = SHA256.Create()) actual = "sha256:" + BitConverter.ToString(sha.ComputeHash(held)).Replace("-", "");
                    if (!string.Equals(actual, digest as string, StringComparison.OrdinalIgnoreCase))
                    {
                        log("SHA-256 mismatch: expected " + digest + ", got " + actual);
                        return -1978335215;     // winget's own code for a hash mismatch, so the message is the same
                    }
                    using (var p = Process.Start(new ProcessStartInfo(file, "--system-level --do-not-launch-chrome") { UseShellExecute = false }))
                    {
                        p.WaitForExit();
                        log("Installer exit code " + p.ExitCode);
                    }
                }
            }
            finally { try { Directory.Delete(dir, true); } catch (IOException) { } catch (UnauthorizedAccessException) { } }

            if (!File.Exists(Exe)) return 1;
            // Chromium reads initial_preferences when it creates a profile. An existing file is somebody's choice.
            string prefs = Path.Combine(Dir, "initial_preferences");
            if (!File.Exists(prefs)) File.WriteAllText(prefs, Preset);
            return 0;
        }

        public static int Uninstall(Action<string> log)
        {
            string setup = File.Exists(Exe) ? Directory.GetFiles(Dir, "setup.exe", SearchOption.AllDirectories).FirstOrDefault() : null;
            if (setup == null) return -1978335212;      // not found
            using (var p = Process.Start(new ProcessStartInfo(setup, "--uninstall --system-level --force-uninstall") { UseShellExecute = false }))
            {
                p.WaitForExit();
                log("Uninstaller exit code " + p.ExitCode);     // not 0 even when it worked, so the file decides
            }
            return File.Exists(Exe) ? 1 : 0;
        }
    }

    // The Store keeps itself current from the MoonOS releases on GitHub: the newest release that is not a
    // pre-release, carries "MoonOS.Store.exe" (GitHub writes the space in a file name as a dot) and has a higher
    // version than this exe. The download is checked against the SHA-256 GitHub lists for the file, and its own
    // version must really be higher, so a wrongly numbered release cannot make the Store update in a loop.
    // There is no code signature: whoever can publish a release in that repository decides what runs here.
    static class SelfUpdate
    {
        const string Api = "https://api.github.com/repos/Krislyz/MoonOS/releases?per_page=10";
        const string Asset = "MoonOS.Store.exe";
        public static readonly Version Current = Assembly.GetExecutingAssembly().GetName().Version;
        static string Exe { get { return Assembly.GetExecutingAssembly().Location; } }

        public sealed class Offer { public Version Version; public string Url, Digest; }

        // GitHub lists releases newest first.
        public static Offer Pick(string json, Version than)
        {
            foreach (Dictionary<string, object> r in ((object[])new JavaScriptSerializer().DeserializeObject(json)).Cast<Dictionary<string, object>>())
            {
                if (true.Equals(r["draft"]) || true.Equals(r["prerelease"])) continue;
                Version v;
                if (!Version.TryParse(Regex.Match((string)r["tag_name"], @"\d+(\.\d+){1,3}").Value, out v)) continue;
                var a = ((object[])r["assets"]).Cast<Dictionary<string, object>>().FirstOrDefault(x => (string)x["name"] == Asset);
                object digest;
                if (a == null || !a.TryGetValue("digest", out digest) || !(digest is string)) continue;
                return v > than ? new Offer { Version = v, Url = (string)a["browser_download_url"], Digest = (string)digest } : null;
            }
            return null;
        }

        public static Offer Check() { using (var w = Chromium.Web()) return Pick(w.DownloadString(Api), Current); }

        // In the Store's own folder; under Program Files that takes administrator rights, so the window starts
        // "--update" elevated. It takes no arguments: nothing the window says can point it at another file.
        public static int Apply(Action<string> log)
        {
            Offer o = Check();
            if (o == null) return 1;
            string fresh = Exe + ".new";
            try
            {
                log("Store update: downloading " + o.Url);
                using (var w = Chromium.Web()) w.DownloadFile(o.Url, fresh);
                string actual;
                using (var file = File.OpenRead(fresh)) using (var sha = SHA256.Create()) actual = "sha256:" + BitConverter.ToString(sha.ComputeHash(file)).Replace("-", "");
                if (!string.Equals(actual, o.Digest, StringComparison.OrdinalIgnoreCase)) { log("Store update: SHA-256 mismatch, expected " + o.Digest + ", got " + actual); return 2; }
                AssemblyName name = AssemblyName.GetAssemblyName(fresh);      // reads the header, runs nothing
                if (name.Name != Assembly.GetExecutingAssembly().GetName().Name || name.Version <= Current) { log("Store update: the download is " + name.Name + " " + name.Version + ", not a newer Store"); return 3; }
                Swap(Exe, fresh);
                log("Store update: now " + name.Version);
                return 0;
            }
            finally { File.Delete(fresh); }
        }

        // Windows lets a running exe be renamed but not deleted, so the old one stays as ".old" until the next update.
        public static void Swap(string exe, string fresh)
        {
            string old = exe + ".old";
            File.Delete(old);
            File.Move(exe, old);
            try { File.Move(fresh, exe); }
            catch (Exception) { File.Move(old, exe); throw; }
        }

        // From the window. True when the new exe is in place.
        public static bool Run(Action<string> log)
        {
            bool writable;
            try { using (File.Create(Exe + ".try", 1, FileOptions.DeleteOnClose)) writable = true; }
            catch (UnauthorizedAccessException) { writable = false; }
            if (writable) return Apply(log) == 0;
            using (var p = Process.Start(new ProcessStartInfo(Exe, "--update") { Verb = "runas", UseShellExecute = true }))
            {
                p.WaitForExit();
                return p.ExitCode == 0;
            }
        }
    }

    static class Engine
    {
        public static readonly string[] Ops = { "install", "upgrade", "uninstall" };

        public const int StillThere = int.MinValue + 1;

        // prompt(true) while the job has a window of its own open, prompt(false) when it is gone again.
        public static int Execute(string op, Target t, Action<string> log, Action<bool> prompt)
        {
            log("--- " + op + " " + t.Token);
            try
            {
                using (var watch = new Watch(prompt)) return Execute(op, t, log, watch);
            }
            catch (Exception e) { log("Error: " + e.Message); return 1; }
        }

        static int Execute(string op, Target t, Action<string> log, Watch watch)
        {
            if (t.Kind == "steam")
            {
                Process.Start(new ProcessStartInfo("steam://install/" + t.Id) { UseShellExecute = true });
                return 0;
            }
            if (t.Kind == "gh") return op == "uninstall" ? Chromium.Uninstall(log) : Chromium.Install(log);
            if (t.Kind == "arp" && op != "uninstall") return 87;       // leftovers can only be removed

            string id = "--id \"" + t.Id + "\"", agree = " --accept-package-agreements --accept-source-agreements";
            string args;
            if (op == "uninstall") args = "uninstall " + id + " -e --silent --accept-source-agreements --disable-interactivity";
            else if (t.Kind == "store") args = op + " " + id + " --source msstore" + agree + " --disable-interactivity";
            else args = op + " " + id + " -e --source winget" + agree + (t.Interactive ? " --interactive" : " --silent --disable-interactivity");
            int code = Winget.Run(args, log);
            log("exit code " + code);
            if (op == "uninstall" && code == 0) code = Confirm(id, watch, log);
            return code;
        }

        // winget calls an uninstall done when the uninstaller's first process ends. Some only then open their window
        // (Riot asks "Uninstall VALORANT?"), others need a few seconds more. So the Store looks whether the program
        // is really gone: at once, then for as long as a window of the uninstaller is open, at least 20 seconds.
        static int Confirm(string id, Watch watch, Action<string> log)
        {
            for (int waited = 0; ; waited += 3)
            {
                if (Winget.Run("list " + id + " -e --accept-source-agreements --disable-interactivity", null) != 0) return 0;
                if (waited >= 20 && !watch.Look())
                {
                    log("Still installed: its uninstaller was cancelled or did not finish.");
                    return StillThere;
                }
                Thread.Sleep(2000);
            }
        }

        // Exit codes from winget's returnCodes.md.
        public static string Describe(string op, Target t, int code, out bool ok)
        {
            ok = true;
            if (t.Kind == "steam" && code == 0) return "Opened in Steam";
            switch (code)
            {
                case 0: return op == "uninstall" ? "Removed" : op == "upgrade" ? "Updated" : "Installed";
                case -1978335189: return "Already up to date";
                case -1978335135: case -1978334963: return "Already installed";
                case -1978334967: case -1978334965: return "Done, restart the PC to finish";
            }
            ok = false;
            switch (code)
            {
                case Winget.Missing: return "winget is missing";
                case StillThere: return "Not removed: its uninstaller was cancelled or is still open";
                case -1978335224: return "Download failed";
                case -1978335215: return "Download did not match its checksum";
                case -1978335216: return "No installer for this PC";
                case -1978335212: return "Not found";
                case -1978334975: case -1978334973: case -1978334959: return "In use: close the program, then try again";
                case -1978334971: return "Disk is full";
                case -1978334969: return "No internet connection";
                case -1978334966: return "Restart the PC, then try again";
                case -1978334964: return "Cancelled";
                case -1978335205: case -1978335204: case -1978335202: return "Needs the Microsoft Store";
            }
            return t.Kind == "steam" ? "Steam did not open" : "Failed (0x" + code.ToString("X8") + "), see the log";
        }
    }

    // Notices when a running job opens a window of its own: an installer that asks something although it was told
    // to be silent. It follows the processes this process has started, and theirs, from the moment it is created.
    sealed class Watch : IDisposable
    {
#pragma warning disable 0649, 0169
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct Entry32
        {
            public uint Size, Usage, Id; public IntPtr Heap; public uint Module, Threads, Parent; public int Priority; public uint Flags;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string File;
        }
        struct Rect { public int Left, Top, Right, Bottom; }
#pragma warning restore 0649, 0169
        delegate bool EachWindow(IntPtr window, IntPtr unused);
        [DllImport("kernel32.dll")] static extern IntPtr CreateToolhelp32Snapshot(uint flags, uint process);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool Process32FirstW(IntPtr snapshot, ref Entry32 entry);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool Process32NextW(IntPtr snapshot, ref Entry32 entry);
        [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
        [DllImport("user32.dll")] static extern bool EnumWindows(EachWindow each, IntPtr unused);
        [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr window);
        [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);
        [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr window, out Rect rect);

        readonly HashSet<uint> family = new HashSet<uint>();
        readonly uint self = (uint)Process.GetCurrentProcess().Id;
        readonly DateTime since = DateTime.Now;
        readonly Action<bool> changed;
        readonly Timer timer;
        bool open, disposed;

        public Watch(Action<bool> changed)
        {
            this.changed = changed;
            timer = new Timer(x => { lock (family) if (!disposed) Look(); }, null, 400, 400);
        }

        // True while a process of the family shows a window.
        public bool Look()
        {
            lock (family)
            {
                Grow();
                bool found = false;
                EnumWindows((w, unused) =>
                {
                    uint pid; Rect r;
                    GetWindowThreadProcessId(w, out pid);
                    if (family.Contains(pid) && IsWindowVisible(w) && GetWindowRect(w, out r) && r.Right - r.Left >= 120 && r.Bottom - r.Top >= 60) found = true;
                    return !found;
                }, IntPtr.Zero);
                if (found != open && changed != null && !disposed) changed(found);
                return open = found;
            }
        }

        void Grow()
        {
            var parents = new Dictionary<uint, uint>();
            IntPtr snapshot = CreateToolhelp32Snapshot(2, 0);       // 2 = all processes
            if (snapshot == new IntPtr(-1)) return;
            try
            {
                var e = new Entry32 { Size = (uint)Marshal.SizeOf(typeof(Entry32)) };
                for (bool more = Process32FirstW(snapshot, ref e); more; more = Process32NextW(snapshot, ref e)) parents[e.Id] = e.Parent;
            }
            finally { CloseHandle(snapshot); }
            for (bool added = true; added; )
            {
                added = false;
                foreach (var p in parents)
                    if ((p.Value == self || family.Contains(p.Value)) && !family.Contains(p.Key) && p.Key != self && Younger(p.Key)) { family.Add(p.Key); added = true; }
            }
        }

        // Process ids are used again: an old process can name a parent id that now belongs to this family.
        bool Younger(uint pid)
        {
            try { using (Process p = Process.GetProcessById((int)pid)) return p.StartTime >= since; }
            catch (Exception) { return false; }
        }

        public void Dispose()
        {
            lock (family) disposed = true;
            timer.Dispose();
        }
    }

    sealed class Job : Notifier
    {
        public readonly string Op;
        public readonly Target Target;
        public bool Done, Failed;

        public string Name { get; private set; }
        public string State { get; private set; }
        public Brush StateBrush { get; private set; }

        public Job(string name, string op, Target target)
        {
            Name = name; Op = op; Target = target;
            State = "Queued"; StateBrush = Theme.Muted;
        }

        public void Start() { Set(Op == "uninstall" ? "Removing\u2026" : Op == "upgrade" ? "Updating\u2026" : "Installing\u2026", Theme.Accent); }

        // The job has opened a window of its own (see Watch).
        public void Prompt(bool on)
        {
            if (Done) return;
            if (on) Set("Waiting for your answer in its window", Theme.Warn); else Start();
        }

        public void Finish(int code)
        {
            bool ok;
            string text = Engine.Describe(Op, Target, code, out ok);
            Done = true; Failed = !ok;
            Set(text, ok ? Theme.Good : Theme.Bad);
        }

        public void Stop(string why)
        {
            if (Done) return;
            Done = Failed = true;
            Set(why, Theme.Bad);
        }

        void Set(string state, Brush brush) { State = state; StateBrush = brush; Changed("State"); Changed("StateBrush"); }
    }

    sealed class Ui
    {
        public readonly Window Window;
        readonly List<Entry> all;
        readonly ListBox nav;
        readonly TextBox search;
        readonly ItemsControl tiles, jobList;
        readonly ScrollViewer scroll;
        readonly TextBlock heading, hint, empty, status;
        readonly Button go, clear, selectAll, updateAll, openLog;
        readonly FrameworkElement progress, bar, root;
        readonly Dictionary<string, TextBlock> counts = new Dictionary<string, TextBlock>();

        Snapshot snapshot = new Snapshot();
        string view = "rec", idle = "", notice;
        bool loaded, busy, finished, syncing, wasUninstalling;

        T Find<T>(string name) where T : class { return (T)Window.FindName(name); }

        public Ui()
        {
            using (Stream s = Program.Res("Main.xaml")) Window = (Window)XamlReader.Load(s);
            using (Stream s = Program.Res("icon.png")) Window.Icon = BitmapFrame.Create(s, BitmapCreateOptions.None, BitmapCacheOption.OnLoad);
            all = Catalog.Load();
            foreach (Entry e in all) e.LoadIcon();

            root = Find<FrameworkElement>("Root"); nav = Find<ListBox>("Nav"); search = Find<TextBox>("Search");
            tiles = Find<ItemsControl>("Tiles"); jobList = Find<ItemsControl>("Jobs"); scroll = Find<ScrollViewer>("Scroll");
            heading = Find<TextBlock>("Heading"); hint = Find<TextBlock>("Hint"); empty = Find<TextBlock>("Empty"); status = Find<TextBlock>("Status");
            go = Find<Button>("Go"); clear = Find<Button>("Clear"); selectAll = Find<Button>("SelectAll"); updateAll = Find<Button>("UpdateAll"); openLog = Find<Button>("OpenLog");
            progress = Find<FrameworkElement>("Progress"); bar = Find<FrameworkElement>("Bar");

            AddNav("rec", "Recommended"); AddNav("all", "All programs"); AddLine();
            foreach (string c in all.Select(e => e.Category).Distinct()) AddNav(c, c);
            AddLine(); AddNav("installed", "Installed"); AddNav("updates", "Updates");
            nav.SelectedIndex = 0;

            nav.SelectionChanged += (s, e) =>
            {
                var item = nav.SelectedItem as ListBoxItem;
                if (syncing || item == null) return;
                view = (string)item.Tag;
                if (search.Text.Length > 0) { syncing = true; search.Text = ""; syncing = false; }
                Show();
            };
            search.TextChanged += (s, e) =>
            {
                if (syncing) return;
                syncing = true;     // searching looks in every category, so no section stays highlighted
                nav.SelectedItem = search.Text.Trim().Length > 0 ? null : nav.Items.OfType<ListBoxItem>().First(i => (string)i.Tag == view);
                syncing = false;
                Show();
            };
            tiles.AddHandler(Button.ClickEvent, new RoutedEventHandler((s, e) =>
            {
                var b = e.OriginalSource as Button;
                var entry = b == null ? null : b.DataContext as Entry;
                if (entry == null || busy) return;
                if (entry.Selected) Deselect(entry); else Select(entry, true);
                Bar();
            }));
            selectAll.Click += (s, e) => { foreach (Entry x in (IEnumerable<Entry>)tiles.ItemsSource) if (!x.Selected) Select(x, false); Bar(); };
            clear.Click += (s, e) => { ClearSelection(); Bar(); };
            openLog.Click += (s, e) => Process.Start("notepad.exe", "\"" + Program.LogFile + "\"");
            updateAll.Click += async (s, e) =>
            {
                ClearSelection();
                foreach (Entry x in all.Where(x => x.HasUpdate)) x.Selected = true;
                await Start(false);
            };
            go.Click += async (s, e) => { if (finished) await EndBatch(); else await Start(Uninstalling); };
            scroll.SizeChanged += (s, e) =>
            {
                double w = scroll.ActualWidth - 10;     // room for the scroll bar
                if (w > 0) tiles.Tag = Math.Floor(w / Math.Max(1, (int)(w / 236)));
            };
            Window.SourceInitialized += (s, e) => Glass.Apply(Window, root);
            Window.Loaded += async (s, e) => { await Refresh(); await UpdateSelf(); };
            Window.Closing += (s, e) =>
            {
                if (busy && MessageBox.Show(Window, "Programs are still being installed. The one in progress will finish, the rest are skipped.\n\nClose anyway?",
                        "MoonOS Store", MessageBoxButton.YesNo, MessageBoxImage.Warning) != MessageBoxResult.Yes) e.Cancel = true;
            };
            Show();
        }

        void AddNav(string key, string label)
        {
            var count = new TextBlock();
            DockPanel.SetDock(count, Dock.Right);
            var row = new DockPanel();
            row.Children.Add(count);
            row.Children.Add(new TextBlock { Text = label, TextTrimming = TextTrimming.CharacterEllipsis });
            var item = new ListBoxItem { Tag = key, Content = row };
            System.Windows.Automation.AutomationProperties.SetName(item, label);     // for screen readers: the row itself holds two text blocks
            nav.Items.Add(item);
            counts[key] = count;
        }

        void AddLine()
        {
            nav.Items.Add(new ListBoxItem { Style = (Style)Window.FindResource("NavLine") });
        }

        bool Uninstalling { get { return view == "installed" && search.Text.Trim().Length == 0; } }

        static string Count(int n, string what) { return n + " " + what + (n == 1 ? "" : "s"); }

        void Show()
        {
            string s = search.Text.Trim(), head, note, none = "";
            IEnumerable<Entry> q;
            bool category = false;
            if (s.Length > 0) { q = all.Where(e => e.Matches(s)); head = "Search results"; note = "From every category"; none = "No program with that name. Try a shorter word."; }
            else if (view == "rec") { q = all.Where(e => e.Recommended); head = "Recommended"; note = "One good pick for each everyday need"; }
            else if (view == "all") { q = all; head = "All programs"; note = null; }
            else if (view == "installed") { q = all.Where(e => e.Installed); head = "Installed"; note = "Select programs to uninstall them"; none = "Nothing from the catalogue is installed yet."; }
            else if (view == "updates") { q = all.Where(e => e.HasUpdate); head = "Updates"; note = ""; none = "Everything is up to date."; }
            else { q = all.Where(e => e.Category == view); head = view; note = null; category = true; }
            List<Entry> list = q.ToList();

            // A selection means "install" everywhere except on the Installed page, where it means "uninstall".
            if (Uninstalling != wasUninstalling) ClearSelection();
            wasUninstalling = Uninstalling;

            Entry.ShowCategory = !category;
            foreach (Entry e in all) e.Refresh();
            heading.Text = head;
            hint.Text = note ?? Count(list.Count, "program");
            tiles.ItemsSource = list;
            empty.Text = loaded || s.Length > 0 ? none : "Checking what is installed\u2026";
            empty.Visibility = list.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
            selectAll.Visibility = list.Count > 0 && s.Length == 0 && (view == "rec" || view == "updates") ? Visibility.Visible : Visibility.Hidden;
            scroll.ScrollToTop();
            Bar();
        }

        bool Offered(Choice c) { return c.Targets.All(t => t.Kind != "steam") || snapshot.Installed.ContainsKey("Valve.Steam"); }

        void Select(Entry e, bool ask)
        {
            if (Uninstalling || (e.Installed && e.HasUpdate)) { e.Chosen = null; e.Selected = true; return; }
            // What can still be added: with several choices (Java 21 and Java 8, say) more than one can be on the PC.
            List<Choice> open = e.Choices.Where(c => Offered(c) && !snapshot.Has(c.Targets[0])).ToList();
            if (open.Count == 0) { notice = e.Name + " is installed. Open Installed to remove it."; return; }
            Choice pick = open.Count == 1 || !ask ? open[0] : Ask(e, open);
            if (pick == null) return;
            e.Chosen = pick;
            e.Selected = true;
        }

        static void Deselect(Entry e) { e.Chosen = null; e.Selected = false; }

        void ClearSelection() { foreach (Entry e in all.Where(e => e.Selected)) Deselect(e); }

        Choice Ask(Entry e, List<Choice> options)
        {
            var dialog = new Window
            {
                Title = e.Name, Owner = Window, WindowStartupLocation = WindowStartupLocation.CenterOwner, SizeToContent = SizeToContent.WidthAndHeight,
                ResizeMode = ResizeMode.NoResize, ShowInTaskbar = false, MinWidth = 340, Background = Theme.Make("#0F1730"), Foreground = Theme.Text,
                FontFamily = Window.FontFamily, FontSize = Window.FontSize
            };
            var panel = new StackPanel { Margin = new Thickness(24, 20, 24, 18) };
            panel.Children.Add(new TextBlock { Text = "Which one?", FontSize = 16, FontWeight = FontWeights.SemiBold, Margin = new Thickness(0, 0, 0, 12) });
            var list = new StackPanel();     // scrolls: Riot Client has a choice per game and region
            panel.Children.Add(new ScrollViewer { Content = list, MaxHeight = 330, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Focusable = false });
            foreach (Choice c in options)
                list.Children.Add(new RadioButton { Content = c.Label, Tag = c, Foreground = Theme.Text, Margin = new Thickness(0, 5, 0, 5), IsChecked = c == options[0] });
            var add = new Button { Content = "Select", IsDefault = true, Style = (Style)Window.FindResource("Primary"), Margin = new Thickness(8, 0, 0, 0) };
            var cancel = new Button { Content = "Cancel", IsCancel = true, Style = (Style)Window.FindResource("Flat") };
            add.Click += (s, a) => dialog.DialogResult = true;
            var buttons = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 16, 0, 0) };
            buttons.Children.Add(cancel); buttons.Children.Add(add);
            panel.Children.Add(buttons);
            dialog.Content = panel;
            dialog.SourceInitialized += (s, a) => Glass.Apply(dialog, null);
            if (dialog.ShowDialog() != true) return null;
            return (Choice)list.Children.OfType<RadioButton>().First(r => r.IsChecked == true).Tag;
        }

        void Bar()
        {
            clear.Visibility = Visibility.Collapsed;
            go.Background = Theme.Accent;
            if (busy) { go.Content = "Working\u2026"; go.IsEnabled = false; status.Text = ""; return; }
            if (finished) { go.Content = "Done"; go.IsEnabled = true; status.Text = ""; return; }

            List<Entry> sel = all.Where(e => e.Selected).ToList();
            bool updates = sel.Count > 0 && sel.All(e => e.Chosen == null);
            go.Content = (Uninstalling ? "Uninstall" : updates ? "Update" : "Install") + (sel.Count > 0 ? " " + sel.Count : "");
            if (Uninstalling) go.Background = Theme.Bad;
            go.IsEnabled = sel.Count > 0 && loaded && snapshot.WingetOk;
            if (sel.Count > 0) clear.Visibility = Visibility.Visible;
            status.Text = notice ?? (sel.Count > 0 && snapshot.WingetOk ? sel.Count + " selected" : idle);
            notice = null;
        }

        async Task Refresh()
        {
            idle = "Checking what is installed\u2026";
            Bar();
            snapshot = await Task.Run(() => Snapshot.Read(all));
            Apply();
        }

        // A newer Store on GitHub replaces this one and starts in its place, unless the user is already busy here.
        async Task UpdateSelf()
        {
            try
            {
                SelfUpdate.Offer offer = await Task.Run(() => SelfUpdate.Check());
                if (offer == null || busy || finished || all.Any(e => e.Selected)) return;
                idle = "Updating the Store to version " + offer.Version.ToString(3) + "\u2026";
                Bar();
                bool done = await Task.Run(() => SelfUpdate.Run(Program.Log));
                idle = "";
                if (done && !busy && !finished && !all.Any(e => e.Selected))
                {
                    Process.Start(Assembly.GetExecutingAssembly().Location);
                    Application.Current.Shutdown();
                    return;
                }
                if (done) notice = "The Store was updated. The new version shows at its next start.";
                Bar();
            }
            catch (Exception e)       // offline, GitHub's rate limit, administrator rights declined: stay on this version
            {
                Program.Log("Store update skipped: " + e.Message);
                idle = "";
                Bar();
            }
        }

        void Apply()
        {
            loaded = true;
            foreach (Entry e in all) e.Apply(snapshot);
            int installed = all.Count(e => e.Installed), updates = all.Count(e => e.HasUpdate);
            counts["installed"].Text = installed > 0 ? installed.ToString() : "";
            counts["updates"].Text = updates > 0 ? updates.ToString() : "";
            counts["updates"].Foreground = Theme.Warn;
            updateAll.Content = "Update all (" + updates + ")";
            updateAll.Visibility = updates > 0 ? Visibility.Visible : Visibility.Collapsed;
            idle = snapshot.WingetOk ? "" : "winget is not on this PC, so nothing can be installed. Get App Installer from Microsoft first.";
            if (!busy && !finished) Show();
        }

        async Task Start(bool uninstall)
        {
            List<Entry> sel = all.Where(e => e.Selected).ToList();
            if (sel.Count == 0 || busy) return;
            if (uninstall && MessageBox.Show(Window, "Uninstall " + Count(sel.Count, "program") + "?\n\n" + string.Join("\n", sel.Select(e => e.Name)),
                    "MoonOS Store", MessageBoxButton.YesNo, MessageBoxImage.Warning) != MessageBoxResult.Yes) return;

            var jobs = new List<Job>();
            foreach (Entry e in sel)
            {
                IEnumerable<Target> targets = uninstall ? Enumerable.Reverse(e.InstalledTargets).Concat(e.InstalledExtras)
                    : e.Chosen != null ? e.Chosen.Targets.Where(t => !snapshot.Has(t)) : e.UpdateTargets;
                string op = uninstall ? "uninstall" : e.Chosen != null ? "install" : "upgrade";
                bool first = true;
                foreach (Target t in targets.ToList())
                {
                    // A leftover is named by what it is: "Riot Client \u00B7 Riot Vanguard".
                    string part = t.Kind == "arp" ? t.Id.Substring(t.Id.LastIndexOf('\\') + 1) : first ? null : t.Id;
                    jobs.Add(new Job(part == null ? e.Name : e.Name + " \u00B7 " + part, op, t));
                    if (t.Kind != "arp") first = false;
                }
            }
            if (jobs.Count == 0) return;

            busy = true;
            jobList.ItemsSource = jobs;
            progress.Visibility = bar.Visibility = Visibility.Visible;
            scroll.Visibility = empty.Visibility = selectAll.Visibility = updateAll.Visibility = Visibility.Collapsed;
            nav.IsEnabled = search.IsEnabled = false;
            heading.Text = "Working";
            hint.Text = "Keep this window open. You can use the PC meanwhile.";
            Bar();
            Program.Log("=== " + DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " ===");

            List<Job> admin = jobs.Where(j => j.Target.Elevated).ToList();
            if (admin.Count > 0) { if (Program.IsElevated) await RunHere(admin); else await RunElevated(admin); }
            await RunHere(jobs.Where(j => !j.Target.Elevated).ToList());

            busy = false; finished = true;
            int failed = jobs.Count(j => j.Failed);
            bar.Visibility = Visibility.Hidden;
            heading.Text = failed == 0 ? "Done" : "Done, with problems";
            hint.Text = failed == 0 ? "" : failed + " of " + jobs.Count + " did not finish";
            openLog.Visibility = failed > 0 ? Visibility.Visible : Visibility.Collapsed;
            Bar();
        }

        async Task EndBatch()
        {
            finished = false;
            progress.Visibility = openLog.Visibility = Visibility.Collapsed;
            scroll.Visibility = Visibility.Visible;
            nav.IsEnabled = search.IsEnabled = true;
            ClearSelection();
            Show();
            await Refresh();
        }

        static async Task RunHere(List<Job> jobs)
        {
            foreach (Job j in jobs)
            {
                j.Start();
                Job job = j;
                Action<bool> prompt = on => Application.Current.Dispatcher.BeginInvoke(new Action(() => job.Prompt(on)));
                j.Finish(await Task.Run(() => Engine.Execute(job.Op, job.Target, Program.Log, prompt)));
            }
        }

        // One UAC prompt for the whole batch: a second copy of this exe is started elevated, runs the machine-wide
        // installs in order and reports over a named pipe: "S 2" job 2 started, "E 2 0" it ended with exit code 0,
        // "W 2 1" it opened a window of its own ("W 2 0": closed again), "L text" a line for the log.
        static async Task RunElevated(List<Job> jobs)
        {
            string name = "MoonOSStore-" + Guid.NewGuid().ToString("N");
            using (var server = new NamedPipeServerStream(name, PipeDirection.In, 1, PipeTransmissionMode.Byte, PipeOptions.Asynchronous))
            {
                Process helper;
                try
                {
                    helper = Process.Start(new ProcessStartInfo(Assembly.GetExecutingAssembly().Location,
                        "--worker " + name + " " + string.Join(" ", jobs.Select(j => "\"" + j.Op + "|" + j.Target.Token + "\""))) { Verb = "runas", UseShellExecute = true });
                }
                catch (Win32Exception)
                {
                    foreach (Job j in jobs) j.Stop("Skipped: administrator rights were declined");
                    return;
                }
                Task connected = Task.Factory.FromAsync(server.BeginWaitForConnection, server.EndWaitForConnection, null);
                if (await Task.WhenAny(connected, Task.Run(() => helper.WaitForExit())) != connected)
                {
                    foreach (Job j in jobs) j.Stop("The installer helper did not start");
                    return;
                }
                using (var reader = new StreamReader(server, Encoding.UTF8))
                {
                    string line;
                    while ((line = await reader.ReadLineAsync()) != null)
                    {
                        string[] p = line.Split(' ');
                        int i, code;
                        if (line.StartsWith("L ")) Program.Log(line.Substring(2));
                        else if (p.Length == 2 && p[0] == "S" && int.TryParse(p[1], out i) && i >= 0 && i < jobs.Count) jobs[i].Start();
                        else if (p.Length == 3 && p[0] == "W" && int.TryParse(p[1], out i) && i >= 0 && i < jobs.Count) jobs[i].Prompt(p[2] == "1");
                        else if (p.Length == 3 && p[0] == "E" && int.TryParse(p[1], out i) && int.TryParse(p[2], out code) && i >= 0 && i < jobs.Count) jobs[i].Finish(code);
                    }
                }
                foreach (Job j in jobs) j.Stop("Stopped");
            }
        }

        // For --selftest: lays the window out without showing it, with a little made-up state, and saves a picture.
        public void Render(string png)
        {
            snapshot.Installed["VideoLAN.VLC"] = "3.0.24";
            snapshot.Installed["7zip.7zip"] = "26.05";
            snapshot.Upgrades["7zip.7zip"] = "26.06";
            Apply();
            foreach (Entry e in all.Where(e => e.Name == "Steam" || e.Name == "Discord" || e.Name == "Spotify")) Select(e, false);
            Bar();
            for (int pass = 0; pass < 2; pass++)    // the second pass picks up the tile width set during the first
            {
                root.Measure(new Size(Window.Width, Window.Height));
                root.Arrange(new Rect(0, 0, Window.Width, Window.Height));
                root.UpdateLayout();
                Window.Dispatcher.Invoke(DispatcherPriority.ApplicationIdle, new Action(() => { }));
            }
            var bitmap = new RenderTargetBitmap((int)Window.Width, (int)Window.Height, 96, 96, PixelFormats.Pbgra32);
            bitmap.Render(root);
            var encoder = new PngBitmapEncoder();
            encoder.Frames.Add(BitmapFrame.Create(bitmap));
            using (FileStream f = File.Create(png)) encoder.Save(f);
        }
    }

    // Dark title bar, and Mica behind the window on Windows 11 22H2 and later. Without Mica the window keeps its navy.
    static class Glass
    {
        [StructLayout(LayoutKind.Sequential)]
        struct Margins { public int Left, Right, Top, Bottom; }

        [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, ref int value, int size);
        [DllImport("dwmapi.dll")] static extern int DwmExtendFrameIntoClientArea(IntPtr hwnd, ref Margins margins);

        public static void Apply(Window w, FrameworkElement tint)
        {
            IntPtr hwnd = new WindowInteropHelper(w).Handle;
            int on = 1, mica = 2;
            DwmSetWindowAttribute(hwnd, 20, ref on, 4);                                         // DWMWA_USE_IMMERSIVE_DARK_MODE
            if (tint == null || Environment.OSVersion.Version.Build < 22621) return;
            if (DwmSetWindowAttribute(hwnd, 38, ref mica, 4) != 0) return;                      // DWMWA_SYSTEMBACKDROP_TYPE
            var all = new Margins { Left = -1, Right = -1, Top = -1, Bottom = -1 };
            DwmExtendFrameIntoClientArea(hwnd, ref all);
            HwndSource.FromHwnd(hwnd).CompositionTarget.BackgroundColor = Colors.Transparent;
            w.Background = Brushes.Transparent;
            ((Panel)tint).Background = Theme.Make("#A60B1124");                                 // navy, 65%, over the Mica
        }
    }

    static class Program
    {
        public static readonly string LogFile = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), @"MoonOS Store\store.log");
        static readonly object LogLock = new object();

        public static Stream Res(string name) { return Assembly.GetExecutingAssembly().GetManifestResourceStream(name); }

        public static bool IsElevated { get { return new WindowsPrincipal(WindowsIdentity.GetCurrent()).IsInRole(WindowsBuiltInRole.Administrator); } }

        public static void Log(string line)
        {
            lock (LogLock)
            {
                try
                {
                    Directory.CreateDirectory(Path.GetDirectoryName(LogFile));
                    if (File.Exists(LogFile) && new FileInfo(LogFile).Length > 1024 * 1024) File.Delete(LogFile);
                    File.AppendAllText(LogFile, line + Environment.NewLine);
                }
                catch (IOException) { }
                catch (UnauthorizedAccessException) { }
            }
        }

        [STAThread]
        static int Main(string[] args)
        {
            ServicePointManager.SecurityProtocol = SecurityProtocolType.Tls12 | (SecurityProtocolType)12288;    // 12288 = TLS 1.3
            if (args.Length >= 2 && args[0] == "--worker") return Worker(args);
            if (args.Length == 2 && args[0] == "--selftest") return SelfTest(args[1]);
            if (args.Length == 1 && args[0] == "--update")
            {
                try { return SelfUpdate.Apply(Log); }
                catch (Exception e) { Log("Store update failed: " + e.Message); return 1; }
            }

            var app = new Application();
            app.DispatcherUnhandledException += (s, e) =>
            {
                Log("Error: " + e.Exception);
                MessageBox.Show(e.Exception.Message, "MoonOS Store", MessageBoxButton.OK, MessageBoxImage.Error);
                e.Handled = true;
            };
            app.Run(new Ui().Window);
            return 0;
        }

        // The elevated helper. It only does what the catalogue allows: an op from Engine.Ops on a target that is
        // written in catalog.txt, whatever its command line says.
        static int Worker(string[] args)
        {
            var allowed = new HashSet<string>(Catalog.Load().SelectMany(e => e.AllTargets.Concat(e.Extras)).Select(t => t.Token));
            try
            {
                using (var pipe = new NamedPipeClientStream(".", args[1], PipeDirection.Out))
                {
                    pipe.Connect(15000);
                    var writer = new StreamWriter(pipe, new UTF8Encoding(false)) { AutoFlush = true };
                    bool listening = true;      // false once the window is gone: finish the running install, skip the rest
                    Action<string> send = s =>
                    {
                        lock (writer)       // winget's output and the window watch report from their own threads
                        {
                            if (!listening) return;
                            try { writer.WriteLine(s); } catch (Exception) { listening = false; }
                        }
                    };
                    for (int i = 2; i < args.Length && listening; i++)
                    {
                        string[] p = args[i].Split('|');
                        int code = 87;          // ERROR_INVALID_PARAMETER
                        send("S " + (i - 2));
                        if (p.Length == 2 && Engine.Ops.Contains(p[0]) && allowed.Contains(p[1]))
                        {
                            int job = i - 2;
                            code = Engine.Execute(p[0], Target.Parse(p[1]), l => send("L " + l), on => send("W " + job + (on ? " 1" : " 0")));
                        }
                        send("E " + (i - 2) + " " + code);
                    }
                }
            }
            catch (Exception) { return 1; }
            return 0;
        }

        static int SelfTest(string folder)
        {
            var problems = new List<string>();
            Action<bool, string> check = (ok, what) => { if (!ok) problems.Add(what); };
            string summary = "";
            try
            {
                List<Entry> all = Catalog.Load();
                foreach (Entry e in all) e.LoadIcon();
                summary = all.Count + " programs, " + all.Select(e => e.Category).Distinct().Count() + " categories, "
                    + all.Count(e => e.Icon != null) + " icons, " + all.Count(e => e.Recommended) + " recommended";
                check(all.Count >= 130, "fewer than 130 programs");
                check(all.Select(e => e.Name).Distinct().Count() == all.Count, "two programs share a name");
                check(all.Select(e => e.Slug).Distinct().Count() == all.Count, "two programs share an icon file name");
                check(all.Any(e => e.Recommended), "the Recommended page is empty");
                check(all.All(e => e.Choices.Count > 0 && e.Choices.All(c => c.Targets.Count > 0)), "a program without a target");
                check(all.All(e => e.Choices.Select(c => c.Label).Distinct().Count() == e.Choices.Count), "two choices share a label");
                check(all.SelectMany(e => e.AllTargets).All(t => !t.Interactive || t.User), "an installer with a window must run as the user");
                foreach (string name in Assembly.GetExecutingAssembly().GetManifestResourceNames().Where(n => n.StartsWith("icons.")))
                    check(all.Any(e => "icons." + e.Slug + ".png" == name), name + " belongs to no program");

                Target d = Target.Parse("Discord.Discord~^");
                check(d.Kind == "winget" && d.Id == "Discord.Discord" && d.User && d.Interactive && !d.Elevated, "target suffixes");
                check(Target.Parse("Notepad++.Notepad++").Elevated && Target.Parse("gh:chromium").Elevated && !Target.Parse("store:9PLM9XGG6VKS").Elevated, "who runs what");
                try { Target.Parse("Bad Id\" --override x"); check(false, "a target with spaces and quotes was accepted"); } catch (FormatException) { }

                var ids = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { "Git.Git", "Unity.UnityHub", "VideoLAN.VLC", "Parsec.Parsec", "RiotGames.Valorant.EU" };
                var rows = new[]
                {
                    "Name                 Id              Version    Available  Source",
                    "Git                  Git.Git         2.56.0.3   2.56.1.2   winget",
                    "Go Programming Language amd64 go1.27.3  GoLang.Go  1.27.3  1.27.4  winget",
                    "Unity Hub            Unity.UnityHub  < 4.0.3    4.1.0      winget",
                    "Parsec               Parsec.Parsec   > 150.93   150.104    winget",
                    "VLC media player     VideoLAN.VLC    3.0.24     winget",
                    "VALORANT             RiotGames.Valorant.EU  Unknown  143.0.0.2321459  winget",
                    "qBittorrent          ARP\\Machine\\X86\\qBittorrent   5.2.3",
                    "Arma 3               ARP\\Machine\\X64\\Steam App 107410   Unknown",
                    "WhatsApp             MSIX\\5319275A.WhatsAppDesktop_2.2647.101.0_x64__cv1g1gvanyjgm   2.2647.101.0"
                };
                var have = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                var up = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                Winget.ParseList(rows, ids, have, up);
                check(have.Count == 5 && have["RiotGames.Valorant.EU"] == "" && have["Parsec.Parsec"] == "" && have["git.git"] == "2.56.0.3" && have["VideoLAN.VLC"] == "3.0.24" && have["Unity.UnityHub"] == "", "reading winget's list: installed");
                check(up.Count == 3 && up["Parsec.Parsec"] == "150.104" && up["Git.Git"] == "2.56.1.2" && up["Unity.UnityHub"] == "4.1.0", "reading winget's list: updates");
                check(string.Join("|", Winget.LooseNames(rows)) == "qBittorrent|Arma 3|WhatsApp", "reading winget's list: unmatched rows");

                bool ok;
                check(Engine.Describe("install", d, 0, out ok) == "Installed" && ok, "exit code 0");
                Engine.Describe("install", d, -1978335189, out ok); check(ok, "'no update found' is not a failure");
                Engine.Describe("install", d, 1603, out ok); check(!ok, "an unknown exit code is a failure");
                check(Chromium.IsNewer("159.0.8154.58", "158.0.8127.108") && !Chromium.IsNewer("158.0.1.1", "158.0.1.1") && !Chromium.IsNewer(null, "1.0"), "Chromium version comparison");

                Func<string, bool, bool, string> release = (tag, pre, asset) => "{\"tag_name\":\"" + tag + "\",\"draft\":false,\"prerelease\":" + (pre ? "true" : "false") + ",\"assets\":["
                    + (asset ? "{\"name\":\"MoonOS.Store.exe\",\"browser_download_url\":\"https://example.invalid/" + tag + "\",\"digest\":\"sha256:AB\"}" : "{\"name\":\"MoonOS.apbx\"}") + "]}";
                string feed = "[" + release("v0.3.0", true, true) + "," + release("v0.2.1", false, false) + "," + release("v0.2.0", false, true) + "," + release("v0.1.0", false, true) + "]";
                SelfUpdate.Offer offer = SelfUpdate.Pick(feed, new Version(0, 1, 9, 0));
                check(offer != null && offer.Version == new Version(0, 2, 0) && offer.Url.EndsWith("v0.2.0") && offer.Digest == "sha256:AB", "Store update: newest full release with the exe");
                check(SelfUpdate.Pick(feed, new Version(0, 2, 0, 0)) == null && SelfUpdate.Pick("[]", new Version(0, 1)) == null, "Store update: nothing newer");
                Target left = Target.Parse("ARP\\Machine\\X64\\Riot Vanguard"), mine = Target.Parse("ARP\\User\\X64\\Riot Game Riot_Client.");
                check(left.Kind == "arp" && left.Elevated && !mine.Elevated && mine.Id.EndsWith("Riot_Client."), "leftover targets");
                try { Target.Parse("ARP\\Machine\\X64\\a\" --override x"); check(false, "a leftover id with a quote must be refused"); } catch (FormatException) { }
                Entry riot = all.First(e => e.Name == "Riot Client");
                var gone = new Snapshot(); gone.Arp.Add("ARP\\Machine\\X64\\Riot Vanguard");
                riot.Apply(gone);
                check(riot.Installed && riot.InstalledExtras.Count == 1 && riot.InstalledTargets.Count == 0, "a program of which only a leftover remains can still be removed");
                riot.Apply(new Snapshot());

                var waiting = new Job("x", "install", d);
                waiting.Start(); waiting.Prompt(true);
                check(waiting.State.StartsWith("Waiting for your answer"), "a job with its own window open says so");
                waiting.Prompt(false); check(waiting.State.StartsWith("Installing"), "and goes back when the window closes");
                waiting.Finish(0); waiting.Prompt(true); check(waiting.State == "Installed", "a finished job keeps its result");

                string exe = Path.Combine(folder, "swap.exe");
                File.WriteAllText(exe, "old"); File.WriteAllText(exe + ".new", "new"); File.WriteAllText(exe + ".old", "older");
                SelfUpdate.Swap(exe, exe + ".new");
                check(File.ReadAllText(exe) == "new" && File.ReadAllText(exe + ".old") == "old" && !File.Exists(exe + ".new"), "Store update: swapping the exe");

                new Ui().Render(Path.Combine(folder, "store.png"));
            }
            catch (Exception e) { problems.Add(e.ToString()); }
            File.WriteAllText(Path.Combine(folder, "selftest.txt"), summary + Environment.NewLine
                + (problems.Count == 0 ? "OK" : "FAILED" + Environment.NewLine + string.Join(Environment.NewLine, problems)) + Environment.NewLine);
            return problems.Count == 0 ? 0 : 1;
        }
    }
}
