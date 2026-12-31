param()
$ErrorActionPreference = 'Stop'
[Console]::InputEncoding  = [System.Text.Encoding]::UTF8
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName Microsoft.VisualBasic

Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class W32 {
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
  [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);
  [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
  [DllImport("user32.dll")] public static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, UIntPtr dwExtraInfo);
  [DllImport("user32.dll")] public static extern void SwitchToThisWindow(IntPtr hWnd, bool fAltTab);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr hWnd, System.Text.StringBuilder sb, int n);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int X, int Y);
  [DllImport("user32.dll")] public static extern void mouse_event(uint dwFlags, uint dx, uint dy, uint dwData, UIntPtr dwExtraInfo);
}

public static class W32Dlg {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumChildWindows(IntPtr p, EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr h);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr h, System.Text.StringBuilder sb, int n);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(IntPtr h, System.Text.StringBuilder sb, int n);
  [DllImport("user32.dll")] public static extern int GetDlgCtrlID(IntPtr h);
  [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
  [DllImport("user32.dll", CharSet = CharSet.Unicode, EntryPoint = "SendMessageW")] public static extern IntPtr SendMessageText(IntPtr h, uint msg, IntPtr w, string l);
  public static System.Collections.Generic.List<IntPtr> Dialogs() {
    var list = new System.Collections.Generic.List<IntPtr>();
    EnumWindows(delegate(IntPtr h, IntPtr l) {
      if (!IsWindowVisible(h)) return true;
      var sb = new System.Text.StringBuilder(64);
      GetClassName(h, sb, 64);
      if (sb.ToString() != "#32770") return true;
      var tb = new System.Text.StringBuilder(256);
      GetWindowText(h, tb, 256);
      string t = tb.ToString();
      if (t == "Open" || t.IndexOf("Open") >= 0 || t == "\u6253\u5f00" || t.IndexOf("\u6253\u5f00") >= 0) list.Add(h);
      return true;
    }, IntPtr.Zero);
    return list;
  }
  public static IntPtr FindChild(IntPtr parent, int id, string cls) {
    IntPtr found = IntPtr.Zero;
    EnumChildWindows(parent, delegate(IntPtr h, IntPtr l) {
      if (GetDlgCtrlID(h) == id) {
        var sb = new System.Text.StringBuilder(64);
        GetClassName(h, sb, 64);
        if (sb.ToString() == cls) { found = h; return false; }
      }
      return true;
    }, IntPtr.Zero);
    return found;
  }
}
"@

$AE = [System.Windows.Automation.AutomationElement]
$TS = [System.Windows.Automation.TreeScope]
$CT = [System.Windows.Automation.ControlType]

function B64([string]$s) {
  if ($null -eq $s) { $s = "" }
  return [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($s))
}
function UnB64([string]$s) {
  if ($null -eq $s) { return "" }
  return [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($s))
}
function Emit($obj) {
  [Console]::Out.WriteLine(($obj | ConvertTo-Json -Compress -Depth 6))
  [Console]::Out.Flush()
}
function CleanText([string]$s) {
  if ($null -eq $s) { return "" }
  return ($s -replace "[\u200B\uFEFF\u200D]", "").Trim()
}

function Get-MainProc {
  $procs = @(Get-Process -Name Claude -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero -and $_.MainWindowTitle -eq 'Claude' })
  if ($procs.Count -eq 0) { return $null }
  $p = $procs | Where-Object { $_.Path -like '*Claude_*' } | Select-Object -First 1
  if ($null -eq $p) { $p = $procs[0] }
  return $p
}

