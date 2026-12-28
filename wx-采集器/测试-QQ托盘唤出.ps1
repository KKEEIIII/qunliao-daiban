# 测试-QQ托盘唤出.ps1 —— 验证"QQ 主面板收进托盘时先唤出"这条新逻辑（2026-12-02）
#
# 背景：11-25~12-01 的 60 轮采集里 49 轮是 env-skip，
#   日志写着「匹配类名/标题的窗口：可见 0 个、隐藏 2 个」——
#   窗口一直在，只是 IsWindowVisible=False，而 Find-QqMainWindow 只认可见窗口。
#   所以这里把两个新函数单独抽出来测：找隐藏窗口 + ShowWindow 唤出。
#
# 做法：不加载 wxlib（它需要真实 user32），用一个同名的假 [WxNative] 顶替，
#   这样 ShowWindow 变成可观察、可控制的桩，不会真的动桌面。
$ErrorActionPreference = 'Stop'
$fail = 0
function Check($name, $ok) {
  if ($ok) { Write-Host ("  PASS  " + $name) }
  else { Write-Host ("  FAIL  " + $name); $script:fail++ }
}

if (-not ('WxNative' -as [type])) {
  Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
public class WxNative {
  public static List<string> Rows = new List<string>();
  public static int ShowCount = 0;
  public static int LastCmd = 0;
  public static bool ShowWorks = true;
  public static List<string> ListTopWindows(uint[] pids) { return Rows; }
  public static List<string> ListQqWindows(uint[] pids) { return Rows; }
  public static bool ShowWindow(IntPtr h, int cmd) {
    ShowCount++; LastCmd = cmd;
    if (ShowWorks) { VisibleNow = true; Minimized = false; }
    return true;
  }
  public static bool VisibleNow = false;
  public static bool Minimized = false;
  public static bool IsMin(IntPtr h) { return Minimized; }
  public static int GetDpiForWindow(IntPtr h) { return 96; }
}
'@
}

