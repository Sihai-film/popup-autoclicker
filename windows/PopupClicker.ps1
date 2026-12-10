# 弹窗自动点击 - 桌面小程序（纯本机运行，不需要联网，不需要 AI）
#   双击桌面图标打开；点「添加」，把鼠标指向弹窗里要点的按钮，按 F8 即可记住。
#   项目主页：https://github.com/Sihai-film/popup-autoclicker   MIT License (c) 2026 四海 / SIHAI FILM
param([switch]$Minimized, [switch]$Install)

$ErrorActionPreference = 'Continue'
$AppName   = '弹窗自动点击'
$AppDir    = $PSScriptRoot
$ScriptPath = $MyInvocation.MyCommand.Path
$RulesFile = Join-Path $AppDir 'rules.json'
$LogFile   = Join-Path $AppDir 'clicks.log'
$IcoFile   = Join-Path $AppDir 'app.ico'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes

Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class PcNative {
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern void mouse_event(uint f, uint x, uint y, uint d, UIntPtr e);
    [DllImport("user32.dll")] public static extern short GetAsyncKeyState(int k);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X; public int Y; }
    [DllImport("user32.dll")] public static extern bool GetCursorPos(out POINT p);
    public static void Click(int x, int y) {
        POINT old; GetCursorPos(out old);
        SetCursorPos(x, y);
        mouse_event(0x0002, 0, 0, 0, UIntPtr.Zero);
        mouse_event(0x0004, 0, 0, 0, UIntPtr.Zero);
        System.Threading.Thread.Sleep(40);
        SetCursorPos(old.X, old.Y);
    }
}
'@
[PcNative]::SetProcessDPIAware() | Out-Null

# ------------------------------------------------------------ 图标
function New-AppBitmap([int]$size) {
    $bmp = New-Object System.Drawing.Bitmap($size, $size)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $g.Clear([System.Drawing.Color]::Transparent)
    $s = $size / 24.0
    $bg = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(37, 99, 235))
    $g.FillEllipse($bg, 0.5 * $s, 0.5 * $s, 23 * $s, 23 * $s)
    $pts = @(@(8,5), @(8,19), @(11.5,15.5), @(14,21), @(16.2,20), @(13.8,14.6), @(18.5,14.6)) |
        ForEach-Object { New-Object System.Drawing.PointF(($_[0] * $s), ($_[1] * $s)) }
    $g.FillPolygon([System.Drawing.Brushes]::White, [System.Drawing.PointF[]]$pts)
    $g.Dispose()
    return $bmp
}

function Save-IcoFile([string]$path) {
    $bmp = New-AppBitmap 256
    $ms = New-Object System.IO.MemoryStream
    $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
    $png = $ms.ToArray()
    $fs = [System.IO.File]::Create($path)
    $bw = New-Object System.IO.BinaryWriter($fs)
    $bw.Write([uint16]0); $bw.Write([uint16]1); $bw.Write([uint16]1)
    $bw.Write([byte]0); $bw.Write([byte]0); $bw.Write([byte]0); $bw.Write([byte]0)
    $bw.Write([uint16]1); $bw.Write([uint16]32)
    $bw.Write([uint32]$png.Length); $bw.Write([uint32]22)
    $bw.Write($png)
    $bw.Close()
}

function New-AppShortcut([string]$lnkPath, [string]$extraArgs) {
    if (-not (Test-Path $IcoFile)) { Save-IcoFile $IcoFile }
    $sh = New-Object -ComObject WScript.Shell
    $lnk = $sh.CreateShortcut($lnkPath)
    $lnk.TargetPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $lnk.Arguments = "-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$ScriptPath`" $extraArgs".Trim()
    $lnk.WorkingDirectory = $AppDir
    $lnk.IconLocation = "$IcoFile,0"
    $lnk.WindowStyle = 7
    $lnk.Description = $AppName
    $lnk.Save()
}

$StartupLnk = Join-Path ([Environment]::GetFolderPath('Startup')) "$AppName.lnk"

