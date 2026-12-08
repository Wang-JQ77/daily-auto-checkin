# extract-workbuddy-key.ps1
# Extracts the WorkBuddy at-rest encryption key from the running client process
# and caches it to ~/.daily-checkin/workbuddy-secret.txt
#
# WorkBuddy 5.x stores login tokens as {$wbEncrypted:1, envelope:"..."} (AES-256-GCM).
# The key material is held by the client native module and is NOT persisted to disk,
# so it must be read from process memory once. The key is stable across restarts,
# so a single extraction is enough until the client rotates it.
#
# Usage: .\extract-workbuddy-key.ps1 [-NoStart]

param([switch]$NoStart)

$ErrorActionPreference = 'Stop'

$cs = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public class WbKeyHunter
{
    const int PROCESS_QUERY_INFORMATION = 0x0400;
    const int PROCESS_VM_READ = 0x0010;
    const int MEM_COMMIT = 0x1000;
    const int PAGE_GUARD = 0x100;

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr OpenProcess(int access, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReadProcessMemory(IntPtr hProcess, IntPtr baseAddr, byte[] buffer, IntPtr size, out IntPtr bytesRead);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr VirtualQueryEx(IntPtr hProcess, IntPtr addr, out MEMORY_BASIC_INFORMATION mbi, IntPtr length);

    [StructLayout(LayoutKind.Sequential)]
    struct MEMORY_BASIC_INFORMATION
    {
        public IntPtr BaseAddress;
        public IntPtr AllocationBase;
        public uint AllocationProtect;
        public IntPtr RegionSize;
        public uint State;
        public uint Protect;
        public uint Type;
    }

    static bool IsReadable(uint protect)
    {
        if ((protect & PAGE_GUARD) != 0) return false;
        uint p = protect & 0xFF;
        return p == 0x02 || p == 0x04 || p == 0x08 || p == 0x20 || p == 0x40 || p == 0x80;
    }

    static bool IsB64Char(byte b)
    {
        return (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') || b == '+' || b == '/';
    }

    public static List<string> CollectKeys(int pid, int limit)
    {
        var set = new HashSet<string>();
        IntPtr h = OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_VM_READ, false, pid);
        if (h == IntPtr.Zero) return new List<string>();
        try
        {
            IntPtr addr = IntPtr.Zero;
            MEMORY_BASIC_INFORMATION mbi;
            int mbiSize = Marshal.SizeOf(typeof(MEMORY_BASIC_INFORMATION));
            while (addr.ToInt64() < 0x7FFFFFFFFFFF && set.Count < limit)
            {
                if (VirtualQueryEx(h, addr, out mbi, (IntPtr)mbiSize) == IntPtr.Zero) break;
                long regionSize = mbi.RegionSize.ToInt64();
                if (regionSize <= 0) break;
                if (mbi.State == MEM_COMMIT && IsReadable(mbi.Protect) && regionSize <= 512L * 1024 * 1024)
                {
                    int size = (int)regionSize;
                    byte[] buf = new byte[size];
                    IntPtr read;
                    if (ReadProcessMemory(h, mbi.BaseAddress, buf, (IntPtr)size, out read))
                    {
                        int n = (int)read.ToInt64();
                        for (int i = 0; i + 44 <= n; i++)
                        {
                            if (buf[i + 43] != '=') continue;
                            bool ok = true;
                            for (int k = 0; k < 43; k++) { if (!IsB64Char(buf[i + k])) { ok = false; break; } }
                            if (!ok) continue;
                            if (i > 0 && (IsB64Char(buf[i - 1]) || buf[i - 1] == '=')) continue;
                            if (i + 44 < n && IsB64Char(buf[i + 44])) continue;
                            set.Add(Encoding.ASCII.GetString(buf, i, 44));
                            if (set.Count >= limit) break;
                        }
                    }
                }
                addr = new IntPtr(mbi.BaseAddress.ToInt64() + regionSize);
            }
        }
        finally { CloseHandle(h); }
        return new List<string>(set);
    }
}
'@

Add-Type -TypeDefinition $cs

# ---- 1. Read target keyId from the encrypted session file ----
$sessionFile = Join-Path $env:LOCALAPPDATA 'CodeBuddyExtension\Data\Public\auth\workbuddy-desktop.info'
if (-not (Test-Path $sessionFile)) {
    Write-Host "[ERROR] WorkBuddy session file not found. Please log in to WorkBuddy first." -ForegroundColor Red
    exit 1
}

$session = Get-Content $sessionFile -Raw | ConvertFrom-Json
$at = $session.auth.accessToken

if ($at -is [string]) {
    Write-Host "[INFO] Credentials are NOT encrypted; no key extraction needed." -ForegroundColor Yellow
    exit 0
}

$envJson = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($at.envelope))
$keyId = ($envJson | ConvertFrom-Json).keyId
Write-Host "[INFO] target keyId: $keyId"

# ---- 2. Make sure WorkBuddy is running ----
$procs = Get-Process | Where-Object { $_.Name -like '*WorkBuddy*' } | Sort-Object WorkingSet64 -Descending
if (-not $procs) {
    if ($NoStart) {
        Write-Host "[ERROR] WorkBuddy is not running. Start it first, then retry." -ForegroundColor Red
        exit 1
    }
    Write-Host "[INFO] Starting WorkBuddy to capture the key..."
    $exe = Get-ChildItem 'D:\WorkBuddy\versions' -Directory -ErrorAction SilentlyContinue |
        Sort-Object Name -Descending | Select-Object -First 1
    $target = if ($exe) { Join-Path $exe.FullName 'WorkBuddy-app.exe' } else { 'D:\WorkBuddy\WorkBuddy.exe' }
    if (-not (Test-Path $target)) { $target = 'D:\WorkBuddy\WorkBuddy.exe' }
    Start-Process $target
    Start-Sleep -Seconds 22
    $procs = Get-Process | Where-Object { $_.Name -like '*WorkBuddy*' } | Sort-Object WorkingSet64 -Descending
}

if (-not $procs) {
    Write-Host "[ERROR] Failed to start WorkBuddy." -ForegroundColor Red
    exit 1
}
Write-Host "[INFO] scanning $($procs.Count) process(es)..."

# ---- 3. Collect candidates and match against keyId ----
$sha = [System.Security.Cryptography.SHA256]::Create()
$match = $null
foreach ($p in $procs) {
    if ($match) { break }
    $mb = [math]::Round($p.WorkingSet64 / 1MB, 0)
    Write-Host "  scanning PID $($p.Id) ($mb MB)"
    $cands = [WbKeyHunter]::CollectKeys($p.Id, 3000)
    foreach ($c in $cands) {
        $inner = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($c))
        $outer = $sha.ComputeHash($inner)
        $hex = -join ($outer[0..7] | ForEach-Object { $_.ToString('x2') })
        if ($hex -eq $keyId) { $match = $c; break }
    }
}

if (-not $match) {
    Write-Host "[FAILED] Key not found in memory. Try restarting WorkBuddy and run again." -ForegroundColor Red
    exit 1
}

# ---- 4. Cache the key ----
$baseDir = Join-Path $env:USERPROFILE '.daily-checkin'
New-Item -ItemType Directory -Force -Path $baseDir | Out-Null
$outFile = Join-Path $baseDir 'workbuddy-secret.txt'
Set-Content -Path $outFile -Value $match -NoNewline -Encoding ASCII

Write-Host ""
Write-Host "[OK] Key extracted and saved to $outFile" -ForegroundColor Green
Write-Host "     keyId: $keyId"
Write-Host "     length: $($match.Length) chars"
