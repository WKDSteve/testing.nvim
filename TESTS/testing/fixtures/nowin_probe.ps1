# TESTS/testing/fixtures/nowin_probe.ps1 -- start a command the way a hub starts the engine (CREATE_NO_WINDOW, in a job
# object of its own) and report every window a process of its tree showed until the whole tree ended.
#
# Used by TESTS/testing/fleet_no_window_spec.lua. Windows and PowerShell 7 only; no admin rights, nothing injected, no
# foreign process memory read (the same technique as app-proc-watch of the author's tasks-vault, cut down to the one
# question "did a process of the tree get a window?").
#
#   pwsh -NoProfile -File nowin_probe.ps1 -CommandLine <line> -Stdin <file> -Stdout <file> -Stderr <file> -Out <json>
#        [-EnvFile <json>] [-TimeoutSeconds 120] [-PollMs 20]
#
# The child gets the environment of -EnvFile (else this script's) and this script's working directory. Exit 0 = the tree showed no window, 1 = it did
# (the JSON names each), 2 = the probe failed (the JSON or stderr says why).
#
# How a window is seen (each one counts once, by its handle):
# - a WinEvent hook out of context (EVENT_OBJECT_CREATE and EVENT_OBJECT_SHOW of top-level windows) reads the window
#   at the event: class, process, visible, owner; a process belongs to the tree when IsProcessInJob says so (at the
#   event) or the job reported its PID (JOB_OBJECT_MSG_NEW_PROCESS, checked again at the end);
# - a poll (every -PollMs, 20 ms) of the windows of the tree's processes catches what the hook missed.
# A window of the tree counts when it was visible (a console window of conhost, any GUI window) or when it is a
# PseudoConsoleWindow with an owner (a console handed to Windows Terminal: the terminal window owns it). A hidden
# ConsoleWindowClass (the console of a CREATE_NO_WINDOW process) and an owner-less PseudoConsoleWindow (a ConPTY of
# the tree itself) are no window anyone sees.

param(
  [Parameter(Mandatory)] [string] $CommandLine,
  [Parameter(Mandatory)] [string] $Stdin,
  [Parameter(Mandatory)] [string] $Stdout,
  [Parameter(Mandatory)] [string] $Stderr,
  [Parameter(Mandatory)] [string] $Out,
  [string] $EnvFile,
  [int] $TimeoutSeconds = 120,
  [int] $PollMs = 20
)

$ErrorActionPreference = 'Stop'

if (-not $IsWindows) {
  [Console]::Error.WriteLine('nowin_probe: Windows only')
  exit 2
}