if ($Install) {
    Save-IcoFile $IcoFile
    $desk = Join-Path ([Environment]::GetFolderPath('Desktop')) "$AppName.lnk"
    New-AppShortcut $desk ''
    Write-Output "Desktop shortcut: $desk"
    return
}

# ------------------------------------------------------------ 只允许运行一个
$createdNew = $false
$MutexName = 'Local\PopupClicker_SingleInstance'
$script:Mutex = [System.Threading.Mutex]::new($true, $MutexName, [ref]$createdNew)
if (-not $createdNew) {
    [System.Windows.Forms.MessageBox]::Show("$AppName 已经在运行了。`n看看屏幕右下角的托盘图标（可能在 ^ 里面），双击它就能打开。", $AppName) | Out-Null
    return
}

# ------------------------------------------------------------ UI 自动化工具
$AE = [System.Windows.Automation.AutomationElement]
$TS = [System.Windows.Automation.TreeScope]
$CT = [System.Windows.Automation.ControlType]
$condAll    = [System.Windows.Automation.Condition]::TrueCondition
$condWindow = New-Object System.Windows.Automation.PropertyCondition($AE::ControlTypeProperty, $CT::Window)

function Normalize-Name([string]$n) {
    if ($null -eq $n) { return '' }
    return (($n -replace '\(&?[A-Za-z0-9]\)', '') -replace '&', '').Trim()
}

$script:ProcCache = @{}
function Get-ProcName([int]$procId) {
    if (-not $script:ProcCache.ContainsKey($procId)) {
        $p = Get-Process -Id $procId -ErrorAction SilentlyContinue
        $script:ProcCache[$procId] = if ($p) { $p.ProcessName } else { '' }
    }
    return $script:ProcCache[$procId]
}