# 从采集器里按 AST 抽出两个新函数（不执行整份脚本）
$collector = Join-Path $PSScriptRoot '采集器-QQ.ps1'
$tokens = $null; $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($collector, [ref]$tokens, [ref]$errors)
Check '采集器能解析（0 个语法错误）' ($errors.Count -eq 0)
foreach ($n in @('Get-QqWindowRows', 'Find-QqTrayMainWindow', 'Invoke-QqSummonFromTray')) {
  $fn = $ast.Find({ param($x) $x -is [Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq $n }, $true)
  Check ("存在函数 " + $n) ($null -ne $fn)
  if ($fn) { . ([scriptblock]::Create($fn.Extent.Text)) }
}

# 唤出测试为了"不碰桌面"用 Find-QqMainWindow 桩；窗口选择逻辑另取一份**真实实现**来测。
$mainFn = $ast.Find({ param($x) $x -is [Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq 'Find-QqMainWindow' }, $true)
Check '存在函数 Find-QqMainWindow' ($null -ne $mainFn)
if ($mainFn) {
  $realMainText = $mainFn.Extent.Text -replace 'function\s+Find-QqMainWindow', 'function Find-QqMainWindowReal'
  . ([scriptblock]::Create($realMainText))
}

# ---------- 桩 ----------
$script:logs = @()
function Log { param($m) $script:logs += [string]$m }
function Start-Sleep { param($Milliseconds) }
function Get-Process {
  param($Name, $ErrorAction)
  if ($script:procCount -le 0) { return @() }
  $out = @(); for ($i = 1; $i -le $script:procCount; $i++) { $out += [pscustomobject]@{ Id = 1000 + $i } }
  return $out
}
# 真实 Find-QqMainWindow 只认可见窗口；这里用 VisibleNow 模拟 ShowWindow 的效果
function Find-QqMainWindow {
  if ([WxNative]::VisibleNow) { return [pscustomobject]@{ hwnd = [IntPtr]777; w = 900; h = 700; min = [WxNative]::Minimized } }
  return $null
}

$cfg = [pscustomobject]@{
  processName    = 'QQ'
  windowClass    = 'Chrome_WidgetWin_1'
  windowTitle    = 'QQ'
  summonFromTray = $true
}
function Row([string]$hwnd, [string]$vis, [int]$w, [int]$h, [string]$cls, [string]$title, [string]$style = '0x4C70000', [string]$min = 'False') {
  return ($hwnd + '|' + $vis + '|' + $min + '|10|10|' + $w + '|' + $h + '|' + $cls + '|' + $title + '|' + $style)
}
function Reset-Test([int]$procs = 1) {
  $script:procCount = $procs
  $script:logs = @()
  [WxNative]::Rows = New-Object 'System.Collections.Generic.List[string]'
  [WxNative]::ShowCount = 0
  [WxNative]::LastCmd = 0
  [WxNative]::ShowWorks = $true
  [WxNative]::VisibleNow = $false
  [WxNative]::Minimized = $false
  $cfg.summonFromTray = $true
}

Write-Host ''
Write-Host '=== 1. QQ 根本没运行（无进程）==='
Reset-Test -procs 0
Check '找隐藏窗口返回 null' ($null -eq (Find-QqTrayMainWindow))
Check '唤出返回 false' (-not (Invoke-QqSummonFromTray))
Check '没有去点窗口' ([WxNative]::ShowCount -eq 0)

Write-Host ''
Write-Host '=== 2. 主面板本来就可见：不该动它 ==='
Reset-Test
[WxNative]::VisibleNow = $true
Check '唤出返回 true' ([bool](Invoke-QqSummonFromTray))
Check '没有调用 ShowWindow（不打扰用户）' ([WxNative]::ShowCount -eq 0)
Check '没有写"唤出"日志' (-not ($script:logs -join ' ' -match '唤出'))

Write-Host ''
Write-Host '=== 3. 只有隐藏窗口，SW_RESTORE 一次就够（线上真实情形）==='
Reset-Test
[WxNative]::Rows.Add((Row '0x105B4' 'False' 1012 752 'Chrome_WidgetWin_1' 'QQ'))
Check '能找到隐藏的主面板' ($null -ne (Find-QqTrayMainWindow))
Check '唤出返回 true' ([bool](Invoke-QqSummonFromTray))
Check '调用了一次 ShowWindow' ([WxNative]::ShowCount -eq 1)
Check '用的是 SW_RESTORE(9)' ([WxNative]::LastCmd -eq 9)
Check '日志说明已唤出' (($script:logs -join ' ') -match '已把 QQ 主面板从托盘唤出')


Write-Host ''
Write-Host '=== 3b. 窗口在但最小化（2026-12-02 13:09 那轮就是白跑在这里）==='
Reset-Test
[WxNative]::VisibleNow = $true
[WxNative]::Minimized = $true
Check '最小化时也返回 true' ([bool](Invoke-QqSummonFromTray))
Check '最小化时会真的去还原（SW_RESTORE）' (([WxNative]::ShowCount -eq 1) -and ([WxNative]::LastCmd -eq 9))
Check '日志说明是最小化而不是托盘' (($script:logs -join ' ') -match '最小化')

Write-Host ''
Write-Host ''
Write-Host '=== 3c. 最小化主面板只有 159x27：不能被 w<200 过滤（2026-12-03 真 bug）==='
Reset-Test
[WxNative]::Rows.Add((Row '0x303AC' 'True' 159 27 'Chrome_WidgetWin_1' 'QQ' '0x34C70000' 'True'))
[WxNative]::Rows.Add((Row '0x1' 'False' 800 600 'Chrome_WidgetWin_1' 'QQ' '0x4C70000' 'False'))
[WxNative]::Rows.Add((Row '0x2' 'False' 699 614 'Chrome_WidgetWin_1' 'QQ' '0x4C70000' 'False'))
[WxNative]::Rows.Add((Row '0x3' 'False' 46 38 'Chrome_WidgetWin_1' 'QQ' '0x4C70000' 'False'))
[WxNative]::Rows.Add((Row '0x4' 'True' 800 600 'Chrome_WidgetWin_1' 'QQ' '0x4C70000' 'False'))
$m = Find-QqMainWindowReal
Check '能找到 159x27 的最小化主面板（不被尺寸过滤）' ($null -ne $m -and $m.w -eq 159 -and $m.h -eq 27)
Check '标记为 minimized（供唤出分支还原）' ($null -ne $m -and $m.min)
Check '800x600 / 699x614 / 46x38 不被当成主面板' ($null -ne $m -and $m.w -eq 159)
Reset-Test
[WxNative]::Rows.Add((Row '0x4' 'True' 800 600 'Chrome_WidgetWin_1' 'QQ' '0x4C70000' 'False'))
Check '只有可见诱饵时返回 null（交给托盘路径，不假成功）' ($null -eq (Find-QqMainWindowReal))

Write-Host ''
Write-Host '=== 3d. 从最小化状态收进托盘：隐藏的 159x27 主面板优先于诱饵 ==='
Reset-Test
[WxNative]::Rows.Add((Row '0x303AC' 'False' 159 27 'Chrome_WidgetWin_1' 'QQ' '0x34C70000' 'True'))
[WxNative]::Rows.Add((Row '0x1' 'False' 800 600 'Chrome_WidgetWin_1' 'QQ' '0x4C70000' 'False'))
$t = Find-QqTrayMainWindow
Check '隐藏的 159x27 主面板优先于 800x600 诱饵' ($null -ne $t -and $t.w -eq 159)
Reset-Test
[WxNative]::Rows.Add((Row '0x3' 'False' 46 38 'Chrome_WidgetWin_1' 'QQ' '0x4C70000' 'False'))
Check '只有 46x38 辅助窗口时返回 null（不误认）' ($null -eq (Find-QqTrayMainWindow))

Write-Host ''
Write-Host '=== 4. 隐藏窗口存在但唤不出来：不许假装成功 ==='
Reset-Test
[WxNative]::Rows.Add((Row '0x105B4' 'False' 1012 752 'Chrome_WidgetWin_1' 'QQ'))
[WxNative]::ShowWorks = $false
Check '唤出返回 false' (-not (Invoke-QqSummonFromTray))
Check '两次都试了（9 → 5）' (([WxNative]::ShowCount -eq 2) -and ([WxNative]::LastCmd -eq 5))
Check '日志明确说失败' (($script:logs -join ' ') -match '唤出失败')

Write-Host ''
Write-Host '=== 5. 类名/标题不匹配的隐藏窗口必须忽略（诱饵窗口）==='
Reset-Test
[WxNative]::Rows.Add((Row '0x1' 'False' 900 700 'TXGuiFoundation' 'QQ空间'))
[WxNative]::Rows.Add((Row '0x2' 'False' 900 700 'NotQQ' 'QQ'))
Check '找不到可用隐藏窗口' ($null -eq (Find-QqTrayMainWindow))
Check '不去点诱饵窗口' (-not (Invoke-QqSummonFromTray) -and [WxNative]::ShowCount -eq 0)

Write-Host ''
Write-Host '=== 6. 多个隐藏匹配窗口：取面积最大的 ==='
Reset-Test
[WxNative]::Rows.Add((Row '0x1' 'False' 300 200 'Chrome_WidgetWin_1' 'QQ'))
[WxNative]::Rows.Add((Row '0x2' 'False' 1012 752 'Chrome_WidgetWin_1' 'QQ'))
$t = Find-QqTrayMainWindow
Check '选中面积最大的那个' ($null -ne $t -and $t.w -eq 1012)

Write-Host ''
Write-Host '=== 7. 配置关掉（summonFromTray=false）就完全不碰窗口 ==='
Reset-Test
[WxNative]::Rows.Add((Row '0x105B4' 'False' 1012 752 'Chrome_WidgetWin_1' 'QQ'))
$cfg.summonFromTray = $false
Check '唤出返回 false' (-not (Invoke-QqSummonFromTray))
Check '没有调用 ShowWindow' ([WxNative]::ShowCount -eq 0)

Write-Host ''
Write-Host '=== 8. -Quiet 不写日志（给空跑/预检用）==='
Reset-Test
[WxNative]::Rows.Add((Row '0x105B4' 'False' 1012 752 'Chrome_WidgetWin_1' 'QQ'))
$null = Invoke-QqSummonFromTray -Quiet
Check '静默模式下没有日志' ($script:logs.Count -eq 0)
Check '但仍然真的唤出了' ([WxNative]::VisibleNow)

Write-Host ''
Write-Host '=== 9. 接线：Invoke-QqPass 里必须在选模式之前先唤出，且 -Peek 不动桌面 ==='
$passFn = $ast.Find({ param($x) $x -is [Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq 'Invoke-QqPass' }, $true)
$passText = if ($passFn) { $passFn.Extent.Text } else { '' }
Check 'Invoke-QqPass 调到 Invoke-QqSummonFromTray' ($passText -match 'Invoke-QqSummonFromTray')
Check '唤出受 -Peek 保护' ($passText -match 'if \(-not \$Peek\) \{ \[void\]\(Invoke-QqSummonFromTray\) \}')
$idxCall = $passText.IndexOf('Invoke-QqSummonFromTray')
$idxMode = $passText.IndexOf("`$mode = 'auto'")
Check '唤出发生在选模式之前（Maa 与屏幕模式都受益）' ($idxCall -ge 0 -and $idxMode -gt $idxCall)

Write-Host ''
if ($fail -eq 0) { Write-Host '===== 全部通过 ====='; exit 0 }
Write-Host ("===== 失败 {0} 项 =====" -f $fail); exit 1