function Test-Fg($h) { return ([W32]::GetForegroundWindow() -eq $h) }
function Get-FgInfo {
  try {
    $h = [W32]::GetForegroundWindow()
    $sb = New-Object System.Text.StringBuilder 256
    [W32]::GetWindowText($h, $sb, 256) | Out-Null
    $fgPid = [uint32]0
    [W32]::GetWindowThreadProcessId($h, [ref]$fgPid) | Out-Null
    $pn = ""
    try { $pn = (Get-Process -Id $fgPid -ErrorAction SilentlyContinue).ProcessName } catch {}
    return ("{0}: {1}" -f $pn, $sb.ToString()).Trim()
  } catch { return "" }
}
function Focus-Win($p) {
  $h = $p.MainWindowHandle
  if (Test-Fg $h) { return $true }
  if ([W32]::IsIconic($h)) { [W32]::ShowWindow($h, 9) | Out-Null; Start-Sleep -Milliseconds 50 }
  if (Test-Fg $h) { return $true }
  # 1) AppActivate
  try { [Microsoft.VisualBasic.Interaction]::AppActivate($p.Id) | Out-Null } catch {}
  Start-Sleep -Milliseconds 60
  if (Test-Fg $h) { return $true }
  # 2) Alt-key nudge + AttachThreadInput + SetForegroundWindow
  try {
    [W32]::keybd_event(0x12, 0, 0, [UIntPtr]::Zero)
    [W32]::keybd_event(0x12, 0, 2, [UIntPtr]::Zero)
    $fg = [W32]::GetForegroundWindow()
    $fgPid = [uint32]0
    $fgThread = [W32]::GetWindowThreadProcessId($fg, [ref]$fgPid)
    $curThread = [W32]::GetCurrentThreadId()
    [W32]::AttachThreadInput($curThread, $fgThread, $true) | Out-Null
    [W32]::BringWindowToTop($h) | Out-Null
    [W32]::SetForegroundWindow($h) | Out-Null
    [W32]::AttachThreadInput($curThread, $fgThread, $false) | Out-Null
  } catch {}
  Start-Sleep -Milliseconds 60
  if (Test-Fg $h) { return $true }
  # 3) SwitchToThisWindow
  try { [W32]::SwitchToThisWindow($h, $true) } catch {}
  Start-Sleep -Milliseconds 80
  if (Test-Fg $h) { return $true }
  # 4) minimize + restore (activates the window)
  try {
    [W32]::ShowWindow($h, 6) | Out-Null
    Start-Sleep -Milliseconds 90
    [W32]::ShowWindow($h, 9) | Out-Null
    [W32]::SetForegroundWindow($h) | Out-Null
  } catch {}
  Start-Sleep -Milliseconds 90
  return (Test-Fg $h)
}

function Get-Root($winEl) {
  $c1 = New-Object System.Windows.Automation.PropertyCondition($AE::ControlTypeProperty, $CT::Document)
  $c2 = New-Object System.Windows.Automation.PropertyCondition($AE::AutomationIdProperty, "RootWebArea")
  $cond = New-Object System.Windows.Automation.AndCondition($c1, $c2)
  $docs = $winEl.FindAll($TS::Descendants, $cond)
  $first = $null
  foreach ($d in $docs) {
    if ($null -eq $first) { $first = $d }
    $nm = $d.Current.Name
    if ($null -ne $nm -and $nm -like '* - Claude Code*') { return $d }
    try {
      $u = $d.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value
      if ($null -ne $u -and $u -match '^app://localhost/epitaxy') { return $d }
    } catch {}
  }
  return $first
}
function Get-DocInfo($winEl) {
  $doc = Get-Root $winEl
  $title = ""; $url = ""; $sid = ""
  if ($null -ne $doc) {
    $n = $doc.Current.Name
    if ($null -ne $n) { $title = ($n -replace ' - Claude Code$', '') }
    try {
      $vp = $doc.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
      $url = $vp.Current.Value
    } catch {}
  }
  if ($url -match '(local_[0-9a-fA-F-]{36})') { $sid = $Matches[1] }
  return @{ title = $title; url = $url; sid = $sid }
}
function Get-Prompt($winEl) {
  $c1 = New-Object System.Windows.Automation.PropertyCondition($AE::ControlTypeProperty, $CT::Edit)
  $c2 = New-Object System.Windows.Automation.PropertyCondition($AE::NameProperty, "Prompt")
  $cond = New-Object System.Windows.Automation.AndCondition($c1, $c2)
  $e = $winEl.FindFirst($TS::Descendants, $cond)
  if ($null -ne $e) { return $e }
  # fallback: any Edit whose class contains ProseMirror
  $all = $winEl.FindAll($TS::Descendants, (New-Object System.Windows.Automation.PropertyCondition($AE::ControlTypeProperty, $CT::Edit)))
  foreach ($x in $all) { if ($x.Current.ClassName -like '*ProseMirror*') { return $x } }
  return $null
}
function Get-PromptValue($edit) {
  try {
    $vp = $edit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
    return $vp.Current.Value
  } catch { return $null }
}
function Find-Button($winEl, [string[]]$names) {
  foreach ($want in $names) {
    $c1 = New-Object System.Windows.Automation.PropertyCondition($AE::ControlTypeProperty, $CT::Button)
    $c2 = New-Object System.Windows.Automation.PropertyCondition($AE::NameProperty, $want)
    $cond = New-Object System.Windows.Automation.AndCondition($c1, $c2)
    $b = $winEl.FindFirst($TS::Descendants, $cond)
    if ($null -ne $b) { return $b }
  }
  return $null
}
function Get-SidebarLinks($winEl) {
  $all = $winEl.FindAll($TS::Descendants, (New-Object System.Windows.Automation.PropertyCondition($AE::ControlTypeProperty, $CT::Hyperlink)))
  $out = @()
  foreach ($l in $all) {
    if ($l.Current.ClassName -like '*sb-row-main*') { $out += $l }
  }
  return $out
}

