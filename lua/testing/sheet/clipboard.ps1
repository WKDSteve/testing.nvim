# The system clipboard of Windows for the `clipboard` step of a test sheet (testing.sheet.clipboard).
# Its text is the constant -Command of powershell.exe (no double quotes in it, no -File: no execution policy); what varies comes from the environment and from files:
#   TESTING_CLIP_OP      save | restore | set | read
#   TESTING_CLIP_DIR     the folder of the files
#   TESTING_CLIP_FORMAT  read: text | html | image
# save    every format the clipboard holds as data (a text, a stream, a list of files) into the folder, with an
#         index (index.tsv: kind, file, format); what is neither (a handle) is left out and named in skipped.txt
# restore what save left, in one go; an empty index empties the clipboard
# set     text.txt (Unicode text), html.txt (the whole CF_HTML), image.png: what is there, in one go
# read    out.txt (the text, the CF_HTML) or out.png and out.txt (<width>x<height>); exit 3 when the format is absent
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
# WinForms reads CF_HTML as ANSI (an umlaut comes back broken), WPF as the UTF-8 it is
Add-Type -AssemblyName PresentationCore
$op = $env:TESTING_CLIP_OP
$dir = $env:TESTING_CLIP_DIR
$utf8 = New-Object System.Text.UTF8Encoding $false
$tab = [string][char]9
function Put($obj) {
  [System.Windows.Forms.Clipboard]::SetDataObject($obj, $true, 20, 100)
}
function Get-Clip() {
  for ($i = 0; $i -lt 20; $i++) {
    try { return [System.Windows.Forms.Clipboard]::GetDataObject() } catch { Start-Sleep -Milliseconds 100 }
  }
  return [System.Windows.Forms.Clipboard]::GetDataObject()
}
if ($op -eq 'save') {
  $o = Get-Clip
  $index = New-Object System.Collections.Generic.List[string]
  $skipped = New-Object System.Collections.Generic.List[string]
  $n = 0
  if ($o) {
    foreach ($f in $o.GetFormats($false)) {
      $n++
      $d = $null
      try { $d = $o.GetData($f, $false) } catch { $d = $null }
      if ($f -eq [System.Windows.Forms.DataFormats]::Html) {
        $html = [string][System.Windows.Clipboard]::GetData($f)
        $d = New-Object System.IO.MemoryStream (, $utf8.GetBytes($html))
      }
      if ($d -is [string]) {
        [IO.File]::WriteAllText((Join-Path $dir ('{0}.txt' -f $n)), $d, $utf8)
        $index.Add((('text', ('{0}.txt' -f $n), $f) -join $tab))
      } elseif ($d -is [System.IO.MemoryStream]) {
        [IO.File]::WriteAllBytes((Join-Path $dir ('{0}.bin' -f $n)), $d.ToArray())
        $index.Add((('bytes', ('{0}.bin' -f $n), $f) -join $tab))
      } elseif ($d -is [string[]]) {
        [IO.File]::WriteAllLines((Join-Path $dir ('{0}.lst' -f $n)), $d, $utf8)
        $index.Add((('list', ('{0}.lst' -f $n), $f) -join $tab))
      } else {
        $skipped.Add($f)
      }
    }
  }
  [IO.File]::WriteAllLines((Join-Path $dir 'index.tsv'), $index, $utf8)
  [IO.File]::WriteAllLines((Join-Path $dir 'skipped.txt'), $skipped, $utf8)
  exit 0
}
if ($op -eq 'restore') {
  $lines = [IO.File]::ReadAllLines((Join-Path $dir 'index.tsv'), $utf8) | Where-Object { $_ -ne '' }
  if (-not $lines) {
    for ($i = 0; $i -lt 20; $i++) {
      try { [System.Windows.Forms.Clipboard]::Clear(); exit 0 } catch { Start-Sleep -Milliseconds 100 }
    }
    [System.Windows.Forms.Clipboard]::Clear()
    exit 0
  }
  $o = New-Object System.Windows.Forms.DataObject
  foreach ($line in $lines) {
    $kind, $file, $f = $line -split $tab, 3
    $p = Join-Path $dir $file
    if ($kind -eq 'text') {
      $o.SetData($f, $false, [IO.File]::ReadAllText($p, $utf8))
    } elseif ($kind -eq 'bytes') {
      $o.SetData($f, $false, (New-Object System.IO.MemoryStream (, [IO.File]::ReadAllBytes($p))))
    } elseif ($kind -eq 'list') {
      $o.SetData($f, $false, [string[]][IO.File]::ReadAllLines($p, $utf8))
    }
  }
  Put $o
  exit 0
}
if ($op -eq 'set') {
  $o = New-Object System.Windows.Forms.DataObject
  $t = Join-Path $dir 'text.txt'
  $h = Join-Path $dir 'html.txt'
  $i = Join-Path $dir 'image.png'
  if (Test-Path -LiteralPath $t) {
    $o.SetData([System.Windows.Forms.DataFormats]::UnicodeText, $false, [IO.File]::ReadAllText($t, $utf8))
  }
  if (Test-Path -LiteralPath $h) {
    # CF_HTML is UTF-8 bytes whose header counts bytes: handed over as a stream, as written
    $o.SetData([System.Windows.Forms.DataFormats]::Html, $false, (New-Object System.IO.MemoryStream (, [IO.File]::ReadAllBytes($h))))
  }
  if (Test-Path -LiteralPath $i) {
    $bytes = [IO.File]::ReadAllBytes($i)
    $o.SetData('PNG', $false, (New-Object System.IO.MemoryStream (, $bytes)))
    $img = [System.Drawing.Image]::FromStream((New-Object System.IO.MemoryStream (, $bytes)))
    $o.SetData([System.Windows.Forms.DataFormats]::Bitmap, $true, (New-Object System.Drawing.Bitmap $img))
  }
  Put $o
  exit 0
}
if ($op -eq 'read') {
  $o = Get-Clip
  $format = $env:TESTING_CLIP_FORMAT
  if (-not $o) { exit 3 }
  if ($format -eq 'text') {
    if (-not $o.GetDataPresent([System.Windows.Forms.DataFormats]::UnicodeText, $false)) { exit 3 }
    [IO.File]::WriteAllText((Join-Path $dir 'out.txt'), [string]$o.GetData([System.Windows.Forms.DataFormats]::UnicodeText, $false), $utf8)
    exit 0
  }
  if ($format -eq 'html') {
    if (-not $o.GetDataPresent([System.Windows.Forms.DataFormats]::Html, $false)) { exit 3 }
    $d = [string][System.Windows.Clipboard]::GetData([System.Windows.Forms.DataFormats]::Html)
    [IO.File]::WriteAllText((Join-Path $dir 'out.txt'), $d, $utf8)
    exit 0
  }
  if ($format -eq 'image') {
    $out = Join-Path $dir 'out.png'
    if ($o.GetDataPresent('PNG', $false)) {
      $s = $o.GetData('PNG', $false)
      [IO.File]::WriteAllBytes($out, $s.ToArray())
      $img = [System.Drawing.Image]::FromFile($out)
    } elseif ([System.Windows.Forms.Clipboard]::ContainsImage()) {
      $img = [System.Windows.Forms.Clipboard]::GetImage()
      $img.Save($out, [System.Drawing.Imaging.ImageFormat]::Png)
    } else {
      exit 3
    }
    [IO.File]::WriteAllText((Join-Path $dir 'out.txt'), ('{0}x{1}' -f $img.Width, $img.Height), $utf8)
    $img.Dispose()
    exit 0
  }
  exit 2
}
exit 2
