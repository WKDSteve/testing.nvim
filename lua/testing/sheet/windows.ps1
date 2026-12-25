# The top-level windows of the session for the window and close steps of a test sheet (testing.sheet.windows).
# Its text is the constant -Command of powershell.exe (no double quotes in it, no -File: no execution policy). One
# process answers for a whole sheet: starting one costs a second and more. It reads one command per line from stdin and
# ends with it, so it cannot outlive the run that started it, however that ends.
#   list            one line per window: handle, process id, process name, visual state (Normal, Maximized, Minimized or
#                   empty), offscreen (True/False), in front (1/0), title; fields joined by a tab, the title last
#   close <handle>  asks the window to close as its close button does (UI Automation WindowPattern.Close, no kill, no
#                   keys)
# After each command a line `end <code>`: 0 done, 3 no such window or it cannot be asked, 1 with the error behind it.
$ErrorActionPreference = 'Stop'
$utf8 = New-Object System.Text.UTF8Encoding $false
$in = New-Object System.IO.StreamReader ([Console]::OpenStandardInput()), $utf8
$out = New-Object System.IO.StreamWriter ([Console]::OpenStandardOutput()), $utf8
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
$A = [System.Windows.Automation.AutomationElement]
$root = $A::RootElement
$tab = [string][char]9
function Get-Windows {
  $root.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)
}
function Write-Windows {
  $all = Get-Windows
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
  foreach ($l in $lines) { $out.WriteLine($l) }
}
function Close-Window([int64]$want) {
  foreach ($w in Get-Windows) {
    # a window that goes away while the others are read is not the one that was asked for
    try { $handle = [int64]$w.Current.NativeWindowHandle } catch { continue }
    if ($handle -eq $want) {
      $pat = $null
      if (-not $w.TryGetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern, [ref]$pat)) { return 3 }
      $pat.Close()
      return 0
    }
  }
  return 3
}
while ($true) {
  $line = $in.ReadLine()
  if ($line -eq $null) { break }
  try {
    $code = 0
    if ($line -eq 'list') { Write-Windows }
    elseif ($line -match '^close ([0-9]+)$') { $code = Close-Window ([int64]$Matches[1]) }
    else { throw 'unknown command' }
    $out.WriteLine('end ' + $code)
  } catch {
    $out.WriteLine('end 1 ' + ([string]$_ -replace '[\r\n\t]', ' '))
  }
  $out.Flush()
}