function Split-Words([string]$s) {
    if ([string]::IsNullOrWhiteSpace($s)) { return @() }
    return @($s -split '\|' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}
function Test-AnyContains([string]$hay, [string]$needles) {
    $words = Split-Words $needles
    if ($words.Count -eq 0) { return $true }
    if ($null -eq $hay) { $hay = '' }
    foreach ($w in $words) { if ($hay.IndexOf($w, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true } }
    return $false
}
function Test-NameIs([string]$name, [string]$wanted) {
    $nm = Normalize-Name $name
    foreach ($w in (Split-Words $wanted)) { if ($nm -ieq $w) { return $true } }
    return $false
}
function Test-ProcMatch([string]$pname, [string]$wanted) {
    $words = Split-Words $wanted
    if ($words.Count -eq 0) { return $true }
    foreach ($w in $words) { if ($pname -ieq ($w -replace '\.exe$', '')) { return $true } }
    return $false
}

# ------------------------------------------------------------ 规则
$script:Rules = New-Object System.Collections.ArrayList
$script:LogBox = $null

function Add-Log([string]$msg) {
    $line = '{0}  {1}' -f (Get-Date -Format 'MM-dd HH:mm:ss'), $msg
    try { Add-Content -Path $LogFile -Value $line -Encoding UTF8 } catch {}
    if ($script:LogBox) {
        $script:LogBox.AppendText($line + "`r`n")
        if ($script:LogBox.Lines.Count -gt 500) { $script:LogBox.Lines = $script:LogBox.Lines[-300..-1] }
    }
}

function Load-Rules {
    $script:Rules.Clear()
    if (-not (Test-Path $RulesFile)) { return }
    try {
        $cfg = Get-Content $RulesFile -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($r in @($cfg.rules)) {
            if (-not $r) { continue }
            [void]$script:Rules.Add([pscustomobject]@{
                name = [string]$r.name; enabled = ($r.enabled -ne $false)
                window = [string]$r.window; process = [string]$r.process
                text = [string]$r.text; button = [string]$r.button; count = [int]$r.count
            })
        }
    } catch { Add-Log "规则文件读取失败：$_" }
}

function Save-Rules {
    $list = @($script:Rules | ForEach-Object {
        [ordered]@{ name = $_.name; enabled = [bool]$_.enabled; window = $_.window; process = $_.process
                    text = $_.text; button = $_.button; count = [int]$_.count }
    })
    $json = ConvertTo-Json -InputObject ([ordered]@{ rules = $list }) -Depth 5
    Set-Content -Path $RulesFile -Value $json -Encoding UTF8
}

# ------------------------------------------------------------ 自动点击
$script:Running = $true
$script:Busy = $false
$script:Capturing = $false
$script:LastClick = @{}
$script:NeedRefresh = $false

function Invoke-Target($el, $win) {
    try {
        $p = $null
        if ($el.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$p)) { $p.Invoke(); return '直接触发' }
    } catch {}
    try {
        $h = $win.Current.NativeWindowHandle
        if ($h) { [PcNative]::SetForegroundWindow([IntPtr]$h) | Out-Null; Start-Sleep -Milliseconds 80 }
        $r = $el.Current.BoundingRectangle
        if (-not $r.IsEmpty -and $r.Width -gt 0 -and -not [double]::IsInfinity($r.X)) {
            [PcNative]::Click([int]($r.X + $r.Width / 2), [int]($r.Y + $r.Height / 2))
            return '模拟鼠标'
        }
    } catch {}
    return $null
}

function Try-Rules($w, [string]$pname, $rules) {
    $title = $w.Current.Name
    if ($null -eq $title) { $title = '' }
    $els = $null; $text = $null
    foreach ($rule in $rules) {
        if (-not (Test-AnyContains $title $rule.window)) { continue }
        if ($null -eq $els) { $els = @($w.FindAll($TS::Descendants, $condAll) | Where-Object { $_.Current.Name }) }
        if ($rule.text) {
            if ($null -eq $text) { $text = ($els | ForEach-Object { $_.Current.Name }) -join ' ' }
            if (-not (Test-AnyContains $text $rule.text)) { continue }
        }
        $hits = @($els | Where-Object { Test-NameIs $_.Current.Name $rule.button })
        if ($hits.Count -eq 0) { continue }
        $target = $hits | Where-Object { $_.Current.ControlType -eq $CT::Button } | Select-Object -First 1
        if (-not $target) { $target = $hits[0] }

        # 同一个窗口只点一次；窗口关掉、下次重新弹出来才会再点
        $key = ($w.GetRuntimeId() -join '.') + '|' + $rule.name
        if ($script:LastClick.ContainsKey($key)) { return $true }
        $bname = Normalize-Name $target.Current.Name
        $how = Invoke-Target $target $w
        if ($how) {
            $script:LastClick[$key] = Get-Date
            $rule.count = [int]$rule.count + 1
            Add-Log "已自动点击【$bname】  窗口「$title」  规则：$($rule.name)"
            $script:NeedRefresh = $true
            return $true
        }
    }
    return $false
}

function Invoke-WatchTick {
    if (-not $script:Running -or $script:Busy -or $script:Capturing) { return }
    $enabled = @($script:Rules | Where-Object { $_.enabled -and $_.button -and ($_.window -or $_.process) })
    if ($enabled.Count -eq 0) { return }
    $script:Busy = $true
    $seen = New-Object System.Collections.Generic.HashSet[string]
    try {
        foreach ($top in $AE::RootElement.FindAll($TS::Children, $condAll)) {
            try {
                $wpid = $top.Current.ProcessId
                if ($wpid -eq $PID) { continue }
                $pname = Get-ProcName $wpid
                $forProc = @($enabled | Where-Object { Test-ProcMatch $pname $_.process })
                if ($forProc.Count -eq 0) { continue }
                $wins = @($top) + @($top.FindAll($TS::Children, $condWindow))
                foreach ($w in $wins) { try { [void]$seen.Add(($w.GetRuntimeId() -join '.')) } catch {} }
                foreach ($w in $wins) { if (Try-Rules $w $pname $forProc) { break } }
            } catch {}
        }
        # 忘掉已经关闭的窗口，这样它下次弹出来还会被点
        foreach ($k in @($script:LastClick.Keys)) {
            if (-not $seen.Contains($k.Split('|')[0])) { $script:LastClick.Remove($k) }
        }
    } finally { $script:Busy = $false }
    if ($script:NeedRefresh) { $script:NeedRefresh = $false; Save-Rules; Refresh-List }
}

# ------------------------------------------------------------ 抓取鼠标下的按钮
function Get-PointInfo($pt) {
    $el = $AE::FromPoint((New-Object System.Windows.Point($pt.X, $pt.Y)))
    if (-not $el -or $el.Current.ProcessId -eq $PID) { return $null }
    $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
    $root = $AE::RootElement

    # 指到按钮里面的文字时，往上找真正的按钮
    $btn = $el; $cur = $el
    for ($i = 0; $i -lt 3 -and $cur; $i++) {
        if ($cur.Current.ControlType -eq $CT::Button -and $cur.Current.Name) { $btn = $cur; break }
        $cur = $walker.GetParent($cur)
        if ($cur -and $cur.Equals($root)) { break }
    }
    $win = $null; $last = $el; $cur = $el
    while ($cur -and -not $cur.Equals($root)) {
        if (-not $win -and $cur.Current.ControlType -eq $CT::Window -and -not $cur.Equals($btn)) { $win = $cur }
        $last = $cur
        $cur = $walker.GetParent($cur)
    }
    if (-not $win) { $win = $last }
    return [pscustomobject]@{
        Button  = Normalize-Name $btn.Current.Name
        Window  = [string]$win.Current.Name
        Process = Get-ProcName $el.Current.ProcessId
    }
}

# ------------------------------------------------------------ 界面
$script:UiFont   = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$script:BoldFont = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold)
$script:AppIcon  = [System.Drawing.Icon]::FromHandle((New-AppBitmap 64).GetHicon())
[System.Windows.Forms.Application]::EnableVisualStyles()