Add-Type -TypeDefinition @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public static class NoWinProbe {
  // ── Win32 ──
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
  struct STARTUPINFO {
    public int cb; public string lpReserved; public string lpDesktop; public string lpTitle;
    public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
    public short wShowWindow, cbReserved2; public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
  }
  [StructLayout(LayoutKind.Sequential)]
  struct PROCESS_INFORMATION { public IntPtr hProcess, hThread; public int dwProcessId, dwThreadId; }
  [StructLayout(LayoutKind.Sequential)]
  struct SECURITY_ATTRIBUTES { public int nLength; public IntPtr lpSecurityDescriptor; public bool bInheritHandle; }
  [StructLayout(LayoutKind.Sequential)]
  struct JOBOBJECT_ASSOCIATE_COMPLETION_PORT { public IntPtr CompletionKey, CompletionPort; }
  [StructLayout(LayoutKind.Sequential)]
  struct MSG { public IntPtr hwnd; public uint message; public IntPtr wParam, lParam; public uint time; public int x, y; }

  delegate void WinEventProc(IntPtr hook, uint ev, IntPtr hwnd, int idObject, int idChild, uint thread, uint time);
  delegate bool EnumWindowsProc(IntPtr hwnd, IntPtr lParam);

  [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)]
  static extern bool CreateProcessW(string app, StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags,
    IntPtr env, string dir, ref STARTUPINFO si, out PROCESS_INFORMATION pi);
  [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)]
  static extern IntPtr CreateFileW(string name, uint access, uint share, ref SECURITY_ATTRIBUTES sa, uint disp,
    uint flags, IntPtr template);
  [DllImport("kernel32", SetLastError = true)] static extern IntPtr CreateJobObjectW(IntPtr sa, IntPtr name);
  [DllImport("kernel32", SetLastError = true)]
  static extern bool SetInformationJobObject(IntPtr job, int cls, ref JOBOBJECT_ASSOCIATE_COMPLETION_PORT info, int len);
  [DllImport("kernel32", SetLastError = true)] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr proc);
  [DllImport("kernel32", SetLastError = true)] static extern bool TerminateJobObject(IntPtr job, uint code);
  [DllImport("kernel32", SetLastError = true)]
  static extern IntPtr CreateIoCompletionPort(IntPtr file, IntPtr port, IntPtr key, uint threads);
  [DllImport("kernel32", SetLastError = true)]
  static extern bool GetQueuedCompletionStatus(IntPtr port, out uint bytes, out IntPtr key, out IntPtr overlapped,
    uint ms);
  [DllImport("kernel32", SetLastError = true)] static extern uint ResumeThread(IntPtr thread);
  [DllImport("kernel32", SetLastError = true)] static extern bool CloseHandle(IntPtr h);
  [DllImport("kernel32", SetLastError = true)] static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
  [DllImport("kernel32", SetLastError = true)] static extern bool IsProcessInJob(IntPtr proc, IntPtr job, out bool r);
  [DllImport("kernel32", SetLastError = true)] static extern bool GetExitCodeProcess(IntPtr proc, out uint code);
  [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)]
  static extern bool QueryFullProcessImageNameW(IntPtr proc, int flags, StringBuilder name, ref int size);
  [DllImport("kernel32")] static extern uint GetCurrentThreadId();

  [DllImport("user32")] static extern IntPtr SetWinEventHook(uint min, uint max, IntPtr mod, WinEventProc proc,
    uint pid, uint thread, uint flags);
  [DllImport("user32")] static extern bool UnhookWinEvent(IntPtr hook);
  [DllImport("user32")] static extern int GetMessageW(out MSG msg, IntPtr hwnd, uint min, uint max);
  [DllImport("user32")] static extern bool PostThreadMessageW(uint thread, uint msg, IntPtr w, IntPtr l);
  [DllImport("user32")] static extern bool EnumWindows(EnumWindowsProc proc, IntPtr lParam);
  [DllImport("user32")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, out int pid);
  [DllImport("user32")] static extern bool IsWindowVisible(IntPtr hwnd);
  [DllImport("user32")] static extern IntPtr GetAncestor(IntPtr hwnd, uint flags);
  [DllImport("user32")] static extern IntPtr GetWindow(IntPtr hwnd, uint cmd);
  [DllImport("user32", CharSet = CharSet.Unicode)] static extern int GetClassNameW(IntPtr hwnd, StringBuilder s, int n);
  [DllImport("user32", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr hwnd, StringBuilder s, int n);

  const uint CREATE_SUSPENDED = 0x4, CREATE_NO_WINDOW = 0x08000000, CREATE_UNICODE_ENVIRONMENT = 0x400;
  const uint CREATE_BREAKAWAY_FROM_JOB = 0x01000000;
  const int STARTF_USESTDHANDLES = 0x100;
  const uint GENERIC_READ = 0x80000000, GENERIC_WRITE = 0x40000000, FILE_SHARE_RW = 3;
  const uint OPEN_EXISTING = 3, CREATE_ALWAYS = 2;
  const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
  const uint EVENT_OBJECT_CREATE = 0x8000, EVENT_OBJECT_SHOW = 0x8002;
  const uint WINEVENT_OUTOFCONTEXT = 0, WINEVENT_SKIPOWNPROCESS = 2;
  const uint GA_ROOT = 2, GW_OWNER = 4, WM_QUIT = 0x12;
  const int JobObjectAssociateCompletionPortInformation = 7;
  const uint JOB_OBJECT_MSG_ACTIVE_PROCESS_ZERO = 4, JOB_OBJECT_MSG_NEW_PROCESS = 6;

  // ── state ──
  static IntPtr job;
  static readonly object gate = new object();
  static readonly HashSet<int> treePids = new HashSet<int>();
  static readonly Dictionary<int, string> images = new Dictionary<int, string>();
  // every window seen of interest, by handle (the first reading wins; visible/owner are or-ed in)
  static readonly Dictionary<IntPtr, Dictionary<string, object>> windows = new Dictionary<IntPtr, Dictionary<string, object>>();
  static readonly ConcurrentQueue<Tuple<IntPtr, string>> events = new ConcurrentQueue<Tuple<IntPtr, string>>();
  static WinEventProc hookProc; // kept alive against the GC
  static uint hookThread;
  static readonly ManualResetEvent hookReady = new ManualResetEvent(false);

  static string ClassOf(IntPtr h) { var s = new StringBuilder(256); GetClassNameW(h, s, 256); return s.ToString(); }
  static string TitleOf(IntPtr h) { var s = new StringBuilder(256); GetWindowTextW(h, s, 256); return s.ToString(); }

  static string ImageOf(int pid) {
    IntPtr p = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
    if (p == IntPtr.Zero) return null;
    try { var s = new StringBuilder(1024); int n = 1024; return QueryFullProcessImageNameW(p, 0, s, ref n) ? s.ToString() : null; }
    finally { CloseHandle(p); }
  }

  // true/false when the process could be asked, null when it is gone
  static bool? InJob(int pid) {
    IntPtr p = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
    if (p == IntPtr.Zero) return null;
    try { bool r; return IsProcessInJob(p, job, out r) ? (bool?)r : null; } finally { CloseHandle(p); }
  }

  static bool IsConhost(string image) {
    return image != null && image.EndsWith("\\conhost.exe", StringComparison.OrdinalIgnoreCase);
  }

  // the image of a process, also of one that has just ended: as it was read while it lived (under `gate`)
  static string NameOf(int pid) {
    string image = ImageOf(pid);
    if (image != null) images[pid] = image; else images.TryGetValue(pid, out image);
    return image;
  }

  // read a window now; `how` is the source (create, show, poll)
  static void Note(IntPtr hwnd, string how) {
    if (GetAncestor(hwnd, GA_ROOT) != hwnd) return;
    int pid; GetWindowThreadProcessId(hwnd, out pid);
    if (pid == 0) return;
    string cls = ClassOf(hwnd);
    bool visible = IsWindowVisible(hwnd) || how == "show";
    IntPtr owner = GetWindow(hwnd, GW_OWNER);
    bool? inJob = InJob(pid);
    bool interesting = inJob == true || cls == "PseudoConsoleWindow" || cls == "ConsoleWindowClass";
    lock (gate) {
      if (!interesting && !treePids.Contains(pid) && !windows.ContainsKey(hwnd)) return;
      Dictionary<string, object> w;
      if (!windows.TryGetValue(hwnd, out w)) {
        w = new Dictionary<string, object>();
        w["hwnd"] = hwnd.ToInt64(); w["class"] = cls; w["title"] = TitleOf(hwnd); w["pid"] = pid;
        w["image"] = NameOf(pid); w["in_job"] = inJob; w["first_seen"] = how; w["visible"] = false;
        w["owner"] = 0L; w["owner_class"] = null; w["owner_pid"] = 0;
        windows[hwnd] = w;
      }
      if (inJob == true) w["in_job"] = true;
      if ((int)w["pid"] != pid) {
        // a console window belongs to conhost before its program is attached and again once the program has ended: the
        // program stays the one named, else the name would hang on when the last look fell. A process that ended before
        // its name was read does not take the place of a named program either
        string image = NameOf(pid), before = (string)w["image"];
        if (before == null || IsConhost(before) || (image != null && !IsConhost(image))) {
          w["pid"] = pid; w["image"] = image;
          w["in_job"] = inJob ?? (treePids.Contains(pid) ? true : (bool?)null);
        }
      }
      if (visible) w["visible"] = true;
      if (owner != IntPtr.Zero && (long)w["owner"] == 0L) {
        int opid; GetWindowThreadProcessId(owner, out opid);
        w["owner"] = owner.ToInt64(); w["owner_class"] = ClassOf(owner); w["owner_pid"] = opid;
      }
    }
  }

  static void HookThread() {
    hookThread = GetCurrentThreadId();
    hookProc = (hook, ev, hwnd, idObject, idChild, thread, time) => {
      if (idObject != 0 || idChild != 0 || hwnd == IntPtr.Zero) return;
      try { Note(hwnd, ev == EVENT_OBJECT_SHOW ? "show" : "create"); } catch { }
    };
    IntPtr hook = SetWinEventHook(EVENT_OBJECT_CREATE, EVENT_OBJECT_SHOW, IntPtr.Zero, hookProc, 0, 0,
      WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS);
    hookReady.Set();
    if (hook == IntPtr.Zero) return;
    MSG m;
    while (GetMessageW(out m, IntPtr.Zero, 0, 0) > 0) { }
    UnhookWinEvent(hook);
  }

  static void Poll() {
    EnumWindows((h, l) => {
      int pid; GetWindowThreadProcessId(h, out pid);
      bool known; lock (gate) { known = treePids.Contains(pid) || windows.ContainsKey(h); }
      if (known) Note(h, "poll");
      return true;
    }, IntPtr.Zero);
  }

  static IntPtr OpenStd(string path, bool write) {
    var sa = new SECURITY_ATTRIBUTES { nLength = Marshal.SizeOf(typeof(SECURITY_ATTRIBUTES)), bInheritHandle = true };
    IntPtr h = CreateFileW(path, write ? GENERIC_WRITE : GENERIC_READ, FILE_SHARE_RW, ref sa,
      write ? CREATE_ALWAYS : OPEN_EXISTING, 0x80, IntPtr.Zero);
    if (h == new IntPtr(-1)) throw new Win32Exception(Marshal.GetLastWin32Error(), path);
    return h;
  }

  // the counted windows: of the tree, and seen by anyone
  static bool Counts(Dictionary<string, object> w) {
    if (!(w["in_job"] is bool && (bool)w["in_job"]) && !treePids.Contains((int)w["pid"])) return false;
    string cls = (string)w["class"];
    if (cls == "PseudoConsoleWindow") return (long)w["owner"] != 0L;
    return (bool)w["visible"];
  }

  public static Dictionary<string, object> Run(string cmdline, string envBlock, string stdin, string stdout,
      string stderr, int timeoutS, int pollMs) {
    var result = new Dictionary<string, object>();
    job = CreateJobObjectW(IntPtr.Zero, IntPtr.Zero);
    if (job == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateJobObject");
    IntPtr port = CreateIoCompletionPort(new IntPtr(-1), IntPtr.Zero, IntPtr.Zero, 1);
    var assoc = new JOBOBJECT_ASSOCIATE_COMPLETION_PORT { CompletionKey = job, CompletionPort = port };
    if (!SetInformationJobObject(job, JobObjectAssociateCompletionPortInformation, ref assoc, Marshal.SizeOf(assoc)))
      throw new Win32Exception(Marshal.GetLastWin32Error(), "SetInformationJobObject");

    var t = new Thread(HookThread) { IsBackground = true };
    t.Start();
    hookReady.WaitOne();

    IntPtr hin = OpenStd(stdin, false), hout = OpenStd(stdout, true), herr = OpenStd(stderr, true);
    var si = new STARTUPINFO();
    si.cb = Marshal.SizeOf(si);
    si.dwFlags = STARTF_USESTDHANDLES;
    si.hStdInput = hin; si.hStdOutput = hout; si.hStdError = herr;
    PROCESS_INFORMATION pi;
    IntPtr env = envBlock == null ? IntPtr.Zero : Marshal.StringToHGlobalUni(envBlock);
    bool created = CreateProcessW(null, new StringBuilder(cmdline), IntPtr.Zero, IntPtr.Zero, true,
      CREATE_SUSPENDED | CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT, env, null, ref si, out pi);
    int err = Marshal.GetLastWin32Error();
    if (env != IntPtr.Zero) Marshal.FreeHGlobal(env);
    CloseHandle(hin); CloseHandle(hout); CloseHandle(herr);
    if (!created) throw new Win32Exception(err, "CreateProcess " + cmdline);
    if (!AssignProcessToJobObject(job, pi.hProcess))
      throw new Win32Exception(Marshal.GetLastWin32Error(), "AssignProcessToJobObject");
    lock (gate) { treePids.Add(pi.dwProcessId); }
    ResumeThread(pi.hThread);
    CloseHandle(pi.hThread);

    var started = DateTime.UtcNow;
    bool timedOut = false, empty = false;
    while (!empty) {
      uint code; IntPtr key, ov;
      while (GetQueuedCompletionStatus(port, out code, out key, out ov, 0)) {
        int pid = ov.ToInt32();
        if (code == JOB_OBJECT_MSG_NEW_PROCESS) {
          string img = ImageOf(pid);
          lock (gate) { treePids.Add(pid); if (img != null) images[pid] = img; }
        } else if (code == JOB_OBJECT_MSG_ACTIVE_PROCESS_ZERO) {
          empty = true;
        }
      }
      Poll();
      if (empty) break;
      if ((DateTime.UtcNow - started).TotalSeconds > timeoutS) { timedOut = true; TerminateJobObject(job, 1); break; }
      Thread.Sleep(pollMs);
    }
    // late hook events of the last windows
    Thread.Sleep(300);
    PostThreadMessageW(hookThread, WM_QUIT, IntPtr.Zero, IntPtr.Zero);
    t.Join(2000);

    uint exit; GetExitCodeProcess(pi.hProcess, out exit);
    CloseHandle(pi.hProcess);

    var all = new List<object>();
    var counted = new List<object>();
    lock (gate) {
      foreach (var w in windows.Values) {
        // the job may have told the name after the last look at the window
        string late;
        if (w["image"] == null && images.TryGetValue((int)w["pid"], out late)) w["image"] = late;
        all.Add(w);
        if (Counts(w)) counted.Add(w);
      }
      var procs = new List<object>();
      foreach (var pid in treePids) {
        string img; images.TryGetValue(pid, out img);
        procs.Add(new Dictionary<string, object> { { "pid", pid }, { "image", img } });
      }
      result["processes"] = procs;
    }
    result["exit_code"] = (int)exit;
    result["timed_out"] = timedOut;
    result["seconds"] = Math.Round((DateTime.UtcNow - started).TotalSeconds, 2);
    result["windows"] = counted;
    result["seen"] = all;
    return result;
  }
}
'@

try {
  # -EnvFile: a JSON object, the child's whole environment (as a hub passes only its allow-list); without it the child
  # inherits this script's environment
  $block = $null
  if ($EnvFile) {
    $vars = Get-Content -LiteralPath $EnvFile -Raw | ConvertFrom-Json -AsHashtable
    $nul = [string][char]0
    $block = (($vars.Keys | Sort-Object { $_.ToUpperInvariant() } | ForEach-Object { "$_=$($vars[$_])" }) -join $nul) +
      $nul + $nul
  }
  $r = [NoWinProbe]::Run($CommandLine, $block, $Stdin, $Stdout, $Stderr, $TimeoutSeconds, $PollMs)
  $r | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Out -Encoding utf8
  if ($r.windows.Count -gt 0) { exit 1 }
  exit 0
} catch {
  [Console]::Error.WriteLine("nowin_probe: $($_.Exception.Message)")
  @{ error = $_.Exception.Message } | ConvertTo-Json | Set-Content -LiteralPath $Out -Encoding utf8
  exit 2
}
