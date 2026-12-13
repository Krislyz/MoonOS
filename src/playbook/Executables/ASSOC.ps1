# Dot-sourced by APPS.ps1. Makes a program the default for file types, for the signed-in user.
#
# Windows keeps the default for a file type in HKCU\...\Explorer\FileExts\<ext>\UserChoice, together with a hash
# over the extension, the user's SID, the ProgId and the minute of the write. An entry without the right hash is
# ignored, which is why no installer can make itself the default.
#
# The hash below was checked on build 26100.9974 (IoT Enterprise LTSC 2024): it reproduced seven defaults Windows
# itself had written, a default written with it was honoured, and one with a wrong hash was not.
# This is not a documented interface. If Microsoft changes the scheme, Windows ignores the entry and asks
# "How do you want to open this file?" once instead; nothing breaks.

Add-Type -TypeDefinition @'
using System; using System.Text; using System.Security.Cryptography;
public static class MoonAssoc {
    public static string Hash(string ext, string sid, string progId, DateTime utc) {
        long ft = new DateTime(utc.Year, utc.Month, utc.Day, utc.Hour, utc.Minute, 0, DateTimeKind.Utc).ToFileTimeUtc();
        string s = (ext + sid + progId + ((uint)(ft >> 32)).ToString("x8") + ((uint)ft).ToString("x8")
            + "User Choice set via Windows User Experience {D18B6DD5-6124-4341-9318-804003BAFA0B}").ToLowerInvariant();
        byte[] data = Encoding.Unicode.GetBytes(s + "\0");
        byte[] md5 = MD5.Create().ComputeHash(data);
        int words = data.Length / 4; if ((words & 1) == 1) words--;
        if (words < 2) return "";
        uint[] d = new uint[words]; for (int i = 0; i < words; i++) d[i] = BitConverter.ToUInt32(data, i * 4);
        uint m0 = BitConverter.ToUInt32(md5, 0) | 1, m1 = BitConverter.ToUInt32(md5, 4) | 1;
        unchecked {
            uint a1 = m0 + 0x69FB0000u, a2 = m1 + 0x13DB0000u, o1 = 0, o2 = 0;
            for (int p = 0; p < words; p += 2) {
                uint r0 = d[p] + o1;
                uint x = r0 * a1 - 0x10FA9605u * (r0 >> 16);
                x = 0x79F8A395u * x + 0x689B6B9Fu * (x >> 16);
                uint r3 = 0xEA970001u * x - 0x3C101569u * (x >> 16);
                uint r4 = r3 + d[p + 1];
                uint r5 = o2 + r3;
                uint y = r4 * a2 - 0x3CE8EC25u * (r4 >> 16);
                y = 0x59C3AF2Du * y - 0x2232E0F1u * (y >> 16);
                o1 = 0x1EC90001u * y + 0x35BD1EC9u * (y >> 16);
                o2 = r5 + o1;
            }
            uint q1 = 0, q2 = 0;
            for (int p = 0; p < words; p += 2) {
                uint r0 = d[p] + q1;
                uint x = r0 * m0;
                x = 0xB1110000u * x - 0x30674EEFu * (x >> 16);
                x = 0x5B9F0000u * x - 0x78F7A461u * (x >> 16);
                x = 0x12CEB96Du * (x >> 16) - 0x46930000u * x;
                uint r3 = 0x1D830000u * x + 0x257E1D83u * (x >> 16);
                uint y = m1 * (r3 + d[p + 1]);
                y = 0x16F50000u * y - 0x5D8BE90Bu * (y >> 16);
                y = 0x96FF0000u * y - 0x2C7C6901u * (y >> 16);
                y = 0x2B890000u * y + 0x7C932B89u * (y >> 16);
                q1 = 0x9F690000u * y - 0x405B6097u * (y >> 16);
                q2 = q1 + q2 + r3;
            }
            byte[] o = new byte[8];
            BitConverter.GetBytes(o1 ^ q1).CopyTo(o, 0); BitConverter.GetBytes(o2 ^ q2).CopyTo(o, 4);
            return Convert.ToBase64String(o);
        }
    }
}
'@

function Set-FileDefault {
    # Makes $ProgId (which must exist under HKCU\Software\Classes or HKCR) the default for each extension.
    param([Parameter(Mandatory)][string]$ProgId, [Parameter(Mandatory)][string[]]$Extension)
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    if ($sid -eq 'S-1-5-18') { Write-Output 'Running as SYSTEM, so there is no user to set file defaults for. Skipped.'; return }
    $done = 0
    foreach ($ext in $Extension) {
        try {
            # The hash covers the minute of the write, so do not start one in the last seconds of a minute.
            if ([DateTime]::UtcNow.Second -gt 55) { Start-Sleep -Seconds 6 }
            $k = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey("Software\Microsoft\Windows\CurrentVersion\Explorer\FileExts\$ext")
            # Windows denies the user "set value" on an existing UserChoice key; deleting the key is allowed.
            $k.DeleteSubKey('UserChoice', $false)
            $u = $k.CreateSubKey('UserChoice')
            $u.SetValue('ProgId', $ProgId)
            $u.SetValue('Hash', [MoonAssoc]::Hash($ext, $sid, $ProgId, [DateTime]::UtcNow))
            $u.Close(); $k.Close()
            $done++
        } catch { Write-Output "$ext could not be set: $($_.Exception.Message)" }
    }
    Write-Output "$ProgId is now the default for $done of $($Extension.Count) file types."
}