function New-Ctl($type, $x, $y, $w, $h, $text) {
    $c = New-Object "System.Windows.Forms.$type"
    $c.Location = New-Object System.Drawing.Point($x, $y)
    if ($w) { $c.Size = New-Object System.Drawing.Size($w, $h) }
    if ($null -ne $text) { $c.Text = $text }
    return $c
}

function Show-RuleDialog($r, [string]$caption) {
    $d = New-Object System.Windows.Forms.Form
    $d.SuspendLayout()
    $d.AutoScaleDimensions = New-Object System.Drawing.SizeF(96, 96)
    $d.AutoScaleMode = 'Dpi'
    $d.Font = $script:UiFont; $d.Text = $caption; $d.Icon = $script:AppIcon
    $d.FormBorderStyle = 'FixedDialog'; $d.MaximizeBox = $false; $d.MinimizeBox = $false
    $d.StartPosition = 'CenterScreen'; $d.TopMost = $true
    $d.ClientSize = New-Object System.Drawing.Size(540, 420)

    $fields = @(
        @('name',    '规则名称',         '随便起个名字，方便你自己认'),
        @('window',  '弹窗标题包含',     '弹窗最上面那行标题里的字。多个写法用 | 隔开'),
        @('process', '所属程序',         '比如 WeChat、notepad。留空 = 任何程序的这种弹窗都点'),
        @('text',    '弹窗内容包含',     '（可选）弹窗正文里有这些字才点，用来区分同名弹窗'),
        @('button',  '要点的按钮',       '按钮上的字，比如 确定。多个写法用 | 隔开，如 取消|Cancel')
    )
    $boxes = @{}
    $y = 18
    foreach ($f in $fields) {
        $lb = New-Ctl Label 16 ($y + 3) 140 22 $f[1]; $lb.Font = $script:BoldFont
        $tb = New-Ctl TextBox 160 $y 360 24 ([string]$r.($f[0]))
        $hint = New-Ctl Label 160 ($y + 27) 370 20 $f[2]; $hint.ForeColor = [System.Drawing.Color]::Gray
        $d.Controls.AddRange(@($lb, $tb, $hint))
        $boxes[$f[0]] = $tb
        $y += 66
    }
    $chk = New-Ctl CheckBox 160 $y 200 24 '启用这条规则'; $chk.Checked = ($r.enabled -ne $false)
    $ok  = New-Ctl Button 300 ($y + 40) 105 32 '保存'; $ok.DialogResult = 'OK'
    $no  = New-Ctl Button 415 ($y + 40) 105 32 '取消'; $no.DialogResult = 'Cancel'
    $d.Controls.AddRange(@($chk, $ok, $no))
    $d.AcceptButton = $ok; $d.CancelButton = $no
    $ok.Add_Click({
        if (-not $boxes['button'].Text.Trim()) {
            [System.Windows.Forms.MessageBox]::Show($d, '「要点的按钮」不能空着。', $AppName) | Out-Null; $d.DialogResult = 'None'
        } elseif (-not $boxes['window'].Text.Trim() -and -not $boxes['process'].Text.Trim()) {
            [System.Windows.Forms.MessageBox]::Show($d, '「弹窗标题包含」和「所属程序」至少要填一个，不然会到处乱点。', $AppName) | Out-Null; $d.DialogResult = 'None'
        }
    })
    $d.ResumeLayout($false)

    if ($d.ShowDialog() -ne 'OK') { return $null }
    $name = $boxes['name'].Text.Trim()
    if (-not $name) { $name = $boxes['button'].Text.Trim() }
    return [pscustomobject]@{
        name = $name; enabled = $chk.Checked
        window = $boxes['window'].Text.Trim(); process = $boxes['process'].Text.Trim()
        text = $boxes['text'].Text.Trim(); button = $boxes['button'].Text.Trim(); count = [int]$r.count
    }
}