function Try-UiaFallback($winEl, [string]$text) {
  # 不依赖前台/焦点的纯 UIA 发送（仅纯文字、且会话空闲出现 Send 按钮时可用；锁屏时也可用）
  try {
    $edit0 = Get-Prompt $winEl
    if ($null -eq $edit0) { return $null }
    $vp = $edit0.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
    $headN = (($text.Trim() -replace "\s+", ""))
    if ($headN.Length -gt 30) { $headN = $headN.Substring(0, 30) }
    $vp.SetValue($text)
    $sb2 = $null
    $ready = $false
    for ($i = 0; $i -lt 10; $i++) {
      Start-Sleep -Milliseconds 150
      $curN = ((CleanText (Get-PromptValue $edit0)) -replace "\s+", "")
      if ($curN.Length -eq 0 -or -not ($curN.Contains($headN) -or $headN.Contains($curN))) { continue }
      $sb2 = Find-Button $winEl @('Send')
      if ($null -ne $sb2 -and $sb2.Current.IsEnabled) { $ready = $true; break }
    }
    if (-not $ready) {
      try { $vp.SetValue("") } catch {}
      return $null
    }
    $sb2.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    for ($i = 0; $i -lt 10; $i++) {
      Start-Sleep -Milliseconds 150
      $after0 = CleanText (Get-PromptValue $edit0)
      if ($after0.Length -eq 0) {
        return @{ ok = $true; sent = $true; foreground = $false; via = 'uia'; prompt_cleared = $true; has_stop = $false }
      }
    }
    try { $vp.SetValue("") } catch {}
    return $null
  } catch { return $null }
}

