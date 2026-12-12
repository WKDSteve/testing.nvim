# The top-level windows of the session for the window and close steps of a test sheet (testing.sheet.windows).
# Its text is the constant -Command of powershell.exe (no double quotes in it, no -File: no execution policy); what
# varies comes from the environment:
#   TESTING_WIN_OP      list | close
#   TESTING_WIN_OUT     list: the file of the lines
#   TESTING_WIN_HANDLE  close: the native handle of the window
# list   one line per window: handle, process id, process name, visual state (Normal, Maximized, Minimized or empty),
#        offscreen (True/False), in front (1/0), title; fields joined by a tab, the title last
# close  asks the window to close as its close button does (UI Automation WindowPattern.Close, no kill, no keys);
#        exit 3 when there is no such window or it cannot be asked
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
$A = [System.Windows.Automation.AutomationElement]
$root = $A::RootElement
$tab = [string][char]9
$utf8 = New-Object System.Text.UTF8Encoding $false
$all = $root.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)
if ($env:TESTING_WIN_OP -eq 'list') {
  $front = 0
  try {
    $e = $A::FocusedElement
    $walker = [System.Windows.Automation.TreeWalker]::RawViewWalker
    while ($e -ne $null) {
      $parent = $walker.GetParent($e)
      if ($parent -eq $null -or [System.Windows.Automation.Automation]::Compare($parent, $root)) { break }
      $e = $parent
    }
    if ($e -ne $null) { $front = $e.Current.NativeWindowHandle }
  } catch { $front = 0 }
  $names = @{}
  foreach ($p in Get-Process) { $names[$p.Id] = $p.ProcessName }
  $lines = New-Object System.Collections.Generic.List[string]
  foreach ($w in $all) {
    try {
      $c = $w.Current
      $state = ''
      $pat = $null
      if ($w.TryGetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern, [ref]$pat)) {
        $state = [string]$pat.Current.WindowVisualState
      }
      $name = $names[$c.ProcessId]
      if (-not $name) { $name = '' }
      $isFront = if ($c.NativeWindowHandle -eq $front) { '1' } else { '0' }
      $title = ([string]$c.Name) -replace '[\r\n\t]', ' '
      $lines.Add((([string]$c.NativeWindowHandle), ([string]$c.ProcessId), $name, $state, ([string]$c.IsOffscreen), $isFront, $title) -join $tab)
    } catch { }
  }
  [IO.File]::WriteAllLines($env:TESTING_WIN_OUT, $lines, $utf8)
  exit 0
}
if ($env:TESTING_WIN_OP -eq 'close') {
  $want = [int64]$env:TESTING_WIN_HANDLE
  foreach ($w in $all) {
    if ([int64]$w.Current.NativeWindowHandle -eq $want) {
      $pat = $null
      if (-not $w.TryGetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern, [ref]$pat)) { exit 3 }
      $pat.Close()
      exit 0
    }
  }
  exit 3
}
exit 2