# ---- 主窗口
$form = New-Object System.Windows.Forms.Form
$form.SuspendLayout()
$form.AutoScaleDimensions = New-Object System.Drawing.SizeF(96, 96)
$form.AutoScaleMode = 'Dpi'
$form.Font = $script:UiFont; $form.Text = $AppName; $form.Icon = $script:AppIcon
$form.StartPosition = 'CenterScreen'
$form.ClientSize = New-Object System.Drawing.Size(780, 600)
$form.MinimumSize = New-Object System.Drawing.Size(640, 480)

$lblTitle = New-Ctl Label 16 12 400 32 $AppName
$lblTitle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 15, [System.Drawing.FontStyle]::Bold)
$lblStatus = New-Ctl Label 18 48 520 22 ''
$lblStatus.Font = $script:BoldFont
$lblHelp = New-Ctl Label 18 72 740 22 '加新弹窗：等弹窗出来 → 点「添加」→ 鼠标指着弹窗里要点的按钮 → 按键盘 F8。以后同样的弹窗一出现就会自动点。'
$lblHelp.ForeColor = [System.Drawing.Color]::DimGray
$lblHelp.Anchor = 'Top, Left, Right'

$btnToggle = New-Ctl Button 624 14 140 42 ''
$btnToggle.Anchor = 'Top, Right'
$btnToggle.Font = $script:BoldFont

$list = New-Ctl ListView 16 102 748 280 $null
$list.View = 'Details'; $list.CheckBoxes = $true; $list.FullRowSelect = $true
$list.HideSelection = $false; $list.MultiSelect = $false; $list.GridLines = $true
$list.Anchor = 'Top, Bottom, Left, Right'
[void]$list.Columns.Add('规则名称', 170)
[void]$list.Columns.Add('弹窗标题包含', 190)
[void]$list.Columns.Add('所属程序', 120)
[void]$list.Columns.Add('点哪个按钮', 140)
[void]$list.Columns.Add('已点次数', 80)