function Attach-Files($winEl, $edit, [string[]]$paths) {
  # Attach arbitrary files through the composer "+" menu -> "Add files or photos" -> native Open dialog.
  $doc = Get-Root $winEl
  if ($null -eq $doc) { return @{ ok = $false; err = 'no_doc' } }
  $pm = Get-MainProc
  if ($null -ne $pm) { $null = Focus-Win $pm }
  Start-Sleep -Milliseconds 120
  $add = $null
  foreach ($nm in @('Add', 'Add files or photos', ([string][char]0x6DFB + [char]0x52A0))) {
    $c1 = New-Object System.Windows.Automation.PropertyCondition($AE::ControlTypeProperty, $CT::Button)
    $c2 = New-Object System.Windows.Automation.PropertyCondition($AE::NameProperty, $nm)
    $add = $doc.FindFirst($TS::Descendants, (New-Object System.Windows.Automation.AndCondition($c1, $c2)))
    if ($null -ne $add) { break }
  }
  if ($null -eq $add) { return @{ ok = $false; err = 'attach_button_not_found' } }
  $before = @([W32Dlg]::Dialogs() | ForEach-Object { $_.ToInt64() })
  $ec = $null
  $opened = $false
  try {
    $ec = $add.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
    if ($ec.Current.ExpandCollapseState -eq [System.Windows.Automation.ExpandCollapseState]::Expanded) { $ec.Collapse(); Start-Sleep -Milliseconds 150 }
    $ec.Expand()
    $opened = $true
  } catch {}
  if (-not $opened) {
    try { $add.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke(); $opened = $true } catch {}
  }
  if (-not $opened) { return @{ ok = $false; err = 'attach_menu_open_failed' } }
  Start-Sleep -Milliseconds 500
  $miCond = New-Object System.Windows.Automation.PropertyCondition($AE::ControlTypeProperty, $CT::MenuItem)
  $wantItem = @('Add files', 'Add file', ([string][char]0x6DFB + [char]0x52A0 + [char]0x6587 + [char]0x4EF6))
  $mi = $null
  foreach ($m in $AE::RootElement.FindAll($TS::Descendants, $miCond)) {
    $n = $m.Current.Name
    if ($null -eq $n) { continue }
    foreach ($w in $wantItem) { if ($n -like ($w + '*')) { $mi = $m; break } }
    if ($null -ne $mi) { break }
  }
  if ($null -eq $mi) { try { if ($null -ne $ec) { $ec.Collapse() } } catch {}; return @{ ok = $false; err = 'attach_menu_item_not_found' } }
  try { $mi.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke() } catch {}
  $dlg = [IntPtr]::Zero
  for ($i = 0; $i -lt 32; $i++) {
    Start-Sleep -Milliseconds 250
    foreach ($h in [W32Dlg]::Dialogs()) { if ($before -notcontains $h.ToInt64()) { $dlg = $h; break } }
    if ($dlg -ne [IntPtr]::Zero) { break }
  }
  if ($dlg -eq [IntPtr]::Zero) { return @{ ok = $false; err = 'attach_dialog_not_found' } }
  # locate filename edit (id 1148, class Edit) and Open button (id 1) via Win32
  $hEdit = [IntPtr]::Zero; $hOpen = [IntPtr]::Zero
  for ($i = 0; $i -lt 20; $i++) {
    $hEdit = [W32Dlg]::FindChild($dlg, 1148, 'Edit')
    $hOpen = [W32Dlg]::FindChild($dlg, 1, 'Button')
    if ($hEdit -ne [IntPtr]::Zero -and $hOpen -ne [IntPtr]::Zero) { break }
    Start-Sleep -Milliseconds 200
  }
  if ($hEdit -eq [IntPtr]::Zero -or $hOpen -eq [IntPtr]::Zero) {
    [W32Dlg]::PostMessage($dlg, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null
    return @{ ok = $false; err = 'attach_dialog_controls_not_found' }
  }
  $quoted = (($paths | ForEach-Object { '"' + ($_ -replace '"', '') + '"' }) -join ' ')
  [W32Dlg]::SendMessageText($hEdit, 0x000C, [IntPtr]::Zero, $quoted) | Out-Null
  Start-Sleep -Milliseconds 250
  [W32Dlg]::PostMessage($hOpen, 0x00F5, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null
  $closedOk = $false
  for ($i = 0; $i -lt 60; $i++) {
    Start-Sleep -Milliseconds 250
    if (-not [W32Dlg]::IsWindow($dlg) -or -not [W32Dlg]::IsWindowVisible($dlg)) { $closedOk = $true; break }
  }
  if (-not $closedOk) {
    [W32Dlg]::PostMessage($dlg, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null
    return @{ ok = $false; err = 'attach_dialog_not_closed' }
  }
  Start-Sleep -Milliseconds 600
  $p3 = Get-MainProc
  if ($null -ne $p3) { $null = Focus-Win $p3 }
  try { $edit.SetFocus() } catch {}
  Start-Sleep -Milliseconds 150
  return @{ ok = $true; count = $paths.Count }
}

function Handle($req) {
  $cmd = $req.cmd
  if ($cmd -eq 'ping') { return @{ ok = $true; ready = $true } }

  $p = Get-MainProc
  if ($null -eq $p) { return @{ ok = $false; err = 'no_window'; err_text = 'Claude desktop main window not found' } }
  $winEl = $AE::FromHandle($p.MainWindowHandle)
  if ($null -eq $winEl) { return @{ ok = $false; err = 'no_window' } }

  switch ($cmd) {
    'focus' {
      $f = Focus-Win $p
      return @{ ok = $true; foreground = [bool]$f }
    }
    'sid' {
      $info = Get-DocInfo $winEl
      $f = ([W32]::GetForegroundWindow() -eq $p.MainWindowHandle)
      return @{
        ok = $true
        foreground = [bool]$f
        active_title_b64 = (B64 $info.title)
        active_sid = $info.sid
      }
    }
    'state' {
      $f = ([W32]::GetForegroundWindow() -eq $p.MainWindowHandle)
      $info = Get-DocInfo $winEl
      $edit = Get-Prompt $winEl
      $pv = if ($edit) { CleanText (Get-PromptValue $edit) } else { $null }
      $stop = Find-Button $winEl @('Stop', '停止')
      return @{
        ok = $true
        pid = $p.Id
        foreground = [bool]$f
        active_title_b64 = (B64 $info.title)
        active_sid = $info.sid
        url_b64 = (B64 $info.url)
        prompt_b64 = (B64 $pv)
        has_prompt = [bool]($null -ne $edit)
        has_stop = [bool]($null -ne $stop)
      }
    }
    'list' {
      $links = @(Get-SidebarLinks $winEl)
      $names = @()
      foreach ($l in $links) {
        $names += @{ b64 = (B64 $l.Current.Name); offscreen = [bool]$l.Current.IsOffscreen }
      }
      return @{ ok = $true; links = $names }
    }
    'open' {
      $title = UnB64 $req.title_b64
      $sid = if ($req.sid) { [string]$req.sid } else { "" }
      $info = Get-DocInfo $winEl
      $active = $info.title; $activeSid = $info.sid
      if (($sid -ne "" -and $activeSid -eq $sid) -or ($sid -eq "" -and $active -eq $title)) {
        return @{ ok = $true; switched = $false; active_title_b64 = (B64 $active); active_sid = $activeSid }
      }
      $links = @(Get-SidebarLinks $winEl)
      $exact = $null; $prefix = $null
      foreach ($l in $links) {
        $n = $l.Current.Name
        if ($n -eq $title -or $n -eq "$title Running" -or $n -like "$title *nested session*" -or $n -like "$title *unread*") { $exact = $l; break }
        if ($null -eq $prefix -and $n -like "$title *") { $prefix = $l }
      }
      $target = if ($exact) { $exact } else { $prefix }
      if ($null -eq $target) {
        return @{ ok = $false; err = 'not_in_sidebar'; active_title_b64 = (B64 $active); active_sid = $activeSid }
      }
      try {
        $ip = $target.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
        $ip.Invoke()
      } catch {
        return @{ ok = $false; err = 'invoke_failed'; err_text = $_.Exception.Message }
      }
      $now = $active; $nowSid = $activeSid
      for ($i = 0; $i -lt 80; $i++) {
        Start-Sleep -Milliseconds 80
        $d = Get-DocInfo $winEl
        $now = $d.title; $nowSid = $d.sid
        if ($sid -ne "" -and $nowSid -eq $sid) { break }
        if ($sid -eq "" -and $now -eq $title) { break }
      }
      $matched = if ($sid -ne "") { $nowSid -eq $sid } else { $now -eq $title }
      return @{ ok = [bool]$matched; switched = $true; active_title_b64 = (B64 $now); active_sid = $nowSid }
    }
    'send' {
      $text = UnB64 $req.text_b64
      if ($req.force_uia) {
        $fb0 = Try-UiaFallback $winEl $text
        if ($null -ne $fb0) { return $fb0 }
        return @{ ok = $false; err = 'uia_fallback_failed' }
      }
      # 1) bring the app to the foreground (retry until it really is)
      $fgOk = $false
      for ($i = 0; $i -lt 3; $i++) {
        $fgOk = Focus-Win $p
        if ($fgOk) { break }
        Start-Sleep -Milliseconds 100
      }
      if (-not $fgOk) {
        $fgi = Get-FgInfo
        $hasImgs = ($null -ne $req.images_b64 -and @($req.images_b64).Count -gt 0)
        $hasFiles0 = ($null -ne $req.files -and @($req.files).Count -gt 0)
        if (-not $hasImgs -and -not $hasFiles0 -and $text.Length -gt 0) {
          $fb = Try-UiaFallback $winEl $text
          if ($null -ne $fb) { return $fb }
        }
        return @{ ok = $false; err = 'cannot_focus'; fg_b64 = (B64 $fgi) }
      }
      $edit = Get-Prompt $winEl
      if ($null -eq $edit) { return @{ ok = $false; err = 'no_prompt' } }
      $oldClip = $null; $hadClip = $false
      try {
        try { $hadClip = [System.Windows.Forms.Clipboard]::ContainsText(); if ($hadClip) { $oldClip = [System.Windows.Forms.Clipboard]::GetText() } } catch {}
        $clipOk = $false
        for ($i = 0; $i -lt 4; $i++) {
          try { [System.Windows.Forms.Clipboard]::SetText($text); $clipOk = $true; break } catch { Start-Sleep -Milliseconds 100 }
        }
        if (-not $clipOk) { return @{ ok = $false; err = 'clipboard_failed' } }
        Start-Sleep -Milliseconds 60
        # 2) focus the composer and make sure keyboard focus landed on it
        $focused = $false; $seenOther = $false
        for ($i = 0; $i -lt 3; $i++) {
          try { $edit.SetFocus() } catch {}
          Start-Sleep -Milliseconds 120
          try {
            $fe = [System.Windows.Automation.AutomationElement]::FocusedElement
            if ($null -eq $fe) { break }
            $fn = $fe.Current.Name; $ft = $fe.Current.ControlType.ProgrammaticName
            if ($fn -eq 'Prompt' -or $ft -match 'Edit') { $focused = $true; break }
            $seenOther = $true
          } catch { break }
        }
        if (-not $focused -and $seenOther) { return @{ ok = $false; err = 'prompt_not_focused' } }
        $headN = ""
        if ($text.Length -gt 0) {
          $head = $text.Trim()
          if ($head.Length -gt 30) { $head = $head.Substring(0, 30) }
          $headN = ($head -replace "\s+", "")
          $cur = ""
          $pasted = $false
          for ($i = 0; $i -lt 4; $i++) {
            [System.Windows.Forms.SendKeys]::SendWait("^a")
            Start-Sleep -Milliseconds 35
            [System.Windows.Forms.SendKeys]::SendWait("^v")
            Start-Sleep -Milliseconds 220
            $cur = CleanText (Get-PromptValue $edit)
            $curN = ($cur -replace "\s+", "")
            if ($curN.Length -gt 0 -and ($curN.Contains($headN) -or $headN.Contains($curN))) { $pasted = $true; break }
            Start-Sleep -Milliseconds 150
          }
          if (-not $pasted) {
            return @{ ok = $false; err = 'paste_failed'; prompt_b64 = (B64 $cur); foreground = [bool]$fgOk }
          }
        }
        # 2a) attach arbitrary files: composer "+" menu -> "Add files or photos" -> native Open dialog
        $files = @()
        if ($req.files) { $files = @($req.files | Where-Object { $_ }) }
        if ($files.Count -gt 0) {
          $ar = Attach-Files $winEl $edit ([string[]]$files)
          if (-not $ar.ok) { return @{ ok = $false; err = ('attach_failed:' + $ar.err); foreground = [bool]$fgOk } }
          Start-Sleep -Milliseconds 250
          if ($headN.Length -gt 0) {
            $curF = ((CleanText (Get-PromptValue $edit)) -replace "\s+", "")
            if ($curF.Length -eq 0 -or -not $curF.Contains($headN)) {
              return @{ ok = $false; err = 'attach_lost_text'; prompt_b64 = (B64 $curF); foreground = [bool]$fgOk }
            }
          }
        }
        # 2b) attach images: clipboard bitmap -> Ctrl+V (keeps the typed text in the composer)
        $imgs = @()
        if ($req.images_b64) { $imgs = @($req.images_b64) }
        if ($imgs.Count -gt 0) {
          Add-Type -AssemblyName System.Drawing
          $imgPasted = 0
          foreach ($ib in $imgs) {
            $bytes = [Convert]::FromBase64String([string]$ib)
            $ms = [System.IO.MemoryStream]::new($bytes)
            $tmpImg = [System.Drawing.Image]::FromStream($ms)
            $bmp = New-Object System.Drawing.Bitmap($tmpImg)
            $tmpImg.Dispose()
            $setOk = $false
            for ($i = 0; $i -lt 4; $i++) {
              try { [System.Windows.Forms.Clipboard]::SetImage($bmp); $setOk = $true; break } catch { Start-Sleep -Milliseconds 100 }
            }
            if (-not $setOk) { return @{ ok = $false; err = 'clipboard_image_failed'; images_pasted = $imgPasted; foreground = [bool]$fgOk } }
            Start-Sleep -Milliseconds 80
            [System.Windows.Forms.SendKeys]::SendWait("^v")
            Start-Sleep -Milliseconds 380
            $imgPasted++
          }
          Start-Sleep -Milliseconds 200
          if ($headN.Length -gt 0) {
            $cur2 = ((CleanText (Get-PromptValue $edit)) -replace "\s+", "")
            if ($cur2.Length -eq 0 -or -not $cur2.Contains($headN)) {
              return @{ ok = $false; err = 'image_paste_lost_text'; prompt_b64 = (B64 $cur2); images_pasted = $imgPasted; foreground = [bool]$fgOk }
            }
          }
        }
        # 3) press Enter and confirm the composer cleared
        $after = ""
        $cleared = $false
        for ($i = 0; $i -lt 4; $i++) {
          [System.Windows.Forms.SendKeys]::SendWait("{ENTER}")
          Start-Sleep -Milliseconds 260
          $after = CleanText (Get-PromptValue $edit)
          if ($after.Length -eq 0) { $cleared = $true; break }
          Start-Sleep -Milliseconds 200
        }
        $stop = if (-not $cleared) { Find-Button $winEl @('Stop', '停止') } else { $null }
        if (-not $cleared -and $null -eq $stop) {
          return @{ ok = $false; err = 'enter_not_sent'; prompt_b64 = (B64 $after); foreground = [bool]$fgOk }
        }
        return @{
          ok = $true
          sent = $true
          foreground = [bool]$fgOk
          prompt_after_b64 = (B64 $after)
          prompt_cleared = [bool]$cleared
          has_stop = [bool]($null -ne $stop)
        }
      } catch {
        return @{ ok = $false; err = 'send_exception'; err_text = $_.Exception.Message }
      } finally {
        try { if ($hadClip -and $null -ne $oldClip) { [System.Windows.Forms.Clipboard]::SetText($oldClip) } } catch {}
      }
    }
    'stop' {
      $stop = Find-Button $winEl @('Stop', '停止')
      if ($null -eq $stop) { return @{ ok = $false; err = 'not_running' } }
      try {
        $ip = $stop.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
        $ip.Invoke()
      } catch {
        return @{ ok = $false; err = 'invoke_failed'; err_text = $_.Exception.Message }
      }
      return @{ ok = $true }
    }
    'new' {
      $ws = UnB64 $req.ws_b64
      $prevSid = if ($req.prev_sid) { [string]$req.prev_sid } else { "" }
      $c1 = New-Object System.Windows.Automation.PropertyCondition($AE::ControlTypeProperty, $CT::Button)
      $c2 = New-Object System.Windows.Automation.PropertyCondition($AE::NameProperty, "New session in $ws")
      $btn = $winEl.FindFirst($TS::Descendants, (New-Object System.Windows.Automation.AndCondition($c1, $c2)))
      if ($null -eq $btn) {
        $all = $winEl.FindAll($TS::Descendants, (New-Object System.Windows.Automation.PropertyCondition($AE::ControlTypeProperty, $CT::Button)))
        foreach ($b in $all) {
          $nm = $b.Current.Name
          if ($nm -eq "New session in $ws" -or $nm -like "New session in $ws,*" -or $nm -like "New session in $ws, *") { $btn = $b; break }
        }
      }
      if ($null -eq $btn) { return @{ ok = $false; err = 'workspace_button_not_found' } }
      try {
        $ip = $btn.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
        $ip.Invoke()
      } catch {
        return @{ ok = $false; err = 'invoke_failed'; err_text = $_.Exception.Message }
      }
      $sid = ""; $title = ""; $draft = $false
      for ($i = 0; $i -lt 80; $i++) {
        Start-Sleep -Milliseconds 100
        $d = Get-DocInfo $winEl
        if ($d.sid -ne "" -and $d.sid -ne $prevSid) { $sid = $d.sid; $title = $d.title; break }
        if ($d.sid -eq "" -and $d.url -match 'epitaxy/?$') { $draft = $true; $title = $d.title; break }
      }
      if ($sid -ne "") { return @{ ok = $true; sid = $sid; draft = $false; title_b64 = (B64 $title) } }
      if ($draft) { return @{ ok = $true; sid = ""; draft = $true; title_b64 = (B64 $title) } }
      return @{ ok = $false; err = 'no_new_session' }
    }
    'actions' {
      $found = @()
      $all = $winEl.FindAll($TS::Descendants, (New-Object System.Windows.Automation.PropertyCondition($AE::ControlTypeProperty, $CT::Button)))
      foreach ($b in $all) {
        $n = $b.Current.Name
        if ($null -eq $n -or $n.Length -eq 0 -or $n.Length -gt 80) { continue }
        if ($b.Current.IsOffscreen) { continue }
        $cls = $b.Current.ClassName
        if ($cls -like '*sb-row-main*' -or $cls -like '*cds-row-control*' -or $cls -like '*df-heading-btn*' -or $cls -like '*cds-segment*') { continue }
        if ($n -match '^(Allow(\s+once)?|Always allow( all)?|Allow all|Deny( all)?|Approve|Reject|允许(一次)?|始终允许|总是允许|拒绝|不允许)(\b.*)?$') {
          if ($found -notcontains $n) { $found += $n }
        }
      }
      $out = @()
      foreach ($nm in $found) { $out += @{ b64 = (B64 $nm) } }
      return @{ ok = $true; actions = $out }
    }
    'click_action' {
      $want = UnB64 $req.name_b64
      $btn = Find-Button $winEl @($want)
      if ($null -eq $btn) { return @{ ok = $false; err = 'button_not_found' } }
      try {
        $ip = $btn.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
        $ip.Invoke()
      } catch {
        return @{ ok = $false; err = 'invoke_failed'; err_text = $_.Exception.Message }
      }
      return @{ ok = $true }
    }
    'attach_test' {
      $editT = Get-Prompt $winEl
      if ($null -eq $editT) { return @{ ok = $false; err = 'no_prompt' } }
      $pathsT = @()
      foreach ($pb in @($req.paths_b64)) { if ($pb) { $pathsT += (UnB64 $pb) } }
      if ($pathsT.Count -eq 0) { return @{ ok = $false; err = 'no_paths' } }
      $pFg = Get-MainProc
      $fgT = $false
      if ($null -ne $pFg) { $fgT = Focus-Win $pFg }
      try { $editT.SetFocus() } catch {}
      Start-Sleep -Milliseconds 150
      $res = Attach-Files $winEl $editT ([string[]]$pathsT)
      $names = @()
      try {
        $docT = Get-Root $winEl
        foreach ($t in $docT.FindAll($TS::Descendants, (New-Object System.Windows.Automation.PropertyCondition($AE::ControlTypeProperty, $CT::Text)))) {
          $tn = $t.Current.Name
          if ($tn -and $tn.Length -lt 120) {
            foreach ($fp in $pathsT) {
              $bn = [System.IO.Path]::GetFileName($fp)
              if ($tn.Contains($bn)) { if ($names -notcontains $tn) { $names += $tn } }
            }
          }
        }
      } catch {}
      $res['found'] = $names
      $res['prompt_len'] = ((CleanText (Get-PromptValue $editT))).Length
      return $res
    }
    default {
      return @{ ok = $false; err = 'unknown_cmd' }
    }
  }
}

Emit @{ ready = $true; pid = $PID }
while ($true) {
  $line = $null
  try { $line = [Console]::In.ReadLine() } catch { break }
  if ($null -eq $line) { break }
  if ($line.Trim().Length -eq 0) { continue }
  $resp = $null
  try {
    $req = $line | ConvertFrom-Json
    $resp = Handle $req
  } catch {
    $resp = @{ ok = $false; err = 'exception'; err_text = $_.Exception.Message }
  }
  Emit $resp
}