$btnCapture = New-Ctl Button 16 392 190 36 '＋ 添加（指着按钮按 F8）'
$btnCapture.Font = $script:BoldFont
$btnManual  = New-Ctl Button 214 392 96 36 '手动添加'
$btnEdit    = New-Ctl Button 318 392 80 36 '修改'
$btnDelete  = New-Ctl Button 406 392 80 36 '删除'
foreach ($b in @($btnCapture, $btnManual, $btnEdit, $btnDelete)) { $b.Anchor = 'Bottom, Left' }

$chkAuto = New-Ctl CheckBox 600 398 170 24 '开机自动运行'
$chkAuto.Anchor = 'Bottom, Right'
$chkAuto.Checked = (Test-Path $StartupLnk)

$lblLog = New-Ctl Label 16 440 200 20 '运行记录'
$lblLog.Anchor = 'Bottom, Left'
$logBox = New-Ctl TextBox 16 462 748 124 $null
$logBox.Multiline = $true; $logBox.ReadOnly = $true; $logBox.ScrollBars = 'Vertical'
$logBox.BackColor = [System.Drawing.Color]::White
$logBox.Anchor = 'Bottom, Left, Right'
$script:LogBox = $logBox

$form.Controls.AddRange(@($lblTitle, $lblStatus, $lblHelp, $btnToggle, $list, $btnCapture, $btnManual, $btnEdit, $btnDelete, $chkAuto, $lblLog, $logBox))
$form.ResumeLayout($false)

$script:Loading = $false
function Refresh-List {
    $sel = if ($list.SelectedIndices.Count) { $list.SelectedIndices[0] } else { -1 }
    $script:Loading = $true
    $list.BeginUpdate(); $list.Items.Clear()
    foreach ($r in $script:Rules) {
        $it = New-Object System.Windows.Forms.ListViewItem([string]$r.name)
        [void]$it.SubItems.Add([string]$r.window)
        [void]$it.SubItems.Add($(if ($r.process) { $r.process } else { '（不限）' }))
        [void]$it.SubItems.Add([string]$r.button)
        [void]$it.SubItems.Add([string]$r.count)
        $it.Checked = [bool]$r.enabled
        [void]$list.Items.Add($it)
    }
    $list.EndUpdate()
    if ($sel -ge 0 -and $sel -lt $list.Items.Count) { $list.Items[$sel].Selected = $true }
    $script:Loading = $false
}

function Update-Status {
    if ($script:Running) {
        $lblStatus.Text = '● 正在运行：看到下面列表里的弹窗就会自动点'
        $lblStatus.ForeColor = [System.Drawing.Color]::FromArgb(22, 128, 61)
        $btnToggle.Text = '⏸ 暂停'
        $script:MenuToggle.Text = '暂停自动点击'
        $script:Tray.Text = "$AppName（运行中）"
    } else {
        $lblStatus.Text = '● 已暂停：现在不会自动点任何东西'
        $lblStatus.ForeColor = [System.Drawing.Color]::Gray
        $btnToggle.Text = '▶ 开始'
        $script:MenuToggle.Text = '开始自动点击'
        $script:Tray.Text = "$AppName（已暂停）"
    }
}

# ---- 托盘图标
$script:Tray = New-Object System.Windows.Forms.NotifyIcon
$script:Tray.Icon = $script:AppIcon
$menu = New-Object System.Windows.Forms.ContextMenuStrip
$miOpen = $menu.Items.Add('打开主界面')
$script:MenuToggle = $menu.Items.Add('暂停自动点击')
[void]$menu.Items.Add('-')
$miExit = $menu.Items.Add('退出（彻底关闭）')
$script:Tray.ContextMenuStrip = $menu
$script:Tray.Visible = $true

function Show-Main {
    $form.Show()
    if ($form.WindowState -eq 'Minimized') { $form.WindowState = 'Normal' }
    $form.Activate()
}
$script:ReallyExit = $false
$script:HintShown = $false

$script:Tray.Add_DoubleClick({ Show-Main })
$miOpen.Add_Click({ Show-Main })
$toggle = { $script:Running = -not $script:Running; Update-Status; Add-Log $(if ($script:Running) { '已开始自动点击' } else { '已暂停' }) }
$script:MenuToggle.Add_Click($toggle)
$btnToggle.Add_Click($toggle)
$miExit.Add_Click({
    $script:ReallyExit = $true
    $script:Tray.Visible = $false
    $form.Close()
    [System.Windows.Forms.Application]::Exit()
})

$form.Add_FormClosing({
    param($s, $e)
    if (-not $script:ReallyExit) {
        $e.Cancel = $true
        $form.Hide()
        if (-not $script:HintShown) {
            $script:HintShown = $true
            $script:Tray.ShowBalloonTip(4000, $AppName, '我还在后台帮你盯着弹窗。要彻底关掉：右键右下角这个图标 → 退出。', 'Info')
        }
    }
})

# ---- 规则按钮
function Get-SelectedIndex { if ($list.SelectedIndices.Count) { return $list.SelectedIndices[0] } return -1 }

$list.Add_ItemChecked({
    param($s, $e)
    if ($script:Loading) { return }
    $i = $e.Item.Index
    if ($i -ge 0 -and $i -lt $script:Rules.Count) { $script:Rules[$i].enabled = $e.Item.Checked; Save-Rules }
})

$editAction = {
    $i = Get-SelectedIndex
    if ($i -lt 0) { [System.Windows.Forms.MessageBox]::Show($form, '先在列表里点一下要修改的那条规则。', $AppName) | Out-Null; return }
    $new = Show-RuleDialog $script:Rules[$i] '修改规则'
    if ($new) { $script:Rules[$i] = $new; Save-Rules; Refresh-List; Add-Log "修改了规则：$($new.name)" }
}
$btnEdit.Add_Click($editAction)
$list.Add_DoubleClick($editAction)

$btnDelete.Add_Click({
    $i = Get-SelectedIndex
    if ($i -lt 0) { [System.Windows.Forms.MessageBox]::Show($form, '先在列表里点一下要删除的那条规则。', $AppName) | Out-Null; return }
    $r = $script:Rules[$i]
    if ([System.Windows.Forms.MessageBox]::Show($form, "确定删除规则「$($r.name)」吗？", $AppName, 'YesNo', 'Question') -eq 'Yes') {
        $script:Rules.RemoveAt($i); Save-Rules; Refresh-List; Add-Log "删除了规则：$($r.name)"
    }
})

$btnManual.Add_Click({
    $new = Show-RuleDialog ([pscustomobject]@{ enabled = $true; count = 0 }) '手动添加规则'
    if ($new) { [void]$script:Rules.Add($new); Save-Rules; Refresh-List; Add-Log "添加了规则：$($new.name)" }
})

# ---- 抓取模式
$tip = New-Object System.Windows.Forms.Form
$tip.SuspendLayout()
$tip.AutoScaleDimensions = New-Object System.Drawing.SizeF(96, 96)
$tip.AutoScaleMode = 'Dpi'
$tip.FormBorderStyle = 'None'; $tip.TopMost = $true; $tip.ShowInTaskbar = $false
$tip.StartPosition = 'Manual'
$tip.BackColor = [System.Drawing.Color]::FromArgb(30, 41, 59)
$tip.ClientSize = New-Object System.Drawing.Size(600, 96)
$tipMain = New-Ctl Label 16 12 570 28 '把鼠标移到弹窗里【要自动点的按钮】上，然后按键盘 F8'
$tipMain.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 12, [System.Drawing.FontStyle]::Bold)
$tipMain.ForeColor = [System.Drawing.Color]::White
$tipSub = New-Ctl Label 16 44 570 20 '按 Esc 取消'
$tipSub.ForeColor = [System.Drawing.Color]::FromArgb(148, 163, 184); $tipSub.Font = $script:UiFont
$tipNow = New-Ctl Label 16 66 570 22 '当前指向：'
$tipNow.ForeColor = [System.Drawing.Color]::FromArgb(250, 204, 21); $tipNow.Font = $script:UiFont
$tip.Controls.AddRange(@($tipMain, $tipSub, $tipNow))
$tip.ResumeLayout($false)

$script:CapTick = 0
$capTimer = New-Object System.Windows.Forms.Timer
$capTimer.Interval = 50

function Stop-Capture {
    $capTimer.Stop()
    $tip.Hide()
    $script:Capturing = $false
    Show-Main
}

$btnCapture.Add_Click({
    $script:Capturing = $true
    $form.Hide()
    $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $tip.Location = New-Object System.Drawing.Point(($wa.X + ($wa.Width - $tip.Width) / 2), ($wa.Y + 12))
    $tipNow.Text = '当前指向：'
    $tip.Show()
    # 等 F8 / Esc 松开再开始，避免误触发
    while (([PcNative]::GetAsyncKeyState(0x77) -band 0x8000) -or ([PcNative]::GetAsyncKeyState(0x1B) -band 0x8000)) { Start-Sleep -Milliseconds 30 }
    $capTimer.Start()
})

$capTimer.Add_Tick({
    if ([PcNative]::GetAsyncKeyState(0x1B) -band 0x8000) { Stop-Capture; return }
    $pt = [System.Windows.Forms.Cursor]::Position
    $overTip = $tip.Bounds.Contains($pt)
    $f8 = [PcNative]::GetAsyncKeyState(0x77) -band 0x8000

    if ($f8) {
        if ($overTip) { return }
        $info = $null
        try { $info = Get-PointInfo $pt } catch {}
        if (-not $info -or -not $info.Button) {
            $tipNow.Text = '这个位置没认出按钮上的字，换个位置再按 F8 试试'
            while ([PcNative]::GetAsyncKeyState(0x77) -band 0x8000) { Start-Sleep -Milliseconds 30 }
            return
        }
        Stop-Capture
        $proto = [pscustomobject]@{
            name = $(if ($info.Process) { "$($info.Process) - $($info.Button)" } else { $info.Button })
            enabled = $true; window = $info.Window; process = $info.Process; text = ''; button = $info.Button; count = 0
        }
        $new = Show-RuleDialog $proto '确认新规则（一般直接点「保存」就行）'
        if ($new) { [void]$script:Rules.Add($new); Save-Rules; Refresh-List; Add-Log "添加了规则：$($new.name)" }
        return
    }

    $script:CapTick++
    if ($script:CapTick % 6 -eq 0 -and -not $overTip) {
        try {
            $info = Get-PointInfo $pt
            if ($info) { $tipNow.Text = "当前指向：按钮【$($info.Button)】  窗口「$($info.Window)」  程序 $($info.Process)" }
        } catch {}
    }
})

# ---- 开机自启
$chkAuto.Add_CheckedChanged({
    try {
        if ($chkAuto.Checked) { New-AppShortcut $StartupLnk '-Minimized'; Add-Log '已设置开机自动运行' }
        elseif (Test-Path $StartupLnk) { Remove-Item $StartupLnk -Force; Add-Log '已取消开机自动运行' }
    } catch { Add-Log "设置开机自动运行失败：$_" }
})

# ---- 定时检查弹窗
$watchTimer = New-Object System.Windows.Forms.Timer
$watchTimer.Interval = 800
$watchTimer.Add_Tick({ try { Invoke-WatchTick } catch { $script:Busy = $false } })

# ------------------------------------------------------------ 启动
Load-Rules
Refresh-List
Update-Status
Add-Log "程序已启动，共 $($script:Rules.Count) 条规则"
$watchTimer.Start()
if (-not $Minimized) { Show-Main }

$ctx = New-Object System.Windows.Forms.ApplicationContext
[System.Windows.Forms.Application]::Run($ctx)

$script:Tray.Visible = $false
$script:Tray.Dispose()
try { $script:Mutex.ReleaseMutex() } catch {}
