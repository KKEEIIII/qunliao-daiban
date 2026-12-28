# 采集器-QQ.ps1 —— QQ 会话「后台截图 + OCR」采集器（两种抓图方式）
#
# 抓图方式（config-qq.json 的 captureMode）：
#   maa   —— MaaFramework 后台截图（FramePool|PrintWindow）+ AnchoredTouch 后台点击
#            不抢前台、不需要置顶；可以"一次截图 + 逐行点开"自动轮读白名单群
#   screen—— 老办法：短暂置顶 + 屏幕截取（Chromium 窗口 PrintWindow 全黑，只能这样）
#   auto  —— 优先 maa，失败回退 screen（默认）
#
# 用法：
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\采集器-QQ.ps1 -Once
#   ... -Once -ReadOpen        # 只读当前打开的那个群（不用点击）
#   ... -Once -DumpRows        # 打印窗口内所有 OCR 行
#   ... -Once -Peek            # 不写 spool、不更新状态
#   ... -Once -MaaMode         # 强制走 MaaFramework 后台模式
#
# 依赖：MaaFramework 装在 ..\maafw-probe\maa\bin（P/Invoke 调 MaaFramework.dll）
param(
  [switch]$Once,
  [int]$Interval = 1800,
  [switch]$DumpRows,
  [switch]$NoRead,
  [switch]$ReadOpen,
  [switch]$Peek,
  [switch]$SaveShots,
  [switch]$MaaMode,          # 强制 MaaFramework 后台模式
  [switch]$ScreenMode,       # 强制屏幕截取模式
  [string]$ConfigPath = '',  # 指定配置文件（默认 config-qq.json）。回归测试用来试不同抓图分辨率，不动线上配置
  [switch]$NoAutoClick,      # Maa 模式下也只读当前打开的群（不逐行点开）
  [switch]$Calibrate,        # 只标定布局：量出 QQ 窗口的列表宽度/列表上沿，写 layout-profile-qq.txt 后退出
  [switch]$RebaselineAnchors # ⚠️ 已弃用（2026-12-05 用过一次）；保留仅供回滚，不要再跑
)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
. (Join-Path $here 'wxlib.ps1')
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'dsh-接入\运行状态.ps1')   # 记录本轮结果

# ⚠️ 2026-10-26：必须声明 DPI 感知（本机 125% 缩放）。
# 不声明时进程拿到的是**逻辑坐标**（窗口 1012x752 @ (730,277)），而屏幕截图/真实鼠标点击
# 落在**物理坐标**空间（窗口实际 1265x940 @ (912,346)）→ 两套坐标混用，"自动点返回"会
# 落到相邻的会话行上（实测连点三次都点到"要早起要好好学习"）。
# 只影响 QQ 采集器这个进程，微信采集器是另一个进程、不受影响。
if (-not ('QqDpi' -as [type])) {
  Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public class QqDpi { [DllImport("user32.dll")] public static extern bool SetProcessDPIAware(); }'
}
[void][QqDpi]::SetProcessDPIAware()

$cfgPath = if ([string]::IsNullOrWhiteSpace($ConfigPath)) { Join-Path $here 'config-qq.json' }
           elseif ([System.IO.Path]::IsPathRooted($ConfigPath)) { $ConfigPath }
           else { Join-Path $here $ConfigPath }
$cfg = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json

$shotDir = Join-Path $here 'shots'
$logDir = Join-Path $here 'logs'
$stateDir = Join-Path $here 'state'
$spoolDir = Join-Path $here 'spool'
foreach ($d in @($shotDir, $logDir, $stateDir, $spoolDir)) {
  if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
}
$logFile = Join-Path $logDir 'qq-last-pass.txt'
$stateFile = Join-Path $stateDir 'qq-session-state.json'
$maaDir = Join-Path (Split-Path -Parent $here) 'maafw-probe'

function Log([string]$m) {
  $line = "[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $m
  Write-Host $line
  Add-Content -LiteralPath $logFile -Value $line -Encoding UTF8
}
function Norm([string]$s) { if ($null -eq $s) { return '' } return (($s -replace '\s', '') -replace '[：:，。、．（）()]', '') }

# 按 config.chatRules.match 将多个 OCR 白名单词归并成一个逻辑群；未归入规则组的词各自成组。
function Get-QqClickStateDecision {
  <# 纯状态决策 helper：供回归测试和 Read-QqTarget 共用。
     返回 Continue/StopUnchanged/StopUnknown/SameChat，避免把未切换伪装成白名单不匹配。 #>
  param([bool]$AlreadySameChat,[bool]$ListReady,[bool]$OldWasWhitelisted,[string]$OldHeader,
    [string]$NewHeader,[int]$StableCount,[int]$StableLimit=2,[bool]$HeaderValid=$true,[int]$Attempt=1,[int]$MaxAttempts=4)
  if (-not $ListReady) { return 'StopListDesync' }
  if ($AlreadySameChat) { return 'SameChat' }
  if ($HeaderValid) {
    if ($OldHeader -and (Norm $OldHeader) -eq (Norm $NewHeader)) {
      if ($StableCount -ge $StableLimit) { return 'StopUnchanged' }
      return 'Wait'
    }
    return 'Continue'
  }
  if ($Attempt -ge $MaxAttempts) { return 'StopUnknown' }
  return 'Wait'
}

function Test-QqClickStateDecision {
  # Pure helper: classifies the post-click page state without sending input.
  param([bool]$AlreadySameChat,[bool]$ListReady,[bool]$OldWasWhitelisted,[string]$OldHeader,
    [string]$NewHeader,[int]$StableCount,[int]$StableLimit=2,[bool]$HeaderValid=$true,[int]$Attempt=1,[int]$MaxAttempts=4)
  if (-not $ListReady) { return 'StopListDesync' }
  if ($AlreadySameChat) { return 'SameChat' }
  if ($HeaderValid) {
    if ($OldHeader -and (Norm $OldHeader) -eq (Norm $NewHeader)) {
      if ($StableCount -ge $StableLimit) { return 'StopUnchanged' }
      return 'Wait'
    }
    return 'Continue'
  }
  if ($Attempt -ge $MaxAttempts) { return 'StopUnknown' }
  return 'Wait'
}

function ConvertTo-QqListSignature {
  param([AllowEmptyCollection()][object[]]$Rows,[double]$CaptureW,[double]$CaptureH,[double]$XFrom=0.08,[double]$XTo=0.42)
  $x0=[int]($CaptureW*$XFrom); $x1=[int]($CaptureW*$XTo)
  $y0=[int]($CaptureH*0.12); $y1=[int]($CaptureH*0.96)
  return (@($Rows | Where-Object { $_.x -ge $x0 -and $_.x -lt $x1 -and $_.y -ge $y0 -and $_.y -lt $y1 -and -not [string]::IsNullOrWhiteSpace([string]$_.text) } | Sort-Object y |
      ForEach-Object { ([string]$_.text -replace '\s','').Trim() }) -join '|')
}

function Get-QqListSignature {
  param($Ctx,[string]$ShotDir='',[string]$Tag='sig',[double]$XFrom=0.08,[double]$XTo=0.42)
  if ([string]::IsNullOrWhiteSpace($ShotDir)) { $ShotDir = [System.IO.Path]::GetTempPath() }
  if ([string]::IsNullOrWhiteSpace($Tag)) { $Tag = 'sig-' + [guid]::NewGuid().ToString('N') }
  $path=Join-Path $ShotDir ("qq-sig-{0}.png" -f $Tag)
  $s=Get-QqShot -Ctx $Ctx -Path $path
  return (ConvertTo-QqListSignature -Rows @($s.rows) -CaptureW ([double]$Ctx.captureW) -CaptureH ([double]$Ctx.captureH) -XFrom $XFrom -XTo $XTo)
}

function Test-QqHistoryTextBoundary {
  param([object[]]$Lines, [string[]]$Anchors)
  # A single repeated sender or UI label is not a reliable history boundary.
  # 2026-12-05：门槛从 8 字降到 6 字，配合模糊匹配；仍然要求至少 2 行命中。
  $usable = @($Anchors | Where-Object { (($_ -replace '\s', '').Length -ge 6) } | Select-Object -Unique)
  if ($usable.Count -lt 2) { return $false }
  $text = @($Lines | ForEach-Object { if ($_ -is [string]) { $_ } else { [string]$_.text } })
  return (Test-ChatAnchorHit -Lines $text -Anchors $usable -MinimumHits 2)
}

function Get-QqListResetDecision {
  # 到顶只在“有效列表签名非空且连续两次相同”时成立。签名为空/低质量不得被当作重复。
  param([string]$Previous,[string]$Current)
  return (-not [string]::IsNullOrWhiteSpace($Previous) -and -not [string]::IsNullOrWhiteSpace($Current) -and $Previous -eq $Current)
}

function Test-QqListClickAllowed {
  param([bool]$ListReady,[bool]$StopScreen,[bool]$NoAutoClick,[bool]$ReadOpen)
  if ($NoAutoClick -or $ReadOpen) { return $false }  # explicit read-only modes never click
  return ($ListReady -and -not $StopScreen)
}

function Test-QqCandidateLikelyPreview {
  # OCR 行明显像联系人/预览时，空渲染只跳过该行；白名单样式候选仍停止整屏。
  param([string]$Name,[string]$Guess,[string[]]$Whitelist=@())
  $n = ([string]$Name -replace '\s','')
  if ([string]::IsNullOrWhiteSpace($n)) { return $true }
  # 2026-11-19：**先判"明显是预览行"，再判白名单**（原来是反的）。
  #   实测反例：候选名「副台林冰冰示例学校新闻：个是总red..」因为含"示例学校新闻"被判成"白名单样式"，
  #   点开是空渲染 → 整屏剩余 8 个候选全被放弃（19:09 那轮只读到 1 个群、覆盖 1/8）。
  #   群名里几乎不会带冒号，而预览行几乎必然带"发送人：内容"，所以冒号/预览特征要优先。
  if ($n -match '[:：]') { return $true }
  if ($n -match '收到|回复|回了|昨天|今天') { return $true }
  foreach($g in @($Whitelist)) { if($g -and (Test-QqPrefixText -Name $n -Pattern ([string]$g))){ return $false } }
  if ($n.Length -gt 18 -and [string]::IsNullOrWhiteSpace($Guess)) { return $true }
  return $false
}

function Get-QqLogicalGroups {
  param([string[]]$Whitelist = @(), [object[]]$Rules = @())
  $groups = @(); $used = @{}
  foreach ($rule in @($Rules)) {
    if (-not $rule -or -not $rule.match) { continue }
    $aliases = @()
    foreach ($alias in @($rule.match)) {
      $normAlias = Norm ([string]$alias)
      if (-not $normAlias) { continue }
      $actual = @($Whitelist | Where-Object { (Norm ([string]$_)) -eq $normAlias } | Select-Object -First 1)
      if ($actual.Count -gt 0 -and -not $used.ContainsKey($normAlias)) { $aliases += [string]$actual[0] }
    }
    if ($aliases.Count -lt 2) { continue }
    $key = [string]$aliases[0]
    $groups += [pscustomobject]@{ key = $key; aliases = [string[]]$aliases }
    foreach ($alias in $aliases) { $used[(Norm $alias)] = $true }
  }
  foreach ($alias in @($Whitelist)) {
    $normAlias = Norm ([string]$alias)
    if (-not $normAlias -or $used.ContainsKey($normAlias)) { continue }
    $groups += [pscustomobject]@{ key = [string]$alias; aliases = [string[]]@([string]$alias) }
    $used[$normAlias] = $true
  }
  return $groups
}
function Get-QqLogicalKey {
  param([string]$Alias, [object[]]$Groups = @())
  $n = Norm $Alias
  foreach ($group in @($Groups)) {
    foreach ($member in @($group.aliases)) { if ((Norm ([string]$member)) -eq $n) { return [string]$group.key } }
  }
  return $Alias
}
function Test-QqLogicalGroupFound {
  param([string]$Alias, [object[]]$Groups = @(), [hashtable]$Found = @{})
  $key = Get-QqLogicalKey -Alias $Alias -Groups $Groups
  return $Found.ContainsKey($key)
}
function Get-QqMissingLogicalGroups {
  param([object[]]$Groups = @(), [hashtable]$Found = @{})
  # 2026-11-17：去掉原来的 `return ,@(...)`。那个逗号会把整组包成**一个对象**，
  # 于是调用方 `... | ForEach-Object { Format-QqLogicalGroup $_ }` 只收到一个数组，
  # 日志里就打印成 `System.Object[]`（真事故：日志写"本轮没读到的逻辑群：System.Object[]"）。
  return @($Groups | Where-Object { -not $Found.ContainsKey([string]$_.key) })
}
function Get-QqMissingAliases {
  param([object[]]$Groups = @(), [hashtable]$Found = @{})
  $aliases = @()
  foreach ($group in @(Get-QqMissingLogicalGroups -Groups $Groups -Found $Found)) {
    foreach ($alias in @($group.aliases)) { if ($alias -and $aliases -notcontains [string]$alias) { $aliases += [string]$alias } }
  }
  # 同上：原来是 `return ,$aliases`，会让 `($missingNow -join '、')` 打印成 `System.Object[]`
  return $aliases
}
function Format-QqLogicalGroup {
  param($Group)
  if (-not $Group) { return '' }
  $aliases = @($Group.aliases)
  if ($aliases.Count -le 1) { return [string]$Group.key }
  return ('{0}（别名：{1}）' -f $Group.key, (($aliases | Select-Object -Skip 1) -join '/'))
}

# ── 「滚轮点被挡住 → 临时把 QQ 提到最前再滚」（2026-11-17，用户要求）────────────────────────
# 背景：QQ 聊天区经常被别的窗口盖着（DSH 自己的 GUI 就压在上面），于是 Get-QqChatScreenPoint
#   抛「滚轮候选点均被遮挡」→ 历史补扫、滚动找群被整段跳过，只能读当前可见的那 6~7 个群，
#   覆盖统计长期漏「班级群」「某学校-智能体开发比赛」。
# 做法：置顶一下再滚，滚完立刻还原到原来的 z 序。锚点 = 置顶前 QQ 下面那个**别的进程**的窗口，
#   与 Invoke-QqTopmostToTop 用的是同一套（它已经在生产里用，实测能正确还原）。
# ⚠️ 任何提前返回 / 抛异常都必须还原，否则 QQ 会一直压在别人上面 → 统一走 $script:QqFrontState，
#    入口层（-Once 与 while 循环）各有一处兜底还原。
function Enter-QqTempFront {
  param([Parameter(Mandatory=$true)]$Ctx)
  $script:QqFrontState = $null
  $h = $Ctx.win.hwnd
  if (-not [WxNative]::IsValidWindow($h)) { return $null }
  $wasTop = [WxNative]::IsTopmost($h)
  $pidOwn = [uint32]0; [void][WxNative]::GetWindowThreadProcessId($h,[ref]$pidOwn)
  $anchor = [IntPtr]::Zero; $cur = [WxNative]::ZPrev($h); $guard = 0
  while ($cur -ne [IntPtr]::Zero -and $guard -lt 40) {
    $p2=[uint32]0; [void][WxNative]::GetWindowThreadProcessId($cur,[ref]$p2); $guard++
    if($p2 -ne $pidOwn){$anchor=$cur;break}; $cur=[WxNative]::ZPrev($cur)
  }
  $SWP=0x1 -bor 0x2 -bor 0x10
  try { [void][WxNative]::SetWindowPos($h,[IntPtr]::new(-1),0,0,0,0,$SWP) } catch { return $null }
  Start-Sleep -Milliseconds 200
  $script:QqFrontState = [pscustomobject]@{ hwnd=$h; wasTop=$wasTop; anchor=$anchor }
  return $script:QqFrontState
}
function Restore-QqFront {
  $st = $script:QqFrontState
  if (-not $st) { return }
  $script:QqFrontState = $null
  if ($st.wasTop) { return }   # 本来就是置顶状态 → 不用还原
  $SWP=0x1 -bor 0x2 -bor 0x10
  try {
    [void][WxNative]::SetWindowPos($st.hwnd,[IntPtr]::new(-2),0,0,0,0,$SWP)   # 取消 topmost
    if($st.anchor -ne [IntPtr]::Zero){[void][WxNative]::SetWindowPos($st.hwnd,$st.anchor,0,0,0,0,$SWP)}   # 插回原位置
  } catch { Log ('  [warn] Restore-QqFront 还原 z 序失败：' + $_.Exception.Message) }
}

# QQ 完整轮次历史：7 天留存、2MiB 上限；用 JavaScriptSerializer + UTF8 无 BOM 原子重写，
# 不走 ConvertTo-Json/Set-Content。每条包含逻辑群清单、成功/漏读组和轮次状态。
function Initialize-QqRoundCoverage {
  $wl = @($cfg.groupWhitelist | Where-Object { $_ })
  $rules = if ($cfg.PSObject.Properties.Name -contains 'chatRules') { @($cfg.chatRules) } else { @() }
  $script:QqRoundGroups = @(Get-QqLogicalGroups -Whitelist $wl -Rules $rules)
  $script:QqRoundFound = @{}
}
function Get-QqRoundCoverageDetail {
  $groups = @($script:QqRoundGroups)
  $found = if ($script:QqRoundFound) { $script:QqRoundFound } else { @{} }
  $success = @($groups | Where-Object { $found.ContainsKey([string]$_.key) } | ForEach-Object { [string]$_.key })
  $missed = @($groups | Where-Object { -not $found.ContainsKey([string]$_.key) } | ForEach-Object { [string]$_.key })
  $pct = if ($groups.Count -gt 0) { [int][Math]::Round(100.0 * $success.Count / $groups.Count) } else { 0 }
  return [pscustomobject]@{ groups = @($groups | ForEach-Object { [string]$_.key }); success = $success; missed = $missed; percent = $pct; note = ('QQ覆盖 {0}/{1}（{2}%）' -f $success.Count,$groups.Count,$pct) }
}
function Finish-QqRoundObservation {
  param([ValidateSet('complete','env-skip','failure')][string]$Status)
  if ($script:QqWheelObstructed) { $Status = 'env-skip' }
  $detail = Get-QqRoundCoverageDetail
  # -Peek 是空跑：不把这一轮写进 qq-rounds.jsonl（否则自检的 24h 覆盖率会把调试轮也算进去）。
  if ($Peek) {
    $script:QqCoverageNote = $detail.note
    Log '（-Peek：不写轮次覆盖记录）'
    return $detail
  }
  $missed = if ($Status -eq 'complete') { @($detail.missed) } else { @() }
  [void](Write-QqRoundObservation -Status $Status -Groups @($detail.groups) -Success @($detail.success) -Missed $missed)
  $script:QqCoverageNote = $detail.note
  if ($Status -eq 'complete') {
    Log ('  ' + $detail.note)
    if ($detail.missed.Count -gt 0) { Log ('  本轮未覆盖逻辑群：' + ((Get-QqMissingLogicalGroups -Groups @($script:QqRoundGroups) -Found $script:QqRoundFound | ForEach-Object { Format-QqLogicalGroup $_ }) -join '、')) }
  }
  return $detail
}
function Write-QqRoundObservation {
  param([string]$Status, [string[]]$Groups = @(), [string[]]$Success = @(), [string[]]$Missed = @(), [string]$Path = '')
  try {
    if (-not $Path) { $Path = Join-Path $stateDir 'qq-rounds.jsonl' }
    $mutex = New-Object System.Threading.Mutex($false, 'Local\QqRoundHistory')
    $locked = $false
    try {
      try { $locked = $mutex.WaitOne(5000) } catch [System.Threading.AbandonedMutexException] { $locked = $true }
      if (-not $locked) { throw 'QQ 轮次历史锁忙' }
      Add-Type -AssemblyName System.Web.Extensions -ErrorAction SilentlyContinue
      $serializer = New-Object System.Web.Script.Serialization.JavaScriptSerializer
      $now = Get-Date
      $kept = @()
      if (Test-Path -LiteralPath $Path) {
        foreach ($line in [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8)) {
          if ([string]::IsNullOrWhiteSpace($line)) { continue }
          try {
            $old = $serializer.DeserializeObject($line)
            $at = [datetime]::MinValue
            if ([datetime]::TryParse([string]$old.at, [ref]$at) -and $at -ge $now.AddDays(-7)) { $kept += $line }
          } catch { }
        }
      }
      $row = [ordered]@{
        schema = 1; at = $now.ToString('o'); status = $Status
        groups = [string[]]@($Groups); success = [string[]]@($Success); missed = [string[]]@($Missed)
      }
      $kept += $serializer.Serialize($row)
      $maxBytes = 2MB
      while ($kept.Count -gt 1 -and [System.Text.Encoding]::UTF8.GetByteCount(($kept -join "`n") + "`n") -gt $maxBytes) {
        $kept = @($kept | Select-Object -Skip 1)
      }
      $dir = Split-Path -Parent $Path
      if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
      $tmp = $Path + '.tmp-' + [guid]::NewGuid().ToString('N')
      [System.IO.File]::WriteAllText($tmp, (($kept -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
      if (Test-Path -LiteralPath $Path) {
        $bak = $Path + '.bak'
        try { [System.IO.File]::Replace($tmp, $Path, $bak) } catch { [System.IO.File]::Delete($Path); [System.IO.File]::Move($tmp, $Path) }
        if (Test-Path -LiteralPath $bak) { Remove-Item -LiteralPath $bak -Force -ErrorAction SilentlyContinue }
      } else { [System.IO.File]::Move($tmp, $Path) }
      return $true
    } finally {
      if ($locked) { $mutex.ReleaseMutex() }
      $mutex.Dispose()
    }
  } catch {
    try { Log ('  [覆盖统计] 轮次历史写入失败：' + $_.Exception.Message) } catch { }
    return $false
  }
}

# R1（2026-10-27 用户要求）：采集器必须知道**命令执行时间** ——
#   聊天区里的时间分隔行是 "昨天19:22 / 今天9:05 / 星期五23:38" 这种**相对时间**，
#   必须用"本轮执行时间"当基准才能解析成绝对时间（拿 Get-Date 当"现在"去算，
#   在跨零点/长时间运行时会算错一天）。每轮开始时由 Invoke-QqPass 设一次，整轮不变。
function Get-PassNow {
  if ($script:PassNow) { return $script:PassNow }
  return (Get-Date)
}

# OCR 认错字 → 白名单用"滑窗 + 编辑距离"匹配
function Get-Levenshtein([string]$a, [string]$b) {
  $n = $a.Length; $m = $b.Length
  if ($n -eq 0) { return $m }
  if ($m -eq 0) { return $n }
  $prev = New-Object 'int[]' ($m + 1)
  $cur = New-Object 'int[]' ($m + 1)
  for ($j = 0; $j -le $m; $j++) { $prev[$j] = $j }
  for ($i = 1; $i -le $n; $i++) {
    $cur[0] = $i
    for ($j = 1; $j -le $m; $j++) {
      $cost = 0
      if ($a[$i - 1] -ne $b[$j - 1]) { $cost = 1 }
      $cur[$j] = [Math]::Min($prev[$j] + 1, [Math]::Min($cur[$j - 1] + 1, $prev[$j - 1] + $cost))
    }
    $tmp = $prev; $prev = $cur; $cur = $tmp
  }
  return $prev[$m]
}
# 2026-10-26：白名单匹配统一走 wxlib 的 Test-ChatNameMatch（包含 / 数字前缀 / 开头文字容错 / 滑窗距离）。
# 白名单现在同时支持"短关键词"（示例群F/示例部门/某学校/示例群B/示例群I/<示例群号>）和完整群名。
function Test-QqMatch([string]$name, [string]$pattern) {
  $a = Norm $name; $b = Norm $pattern
  if ($a.Length -lt 2 -or $b.Length -lt 2) { return $false }
  if ($a -eq $b) { return $true }
  # 完整群名确认保持严格：允许 QQ OCR 的 1–4 位数字前缀，但去掉后必须全文相等。
  if ($b.Length -ge 5 -and $a -match '^[0-9]{1,4}.+$' -and ($a -replace '^[0-9]{1,4}', '') -ieq $b) { return $true }
  # 短关键词仅作兼容性匹配；完整群名不走包含/编辑距离，避免跨群归属。
  if ($b.Length -le 4 -and $a.StartsWith($b, [StringComparison]::OrdinalIgnoreCase)) { return $true }
  # 2026-11-17（用户要求）：QQ 的 OCR 会把标点读成汉字 —— 实测列表里
  #   `某学校-智能体开发比赛` 被读成 `某学校一智能体开发比赛`（连字符→「一」），
  #   白名单全名做"全文相等"就永远对不上，于是这个群明明点开了、却一直不算读到。
  #   所以 ≥5 字的群名允许"包含"匹配：这类名字足够长，误配风险很小；
  #   短词（示例群F/示例部门/示例群B 等 ≤4 字）仍然只走开头匹配，避免"某学校"吃掉"示例学校新闻"。
  if ($b.Length -ge 5 -and $a.Contains($b)) { return $true }
  return $false
}
# 粗筛（只用来挑"值得点开看看"的行；真正的白名单判定一律用点开后的聊天头部）
# 短词也能粗筛：包含优先，其次开头 min(6, 长度) 个字编辑距离≤1（"示例部门" ← "示例部门"）。
function Test-QqPrefix([string]$name, [string]$pattern) {
  $a = Norm $name; $b = Norm $pattern
  if ([string]::IsNullOrWhiteSpace($b) -or $a.Length -lt 2) { return $false }
  if ($a.Contains($b)) { return $true }
  $pn = [Math]::Min(6, $b.Length)
  $nn = [Math]::Min($pn, $a.Length)
  if ($nn -ge 2 -and (Get-Levenshtein $a.Substring(0, $nn) $b.Substring(0, $pn)) -le 1) { return $true }
  return $false
}

# 行距 + 首行位置 自动校准（2026-10-26）
# 为什么需要：config 里的 rowHeight=57 / firstRowY=120 是按 1079x720 标定的；用户把 QQ 窗口
# 拉大/改缩放后，抓图仍是 969x720，但列表实际行距会变（实测拉高窗口后行距≈77，用 57 去套
# 会把名字归错行 → 白名单群"看不见" → 整轮只认到 5 行、示例群B/示例群I漏采）。
# 做法：按 config 的比例（120/57 ≈ 2.1）同步缩放首行位置，扫描一组候选行距，
#       用"行名命中白名单最多"自证，取分最高者。
function Get-QqGridAuto {
  param(
    [Parameter(Mandatory = $true)]$Ctx,
    [Parameter(Mandatory = $true)]$Rows,
    [string[]]$Whitelist = @(),
    [int]$MaxRows = 12
  )
  $best = $null; $bestScore = -1; $bestChars = -1; $bestDev = [double]::MaxValue
  # 2026-10-26 链路适配：行距/首行**按抓图分辨率自动缩放**，让同一套配置在
  #   968x720（Maa 默认缩放）和 1267x942（ScreenshotUseRawSize 原始分辨率）下都能对齐。
  #   依据：抓图高度 H 变化时，会话行高与首行位置按 H/720 等比变化
  #   （实测 720 高时行距 57、首行名字 y≈103；942 高时行距≈79、首行名字 y≈134，
  #    79/57=1.386、134/103=1.301，与 942/720=1.308 基本一致）。
  #   候选 = 基准行距 57*(H/720) 附近 ±14px 细扫 + 旧固定表（兼容老分辨率）。
  #   同分时优先"最接近基准行距"，避免选到半行距（38 那种能凑出同样命中数但整体错半行）。
  $sf = [double]$Ctx.captureH / 720.0
  if ($sf -le 0) { $sf = 1.0 }
  # 2026-10-26 链路适配（关键）：**先找出真正的"群名行"，再量行距**，不要盲扫候选表。
  #   实测原始分辨率(1267x942)下同一 x 带里的 OCR 行是这样排的：
  #     y=156 h=18 '示例部门一示例群C'   ← 群名行（字号大）
  #     y=185 h=14 '部长黄新新：…'      ← 预览行（字号小，紧跟群名）
  #     y=237 h=17 '某学校新司_示例群D'  ← 下一个群名行
  #     y=265 h=14 '仰新闻栏目导…'      ← 预览行
  #   即"行内间隔≈30、行间间隔≈80"。所以按"间隔 ≥ 40*缩放"贪心取点，得到的就是群名行序列。
  #   之前不区分这个、直接扫候选表，会选出 46px 这种"半行距"，网格整体错位半行
  #   → 点"示例部门示例机构"却打开"示例学校新闻"（实测）。
  $nameYs = @()
  try {
    $sx1 = [double]$Ctx.captureW * 0.08
    $sx2 = [double]$Ctx.captureW * 0.40
    $band = @($Rows | Where-Object { $_.x -ge $sx1 -and $_.x -le $sx2 -and $_.y -gt ([double]$Ctx.captureH * 0.08) } | Sort-Object y)
    $minGap = 40.0 * $sf
    $lastY = -1e9
    foreach ($r in $band) {
      if (([double]$r.y - $lastY) -ge $minGap) { $nameYs += [int]$r.y; $lastY = [double]$r.y }
    }
  } catch { }
  $measPitch = 0.0
  if ($nameYs.Count -ge 3) {
    $gaps = @()
    for ($i = 1; $i -lt $nameYs.Count; $i++) { $gaps += ($nameYs[$i] - $nameYs[$i - 1]) }
    $sorted = @($gaps | Sort-Object)
    $measPitch = [double]$sorted[[int][math]::Floor($sorted.Count / 2)]
  }
  $p0 = if ($measPitch -ge 24) { [int][math]::Round($measPitch) } else { [int][math]::Round(57.0 * $sf) }
  # 2026-11-19：**实测行距很稳时，就只信它**。
  #   起因：真实行距 ~80px，但"命中数"打分总把 65/69px 选出来（错的行距靠同一行重复命中刷分），
  #   网格越往下越漂 → 点到预览行 → CHAT_RENDER_EMPTY → 整屏候选被放弃，覆盖掉到 1/8。
  #   判据：群名行间隔 ≥4 个、且其中 ≥70% 与中位数的差 ≤8px（这时行距是可信的）。
  $pitchStable = $false
  if ($nameYs.Count -ge 5 -and $measPitch -ge 24) {
    $gaps2 = @()
    for ($gi = 1; $gi -lt $nameYs.Count; $gi++) { $gaps2 += ($nameYs[$gi] - $nameYs[$gi - 1]) }
    if ($gaps2.Count -ge 4) {
      $near = @($gaps2 | Where-Object { [Math]::Abs([double]$_ - $measPitch) -le 8 }).Count
      if ($near -ge [Math]::Ceiling($gaps2.Count * 0.7)) { $pitchStable = $true }
    }
  }
  $candPitch = @()
  if ($pitchStable) {
    # 只在实测值 ±3 里挑首行对齐（行距本身不再让"命中数"去决定）
    foreach ($d in @(-3, -2, -1, 0, 1, 2, 3)) { $p = $p0 + $d; if ($p -ge 24) { $candPitch += $p } }
  } else {
    for ($d = -6; $d -le 6; $d++) { $p = $p0 + $d; if ($p -ge 24) { $candPitch += $p } }
    $candPitch += @(38, 42, 46, 50, 54, 57, 61, 65, 69, 73, 77, 81, 86, 92, 98, 104)
  }
  $candPitch = @($candPitch | Sort-Object -Unique)
  $candFirst = @()
  if ($nameYs.Count -gt 0) {
    foreach ($d in @(0, -6, 6, -12, 12)) { $f = $nameYs[0] + $d; if ($f -ge 20) { $candFirst += $f } }
  }
  if ($candFirst.Count -eq 0) { foreach ($p in $candPitch) { $candFirst += [int][math]::Round($p * (120.0 / 57.0)) } }
  foreach ($p in $candPitch) {
    foreach ($first in $candFirst) {
      if ($first -lt 20) { continue }
      $rr = Get-QqSessionRows -Ctx $Ctx -Rows $Rows -MaxRows $MaxRows -RowHeightOverride $p -FirstRowYOverride $first
      $score = 0; $chars = 0; $hitGroups = @{}
      foreach ($r in $rr) {
        $chars += ([string]$r.name).Length
        foreach ($g in $Whitelist) { if (Test-QqPrefix -name $r.name -pattern $g) { $hitGroups[$g] = $true; break } }
      }
      # 2026-11-19：改成"命中的**不同群**数"，不是"命中的行数"。
      #   原来行距偏小时，同一行的 OCR 文本会被塞进多个网格格位 → 同一个群被数好几次，
      #   于是**错的行距反而得分更高**（实测真实行距 ≈80px，却总选出 65/69px），
      #   网格越往下越漂、点到预览行，最终触发 CHAT_RENDER_EMPTY 把整屏候选全放弃。
      $score = $hitGroups.Count
      $dev = [Math]::Abs($p - $p0)
      if ($score -gt $bestScore -or
        ($score -eq $bestScore -and $dev -lt $bestDev) -or
        ($score -eq $bestScore -and $dev -eq $bestDev -and $chars -gt $bestChars)) {
        $bestScore = $score; $bestChars = $chars; $bestDev = $dev
        $best = [pscustomobject]@{ rows = $rr; pitch = $p; first = $first }
      }
    }
  }
  if (-not $best) { $best = [pscustomobject]@{ rows = @(); pitch = 57; first = 120 } }

  # 2026-10-27 加固：自动量出来的行距**离配置基准太远**时，信配置、不信自动。
  # 实测事故（10-26）：窗口 1152x852、抓图 1440x1065，配置比例算出的行距是
  #   57*(1065/720)=84px（同屏量到的群名行间隔 79~84，与之一致），
  #   但自动量成了 61px —— 网格每行少算 20 多 px，第 5、6 行起点击位置就落到隔壁行，
  #   运气不好点开的是别的会话（或者点空），于是 示例群B 这类靠下的群**记录正文几乎全空**
  #   （10-26 那 13 条记录里 10 条只有群名、没有内容）。
  # 判据保守：只有"自动值偏离基准 >25%"才否决，正常波动（不同 DPI/窗口大小）不受影响。
  $baseCfgPitch = 0.0
  try {
    $rowH = [double]$(if ($Ctx.cfg.rowHeight) { $Ctx.cfg.rowHeight } else { 57 })
    $baseCfgPitch = $rowH * ([double]$Ctx.captureH / 720.0)
  } catch { }
  $pitchRejected = $false
  # 注意：实测行距已判定为稳定时（$pitchStable），不再用"配置基准"去否决它——
  #   真实行距随窗口大小/缩放变，配置里的 57 只是 720 高时的标定值，不该压过本屏实测。
  if ($baseCfgPitch -ge 24 -and $best.pitch -gt 0 -and -not $pitchStable) {
    $off = [Math]::Abs([double]$best.pitch - $baseCfgPitch) / $baseCfgPitch
    # 阈值 15%（原 25% 太松：实测抓图高 1024 时基准是 81px，自动量的 61px 偏差 24.7%，
    #   正好卡在 25% 门槛下面逃过否决，而实际群名行间隔就是 79~81 —— 基准是对的）。
    if ($off -gt 0.15) {
      # 只换行距，**首行仍用自动量出来的那个**（列表可能被滚到半行位置，
      #   配置里的 firstRowY 只在"列表在顶部"时才对；上一版把它一起换掉，
      #   结果网格整体落到「预览行」上，示例群B 直接找不到）。
      $newPitch = [int][Math]::Round($baseCfgPitch)
      # 首行候选：左栏**每一行 OCR**都试一遍（不只是自动量出来的 nameYs ——
      #   nameYs 本身就可能因为贪心选点而落在预览行上，这正是 61px 那次错的来源）。
      $altFirst = @()
      try {
        $bx1 = [double]$Ctx.captureW * 0.02
        $bx2 = [double]$Ctx.captureW * 0.42
        $by0 = [double]$Ctx.captureH * 0.08
        $altFirst = @($Rows | Where-Object { $_.x -ge $bx1 -and $_.x -le $bx2 -and $_.y -ge $by0 } | Sort-Object y | ForEach-Object { [int]$_.y } | Select-Object -Unique)
      } catch { Log ('  [warn] 行距自适应备用区域计算失败：' + $_.Exception.Message) }
      if ($altFirst.Count -eq 0) { $altFirst = @($nameYs) }
      if ($altFirst.Count -eq 0) { $altFirst = @([int]$best.first) }
      $better = $null; $betterScore = -1
      foreach ($f0 in $altFirst) {
        if ($f0 -lt 20) { continue }
        $rr = Get-QqSessionRows -Ctx $Ctx -Rows $Rows -MaxRows $MaxRows -RowHeightOverride $newPitch -FirstRowYOverride $f0
        $scHit = @{}
        foreach ($r in $rr) {
          foreach ($g in $Whitelist) { if (Test-QqPrefix -name $r.name -pattern $g) { $scHit[$g] = $true; break } }
        }
        $sc = $scHit.Count   # 同上：只数"不同的群"，避免同一个群被重复计数
        if ($sc -gt $betterScore) { $betterScore = $sc; $better = [pscustomobject]@{ rows = $rr; pitch = $newPitch; first = [int]$f0 } }
      }
      # 只有"不比自动结果差"就采纳（2026-10-27 再修：原来要求"严格更好"，
      #   实测两边命中数都是 4 时反而保留了错的 61px —— 61 相对实测行距 80 差 19px/行，
      #   第 2 行就把 示例群B 跳过去了：示例群B 实际在 y=214，而 61 网格排的是 178/239/300…）。
      if ($better -and $betterScore -ge $bestScore) {
        $best = $better; $bestScore = $betterScore; $pitchRejected = $true
      }
    }
  }
  return [pscustomobject]@{ rows = $best.rows; pitch = $best.pitch; first = $best.first; offset = [int][math]::Round($best.pitch / 2); score = $bestScore; rejected = $pitchRejected; basePitch = [int][Math]::Round($baseCfgPitch) }
}

Add-Type -AssemblyName System.Drawing

function Get-QqWindowRows {
  <# 2026-12-03：QQ 专用窗口枚举（不过滤尺寸）。
     ListTopWindows 会丢掉 w<200/h<150 的窗口，而 QQ 最小化后主面板正好是 159x27
     → 旧逻辑既找不到它、也不会去还原（12-02 13:09 那轮就是这么白跑的）。
     这里用 ListQqWindows，并用 WS_MINIMIZE(0x20000000) 区分"真·最小化主面板"
     和 QQ 的诱饵/辅助窗口（800x600、699x614、46x38…）。 #>
  $procs = @(Get-Process -Name $cfg.processName -ErrorAction SilentlyContinue)
  if ($procs.Count -eq 0) { return @() }
  $pids = @($procs | ForEach-Object { [UInt32]$_.Id })
  $out = @()
  foreach ($line in [WxNative]::ListQqWindows($pids)) {
    $p = $line -split '\|'
    if ($p.Count -lt 10) { continue }
    if ($p[7] -ne $cfg.windowClass) { continue }
    if ($p[8] -ne $cfg.windowTitle) { continue }
    $w = [int]$p[5]; $h = [int]$p[6]
    $style = 0L
    try { $style = [Convert]::ToInt64(($p[9] -replace '^0x', ''), 16) } catch { }
    $min = ($p[2] -eq 'True') -or (($style -band 0x20000000) -ne 0)
    # 诱饵尺寸按 DPI 归一化后再比对：125% 下 800x600 的诱饵实际是 1000x750，
    # 直接用物理像素比会漏掉（2026-12-03 实测）。
    $dpi = 0
    try { $dpi = [WxNative]::GetDpiForWindow([IntPtr][int64]$p[0]) } catch { }
    $f = if ($dpi -gt 0) { $dpi / 96.0 } else { 1.0 }
    $nw = [int][math]::Round($w / $f); $nh = [int][math]::Round($h / $f)
    $knownDecoy = (($nw -eq 800 -and $nh -eq 600) -or ($nw -eq 699 -and $nh -eq 614) -or ($nw -eq 640 -and $nh -eq 424))
    $tinyHelper = (($w -lt 100 -or $h -lt 100) -and -not $min)
    $out += [pscustomobject]@{
      hwnd = [IntPtr][int64]$p[0]; vis = ($p[1] -eq 'True'); min = $min
      w = $w; h = $h; decoy = ($knownDecoy -or $tinyHelper)
    }
  }
  return @($out)
}

function Find-QqMainWindow {
  # 只按"可见 + 最大"选不够可靠（有诱饵窗口）→ Maa 模式会用截图验证。
  # 2026-12-03：改用 Get-QqWindowRows（不过滤尺寸），最小化的主面板也要能认出来。
  $cands = @(Get-QqWindowRows | Where-Object { $_.vis -and -not $_.decoy })
  if ($cands.Count -eq 0) { return $null }
  $minCands = @($cands | Where-Object { $_.min })
  if ($minCands.Count -gt 0) { return ($minCands | Sort-Object { $_.w * $_.h } -Descending | Select-Object -First 1) }
  return ($cands | Sort-Object { $_.w * $_.h } -Descending | Select-Object -First 1)
}

function Find-QqTrayMainWindow {
  # 2026-12-02：QQ 主面板收进托盘时窗口**还在**，只是 IsWindowVisible=False
  #   （实测日志："匹配类名/标题的窗口：可见 0 个、隐藏 2 个"）。
  # 2026-12-03：改走 Get-QqWindowRows（不过滤尺寸 + 过滤诱饵），
  #   否则 159x27 的隐藏主面板会被 ListTopWindows 的 w<200 过滤掉，只剩 800x600 诱饵。
  $cands = @(Get-QqWindowRows | Where-Object { -not $_.vis -and -not $_.decoy })
  if ($cands.Count -eq 0) { return $null }
  $minCands = @($cands | Where-Object { $_.min })
  if ($minCands.Count -gt 0) { return ($minCands | Sort-Object { $_.w * $_.h } -Descending | Select-Object -First 1) }
  return ($cands | Sort-Object { $_.w * $_.h } -Descending | Select-Object -First 1)
}

function Invoke-QqSummonFromTray {
  <# 主面板在托盘里时把它唤出来。返回 $true = 现在有可采集的主窗口了。
     ⚠️ 只"显示已经存在的窗口"，不启动 QQ、不点托盘图标：QQ 根本没运行时这里什么都不做，
     仍然走原来的环境跳过分支 —— 不假装成功。 #>
  param([switch]$Quiet)
  $vis = Find-QqMainWindow
  if ($vis) {
    # ⚠️ 最小化的窗口 IsWindowVisible 仍是 True，但 Maa 抓不到、屏幕模式也要先还原。
    #   2026-12-02 13:09 那轮就是这样白跑的；2026-12-03 又发现最小化时窗口只有 159x27，
    #   会被 ListTopWindows 的 w<200 过滤掉 —— 所以 Find 已改走 ListQqWindows。
    $tiny = ($null -ne $vis.w -and $null -ne $vis.h -and ([int]$vis.w -lt 300 -or [int]$vis.h -lt 250))
    $isMin = [WxNative]::IsMin($vis.hwnd)
    if ($vis.PSObject.Properties['min']) { $isMin = [bool]$vis.min -or $isMin }
    if ($isMin -or $tiny) {
      if (-not $Quiet) { Log ('QQ 主窗口是最小化/过小状态（hwnd={0} {1}x{2}）→ 还原' -f $vis.hwnd, $vis.w, $vis.h) }
      try { [void][WxNative]::ShowWindow($vis.hwnd, 9) } catch { }   # SW_RESTORE
      Start-Sleep -Milliseconds 900
      $now = Find-QqMainWindow
      $ok = ($now -and -not [WxNative]::IsMin($now.hwnd) -and [int]$now.w -ge 300 -and [int]$now.h -ge 250)
      if ($ok) { return $true }
      if (-not $Quiet) { Log ('  ⚠️ 还原后仍不可采集（hwnd={0} {1}x{2}）' -f $(if ($now) { $now.hwnd } else { 'null' }), $(if ($now) { $now.w } else { 0 }), $(if ($now) { $now.h } else { 0 })) }
      return $false
    }
    return $true
  }
  $enabled = $true
  if ($cfg -and $cfg.PSObject.Properties['summonFromTray']) { $enabled = [bool]$cfg.summonFromTray }
  if (-not $enabled) { return $false }
  $tray = Find-QqTrayMainWindow
  if (-not $tray) { return $false }
  if (-not $Quiet) { Log ('QQ 主面板在托盘里（hwnd={0} {1}x{2}）→ 尝试唤出' -f $tray.hwnd, $tray.w, $tray.h) }
  try { [void][WxNative]::ShowWindow($tray.hwnd, 9) } catch { }   # SW_RESTORE
  Start-Sleep -Milliseconds 900
  $now = Find-QqMainWindow
  $ok = ($now -and -not [WxNative]::IsMin($now.hwnd) -and [int]$now.w -ge 300 -and [int]$now.h -ge 250)
  if (-not $ok) {
    try { [void][WxNative]::ShowWindow($tray.hwnd, 5) } catch { }  # SW_SHOW
    Start-Sleep -Milliseconds 900
    $now = Find-QqMainWindow
    $ok = ($now -and -not [WxNative]::IsMin($now.hwnd) -and [int]$now.w -ge 300 -and [int]$now.h -ge 250)
  }
  if ($ok) {
    if (-not $Quiet) { Log '  已把 QQ 主面板从托盘唤出' }
    # 刚显出来的窗口要有时间完成一次绘制，否则紧接着的截图/OCR 可能拿到空白
    Start-Sleep -Milliseconds 600
    return $true
  }
  if (-not $Quiet) { Log ('  ⚠️ 唤出失败：窗口存在但仍不可见/过小（hwnd={0} {1}x{2}）' -f $tray.hwnd, $tray.w, $tray.h) }
  return $false
}

function Get-ScreenRows([int]$Left, [int]$Top, [int]$W, [int]$H, [string]$Tag) {
  $bmp = New-Object System.Drawing.Bitmap($W, $H)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen($Left, $Top, 0, 0, (New-Object System.Drawing.Size($W, $H)))
  $g.Dispose()
  $shot = Join-Path $shotDir ("qq-" + $Tag + ".png")
  $bmp.Save($shot, [System.Drawing.Imaging.ImageFormat]::Png)
  $bmp.Dispose()
  $up = if ($cfg.PSObject.Properties['ocrUpscale']) { [double]$cfg.ocrUpscale } else { 2.0 }
  return [pscustomobject]@{ shot = $shot; rows = (Invoke-WxOcr -Path $shot -Scale $cfg.scale -Upscale $up) }
}

function Get-StateMap([string]$file) {
  $st = @{}
  if (Test-Path -LiteralPath $file) {
    try {
      $s = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json
      foreach ($p in $s.PSObject.Properties) { $st[$p.Name] = $p.Value }
    } catch { $st = @{} }
  }
  return $st
}
function Save-StateMap($map, [string]$file) {
  $obj = [ordered]@{}
  foreach ($k in $map.Keys) { $obj[$k] = $map[$k] }
  ($obj | ConvertTo-Json -Depth 4) | Set-Content -LiteralPath $file -Encoding UTF8
}
function Write-Record($rec, [string]$tag) {
  $file = Join-Path $spoolDir ('messages-{0}.jsonl' -f (Get-Date -Format 'yyyyMMdd'))
  # 2026-11-23：**空正文一律不写**。空正文也能过下游 chars>=4 的闸（chars 其实是换行数），
  #   然后被本地预筛当"非候选"丢掉 —— 等于消息静默丢失（实测 2026-10-25 起 214 条这样没了）。
  #   宁可这一轮少一条，也要在日志里留下证据，方便立刻发现合并又坏了。
  $bodyChk = [string]($rec['text'])
  $nlChk = $bodyChk.IndexOf("`n")
  if ($nlChk -ge 0) { $bodyChk = $bodyChk.Substring($nlChk + 1) }
  if ([string]::IsNullOrWhiteSpace($bodyChk)) {
    Log ("  ⚠️ 拒绝写空正文记录：" + [string]($rec['chat']) + "（正文 0 字）")
    return $false
  }
  # 同 采集器.ps1：Add-Content -Encoding UTF8 新建文件会带 BOM → 插件首行 JSON.parse 失败 → 丢记录。
  $line = ($rec | ConvertTo-Json -Depth 8 -Compress)
  [System.IO.File]::AppendAllText($file, $line + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
  return $true
}

function Write-QqAbortRecords([switch]$Peek) {
  # 2026-11-24：本轮被"环境跳过 / 崩溃"提前打断时，把**已经确认**的记录照常落盘。
  #   以前写出动作只在 Invoke-QqMaaPass 末尾，异常一抛就全丢 —— 实测 11-24 16:12 那轮读了
  #   示例群B 3245 字、示例学校新闻 3852 字、示例群I 2721 字…最后因为一次"滚轮点被遮挡"整轮作废，
  #   spool 里一条没写（要重新采一轮才能补回来，而 QQ 常常又收进托盘了）。
  #   记录在读取时就已验证过身份（头部白名单）与正文，所以中途打断也不影响它们的正确性。
  #   ⚠️ 2026-11-28 修正：**主要来源是 $script:QqPendingRecords**。
  #   采集循环里读到的记录都先攒在那个变量里（嵌套函数不能直接 append 外层数组），
  #   要到最后（Invoke-QqMaaPass 末尾）才折进 $records。所以只刷 $script:QqAbortRecs 是空的
  #   —— 实测 11-28 23:08 那轮读了 示例群B 3316 字、示例群I 648 字、示例部门 466 字，
  #   被打断时一条没写（日志里连"照常写出"都没有）。两边都要收。
  $recs = @(@($script:QqAbortRecs) + @($script:QqPendingRecords) | Where-Object { $null -ne $_ })
  $st = $script:QqAbortState
  $script:QqAbortRecs = $null
  $script:QqPendingRecords = @()
  $script:QqAbortState = $null
  if ($recs.Count -eq 0) { return 0 }
  if ($Peek) { Log ("（-Peek：本轮提前中止；本来会写 {0} 条）" -f $recs.Count); return 0 }
  $n = 0
  foreach ($r in $recs) {
    try { if (Write-Record $r) { $n++ } } catch { Log ('  写记录失败：' + $_.Exception.Message) }
  }
  if ($st -and $st.Count -gt 0) {
    try {
      $map = Get-StateMap $stateFile
      foreach ($k in $st.Keys) { $map[$k] = $st[$k] }
      Save-StateMap $map $stateFile
    } catch { Log ('  保存去重状态失败：' + $_.Exception.Message) }
  }
  Log ("本轮虽提前中止，但已确认的内容照常写出 {0} 条（不丢）" -f $n)
  return $n
}

# ============ MaaFramework 后台模式 ============
function Invoke-QqMaaPass {
  $script:MaaFailed = $true
  $script:QqWheelObstructed = $false
  # 2026-12-28：聊天正文 OCR 放大倍数（列表不放大，避免整轮变慢）
  $script:QqChatUpscale = if ($cfg.PSObject.Properties['ocrUpscale']) { [double]$cfg.ocrUpscale } else { 2.0 }
  if (-not (Test-Path -LiteralPath (Join-Path $maaDir 'qqread.ps1'))) {
    Log ("跳过：找不到 Maa 封装（" + $maaDir + "）"); return 0
  }
  . (Join-Path $maaDir 'maacap.ps1')
  . (Join-Path $maaDir 'qqwin.ps1')
  . (Join-Path $maaDir 'qqread.ps1')

  # 2026-12-28：点开会话 / 读当前会话前，先把聊天滚到最底部。
  #   新锚点存的是"最新边界"；如果聊天停在历史中间，锚点在下方、往上翻永远碰不到 → 白翻 40 屏。
  function Move-QqChatToBottom {
    param([int]$Notches = 40, [int]$SettleMs = 300)
    try {
      if (-not (Test-QqWheelAllowedWithFront -Area 'chat')) { return $false }
      [void](Invoke-QqChatWheel -Ctx $ctx -Notches $Notches -SettleMs $SettleMs)
      Start-Sleep -Milliseconds 250
      return $true
    } catch {
      Log ('  [warn] 滚到聊天底部失败：' + $_.Exception.Message)
      return $false
    } finally {
      try { Restore-QqFront } catch { }
    }
  }

  $ctx = $null
  # ⚠️ 2026-10-15 深夜修（外部复测 2136 版抓的）：Start-QqRead 在 Maa 加载失败（如缺 VC++ 运行库）时
  #   会抛 DllNotFoundException，而它原来在 try 之外 → 异常穿透到脚本顶层 → 退出码 1、不写运行状态、
  #   自检报绿灯（最坏失败模式）。现在任何初始化异常都按"Maa 不可用"处理 → 走回退屏幕模式。
  try {
    $ctx = Start-QqRead -Config $cfg -ProbeDir $maaDir
  } catch {
    Log ('Maa 初始化异常（如缺 VC++ 运行库？），回退屏幕模式：' + $_.Exception.Message)
    Log '  ⚠️ 注意：屏幕模式（openChatOnly=true）只读"当前打开的会话"，不是全量轮读；想后台全量采集请先解决 Maa（最常见是装 VC++ 运行库）'
    $script:MaaInitUnavailable = $true
    return 0
  }
  if (-not $ctx.ok) {
    Log ('Maa 不可用：' + $ctx.reason)
    Log '  ⚠️ 注意：屏幕模式（openChatOnly=true）只读"当前打开的会话"，不是全量轮读；想后台全量采集请先解决 Maa'
    $script:MaaInitUnavailable = $true
    return 0
  }
  $script:MaaFailed = $false
  try {
    $W = $ctx.captureW; $H = $ctx.captureH
    Log ("Maa 后台模式：窗口 {0}｜抓图 {1}x{2}｜输入法 {3}" -f $ctx.win.hwndHex, $W, $H, $ctx.inputMethod)

    # ---------- 可选：把 QQ 挪出屏幕再采集（"眼不见为净"，最后一定还原）----------
    # 为什么：Maa 用的是 Windows.Graphics.Capture 的 CreateForWindow ——
    #   **最小化的窗口抓不到**（实测 CreateForCaptureItem failed ret=-2147024809，画面全黑）；
    #   但只要窗口"处于显示状态"，即使**完全在屏幕之外**也能抓到
    #   （2026-10-15 实测：挪到 x=2760 后 Maa 截图 1008x720 全黑=0%，内容正常）。
    # 所以想"看不见 QQ"又不放弃采集，就用"挪出屏幕"，而不是最小化。
    # ⚠️ 默认关闭（qqOffscreen.enabled）—— 它会移动你的窗口；开启后每次采集都会挪+还原。
    $offCfg = if ($cfg.PSObject.Properties.Name -contains 'qqOffscreen') { $cfg.qqOffscreen } else { $null }
    $offSaved = $null
    if ($offCfg -and [bool]$offCfg.enabled) {
      $scr = 1920
      try {
        $vm = Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue | Where-Object { $_.CurrentHorizontalResolution } | Select-Object -First 1
        if ($vm -and $vm.CurrentHorizontalResolution) { $scr = [int]$vm.CurrentHorizontalResolution }
      } catch { Log ('  [warn] 屏幕宽度探测失败，用默认 1920：' + $_.Exception.Message) }
      $offSaved = Move-QqOffscreen -Hwnd $ctx.win.hwnd -ScreenWidth $scr
      if ($offSaved) {
        Save-QqMoveState -Saved $offSaved
        Log ("  已把 QQ 挪出屏幕（x={0}）→ 采集完会还原到 ({1},{2})" -f $offSaved.offX, $offSaved.left, $offSaved.top)
        Start-Sleep -Milliseconds 800
      } else {
        Log '  （qqOffscreen 已开启，但窗口本就不可见/最小化 → 跳过挪动）'
      }
    }

    # 按群规则：某群"只采带这些关键词的"（QQ 默认 all = 全部消息）
    $chatRules = $null
    if ($cfg.PSObject.Properties.Name -contains 'chatRules') { $chatRules = $cfg.chatRules }

    # ② 先把会话列表滚回**顶部**再读：列表停在中间位置时，网格行和实际行对不齐
    #    （实测：滚到中间后行名会归错行 → 白名单匹配从 4~5 个掉到 2 个，后面全乱）。
    #    这里用真实滚轮向上滚足量（滚轮对 QQ 有效，Maa 的 PostScroll 无效）。
    $wl = @($cfg.groupWhitelist | Where-Object { $_ })
    $coverageGroups = @(Get-QqLogicalGroups -Whitelist $wl -Rules @($chatRules))
    $coverageKeys = @($coverageGroups | ForEach-Object { [string]$_.key })
    $script:QqCoverageNote = ''
    Initialize-QqRoundCoverage

    # 预检（2026-10-26）：**滚到顶部之前**先抓一张图，看有没有「返回/群助手」标记。
    # 为什么必须提前：实测滚轮会把「群助手」浮层滚掉 —— 滚完再检测就永远读不到那一行，
    # 日志永远是"没读到返回"，于是既不自动退回，还会把群助手里的会话当成白名单群采下来
    # （实测误采了 "2026某学校二手跳蚤市场"）。
    $preBackRow = $null; $preAsstRow = $null
    $preW = 0.0; $preH = 0.0
    try {
      # 预检（2026-10-26 后台无感改造）：**优先用 Maa 抓图**，因为它不抢焦点、不需要窗口在前台。
      #   之前用屏幕截图是因为 968x720 的抓图里读不到「〈 返回」那一行（OCR 从昵称直接跳到
      #   第一条会话，y=20~130 整段被跳过）。现在抓图是原始分辨率（1267x942），顶部那行能读到了，
      #   所以默认走抓图；只有抓图完全没看到任何返回/群助手线索、且窗口恰好已在前台时，
      #   才补一次屏幕截图（不为它去抢焦点）。
      $win = $ctx.win
      $preRows = @(); $preW = 0.0; $preH = 0.0; $preSrc = ''
      try {
        $sPre = Get-QqShot -Ctx $ctx -Path (Join-Path $shotDir 'qq-pre-maa.png')
        $preRows = @($sPre.rows); $preW = [double]$ctx.captureW; $preH = [double]$ctx.captureH; $preSrc = '抓图'
      } catch { Log ('  [warn] 预检截图失败：' + $_.Exception.Message) }
      $scanPre = {
        param($rows, $hgt)
        $bk = $null; $asst = $null
        foreach ($r in ($rows | Sort-Object y)) {
          if ($r.y -gt ($hgt * 0.35)) { continue }
          $tp = ([string]$r.text -replace '\s', '')
          if ($tp -like '*返回*') { $bk = $r; break }
        }
        if (-not $bk) {
          foreach ($r in ($rows | Sort-Object y)) {
            if ($r.y -gt ($hgt * 0.35)) { continue }
            $tp = ([string]$r.text -replace '\s', '')
            if ($tp -like '*群助手*') { $asst = $r; break }
          }
        }
        return @($bk, $asst)
      }
      $hitPre = & $scanPre $preRows $preH
      $preBackRow = $hitPre[0]; $preAsstRow = $hitPre[1]
      # 抓图没线索、且窗口已在前台 → 用屏幕截图再确认一次（不主动抢焦点）
      if (-not $preBackRow -and -not $preAsstRow -and [WxNative]::GetForegroundWindow() -eq $win.hwnd) {
        try {
          $prePass = Get-ScreenRows -Left $win.x -Top $win.y -W $win.w -H $win.h -Tag 'pre'
          $hitPre2 = & $scanPre @($prePass.rows) ([double]$win.h)
          if ($hitPre2[0] -or $hitPre2[1]) {
            $preBackRow = $hitPre2[0]; $preAsstRow = $hitPre2[1]
            $preW = [double]$win.w; $preH = [double]$win.h; $preSrc = '屏幕'
          }
        } catch { }
      }
      if ($preBackRow) { Log ("  预检：滚轮前读到「返回」（{0} y={1}）→ 本轮先退回群聊列表" -f $preSrc, $preBackRow.y) }
      elseif ($preAsstRow) { Log ("  预检：滚轮前见「群助手」标记（{0}）→ 本轮先退回群聊列表" -f $preSrc) }
    } catch { Log ('  预检失败（不影响主流程）：' + $_.Exception.Message) }

    # 真实滚轮是**全局鼠标输入**：它被发给"光标下那个窗口"，本身不抢焦点；
    #   真正的风险是落点被别的窗口盖住 → 滚到别人身上（用户最初报的就是这个）。
    # 2026-11-04：判据从"QQ 是否在前台"改成"滚动点是否归 QQ"（wxlib 的 WxGuardedInput.OnPoint），
    #   于是 QQ 在后台、只要没被遮挡就能滚 —— 既不抢焦点，也不会误滚别的应用。
    #   注意 Maa 的后台滚动对 QQ 无效（2/4/32/64/128/256 实测均"返回 True 但画面不动"），只能走真实滚轮。
    function Test-QqWheelAllowed {
      param([string]$Area = 'list')
      try {
        # Get-Qq*ScreenPoint now tests multiple candidate points with TopAt and only returns
        # a point that is still owned by QQ; Invoke-TargetWindowWheel checks again before input.
        if ($Area -eq 'chat') { [void](Get-QqChatScreenPoint -Ctx $ctx) }
        else { [void](Get-QqListScreenPoint -Ctx $ctx) }
        $script:QqWheelObstructed = $false
        return $true
      } catch {
        if ($_.Exception.Message -match '候选点均被遮挡') { $script:QqWheelObstructed = $true }
        return $false
      }
    }

    # 「被遮 → 临时置顶 → 再试一次」（2026-11-17）。只在第一次失败时置顶，避免反复抖动。
    # 置顶后**不自动还原**：调用方滚完要显式 Restore-QqFront（入口层还有兜底）。
    function Test-QqWheelAllowedWithFront {
      param([string]$Area = 'list')
      if (Test-QqWheelAllowed -Area $Area) { return $true }
      if ($script:QqFrontState) { return [bool](Test-QqWheelAllowed -Area $Area) }
      Log ('  {0} 区滚轮点被遮挡 → 临时把 QQ 提到最前再试（滚完立刻还原）' -f $Area)
      $null = Enter-QqTempFront -Ctx $ctx
      return [bool](Test-QqWheelAllowed -Area $Area)
    }

    function Invoke-QqTopmostToTop {
      param($Ctx, [int]$MaxRounds = 8, [int]$StepNotches = 6)
      $h = $Ctx.win.hwnd
      $wasTop = [WxNative]::IsTopmost($h)
      $pidOwn = [uint32]0; [void][WxNative]::GetWindowThreadProcessId($h,[ref]$pidOwn)
      $anchor = [IntPtr]::Zero; $cur = [WxNative]::ZPrev($h); $guard = 0
      while ($cur -ne [IntPtr]::Zero -and $guard -lt 40) {
        $p2=[uint32]0; [void][WxNative]::GetWindowThreadProcessId($cur,[ref]$p2); $guard++
        if($p2 -ne $pidOwn){$anchor=$cur;break}; $cur=[WxNative]::ZPrev($cur)
      }
      $SWP=0x1 -bor 0x2 -bor 0x10
      try {
        [void][WxNative]::SetWindowPos($h,[IntPtr]::new(-1),0,0,0,0,$SWP); Start-Sleep -Milliseconds 180
        try { [void](Get-QqListScreenPoint -Ctx $Ctx) } catch { return [pscustomobject]@{ok=$false;rounds=0;moved=$false;atTop=$false;reason=$_.Exception.Message} }
        $prevSig=''; $rounds=0; $atTop=$false
        for($i=0;$i -lt $MaxRounds;$i++) {
          $sig=Get-QqListSignature -Ctx $Ctx -Tag ("top-{0}" -f $i) -XFrom ([double]$cfg.sessionXFrom) -XTo ([double]$cfg.sessionXTo)
          if (Get-QqListResetDecision -Previous $prevSig -Current $sig) { $atTop=$true; break }
          if ([string]::IsNullOrWhiteSpace($sig)) { return [pscustomobject]@{ok=$false;rounds=$rounds;moved=($rounds -gt 0);atTop=$false;reason='OCR list signature empty'} }
          $prevSig=$sig
          try { [void](Invoke-QqWheel -Ctx $Ctx -Notches (-$StepNotches) -SettleMs 500); $rounds++ }
          catch { return [pscustomobject]@{ok=$false;rounds=$rounds;moved=($rounds -gt 0);atTop=$false;reason=$_.Exception.Message} }
        }
        if(-not $atTop){
          $finalSig=Get-QqListSignature -Ctx $Ctx -Tag 'top-final' -XFrom ([double]$cfg.sessionXFrom) -XTo ([double]$cfg.sessionXTo)
          $atTop=Get-QqListResetDecision -Previous $prevSig -Current $finalSig
        }
        return [pscustomobject]@{ok=$atTop;rounds=$rounds;moved=($rounds -gt 0);atTop=$atTop;reason=$(if($atTop){'signature-stable'}else{'signature-still-changing'})}
      } finally {
        if(-not $wasTop){
          [void][WxNative]::SetWindowPos($h,[IntPtr]::new(-2),0,0,0,0,$SWP)
          if($anchor -ne [IntPtr]::Zero){[void][WxNative]::SetWindowPos($h,$anchor,0,0,0,0,$SWP)}
        }
      }
    }

    $toTop = if ($cfg.PSObject.Properties['normalizeListToTop']) { [bool]$cfg.normalizeListToTop } else { $true }
    $listModePre = (-not $NoAutoClick -and -not $ReadOpen)
    $script:QqListReady = -not ($listModePre -and -not $toTop)
    if ($listModePre -and -not $toTop) { Log '  [列表失步] normalizeListToTop=false，列表位置未知；禁止按列表行点击' }
    if ($toTop -and $listModePre -and -not $preBackRow -and -not $preAsstRow) {
      $maxTopRounds = if ($cfg.PSObject.Properties['listToTopRounds']) { [int]$cfg.listToTopRounds } else { 8 }
      $topmostEnabled = -not ($cfg.PSObject.Properties['topmostScroll'] -and $cfg.topmostScroll -eq $false)
      $normalAllowed = [bool](Test-QqWheelAllowed)
      $method = if ($normalAllowed) { 'normal-signature' } elseif ($topmostEnabled) { 'topmost-signature' } else { 'blocked' }
      $atTop=$false; $rounds=0; $failedReason=''; $prevSig=''
      if ($method -eq 'blocked') {
        $script:QqListReady=$false
        Log '  [列表失步] 滚动点被遮挡且 topmostScroll 已关闭；本轮不按列表行点击'
      } elseif ($method -eq 'topmost-signature') {
        $reset=Invoke-QqTopmostToTop -Ctx $ctx -MaxRounds $maxTopRounds -StepNotches 6
        $atTop=[bool]($reset -and $reset.ok -and $reset.atTop)
        if($reset){$rounds=[int]$reset.rounds;$failedReason=[string]$reset.reason}else{$failedReason='临时置顶签名归位无结果'}
      } else {
        for($i=0;$i -lt $maxTopRounds;$i++) {
          try {
            $sig=Get-QqListSignature -Ctx $ctx -Tag ("normal-{0}" -f $i)
            if ([string]::IsNullOrWhiteSpace($sig)) { $failedReason='OCR 列表签名为空'; break }
            if (Get-QqListResetDecision -Previous $prevSig -Current $sig) { $atTop=$true; break }
            $prevSig=$sig
            try { [void](Invoke-QqWheel -Ctx $ctx -Notches -5 -SettleMs 550); $rounds++ }
            catch {
              $failedReason=$_.Exception.Message
              if($topmostEnabled) {
                Log '  普通滚动中途被遮挡 → 切换一次临时置顶完整签名归位'
                $method='topmost-signature'
                $reset=Invoke-QqTopmostToTop -Ctx $ctx -MaxRounds ([Math]::Max(1,$maxTopRounds-$i)) -StepNotches 6
                $atTop=[bool]($reset -and $reset.ok -and $reset.atTop)
                if($reset){$rounds += [int]$reset.rounds;$failedReason=[string]$reset.reason}
              }
              break
            }
          } catch { $failedReason=$_.Exception.Message; break }
        }
        if(-not $atTop -and -not $failedReason -and $rounds -ge $maxTopRounds){
          $finalSig=Get-QqListSignature -Ctx $ctx -Tag 'normal-final'
          $atTop=Get-QqListResetDecision -Previous $prevSig -Current $finalSig
        }
      }
      if ($atTop) {
        $script:QqWheelObstructed=$false
        Log ("  列表归位：method={0} rounds={1} atTop=True" -f $method,$rounds)
      } else {
        $script:QqListReady=$false
        if (-not $failedReason) { $failedReason='签名在滚动上限内仍变化' }
        Log ("  [列表失步] method={0} rounds={1} atTop=False reason={2}；本轮不按列表行点击" -f $method,$rounds,$failedReason)
      }
    } elseif ($listModePre -and ($preBackRow -or $preAsstRow)) {
      $script:QqListReady=$false
      Log '  [列表状态] 预检发现返回/群助手标记；不滚列表、不点列表候选'
    }

    # 2026-12-28：读当前打开的会话前，先把它滚到底（上次可能停在历史中间）
    [void](Move-QqChatToBottom)
    $listShot = Get-QqShot -Ctx $ctx -Path (Join-Path $shotDir 'qq-maa-list.png')
    $view0 = Get-QqChatView -Ctx $ctx -Rows $listShot.rows

    # 诊断（2026-10-15 加）：把"滚动之后"上部有没有「返回/群助手」标记记进日志。
    # 为什么需要：实测"采集器跑之前"抓图能看到 〈返回，而采集器**跑完之后**就看不到了 ——
    # 怀疑是"滚到顶部"这一步把群助手子列表滚掉了，导致后面的返回检测永远没机会触发。
    # 这行日志一次就能定论（有标记=我的判据有问题；没标记=滚动把它弄没了）。
    try {
      $dbgTop = @()
      foreach ($r in ($listShot.rows | Sort-Object y)) {
        if ($r.y -gt ($ctx.captureH * 0.22)) { continue }
        $t2 = ([string]$r.text -replace '\s', '')
        if ($t2 -like '*返回*' -or $t2 -like '*群助手*') { $dbgTop += ("y=" + $r.y + "[" + $t2 + "]") }
      }
      if ($dbgTop.Count -gt 0) { Log ('  [诊断] 滚动后上部仍见标记：' + ($dbgTop -join ' ')) }
      else { Log '  [诊断] 滚动后上部没有「返回/群助手」标记' }
    } catch { }

    # 状态自检：当前打开的会话或列表里得看得到白名单群的影子，否则判定"QQ 不在群聊列表"
    # 行距自适应：QQ 缩放会改变行间距（实测 57 → 72），硬编码的行距会让网格错位、名字归错行
    $maxRows = [int]$(if ($cfg.autoReadMaxRows) { $cfg.autoReadMaxRows } else { 12 })
    $auto = Get-QqGridAuto -Ctx $ctx -Rows $listShot.rows -Whitelist $wl -MaxRows $maxRows
    $rowsAll = $auto.rows
    $script:QqInitialChatView = $view0
    $script:QqPitch = $auto.pitch
    $script:QqFirstY = $auto.first
    $nameOffset = $auto.offset
    Log ("  行距自适应 = {0}px（点击偏移用 {1}，白名单命中 {2} 个{3}）" -f $auto.pitch, $auto.offset, $auto.score, $(if ($auto.rejected) { "，自动量的值偏离配置基准 $($auto.basePitch)px 太多已否决" } else { '' }))
    $wlVisible = @($wl | Where-Object { $g = $_; @($rowsAll | Where-Object { Test-QqPrefix -name $_.name -pattern $g }).Count -gt 0 })
    $curIsWl = $false
    foreach ($g in $wl) { if (Test-QqHeaderExact -Name $view0.header -Pattern $g) { $curIsWl = $true } }
    $script:QqInitialChatView = $view0
    $script:QqCurrentHeader = [string]$view0.header
    Log ("当前打开='" + $view0.header + "'｜列表行 " + $rowsAll.Count + "｜列表里可见白名单群 " + $wlVisible.Count + " 个（" + ($wlVisible -join '、') + "）")
    # 界面漂了（例如误点进"群助手"子列表）→ 尝试返回，**并且验证是否真的回去了**
    #
    # ⚠️ 2026-10-15 加固（原来连续失败 7 次，日志全是「没看到"返回"，不作自动点击」→ 整轮跳过）：
    #
    # 实测根因（抓图比对得出，不是猜）：进入「群助手」子列表时，会话列顶部会出现一行
    #     ← 返回        群助手
    #   位置在**搜索框下面**（本机抓图 1008x720 时约 y≈98，即面板高度 ~14%）。
    #   但 **Maa 的 OCR 读不出这一行**（实测 y=12~96 那几行 OCR 返回空字符串）→
    #   "找『返回』两个字"这个判据**永远不成立** → 从不点击 → 整轮白跑。
    #
    # 现在三层判据（任一命中就点，点完**重新截图验证**，不假装成功）：
    #   ① 真读到「返回」文字（保留原判据，最可靠）
    #   ② 会话列上部出现「群助手」标记行（子列表特征，实测可见）
    #   ③ 列表行异常少（≤2 行）且看不到任何白名单群 → 盲点一次（需 enabled=true）
    # 位置：默认按**行坐标**定位，比写死像素稳；可用 backXRatio / clickYRatio 覆盖。
      # 检测必须走**原始 OCR 行**（$shotRows）：解析后的会话行里没有"返回"按钮那一行；
      # 而且 QQ 的 OCR 行字段是 .text（字符串），不是微信侧的 .texts（数组）——
      # 这两点曾让"找返回两个字"的判据**恒为假**（2026-10-15 实测定位）。
      $shotRows = @($listShot.rows)
    # ⚠️ 2026-10-15 第二次加固：**有标记就返回，不再要求"列表里看不到白名单群"**。
    # 实测：群助手浮层打开时主列表的白名单群**仍然可见**（同一轮既见 〈返回 又见 可见白名单群 2 个），
    # 所以原来那个门槛会让整个检测块不执行 —— 这才是它 7 次失败的最后一层原因。
    # 现在：**检测无条件执行**（有标记就返回，不管列表里看不看得到白名单群）；
    # 只有没看到任何标记时的盲点才仍然要求看不到白名单群（见下面 ③）。
    if ($true) {
      $bkCfg = if ($cfg.PSObject.Properties.Name -contains 'qqBackAssistant') { $cfg.qqBackAssistant } else { $null }
      $bkEnabled = if ($bkCfg) { [bool]$bkCfg.enabled } else { $false }
      $bkMarkers = @('群助手', '返回')
      $bYRatio = if ($bkCfg -and $bkCfg.clickYRatio) { [double]$bkCfg.clickYRatio } else { 0.136 }
      $bXRatio = if ($bkCfg -and $bkCfg.backXRatio) { [double]$bkCfg.backXRatio } else { 0.03 }

      # ① 原判据：真读到"返回"文字
      # ⚠️ 2026-10-26 修：原来门槛是 y ≤ H*0.20（720 高时 =144px），而实测「〈 返回」贴在
      #   搜索框下面、y≈198（≈H*0.275）→ 每次都被 continue 掉，日志永远是"没读到返回"，
      #   于是停在群助手也不会自动退回，还把群助手里的会话当白名单群采了（误采二手市场群）。
      #   放宽到 H*0.35（≈252px）：仍只扫列表上部，不会误判底部普通会话。
      $backRow = $null
      foreach ($r in ($shotRows | Sort-Object y)) {
        if ($r.y -gt ($H * 0.35)) { continue }
        if (($r.text -replace '\s', '') -like '*返回*') { $backRow = $r; break }
      }
      # ② 子列表特征：会话列上部出现「群助手」标记
      $asstRow = $null
      foreach ($r in ($shotRows | Sort-Object y)) {
        if ($r.y -gt ($H * 0.35)) { continue }
        $txt = ([string]$r.text -replace '\s', '')
        foreach ($m in $bkMarkers) { if ($txt -like ('*' + $m + '*')) { $asstRow = $r; break } }
        if ($asstRow) { break }
      }
      $reason = ''; $clickY = $null
      # 2026-10-26：**预检结果优先**，且预检命中时用**真实鼠标点击屏幕坐标**。
      # 为什么不换算成 Maa 抓图坐标再点：Maa 抓的是客户区(969x720)，而 win.h 含标题栏，
      # 按 win.h 换算会让 y 往下偏一行 —— 实测点到了列表里的会话上（"要早起要好好学习"）。
      # 屏幕坐标直接来自窗口截图，不需要任何换算，最可靠（人工验证过这个坐标能退回）。
      $preClicked = $false
      if ($preBackRow) {
        $win0 = $ctx.win
        # +20/+8 是人工实测能退回的偏移（OCR 给的是"〈 返 回"行首坐标；
        # +12 只落到箭头的左边缘，点了会取消选中而不是退回）。
        $px = [int]($win0.x + $preBackRow.x + 20)
        $py = [int]($win0.y + $preBackRow.y + 8)
        $topH = [WxNative]::TopAt($px, $py)
        if ($topH -eq $win0.hwnd) {
          Log ('  → 滚轮前预检读到"返回"：真实鼠标点屏幕 ({0},{1})' -f $px, $py)
          $savedPt = $null
          try { Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue; $savedPt = [System.Windows.Forms.Cursor]::Position } catch { }
          [WxNative]::Click($px, $py)
          Start-Sleep -Milliseconds 150
          if ($savedPt) { [void][WxNative]::SetCursorPos($savedPt.X, $savedPt.Y) }
          $preClicked = $true
        } else {
          Log ('  预检读到"返回"，但 ({0},{1}) 最顶层不是 QQ（hwnd={2}）→ 不点' -f $px, $py, $topH)
        }
      }
      if (-not $preClicked) {
        if ($preAsstRow) { $reason = '滚轮前预检见「群助手」标记'; $clickY = [int]($H * $bYRatio) }
        elseif ($backRow) { $reason = '顶部读到"返回"'; $clickY = $backRow.y }
        elseif ($asstRow) { $reason = '会话列上部出现「群助手」标记（子列表特征）'; $clickY = [int]($H * $bYRatio) }
        elseif ($bkEnabled -and $rowsAll.Count -le 2) { $reason = ('列表只有 {0} 行、看不到白名单群（盲点）' -f $rowsAll.Count); $clickY = [int]($H * $bYRatio) }
      }

      if ($preClicked -or $null -ne $clickY) {
        if (-not $preClicked) {
          Log ('  → {0}：自动点返回' -f $reason)
          # 读到了「返回」这一行就用它自己的 x（实测 x≈96，用 config 的 0.03 会点到最左边空白处）；
          # 没读到（靠「群助手」标记判定）才退回 config 的 backXRatio。
          $backX = if ($backRow) { [int]($backRow.x + 10) } else { [int][math]::Round($W * $bXRatio) }
          if ($backX -lt 6) { $backX = [int][math]::Round($W * $bXRatio) }
          [void](Invoke-QqClickRow -Ctx $ctx -Row ([pscustomobject]@{ index = 0; y = $clickY; clickX = $backX }) -SettleMs 2000)
        } else {
          Start-Sleep -Milliseconds 1600
        }
        # 2026-12-28：从子列表返回后，当前会话也可能停在历史中间 → 先滚到底
        [void](Move-QqChatToBottom)
        $listShot = Get-QqShot -Ctx $ctx -Path (Join-Path $shotDir 'qq-maa-list.png')
        $view0 = Get-QqChatView -Ctx $ctx -Rows $listShot.rows
        $auto2 = Get-QqGridAuto -Ctx $ctx -Rows $listShot.rows -Whitelist $wl -MaxRows $maxRows
        $rowsAll = $auto2.rows
        $script:QqPitch = $auto2.pitch
        $script:QqFirstY = $auto2.first
        $nameOffset = $auto2.offset
        $wlVisible = @($wl | Where-Object { $g = $_; @($rowsAll | Where-Object { Test-QqPrefix -name $_.name -pattern $g }).Count -gt 0 })
        $curIsWl = $false
        foreach ($g in $wl) { if (Test-QqHeaderExact -Name $view0.header -Pattern $g) { $curIsWl = $true } }
        # 验证改用**屏幕截图**看上部还有没有「返回」——比"列表行数>2"可靠
        # （群助手子列表也可能有 8 行，旧判据会误报"返回成功"，实测踩到）。
        $stillBack = $false
        try {
          $win1 = $ctx.win
          $chk = Get-ScreenRows -Left $win1.x -Top $win1.y -W $win1.w -H $win1.h -Tag 'pre2'
          $stillBack = @($chk.rows | Where-Object { ((([string]$_.text) -replace '\s', '') -like '*返回*') -and $_.y -le ($win1.h * 0.35) }).Count -gt 0
        } catch { }
        $recovered = (-not $stillBack) -and (($rowsAll.Count -gt 2) -or ($wlVisible.Count -gt 0) -or $curIsWl)
        Log (("  返回{0}：当前打开='{1}'｜列表行 {2}｜可见白名单群 {3} 个" -f `
              $(if ($recovered) { '成功' } else { '**未见效**' }), $view0.header, $rowsAll.Count, $wlVisible.Count))
        if (-not $recovered) {
          Log '  点击未见效 → 这个位置不是返回键（或该面板要别的方式切回）；本轮跳过。请核对 config-qq.json 的 qqBackAssistant.backXRatio / clickYRatio'
        } else {
          # 返回验证成功后，预检标记已过期；重新归位列表，否则后面的滚动/点击保护会把正常列表误当群助手子列表。
          $preBackRow = $null; $preAsstRow = $null
          $script:QqListReady = $true
          $returnTopMax = if ($cfg.PSObject.Properties['listToTopRounds']) { [int]$cfg.listToTopRounds } else { 8 }
          $returnAtTop = $false; $returnPrevSig = ''; $returnRounds = 0
          try {
            if (Test-QqWheelAllowed) {
              for ($ri=0; $ri -lt $returnTopMax; $ri++) {
                $rsig = Get-QqListSignature -Ctx $ctx -Tag ("after-return-{0}" -f $ri)
                if ([string]::IsNullOrWhiteSpace($rsig)) { break }
                if (Get-QqListResetDecision -Previous $returnPrevSig -Current $rsig) { $returnAtTop=$true; break }
                $returnPrevSig=$rsig
                [void](Invoke-QqWheel -Ctx $ctx -Notches -5 -SettleMs 550); $returnRounds++
              }
              if (-not $returnAtTop -and $returnPrevSig) {
                $rfinal = Get-QqListSignature -Ctx $ctx -Tag 'after-return-final'
                $returnAtTop = Get-QqListResetDecision -Previous $returnPrevSig -Current $rfinal
              }
            } else {
              $topmostOnReturn = -not ($cfg.PSObject.Properties['topmostScroll'] -and $cfg.topmostScroll -eq $false)
              if ($topmostOnReturn) {
                Log '  返回后普通滚轮点被遮挡 → 切换临时置顶归位'
                $returnTopmost = Invoke-QqTopmostToTop -Ctx $ctx -MaxRounds $returnTopMax -StepNotches 6
                $returnAtTop = [bool]($returnTopmost -and $returnTopmost.ok -and $returnTopmost.atTop)
                if ($returnTopmost) { $returnRounds += [int]$returnTopmost.rounds }
                Log ("  返回后切换临时置顶归位：ok={0} rounds={1}" -f $returnAtTop, $(if($returnTopmost){$returnTopmost.rounds}else{0}))
              }
            }
          } catch {
            Log ('  返回后普通滚轮归位失败：' + $_.Exception.Message)
            $topmostOnReturn = -not ($cfg.PSObject.Properties['topmostScroll'] -and $cfg.topmostScroll -eq $false)
            if ($topmostOnReturn) {
              try {
                $returnTopmost = Invoke-QqTopmostToTop -Ctx $ctx -MaxRounds $returnTopMax -StepNotches 6
                $returnAtTop = [bool]($returnTopmost -and $returnTopmost.ok -and $returnTopmost.atTop)
                if ($returnTopmost) { $returnRounds += [int]$returnTopmost.rounds }
                Log ("  返回后切换临时置顶归位：ok={0} rounds={1}" -f $returnAtTop, $(if($returnTopmost){$returnTopmost.rounds}else{0}))
              } catch { Log ('  返回后临时置顶归位失败：' + $_.Exception.Message) }
            }
          }
          if ($returnAtTop) { $script:QqWheelObstructed=$false; Log ("  返回后列表已归位（滚轮 {0} 次），恢复滚动搜索" -f $returnRounds) }
          else { $script:QqListReady=$false; Log '  返回成功但列表归位未确认；本轮禁止按列表行点击' }
        }
      } else {
        Log '  （没读到"返回"、上部也没有「群助手」标记、行数也不异常 → 不作自动点击）'
      }
    }
    if (-not $curIsWl -and $wlVisible.Count -eq 0) {
      Log '⚠️ 既没打开白名单群、列表里也看不到白名单群 → QQ 可能不在「群聊」列表（需手动切回）；本轮跳过'
      $script:skipNote = 'QQ 不在群聊列表，本轮环境跳过'
      return 0
    }

    $state = Get-StateMap $stateFile
    # 2026-11-24：本轮已确认的记录**先攒在脚本作用域**。
    #   原因：采集途中如果滚轮候选点被遮挡，会抛 INPUT_TARGET_LOST → 整轮按"环境跳过"退出，
    #   而写出动作在函数末尾 → **已经读到的群全被丢掉**（实测 16:12 那轮读了 示例群B/示例学校新闻/示例群I…
    #   一共上万字，最后因为一次遮挡全部作废，spool 里一条没写）。攒在脚本作用域后，
    #   入口的 catch 可以把已确认的内容照常落盘（见 Write-QqAbortRecords）。
    $records = New-Object System.Collections.ArrayList
    $newState = @{}
    $script:QqAbortRecs = $records
    $script:QqAbortState = $newState
    $foundGroups = @{}
    $md5 = [System.Security.Cryptography.MD5]::Create()

    # 当前已打开的白名单群：直接读，不用点
    if ($curIsWl) {
      $hit0 = ''
      foreach ($g in $wl) { if (Test-QqHeaderExact -Name $view0.header -Pattern $g) { $hit0 = $g } }
      $h0 = [BitConverter]::ToString($md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($view0.text))) -replace '-', ''
      $rule0 = Get-ChatRule -Name $hit0 -Rules $chatRules -DefaultMode 'all' -DefaultKeywords @()
      if ($state.ContainsKey(('maa|' + $hit0)) -and $state[('maa|' + $hit0)] -eq $h0) {
        Log ("（已打开：" + $hit0 + " 内容没变化）")
      } elseif ($view0.chars -ge 4) {
        # 2026-12-28：这里和 Add-QqResult 走同一套去重/规则，避免「当前已打开」这条路绕过模糊去重：
        #   实测 16:09 的收尾轮只读当前群，旧 OCR 抖动内容被又写了一条进 spool。
        $fuzzySkip0 = $false
        $lineKey0 = 'lastLines|' + $hit0
        $prevLinesRaw0 = ''
        if ($newState.ContainsKey($lineKey0)) { $prevLinesRaw0 = [string]$newState[$lineKey0] }
        elseif ($state.ContainsKey($lineKey0)) { $prevLinesRaw0 = [string]$state[$lineKey0] }
        $allCur0 = @()
        foreach ($ln00 in ($view0.text -split "`n")) { $nn0 = Norm $ln00; if ($nn0.Length -ge 4) { $allCur0 += $nn0 } }
        $allCur0 = @($allCur0 | Select-Object -Unique)
        $curLines0 = if ($allCur0.Count -gt 80) { @($allCur0[($allCur0.Count - 80)..($allCur0.Count - 1)]) } else { $allCur0 }
        if ($prevLinesRaw0 -and $curLines0.Count -gt 0) {
          $prevLines0 = @($prevLinesRaw0 -split "`n" | Where-Object { $_ })
          $newLineCount0 = 0
          foreach ($cl0 in $curLines0) {
            $matched0 = $false
            foreach ($pl0 in $prevLines0) {
              $minLen0 = [Math]::Min($cl0.Length, $pl0.Length)
              if ([Math]::Abs($cl0.Length - $pl0.Length) -gt [Math]::Max(1, [int][Math]::Floor($minLen0 * 0.2))) { continue }
              if (Test-ChatTextSimilar -A $cl0 -B $pl0 -MinRatio 0.8) { $matched0 = $true; break }
            }
            if (-not $matched0) { $newLineCount0++ }
          }
          if ($newLineCount0 -eq 0) {
            Log ("  {0} 内容没变化（模糊去重：OCR 抖动，{1} 行都与上轮相似），跳过" -f $hit0, $curLines0.Count)
            $newState[$lineKey0] = ($curLines0 -join "`n")
            $fuzzySkip0 = $true
          } else {
            Log ("  {0} 有 {1} 行新内容（模糊去重）" -f $hit0, $newLineCount0)
          }
        }
        if (-not $fuzzySkip0) {
          # 2026-10-26：与正文过滤统一走 Test-BroadcastKeyword（内置"告知所有人"全套词 + OCR 容错）
          if ($rule0.mode -ne 'all' -and -not (Test-BroadcastKeyword -Text $view0.text -ExtraKeywords $rule0.keywords)) {
            Log ("当前打开的 " + $hit0 + " 按规则只采[{0}]，本条没命中 → 不收" -f ($rule0.keywords -join '/'))
          } else {
            # 群名清理：头部可能被 OCR 读成预览行（实测"示例学校新闻栏目编导莹钍：剧场票“．"），
            # 带冒号或过长时改用白名单词。⚠️ 冒号判断用**原始串**（Norm 会把标点删掉）。
            $name0 = [string]$view0.header
            $n0 = Norm $name0
            if ($n0.Length -lt 2 -or $name0.Contains('：') -or $name0.Contains(':') -or $n0.Length -gt 24) { $name0 = $hit0 }
            # R6（2026-10-27）：当前打开的这个群也带结构化发送时间（最旧那条时间戳）
            $times0 = Get-ChatTimesFromLines -Lines @($view0.lines) -Now (Get-PassNow)
            $sendIso0 = if ($times0.oldest) { $times0.oldest.ToString('o') } else { $null }
            [void]$records.Add([ordered]@{
              kind = 'chat'; ts = (Get-Date).ToString('o'); source = 'qq-maa'
              chat = $name0; expected = $hit0; verified = $true; changed = $true
              sendTime = $sendIso0
              text = ($name0 + "`n" + $view0.text)
              lines = @($view0.lines | ForEach-Object { [ordered]@{ x = $_.x; y = $_.y; t = (Format-OcrText ([string]$_.text)) } })
            })
            $newState[('maa|' + $hit0)] = $h0
            if ($curLines0.Count -gt 0) { $newState[$lineKey0] = ($curLines0 -join "`n") }
            Log ("当前打开的白名单群：" + $hit0 + " → 收下 " + $view0.chars + " 字")
          }
        }
      }
      if ($hit0 -and $view0.chars -ge 4) {
        $logicalKey = Get-QqLogicalKey -Alias $hit0 -Groups $coverageGroups
        $foundGroups[$logicalKey] = $true
        $script:QqRoundFound[$logicalKey] = $true
      }
    }

    # ---------- 逐行点开候选（行名粗筛只是省时间；真正的白名单判定用点开后的聊天头部） ----------
    # ⚠️ 2026-10-15 修：`$prevFg`（"收尾时把前台窗口还回去"用的）原来**只在下面的 else 分支里赋值**，
    #    所以走 `-ReadOpen` 这条路径时它是未定义的 → 第 470 行那个"还原前台窗口"的判断永远为假，
    #    QQ 会被一直留在前台（静默，不报错）。这里提到分支之前，两条路径都能记住。
    $prevFg = [WxNative]::GetForegroundWindow()
    if ($NoAutoClick -or $ReadOpen) {
      Log '（-NoAutoClick/-ReadOpen：不逐行点开）'
    } else {
      $settle = if ($cfg.PSObject.Properties['autoReadSettleMs']) { [int]$cfg.autoReadSettleMs } else { 2000 }
      # 是否需要"把 QQ 提到前台"取决于 Maa 的输入方式（2026-10-26 后台无感改造）：
      #   1024 = AnchoredTouch：注入合成触控，**未激活时 QQ 会忽略** → 必须提前台（会打扰用户）。
      #   2 = SendMessage / 4 = PostMessage：直接发窗口消息，**支持后台、不抢焦点、不动鼠标**，
      #       文档明确"抢占鼠标=否、支持后台=是" → 不用提前台，用户完全无感。
      # 配置 maaInputMethod 切换；默认走 SendMessage，失败再退回 AnchoredTouch+提前台。
      $inMethod = if ($cfg.PSObject.Properties['maaInputMethod']) { [int]$cfg.maaInputMethod } else { 2 }
      $needFocus = ($inMethod -eq 1024 -or $inMethod -eq 0)
      if ($needFocus) {
        if (-not (Enable-QqFocus -Ctx $ctx)) {
          Log '  ⚠️ 激活 QQ 失败（SetForegroundWindow 没生效）→ 点击会退回"真实鼠标"方式'
        } else {
          Log '  已把 QQ 提到前台（AnchoredTouch 在未激活时会忽略合成触摸）'
        }
      } else {
        Log ("  后台输入方式 {0}（不抢焦点、不动鼠标）" -f $inMethod)
      }
      # nameOffset 已由上面的"行距自适应"给出（≈行距/2）；这里只在没拿到时兜底。
      # 2026-10-27：兜底值也按抓图高度折算 —— config 里的 28 是按 1079x720 标定的，
      #   换分辨率/DPI 后抓图高度会变（实测 720 / 942 / 1065 都出现过），写死 28 会点到相邻行。
      if (-not $nameOffset -or $nameOffset -le 0) {
        $baseNameOff = if ($cfg.PSObject.Properties['nameClickOffset']) { [double]$cfg.nameClickOffset } else { 28.0 }
        $shotScale = [double]$ctx.captureH / 720.0
        if ($shotScale -le 0) { $shotScale = 1.0 }
        $nameOffset = [int][Math]::Round($baseNameOff * $shotScale)
      }
      # 2026-10-27：点击 x 原来写死 137，**正好落在头像上** → QQ 点头像弹出的是「群资料卡」，
      #   不是进聊天。实测证据：示例群B 的记录里读到「表演部部长杨一诺」「示例学校新闻喙组长刘家佳」
      #   这类成员名（群资料页特征），正文却是空的；同屏其他群能读到 100~200 字。
      #   改成点**群名文字区**（抓图宽 15%，1440 宽时约 216px；群名文字从 x≈150 起）。
      $rowClickX = [int][Math]::Max([double]$ctx.captureW * 0.15, 170.0)
      $script:QqPendingRecords = @()

      # 点一行（2026-10-26 链路适配 · 最终版）：
      #   一律走 Maa 后台点击（不抢焦点、不动鼠标）。原来 raw 模式下改真实鼠标点击，
      #   是因为点击坐标会偏；真因是**点击控制器没设原始尺寸**（抓图和点击是两个控制器），
      #   已在 qqread.ps1 里修掉：两个控制器都设 ScreenshotUseRawSize 后坐标 1:1。
      #   配置 maaClickMode='real' 可强制真实鼠标点击（调试用）。
      function Invoke-QqRowClick {
        param($Row, $SettleMs)
        $clickMode = if ($cfg.PSObject.Properties['maaClickMode']) { [string]$cfg.maaClickMode } else { 'maa' }
        if ($clickMode -eq 'real') {
          $fresh = Update-QqWindowRect -Ctx $ctx
          $cx = if ($Row.clickX) { [int]$Row.clickX } else { $rowClickX }
          $px = [int]($fresh.x + $cx * $fresh.w / [double]$ctx.captureW)
          $py = [int]($fresh.y + $Row.y * $fresh.h / [double]$ctx.captureH)
          if ([WxNative]::TopAt($px, $py) -ne $ctx.win.hwnd -or [WxNative]::GetForegroundWindow() -ne $ctx.win.hwnd) {
            Log ("  [跳过·点不到QQ] 屏幕({0},{1}) 最顶层不是 QQ" -f $px, $py)
            return $false
          }
          [WxNative]::Click($px, $py)
          Start-Sleep -Milliseconds ([int]$SettleMs)
          return $true
        }
        return (Invoke-QqClickRow -Ctx $ctx -Row ([pscustomobject]@{ index = $Row.index; y = $Row.y; clickX = $rowClickX }) -SettleMs $SettleMs)
      }

      # ⚠️ 只点一次！QQ 里"再点一下同一个会话"会把聊天区取消选中变空（用户实测反馈 + 日志印证）。
      #    所以这里不做"再点一次重试"，只做"多点几次截图、多等一会儿"。
      # 注意：必须用"函数"而不是 scriptblock —— 脚本块里给 $records/$newState 赋值只会改到子作用域副本，
      #      外层数组不会被更新（实测：日志说"收下"，spool 却一行没写）。收记录/写状态一律在调用方做。
      function Read-QqTarget {
        param($Target, $Settle)
        if ($script:QqStopScreenOnClickNoChange) {
          Log ("  [点击停止] 前一候选「{0}」点击后界面未切换；不再点击后续候选" -f $Target.name)
          return [pscustomobject]@{ hit=$null; text=''; header=''; chars=0; lines=@(); rowName=([string]$Target.name); noStateChange=$true; clicked=$false }
        }
        # 当前群已打开时不要再点它：QQ 对已选中会话重点击会把聊天区取消选中变空。
        $headerBeforeClick = [string]$script:QqCurrentHeader
        # 当前能确认的白名单聊天先保护住；若列表归位失败，只能继续读这一个已打开群，不能依赖任何列表坐标。
        $listReadyForClick = ($script:QqListReady -or $NoAutoClick -or $ReadOpen)
        if (-not $listReadyForClick) {
          $currentHit = ''
          if ($headerBeforeClick) { foreach ($knownGroup in $wl) { if (Test-QqHeaderExact -Name $headerBeforeClick -Pattern $knownGroup) { $currentHit=$knownGroup; break } } }
          if ($currentHit) {
            $currentView = $script:QqInitialChatView
            if ($currentView -and $currentView.chars -ge 4) {
              Log ("  [列表失步] 不点列表行；只复用当前已确认会话「{0}」" -f $currentHit)
              return [pscustomobject]@{ hit=$currentHit; text=$currentView.text; header=$currentView.header; chars=$currentView.chars; lines=$currentView.lines; rowName=([string]$Target.name); sameCurrentChat=$true; noStateChange=$false; clicked=$false }
            }
          }
          Log ("  [列表失步] 候选「{0}」拒绝点击：归位未确认且当前会话身份不明" -f $Target.name)
          return [pscustomobject]@{ hit=$null; text=''; header=''; chars=0; lines=@(); rowName=([string]$Target.name); listDesync=$true; clicked=$false }
        }
        $sameCanonical = $false
        if ($headerBeforeClick) {
          # 2026-12-28：原来只要“当前标题”和“候选行名”同时命中任一白名单词就算同群 →
          #   短词「示例部门」会把「示例部门·示例群C（153）」和「26示例部门小组（5）」误判成同一个群，
          #   真正的示例部门群被跳过、整轮漏采（16:35 轮 5/6）。改成先取稳定标识（最长命中），
          #   再按逻辑群归并（<示例群号> 那组别名仍算同群），两者一致才视为当前群。
          $curStableCmp = Get-ChatStableKey -Name $headerBeforeClick -Whitelist @($wl)
          $tgtStableCmp = Get-ChatStableKey -Name ([string]$Target.name) -Whitelist @($wl)
          if ($curStableCmp -and $tgtStableCmp) {
            $curLogiCmp = Get-QqLogicalKey -Alias $curStableCmp -Groups $coverageGroups
            $tgtLogiCmp = Get-QqLogicalKey -Alias $tgtStableCmp -Groups $coverageGroups
            if ((Norm ([string]$curLogiCmp)) -eq (Norm ([string]$tgtLogiCmp))) { $sameCanonical = $true }
          }
        }
        $initialDecision = Get-QqClickStateDecision -AlreadySameChat $sameCanonical -ListReady $true -OldWasWhitelisted ([bool]$headerBeforeClick) -OldHeader $headerBeforeClick -NewHeader '' -StableCount 0 -HeaderValid $false -Attempt 1
        if ($initialDecision -eq 'SameChat') {
          Log ("  候选「{0}」与当前已打开标题「{1}」属于同一逻辑群 → 不重复点击" -f $Target.name,$headerBeforeClick)
          return [pscustomobject]@{ hit=$null; text=''; header=$headerBeforeClick; chars=0; lines=@(); rowName=([string]$Target.name); sameCurrentChat=$true; noStateChange=$false; clicked=$false }
        }
        $oldIsWhitelist = $false
        if ($headerBeforeClick) { foreach ($oldGroup in $wl) { if (Test-QqHeaderExact -Name $headerBeforeClick -Pattern $oldGroup) { $oldIsWhitelist=$true; break } } }
        if (-not (Invoke-QqRowClick -Row ([pscustomobject]@{ index = $Target.index; y = $Target.y; clickX = $rowClickX }) -SettleMs $Settle)) {
          throw 'INPUT_TARGET_LOST: QQ 点击未完成，停止本轮'
        }
        # 2026-12-28：点开后先滚到底，确保首屏是最新消息（否则新锚点在下方，永远碰不到）
        [void](Move-QqChatToBottom)
        # 点前状态哨兵：调用方会在每次点击前把当前已知标题写入 QqCurrentHeader。
        # 若候选本身就是当前会话，前面已直接返回，不会重点击造成取消选中。
        $p2 = Join-Path $shotDir 'qq-maa-read.png'
        $unchangedSnapshots = 0; $validSnapshotSeen = $false; $unchangedLimit = 2
        $stateChecks = 0; $listSignatureBefore = ''
        try { $listSignatureBefore = Get-QqListSignature -Ctx $ctx -Tag 'before-click' } catch { }
        $stateChanged = $false
        # 2026-10-27 改：**轮询**等渲染（最多 4 次 ×700ms），不再"只重读一次"。
        #   真机踩到：点开「示例学校新闻」后连续两次读到空画面（标题认不出 + 正文 0 字）→ 整轮跳过这个群；
        #   而人工把该群调出来后同一处能读到 320 字。说明是渲染慢/抓到空帧，不是没内容。
        $s3 = $null; $v3 = $null; $tries = 0
        for ($try = 1; $try -le 4; $try++) {
          $tries = $try
          $s3 = Get-QqShot -Ctx $ctx -Path $p2 -OcrUpscale $script:QqChatUpscale
          $v3 = Get-QqChatView -Ctx $ctx -Rows $s3.rows
          $headerValid = ([bool]$s3.ok -and -not [string]::IsNullOrWhiteSpace($v3.header))
          if ($headerValid -and $headerBeforeClick -and (Norm $v3.header) -eq (Norm $headerBeforeClick)) { $unchangedSnapshots++ } else { $unchangedSnapshots=0 }
          $validSnapshotSeen = ($v3.chars -ge 4 -and $headerValid)
          $stateChecks++
          $sigChanged = $false
          if ($listSignatureBefore) {
            try { $sigChanged = ((Get-QqListSignature -Ctx $ctx -Tag ("after-click-{0}" -f $try)) -ne $listSignatureBefore) } catch { }
          }
          $decision = Get-QqClickStateDecision -AlreadySameChat $false -ListReady $true -OldWasWhitelisted $oldIsWhitelist -OldHeader $headerBeforeClick -NewHeader $v3.header -StableCount $unchangedSnapshots -HeaderValid ([bool]$headerValid) -Attempt $try -MaxAttempts 4
          if ($decision -eq 'Continue') {
            $stateChanged=$true
            break
          } elseif ($decision -eq 'StopUnchanged') {
            # 2026-11-19：和 CHAT_RENDER_EMPTY 同样的道理 —— 如果这一行本来就"像预览行"，
            #   点它不会切换会话是正常的，不该因此放弃整屏剩余候选。
            $prevLikely = Test-QqCandidateLikelyPreview -Name ([string]$Target.name) -Guess ([string]$Target.guess) -Whitelist @($wl)
            if ($prevLikely) {
              Log ("  CLICK_NO_STATE_CHANGE_SKIP_CANDIDATE：候选「{0}」像预览行，点后标题没变属正常；只跳过它，继续读本屏其余候选" -f $Target.name)
              return [pscustomobject]@{hit=$null;text='';header=$v3.header;chars=$v3.chars;lines=$v3.lines;rowName=([string]$Target.name);noStateChange=$true;stopScreen=$false;clicked=$true}
            }
            Log ("  CLICK_NO_STATE_CHANGE：候选「{0}」后 {1} 次截图标题仍是旧标题「{2}」，列表签名变化={3}；停止本屏后续点击" -f $Target.name,$unchangedSnapshots,$v3.header,$sigChanged)
            $script:QqStopScreenOnClickNoChange=$true
            return [pscustomobject]@{hit=$null;text='';header=$v3.header;chars=$v3.chars;lines=$v3.lines;rowName=([string]$Target.name);noStateChange=$true;clicked=$true}
          } elseif ($decision -eq 'StopUnknown') {
            $likelyPreview = Test-QqCandidateLikelyPreview -Name ([string]$Target.name) -Guess ([string]$Target.guess) -Whitelist @($wl)
            $stopScreen = -not $likelyPreview
            $class = if ($likelyPreview) { 'CHAT_RENDER_EMPTY_SKIP_CANDIDATE' } else { 'CHAT_RENDER_EMPTY' }
            Log ("  {0}：候选「{1}」点击后 {2} 次截图仍无有效标题/正文；{3}" -f $class,$Target.name,$try,$(if($stopScreen){'停止本屏后续点击'}else{'只跳过此联系人/预览候选'}))
            if($stopScreen){$script:QqStopScreenOnClickNoChange=$true}
            return [pscustomobject]@{hit=$null;text='';header=[string]$v3.header;chars=[int]$v3.chars;lines=@($v3.lines);rowName=([string]$Target.name);noStateChange=$stopScreen;stopScreen=$stopScreen;stateUnknown=$true;renderEmpty=$true;clicked=$true}
          }
          if ($try -lt 4) { Start-Sleep -Milliseconds 700 }
        }
        if ($tries -gt 1) { Log ('  读面板：重试 {0} 次后读到 正文 {1} 字 / 头部「{2}」' -f ($tries - 1), $v3.chars, $v3.header) }
        if (-not $stateChanged) {
          Log ("  CLICK_STATE_UNCONFIRMED：候选「{0}」未能确认界面已切换；停止本屏后续点击" -f $Target.name)
          $script:QqStopScreenOnClickNoChange = $true
          return [pscustomobject]@{ hit=$null; text=''; header=[string]$v3.header; chars=[int]$v3.chars; lines=@($v3.lines); rowName=([string]$Target.name); noStateChange=$true; stateUnknown=$true; clicked=$true }
        }
        # 状态确认成功后，以新标题更新哨兵；下一候选若为当前会话别名就不二次点击。
        if ($headerValid) { $script:QqCurrentHeader = [string]$v3.header }
        # ---------- 往期记录（2026-10-19）：聊天区滚轮向上翻几屏 ----------
        # 与微信侧同一套合并算法；注意滚轮必须作用在**聊天区**（Invoke-QqWheel 是列表用的，别混用）。
        # 锚点（2026-10-19）：上一轮记录过的最旧 3 行，读到就停
        # 2026-10-26 改：① key 用**稳定标识**（白名单词，取最长命中），不再用会抖的 OCR 群名；
        #   ② 翻页改成"一直翻到锚点为止"（用户要求：固定 2 屏会漏消息）。
        $qqAnchorFile = Join-Path $stateDir 'seen-anchors.txt'
        $qqStable = Get-ChatStableKey -Name $v3.header -Whitelist @($wl)
        $qqAnchorKey = 'qq|' + $qqStable
        # 2026-10-27：锚点升级成 **文本 + 时间**（用户要求：时间也要作为确认锚点的一部分）。
        #   只比文本时，OCR 抖一两个字就永远命不中 → 白翻到硬上限 40 屏；时间判据不受 OCR 抖动影响。
        $qqAnchorRecs = @(Get-ChatAnchorRecords -AnchorFile $qqAnchorFile -Key $qqAnchorKey -Fuzzy $qqStable -Whitelist @($wl))
        $qqAnchors = @($qqAnchorRecs | ForEach-Object { $_.line })
        # 锚点时间取**最新**那条（"上次读到的最新边界"）。
        # 2026-12-05：原来取最旧，导致锚点永远停在老边界、每小时重读 20-27 屏；
        #   旧 2 列锚点没有时间 → $null，自动退化成纯文本锚点。
        $qqAnchorTime = $null
        $qqTmp = @($qqAnchorRecs | Where-Object { $_.time } | Sort-Object { $_.time } -Descending)
        if ($qqTmp.Count -gt 0) { $qqAnchorTime = $qqTmp[0].time }
        $qqAnchorHitFirst = Test-QqHistoryTextBoundary -Lines @($v3.lines) -Anchors $qqAnchors
        $hadAnchor = [bool]($qqAnchors.Count -gt 0 -or $qqAnchorTime)
        $histHit = [bool]$qqAnchorHitFirst
        # 2026-12-28：锚点没在首屏命中时留一条现场（key/锚点数/首屏行），否则白翻 40 屏只能靠猜
        if ($hadAnchor -and -not $qqAnchorHitFirst) {
          $firstPrev = ((@($v3.lines) | ForEach-Object { Get-ChatLineText $_ }) -join ' | ')
          if ($firstPrev.Length -gt 220) { $firstPrev = $firstPrev.Substring(0, 220) + '…' }
          Log ("  锚点首屏未命中：key={0} 锚点数={1}（{2}）首屏{3}行：{4}" -f $qqAnchorKey, $qqAnchors.Count, (($qqAnchors -join ' / ')), @($v3.lines).Count, $firstPrev)
        }
        # R4（用户原话）：如果当前界面的时间就是上一次锚点的时间 → 没有新消息，不用向上翻滚。
        $curTimes = Get-ChatTimesFromLines -Lines @($v3.lines) -Now (Get-PassNow)
        $qqNoNewByTime = [bool]($qqAnchorTime -and $curTimes.newest -and ($curTimes.newest -le $qqAnchorTime))
        if ($qqAnchorHitFirst -and $qqAnchors.Count -gt 0 -and -not $qqNoNewByTime) {
          Log '  往期滚动：当前屏含历史锚点，但可能同时有新消息 → 仍检查更早一屏'
        }
        if ($qqNoNewByTime) {
          Log ('  往期滚动：当前屏最新时间 {0:MM-dd HH:mm} ≤ 锚点时间 {1:MM-dd HH:mm} → 没有新消息，不往前翻（不发滚轮）' -f $curTimes.newest, $qqAnchorTime)
        }
        # R5（用户原话）：点进了**非白名单**群聊/资料卡时，不许翻滚它的历史，直接识别出来去点白名单群。
        #   原来翻页循环在"白名单判定"（下面的 $h3 那一段）**之前**，所以点错一次就把那个群的历史整段翻一遍。
        #   这里的粗判比 $h3 那套**更宽松**（头部 or 列表行名任一命中即可）—— 宁可多收，不可漏；
        #   完整的白名单判定仍然在下面，一点不动。
        $preHit = ''
        foreach ($g in $wl) { if (Test-QqHeaderExact -Name $v3.header -Pattern $g) { $preHit = $g } }
        # 列表名字只用于候选，不得替代当前聊天标题的确认。
        # 2026-11-06：这里原来按**字面**比对猜名，实测把同一个群判成不符：
        #   标题命中白名单 `<示例群号>`，而点击行记下的别名是 `示例群A前缀` → 字面不同 → 整条丢弃。
        #   改成按**逻辑群 key** 比较（config 的 chatRules.match 把别名归到同一个群）。
        $guessOk = $true
        if ($Target.guess) {
          $preKey = Get-QqLogicalKey -Alias ([string]$preHit) -Groups $coverageGroups
          $guessOk = $false
          foreach ($g2 in @($Target.guess -split '/')) {
            if ([string]::IsNullOrWhiteSpace($g2)) { continue }
            if ((Get-QqLogicalKey -Alias ([string]$g2) -Groups $coverageGroups) -eq $preKey) { $guessOk = $true; break }
          }
        }
        # 列表猜名只负责选候选；已切换后的真实白名单标题决定记录归属。
        if ($preHit -and -not $guessOk) { Log ('  LIST_GUESS_MISMATCH：列表猜名与标题不同，按已确认标题归属：' + $preHit) }
        if (-not $preHit) {
          Log ('  标题与目标不符或未识别：{0} → {1}，丢弃本次读取' -f $Target.name, $v3.header)
          return $null
        }
        $histInitial = if ($cfg.PSObject.Properties['qqHistoryScreens']) { [int]$cfg.qqHistoryScreens } else { 2 }
        $histHardMax = if ($cfg.PSObject.Properties['qqHistoryMaxScreens']) { [int]$cfg.qqHistoryMaxScreens } else { 40 }
        $histUntilAnchor = if ($cfg.PSObject.Properties['qqHistoryUntilAnchor']) { [bool]$cfg.qqHistoryUntilAnchor } else { $true }
        $histN = if ($histUntilAnchor -and $hadAnchor) { $histHardMax } else { $histInitial }
        # 2026-12-05：锚点已经在当前屏出现、且还有新消息 → 当前屏已覆盖边界，最多再查 1 屏，
        #   不再像原来那样直接把上限设成 40（那会白翻到上限）。
        if ($qqAnchorHitFirst -and -not $qqNoNewByTime) { $histN = [Math]::Min($histN, 1) }
        # 一次性重建锚点：旧锚点已备份/清空，本轮只读当前屏，不补扫。
        if ($RebaselineAnchors) { $histN = 0 }
        # 不翻的三种情况：① 不在白名单（R5）② 当前屏就是上次的记录（文本）③ 时间上也没有新消息（R4）
        if (-not $preHit -or $qqNoNewByTime) { $histN = 0 }
        if (-not $preHit) {
          Log ("  目标 y={0} 头部'{1}' 不在白名单 → 不翻历史，直接去找白名单群" -f $Target.y, $v3.header)
        }
        $histNotches = if ($cfg.PSObject.Properties['qqHistoryNotches']) { [int]$cfg.qqHistoryNotches } else { 3 }
        $histSettle = if ($cfg.PSObject.Properties['qqHistorySettleMs']) { [int]$cfg.qqHistorySettleMs } else { 600 }
        $histMax = if ($cfg.PSObject.Properties['qqHistoryMaxLines']) { [int]$cfg.qqHistoryMaxLines } else { 300 }
        $historyWheelAllowed = $false
        $histIncomplete = $false
        $histIncompleteWhy = ''
        if ($histN -gt 0 -and $histNotches -gt 0 -and $v3.chars -ge 4) {
          $historyWheelAllowed = [bool](Test-QqWheelAllowedWithFront -Area 'chat')
          if (-not $historyWheelAllowed) { Log '  往期滚动：聊天区滚轮点被遮挡或不归 QQ → 未发滚轮，历史补扫未完成' }
        }
        if ($historyWheelAllowed) {
          Log ("  往期滚动：目标=翻到上次记录的边界（上限 {0} 屏）" -f $histN)
          $screens = @(, @($v3.lines))
          $scrolled = 0
          for ($hi = 1; $hi -le $histN; $hi++) {
            try {
              [void](Invoke-QqChatWheel -Ctx $ctx -Notches (-$histNotches) -SettleMs $histSettle)
              $ph = Join-Path $shotDir ('qq-hist-{0}.png' -f $hi)
              $sh = Get-QqShot -Ctx $ctx -Path $ph -OcrUpscale $script:QqChatUpscale
              $vh = Get-QqChatView -Ctx $ctx -Rows $sh.rows
              # 标题/截图只决定“这一屏能不能用”，不是输入安全违规：
              #   OCR 抖动、空帧都会让标题对不上，但已确认的首屏内容仍然有效。
              #   因此安全降级（停止补扫、保留首屏、不推进锚点），不再整轮崩溃。
              if (-not $sh.ok) { $histIncomplete = $true; $histIncompleteWhy = ('第 {0} 屏截图失败' -f $hi); break }
              if ([string]::IsNullOrWhiteSpace($vh.header)) { $histIncomplete = $true; $histIncompleteWhy = ('第 {0} 屏读不到标题' -f $hi); break }
              if ((Norm $vh.header) -ne (Norm $v3.header)) {
                $histIncomplete = $true
                $histIncompleteWhy = ('第 {0} 屏标题变为「{1}」' -f $hi, $vh.header)
                break
              }
              $scrolled++
              if ($vh.chars -lt 4) { Log ('  往期滚动：第 {0} 屏读不到内容（可能到顶）→ 停止' -f $hi); break }
              # 到顶判断跟**上一屏**比（$screens 最后一项），不是最新那一屏：
              # 以前比 $screens[0]，翻到第 3 屏以后到顶也发现不了，会白滚到硬上限。
              # ⚠️ 2026-11-23：$vh.lines 是 **OCR 行对象**，pscustomobject 的 ToString() 是空串，
              #   直接 `-join` 两边都是空的 → 每屏都被判成"与上一屏相同"，翻一屏就停（还以为到顶了）。
              $vhSig = ((@($vh.lines) | ForEach-Object { Get-ChatLineText $_ }) -join "`n")
              $prevSig = ((@($screens[$screens.Count - 1]) | ForEach-Object { Get-ChatLineText $_ }) -join "`n")
              if ($vhSig -eq $prevSig) { Log ('  往期滚动：第 {0} 屏与上一屏相同（没滚动/到顶）→ 停止' -f $hi); break }
              # 2026-12-05：模糊重叠校验——两屏至少要有一条相同的消息。
              #   接不上说明滚过头/跳屏：标记未完成、保留首屏，不硬合并，也不推进锚点。
              $vhOverlap = Test-ChatScreenOverlap -Previous @($screens[$screens.Count - 1]) -Current @($vh.lines)
              if ($vhOverlap -lt 1) {
                $histIncomplete = $true
                $histIncompleteWhy = ('第 {0} 屏与上一屏没有重叠（可能滚过头）' -f $hi)
                Log ('  往期滚动：' + $histIncompleteWhy + ' → 停止补扫，保留首屏')
                break
              }
              Log ('  往期重叠：第 {0} 屏与上一屏模糊匹配 {1} 行' -f $hi, $vhOverlap)
              # 停止条件（2026-10-27）：文本命中 **或** 时间越过锚点。
              #   原来只有文本判据 —— OCR 抖一两个字就永远命不中，于是白滚到硬上限 40 屏。
              $vhHitText = Test-QqHistoryTextBoundary -Lines @($vh.lines) -Anchors $qqAnchors
              $vhHitTime = $false
              if ($qqAnchorTime) {
                $vhTimes = Get-ChatTimesFromLines -Lines @($vh.lines) -Now (Get-PassNow)
                $vhHitTime = [bool]($vhTimes.oldest -and ($vhTimes.oldest -le $qqAnchorTime))
                if ($vhHitTime) { $vhHitWhy = ('时间越过：本屏最旧 {0:MM-dd HH:mm} ≤ 锚点 {1:MM-dd HH:mm}' -f $vhTimes.oldest, $qqAnchorTime) }
              }
              if ($vhHitText -or $vhHitTime) {
                $histHit = $true
                $screens += , @($vh.lines)
                $whyStop = @()
                if ($vhHitText) { $whyStop += '文本命中锚点' }
                if ($vhHitTime) { $whyStop += $vhHitWhy }
                Log ('  往期滚动：第 {0} 屏到达上次记录的边界（{1}）→ 停止' -f $hi, ($whyStop -join '；'))
                break
              }
              $screens += , @($vh.lines)
            } catch {
              Log ('  往期滚动第 {0} 屏失败：{1}' -f $hi, $_.Exception.Message)
              throw   # 安全失败终止本轮，不恢复滚动、不写锚点、不继续点群
            }
          }
          # 2026-12-05：翻到上限/循环结束仍没碰到锚点 → 不能把锚点往前挪，否则中间没读的那段
          #   会被永久跳过。标记未完成，下一轮从原锚点重试。
          if ($hadAnchor -and $scrolled -gt 0 -and -not $histHit -and -not $histIncomplete) {
            $histIncomplete = $true
            $histIncompleteWhy = ('翻到上限 {0} 屏仍未碰到锚点' -f $histN)
            Log ('  往期滚动：' + $histIncompleteWhy + ' → 本轮不推进锚点，下轮从原处重试')
          }
          # 不管补扫是否完成，都先把聊天区滚回底部，避免界面停在历史中间。
          if ($scrolled -gt 0 -and (Test-QqWheelAllowed -Area 'chat')) {
            [void](Invoke-QqChatWheel -Ctx $ctx -Notches ($histNotches * $scrolled + 2) -SettleMs 400)
          }
          if ($histIncomplete) {
            Log ('  往期滚动：{0} → 停止补扫；保留已确认首屏 {1} 字，本轮不推进锚点' -f $histIncompleteWhy, $v3.chars)
          } elseif ($scrolled -gt 0) {
            $mergedLines = Merge-ChatScreens -Screens $screens -Header $v3.header -MaxLines $histMax -Log { param($m) Log $m }
            # 2026-12-05：合并达到 MaxLines 上限 = 最老的一部分可能被截断（Merge 保留的是最新 N 行）。
            #   这时不能把锚点往前挪，否则没写进 spool 的那段会被永久跳过；保留首屏，下轮重试。
            if (@($mergedLines).Count -ge $histMax) {
              $histIncomplete = $true
              $histIncompleteWhy = ('合并达到 MaxLines 上限（{0} 行，可能截断）' -f $histMax)
              Log ('  往期滚动：' + $histIncompleteWhy + ' → 保留首屏，本轮不推进锚点')
            } else {
              # ⚠️ 2026-11-23：$mergedLines 是行对象，不能直接 -join（会得到空正文）。一律取 .text。
              $mergedText = ((@($mergedLines) | ForEach-Object { Get-ChatLineText $_ }) -join "`n").Trim()
              if ($mergedText.Length -lt 4 -and @($mergedLines).Count -gt 0) {
                Log ('  ⚠️ 合并后正文为空（{0} 行取不到文本）→ 保留首屏正文 {1} 字，不写空正文' -f @($mergedLines).Count, $v3.chars)
              } else {
                $v3 = [pscustomobject]@{ text = $mergedText; header = $v3.header; chars = $mergedText.Length; lines = $mergedLines }
              }
              Log ('  往期滚动：翻了 {0} 屏 → 合并 {1} 行 / {2} 字（已滚回底部）' -f $scrolled, @($mergedLines).Count, $v3.chars)
            }
          }
        }
        Restore-QqFront   # 历史补扫结束（含"没敢滚"的情况）→ 立刻还原窗口层次
        $h3 = ''
        foreach ($g in $wl) { if (Test-QqHeaderExact -Name $v3.header -Pattern $g) { $h3 = $g } }
        # 列表行只能候选，不能替代聊天头部确认；头部读不清就放弃，避免错误群归属。
        if (-not $h3) { Log ("  目标 y={0} → 头部'{1}' 未严格确认，跳过" -f $Target.y, $v3.header) }
        elseif ($v3.chars -lt 4) { Log ("  目标 y={0} → {1} 正文太短（{2} 字），跳过" -f $Target.y, $h3, $v3.chars); $h3 = '' }
        return [pscustomobject]@{ hit = $h3; text = $v3.text; header = $v3.header; chars = $v3.chars; lines = $v3.lines; rowName = ([string]$Target.name); historyComplete = (-not $histIncomplete); anchorHit = [bool]$histHit; anchorScreens = [int]$scrolled; anchorTime = $qqAnchorTime }
      }

      # 判断一条读取结果是否要收下：哈希写进 $newState（哈希表是可变的，能跨作用域生效），
      # 但**新记录对象要 return 给调用方**去 append —— 因为嵌套函数里 `$数组 += x` 只重绑本地副本，
      # 外层数组不会变（实测：日志说"收下"，spool 一行没写）。
      function Add-QqResult {
        param($Result)
        if (-not $Result.hit -or $Result.chars -lt 4) { return $null }
        # 身份和正文已确认即算读到；业务关键词过滤只决定是否写入消息。
        $logicalKey = Get-QqLogicalKey -Alias $Result.hit -Groups $coverageGroups
        $foundGroups[$logicalKey] = $true
        $script:QqRoundFound[$logicalKey] = $true
        $ruleR = Get-ChatRule -Name $Result.hit -Rules $chatRules -DefaultMode 'all' -DefaultKeywords @()
        # 2026-10-26：改用 Test-BroadcastKeyword —— 内置"告知所有人"全套词 + OCR 容错，
        # 配置里的 keywords 作为附加词（短词/完整名写哪种白名单都适用）。
        if ($ruleR.mode -ne 'all' -and -not (Test-BroadcastKeyword -Text $Result.text -ExtraKeywords $ruleR.keywords)) {
          Log ("  {0} 按规则只采[{1}]，本条没命中 → 不收" -f $Result.hit, (@(Get-BroadcastKeywords) + @($ruleR.keywords) -join '/'))
          return $null
        }
        # 2026-12-05：锚点 = 上次读到的**最新边界**（最新 6 行 + 最新时间），
        #   并且必须在内容 hash 判断**之前**保存。原来放在 hash 早退之后：
        #   内容没变化的群锚点永远不前进；存最旧 3 行又会每小时重读 20-27 屏。
        $recTimes = Get-ChatTimesFromLines -Lines @($Result.lines) -Now (Get-PassNow)
        $histCompleteForAnchor = if ($Result.PSObject.Properties['historyComplete']) { [bool]$Result.historyComplete } else { $true }
        if ($histCompleteForAnchor -and -not $Peek) {
          try {
            $anchorAll = @($Result.lines | ForEach-Object { if ($_ -is [string]) { $_ } else { [string]$_.text } } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            $anchorKeep = @($anchorAll | Where-Object {
              $t = ([string]$_ -replace '\s', '')
              # 排除纯 UI/公告行；短行（“好的”“收到”）不单独当锚点。
              $t.Length -ge 6 -and $t -notmatch '^(群公告|群聊成员|群成员|公告|置顶|以下为群公告)'
            })
            if ($anchorKeep.Count -eq 0) { $anchorKeep = $anchorAll }
            $take = [Math]::Min(6, $anchorKeep.Count)
            if ($take -gt 0) {
              $tail = @($anchorKeep[($anchorKeep.Count - $take)..($anchorKeep.Count - 1)])
              $stable = Get-ChatStableKey -Name $Result.header -Whitelist @($wl)
              Save-ChatAnchors -AnchorFile (Join-Path $stateDir 'seen-anchors.txt') -Key ('qq|' + $stable) `
                -Lines $tail -Take 6 -ConsolidateFuzzy $stable -ConsolidateWhitelist @($wl) -Time $recTimes.newest
            }
          } catch { }
        }
        Log ("  [锚点] {0} hit={1} screens={2} time={3} saved={4}" -f $Result.hit, [bool]$Result.anchorHit, [int]$Result.anchorScreens, $(if ($Result.anchorTime) { $Result.anchorTime.ToString('MM-dd HH:mm') } else { 'null' }), [bool]$histCompleteForAnchor)
        try {
          $line = (Get-Date).ToString('o') + "`tqq`t" + $Result.hit + "`t" + [bool]$Result.anchorHit + "`t" + [int]$Result.anchorScreens + "`t" + $(if ($Result.anchorTime) { $Result.anchorTime.ToString('o') } else { '' }) + "`t" + [bool]$histCompleteForAnchor + "`n"
          [IO.File]::AppendAllText((Join-Path $stateDir 'anchor-state.tsv'), $line, (New-Object Text.UTF8Encoding($false)))
        } catch { }
        $hh = [BitConverter]::ToString($md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($Result.text))) -replace '-', ''
        # 去重要同时看"本轮已经收过的"（$newState）和"上一轮落盘的"（$state）——
        # 只看 $state 的话，同一个群在同一轮里被读两次（比如"当前已打开"+"点开候选"）会写两条重复记录。
        $prevHash = $null
        $key = 'maa|' + $Result.hit
        if ($newState.ContainsKey($key)) { $prevHash = $newState[$key] }
        elseif ($state.ContainsKey($key)) { $prevHash = $state[$key] }
        if ($prevHash -eq $hh) {
          Log ("  {0} 内容没变化，跳过" -f $Result.hit)
          return $null
        }
        # 2026-12-28：模糊去重（OCR 抖动）。同一屏每轮 OCR 都会差几个字 → hash 变 → 重复写记录。
        #   按"行"比较：本轮没有一行是上轮没见过的（相似度 80% 以内都算同一行）就跳过。
        $lineKey = 'lastLines|' + $Result.hit
        $prevLinesRaw = ''
        if ($newState.ContainsKey($lineKey)) { $prevLinesRaw = [string]$newState[$lineKey] }
        elseif ($state.ContainsKey($lineKey)) { $prevLinesRaw = [string]$state[$lineKey] }
        $allCur = @()
        foreach ($ln0 in ($Result.text -split "`n")) {
          $n0 = Norm $ln0
          if ($n0.Length -ge 4) { $allCur += $n0 }
        }
        $allCur = @($allCur | Select-Object -Unique)
        # 取**最后 80 行**（最新消息在底部）；老消息被滚动上去不参与比较
        $curLines = if ($allCur.Count -gt 80) { @($allCur[($allCur.Count - 80)..($allCur.Count - 1)]) } else { $allCur }
        if ($prevLinesRaw -and $curLines.Count -gt 0) {
          $prevLines = @($prevLinesRaw -split "`n" | Where-Object { $_ })
          $newLineCount = 0
          foreach ($cl in $curLines) {
            $matched = $false
            foreach ($pl in $prevLines) {
              $minLen = [Math]::Min($cl.Length, $pl.Length)
              if ([Math]::Abs($cl.Length - $pl.Length) -gt [Math]::Max(1, [int][Math]::Floor($minLen * 0.2))) { continue }
              if (Test-ChatTextSimilar -A $cl -B $pl -MinRatio 0.8) { $matched = $true; break }
            }
            if (-not $matched) { $newLineCount++ }
          }
          if ($newLineCount -eq 0) {
            Log ("  {0} 内容没变化（模糊去重：OCR 抖动，{1} 行都与上轮相似），跳过" -f $Result.hit, $curLines.Count)
            $newState[$lineKey] = ($curLines -join "`n")
            return $null
          }
          Log ("  {0} 有 {1} 行新内容（模糊去重）" -f $Result.hit, $newLineCount)
        }
        $newState[('maa|' + $Result.hit)] = $hh
        if ($curLines.Count -gt 0) { $newState[$lineKey] = ($curLines -join "`n") }
        Log ("  {0} → 收下 {1} 字" -f $Result.hit, $Result.chars)
        # 群名（写进 chat 字段）优先用"头部 OCR 认出来的"；头部是乱码时（实测示例群I被读成
        # "确定选鞅剁瞬翦，我们不会干涉特别多，"）退回**列表行名**，别把乱码写进待办。
        $chatName = $Result.header
        if ($Result.rowName) {
          $hdrRaw = [string]$Result.header
          $rowRaw = [string]$Result.rowName
          $hdrNorm = Norm $hdrRaw
          $rowNorm = Norm $rowRaw
          # ⚠️ 判"带不带冒号"必须用**原始串**：Norm 会把 ：: ，。 等标点全删掉，
          #   用 Norm 后的串判断永远为 false（实测踩过这个坑）。
          # 头部不可信：空/乱码、不含白名单词、带冒号（说明读到的是预览行）、明显过长。
          # 实测头部被读成"示例学校新闻栏目编导莹钍：剧场票“．"——它包含"示例学校新闻"，
          # 只判断"含不含白名单词"会误判为可信，于是把预览行当群名写进待办。
          $hdrBad = ($hdrNorm.Length -lt 2) -or
                    (-not $hdrNorm.Contains((Norm $Result.hit))) -or
                    $hdrRaw.Contains('：') -or $hdrRaw.Contains(':') -or
                    ($hdrNorm.Length -gt 24)
          if ($hdrBad) {
            $chatName = $rowRaw
            if ($rowRaw.Contains('：') -or $rowRaw.Contains(':') -or $rowNorm.Length -gt 24) { $chatName = $Result.hit }
          }
        }
        # 锚点已在上面（hash 判断之前）保存；这里只保留发送时间。
        # R6（2026-10-27）：消息的**发送时间**单独结构化（以前只有正文第一行的 "昨天19：22"，下游没法用）。
        #   text 保持原样不动（下游提示词不用改），只多一个 sendTime 字段。
        $sendIso = if ($recTimes.oldest) { $recTimes.oldest.ToString('o') } else { $null }
        return [ordered]@{
          kind = 'chat'; ts = (Get-Date).ToString('o'); source = 'qq-maa'
          chat = $chatName; expected = $Result.hit; verified = $true; changed = $true
          sendTime = $sendIso
          text = ($chatName + "`n" + $Result.text)
          lines = @($Result.lines | ForEach-Object { [ordered]@{ x = $_.x; y = $_.y; t = (Format-OcrText ([string]$_.text)) } })
        }
      }

      # 从一屏 OCR 里挑出"要点的行" —— **每行最多一个点击点**（QQ 里对已选中会话再点一下会取消选中！）
      # 选点规则：优先"名字+偏移"（实测点开正确）；只有当它和别的行的网格中心撞车时才用网格中心。
      function Get-QqTargets {
        param($RowsIn)
        $TS_TOL = 20
        $gridYs = @($RowsIn | ForEach-Object { $_.y })
        $ts = @()
        foreach ($r in $RowsIn) {
          # 2026-10-26：跳过「群助手」这一行。它不是群，是导航入口 —— 点进去会把整轮带进
          # 子列表，之后所有点击都落在子列表里，白名单群全漏（实测：点了它之后"示例群I"没采到，
          # 兜底时抓到的也是子列表的会话）。
          if ((Norm $r.name) -like '*群助手*') { continue }
          # 2026-12-28：名字带冒号 = "发送人：内容"的预览行。scanAllRows=true 时歧义行也会被点，
          #   实测 '25新闻某同学：超人频j首屮新啦、' 被点后打开的是「群助手」→ 别的对话。
          #   预览行一律不点（不论有没有命中白名单）。
          if (([string]$r.name) -match '[:：]') {
            Log ("  [跳过·疑似预览行] '{0}'" -f $r.name)
            continue
          }
          $pre = @($wl | Where-Object { Test-QqPrefix -name $r.name -pattern $_ })
          # 2026-12-28：名字带冒号/预览特征的，几乎一定是"发送人：内容"的预览行，不是群名。
          #   以前只按前缀粗筛，预览行里带白名单词（如"示例部门副部孙：小红书更新"）也会被点，
          #   点开常常落到相邻的另一个会话上（日志：标题与目标不符 → 示例学校新闻后期组长示例成员E）。
          #   这里在点击前就跳过，不再拿预览行去点。
          if ($pre.Count -gt 0 -and (Test-QqCandidateLikelyPreview -Name ([string]$r.name) -Guess ($pre -join '/') -Whitelist @($wl))) {
            Log ("  [跳过·疑似预览行] '{0}'（命中 {1}，但名字带冒号/预览特征）" -f $r.name, ($pre -join '/'))
            continue
          }
          # scanAllRows 仍兜底 OCR 漏名，但不再点击每条普通非白名单行：
          #   · 缺失/极短文字、仅读到一条 OCR 行、明显像预览/时间戳的行保留为“歧义候选”；
          #   · 有正常长度、无预览特征且不匹配白名单的名字视为明确无关，跳过；
          # 点开后的聊天头部仍是唯一白名单确认，歧义候选不会直接写入记录。
          $scanAll = if ($cfg.PSObject.Properties['scanAllRows']) { [bool]$cfg.scanAllRows } else { $false }
          if ($pre.Count -eq 0) {
            if (-not $scanAll) { continue }
            # ⚠️ 不能把 preview-only 当作明确无关：会话名 OCR 漏失时常只剩预览，留作受限兜底。
            $rawName = [string]$r.name
            $normName = Norm $rawName
            $textsN = if ($r.PSObject.Properties['texts']) { @($r.texts | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }) } else { @() }
            $hasPreviewMark = $rawName -match '[：:，,。！？!?…~]' -or
                              $rawName -match '^(今天|昨天|星期[一二三四五六日天]|周[一二三四五六日天]|\d{1,2}[:：]\d{1,2})'
            # 2026-12-28：收紧歧义候选。只在“名字根本没读出来”（≤2 字）或“整行只读到一条 OCR 行”
            #   （名字漏失、只剩预览）时才点。原来把“带标点 / 长度>18”的可读名字也当歧义候选去点，
            #   实测点到 YEU粥粥粥？！蟑螂聚集地（65）、就叫我小柯吧、我的电量 等私人会话
            #   （被 QQ 标成已读），还多次点到群助手、要退回列表。这些名字可读且不含任何白名单词，
            #   没有理由点；真正 OCR 掉名字的行靠上面两个条件仍会被点到。
            $ambiguous = ($normName.Length -le 2) -or ($textsN.Count -le 1)
            if (-not $ambiguous) {
              if ($hasPreviewMark -or ($normName.Length -gt 18)) {
                Log ("  [跳过·歧义行] '{0}'（名字可读且非白名单，不盲点）" -f $rawName)
              }
              continue
            }
            # ⚠️ 2026-10-15 修：避免使用未赋值作用域变量作为边界；末行只在截图边缘跳过。
            if ($ctx -and $r.y -gt ($ctx.captureH * 0.95)) { continue }
          }
          # 优先用"该行文字定位"的 clickY（与行距/缩放无关）；没有才退回网格推算
          if ($r.clickY) {
            $y = [int]$r.clickY; $which = '文字定位'
          } else {
            $candY = $r.y + $nameOffset
            $hitNeighbor = @($gridYs | Where-Object { $_ -ne $r.y -and [Math]::Abs($_ - $candY) -lt $TS_TOL }).Count -gt 0
            if ($hitNeighbor) { $y = $r.y; $which = '网格中心' } else { $y = $candY; $which = '名字+偏移' }
          }
          if (@($ts | Where-Object { [Math]::Abs($_.y - $y) -lt $TS_TOL }).Count -gt 0) { continue }
          $ts += [pscustomobject]@{ index = $r.index; y = $y; which = $which; name = $r.name; guess = ($pre -join '/') }
        }
        return , $ts
      }

      # 采集一屏候选：截图 → 解析候选行 → 逐个点开读 → 收记录；返回找到的群数
      function Invoke-QqScreen {
        param($Settle, [int]$MaxTargets = 0)
        $shotT = Get-QqShot -Ctx $ctx -Path (Join-Path $shotDir 'qq-maa-list.png')
        # 用校准过的行距/首行（Get-QqGridAuto 在 Maa pass 开头算好的 $script:QqPitch / QqFirstY）
        $rowsT = Get-QqSessionRows -Ctx $ctx -Rows $shotT.rows -MaxRows ([int]$(if ($cfg.autoReadMaxRows) { $cfg.autoReadMaxRows } else { 12 })) -RowHeightOverride $script:QqPitch -FirstRowYOverride $script:QqFirstY
        $ts = Get-QqTargets -RowsIn $rowsT
        if ($MaxTargets -gt 0 -and $ts.Count -gt $MaxTargets) { $ts = @($ts | Select-Object -First $MaxTargets) }
        if (-not ($NoAutoClick -or $ReadOpen) -and -not (Test-QqListClickAllowed -ListReady ([bool]$script:QqListReady) -StopScreen ([bool]$script:QqStopScreenOnClickNoChange) -NoAutoClick ([bool]$NoAutoClick) -ReadOpen ([bool]$ReadOpen))) {
          $why = if ($script:QqStopScreenOnClickNoChange) { '上一个点击的状态未切换/未确认' } else { '列表归位未确认' }
          Log ("  [列表/点击状态保护] {0}；候选 {1} 个不再点击，只读当前已打开会话" -f $why,$ts.Count)
          return 0
        }
        Log ("  本屏候选 {0} 个（每行只点一次）" -f $ts.Count)
        $found = 0
        foreach ($t in $ts) {
          if (-not (Test-QqListClickAllowed -ListReady ([bool]$script:QqListReady) -StopScreen ([bool]$script:QqStopScreenOnClickNoChange) -NoAutoClick ([bool]$NoAutoClick) -ReadOpen ([bool]$ReadOpen))) {
            Log ("  [点击停止] 状态闸门触发，本屏剩余 {0} 个候选不再点击" -f ([Math]::Max(0,$ts.Count - $found)))
            break
          }
          $script:QqDoneYs += $t.y
          $r = Read-QqTarget -Target $t -Settle $Settle
          if ($r -and $r.stopScreen) {
            Log ("  [点击停止] 候选「{0}」的界面状态未确认；本屏剩余 {1} 个候选全部跳过" -f $t.name,([Math]::Max(0,$ts.Count - ($found+1))))
            break
          }
          if ($r -and $r.renderEmpty) {
            Log ("  [候选跳过] 空渲染且行名像联系人/预览；继续下一个候选「{0}」" -f $t.name)
            continue
          }
          if ($r -and $r.sameCurrentChat) {
            # 当前聊天本就已选中：复用本轮初始屏读取结果，不重点击，也不把它算成“没切换”。
            $sameView = $script:QqInitialChatView
            $sameResult = [pscustomobject]@{ hit=''; text=$sameView.text; header=$sameView.header; chars=$sameView.chars; lines=$sameView.lines; rowName=$t.name }
            foreach($gSame in $wl){ if(Test-QqHeaderExact -Name $sameView.header -Pattern $gSame){$sameResult.hit=$gSame;break} }
            $rec = Add-QqResult -Result $sameResult
            if($rec){$script:QqPendingRecords += ,$rec;$found++}
            continue
          }
          $rec = Add-QqResult -Result $r
          if ($rec) { $script:QqPendingRecords += , $rec; $found++ }
        }
        return $found
      }
      # 记录"本轮已经点过的 y"（$script: 作用域，函数里也要能加）：即使列表重排/滚动后再解析，
      # 也不会对同一行点第二次 —— 对已选中的 QQ 会话再点一下会把聊天区点空。
      $script:QqDoneYs = @()
      # 兜底专用去重集合（2026-10-26）：兜底**允许再点一次正常路径点过的行**。
      # 为什么：正常路径按"网格行名"判定，网格错位时行名会取到预览行 → 明明点开了示例群I，
      # 却因为名字对不上而丢弃；兜底用**原始 OCR 行**匹配（"第 一 次 月 视 频"），
      # 若沿用 QqDoneYs 就会被"已点过"挡掉，兜底形同虚设。
      $script:QqFallbackYs = @()

      # ① 先处理当前这一屏
      [void](Invoke-QqScreen -Settle $settle)

      # ② 再滚回列表顶部读一屏（可选；实测回滚不稳定，默认关）
      $topPass = if ($cfg.PSObject.Properties['topPassScroll']) { [int]$cfg.topPassScroll } else { 0 }
      if ($script:QqListReady -and -not $script:QqStopScreenOnClickNoChange -and $topPass -gt 0) {
        $missingTop = @(Get-QqMissingAliases -Groups $coverageGroups -Found $foundGroups)
        if ($missingTop.Count -gt 0) {
          Log ("  回到顶部再读一屏（还缺：{0}）" -f ($missingTop -join '、'))
          [void](Invoke-QqScrollList -Ctx $ctx -Direction 'up' -Times $topPass -SettleMs 500)
          Start-Sleep -Milliseconds 1200
          [void](Invoke-QqScreen -Settle $settle)
        }
      }
      # ③ 滚动找群：首屏没看到的白名单群，用**真实滚轮**把列表翻出来（用户要求）
      #
      # 为什么不用 Maa 的滚动：实测 MaaControllerPostScroll 用 2/4/32/64/128/256 六种输入法
      # **全部返回 True 但 QQ 列表纹丝不动**；真实滚轮事件（mouse_event WHEEL）才有效。
      # 滚轮需要光标在列表上，Invoke-QqWheel 会临时移过去、滚完还原。
      $scrollSearchSteps = if ($cfg.PSObject.Properties['scrollSearchSteps']) { [int]$cfg.scrollSearchSteps } else { 8 }
      # 2026-11-17：门禁只算一次（被遮就先临时置顶再试），下面两处都看这个结果，
      #   不能像原来那样把 Test-QqWheelAllowed 调两遍——那样会在置顶/还原之间反复抖动。
      $listWheelOk = $false
      if ($script:QqListReady -and -not $script:QqStopScreenOnClickNoChange -and -not ($NoAutoClick -or $ReadOpen) -and $scrollSearchSteps -gt 0) {
        $listWheelOk = [bool](Test-QqWheelAllowedWithFront -Area 'list')
      }
      if ($script:QqListReady -and -not $script:QqStopScreenOnClickNoChange -and -not ($NoAutoClick -or $ReadOpen) -and $scrollSearchSteps -gt 0 -and -not $listWheelOk) {
        Log '  列表滚动点被遮住 → 跳过"滚动找群"，只读当前可见屏'
      }
      if ($listWheelOk) {
        $missingNow = @(Get-QqMissingAliases -Groups $coverageGroups -Found $foundGroups)
        if ($missingNow.Count -gt 0) {
          Log ("  滚动找群：还缺 {0}（最多滚 {1} 步，每步 2 格）" -f ($missingNow -join '、'), $scrollSearchSteps)
          $rolled = 0
          $rejectedNames = @()
          $searchPrevSig = ''; $searchStableSteps = 0
          for ($step = 1; $step -le $scrollSearchSteps; $step++) {
            if ($script:QqStopScreenOnClickNoChange) { Log '    点击状态未确认，停止后续滚动搜索'; break }
            [void](Invoke-QqWheel -Ctx $ctx -Notches 2)
            $rolled += 2
            $s5 = Get-QqShot -Ctx $ctx -Path (Join-Path $shotDir 'qq-maa-list.png')
            $searchSig = ConvertTo-QqListSignature -Rows @($s5.rows) -CaptureW ([double]$ctx.captureW) -CaptureH ([double]$ctx.captureH) -XFrom ([double]$cfg.sessionXFrom) -XTo ([double]$cfg.sessionXTo)
            if ($searchSig -and $searchSig -eq $searchPrevSig) { $searchStableSteps++ } else { $searchStableSteps=0 }
            $searchPrevSig=$searchSig
            if ($searchStableSteps -ge 2) { Log ("    列表签名连续 {0} 步不变，判定已到底，停止继续下滚" -f $searchStableSteps); break }
            $auto5 = Get-QqGridAuto -Ctx $ctx -Rows $s5.rows -Whitelist $missingNow -MaxRows $maxRows
            $rows5 = $auto5.rows
            # 只挑"还没读到的那些群"对应的行（列表已滚动，y 位置的含义变了，所以不能沿用 $script:QqDoneYs）
            $t5 = @()
            foreach ($r in $rows5) {
              $pre = @($missingNow | Where-Object { Test-QqPrefix -name $r.name -pattern $_ })
              if ($pre.Count -eq 0) { continue }
              # 2026-12-28：滚动找群同样跳过"预览行"（名字带冒号/预览特征），避免点到相邻的个人会话
              if (Test-QqCandidateLikelyPreview -Name ([string]$r.name) -Guess ($pre -join '/') -Whitelist @($wl)) {
                Log ("    [跳过·疑似预览行] '{0}'（命中 {1}）" -f $r.name, ($pre -join '/'))
                continue
              }
              # 过滤①：白名单里带数字的，行名必须**精确**含那段数字（OCR 对数字很准；实测不加这条会把
              #          "2020级初三9班" 当成 "2026级…" 的候选）
              $pre = @($pre | Where-Object {
                  $dg = [regex]::Matches((Norm $_), '\d{2,}') | ForEach-Object { $_.Value }
                  ($dg.Count -eq 0) -or (@($dg | Where-Object { (Norm $r.name).Contains($_) }).Count -eq $dg.Count)
                })
              if ($pre.Count -eq 0) { continue }
              # 过滤②：这一轮已经点过、且头部不是白名单群的那些"行名"不再重复点
              #         （实测：'某学校．' 被连点三次，每次都是"…临时会话"）
              $rn = Norm $r.name
              if (@($rejectedNames | Where-Object { $w = $_; $rn.Length -ge 2 -and ($w.StartsWith($rn) -or $rn.StartsWith($w)) }).Count -gt 0) { continue }
              if ($r.clickY) { $y = [int]$r.clickY }
              else {
                $candY = $r.y + $nameOffset
                $gridYs = @($rows5 | ForEach-Object { $_.y })
                $hitNeighbor = @($gridYs | Where-Object { $_ -ne $r.y -and [Math]::Abs($_ - $candY) -lt 20 }).Count -gt 0
                $y = if ($hitNeighbor) { $r.y } else { $candY }
              }
              if (@($t5 | Where-Object { [Math]::Abs($_.y - $y) -lt 20 }).Count -gt 0) { continue }
              $t5 += [pscustomobject]@{ index = $r.index; y = $y; which = $(if ($hitNeighbor) { '网格中心' } else { '名字+偏移' }); name = $r.name; guess = ($pre -join '/') }
            }
            foreach ($t in $t5) {
              Log ("    滚动第 {0} 步看到候选 '{1}' → 点开读" -f $step, $t.name)
              $r5 = Read-QqTarget -Target $t -Settle $settle
              if ($r5.hit) {
                $rec5 = Add-QqResult -Result $r5
                if ($rec5) { $script:QqPendingRecords += , $rec5 }
              } else {
                $rejectedNames += (Norm $t.name)   # 记住这行不是白名单群，本轮别再点同类行
              }
            }
            $missingNow = @(Get-QqMissingAliases -Groups $coverageGroups -Found $foundGroups)
            if ($missingNow.Count -eq 0) { Log ("    滚动 {0} 步后白名单群全部找到" -f $step); break }
            # 一步都没看到候选就继续滚；连续 3 步无候选说明到底了
            if ($t5.Count -eq 0 -and $step -ge 3) { Log '    连续滚动都没看到候选（可能已到底）'; }
          }
          if ($rolled -gt 0 -and (Test-QqWheelAllowed)) {
            [void](Invoke-QqWheel -Ctx $ctx -Notches (-$rolled))
            Log ("    已把列表滚回原位（向上 {0} 格）" -f $rolled)
          }
        }
      }
      Restore-QqFront   # 滚动找群结束 → 还原窗口层次（兜底：下面还有一处、入口层还有一处）
      $stillMissing = @(Get-QqMissingAliases -Groups $coverageGroups -Found $foundGroups)

      # 兜底（2026-10-26）：OCR 偶尔读到了群名、但 Get-QqSessionRows 的固定行距网格没把它
      #   解析成会话行 → 这个群一次都没被点到（实测 示例群B：原始行明明有「示例群B 有 限 集 团」，
      #   却整轮没点）。这里对还没读到的群，直接按**原始 OCR 行**找关键词，点一次再做头部判定；
      #   点错不记，继续试下一个候选（不影响正常路径）。
      if ($script:QqListReady -and -not $script:QqStopScreenOnClickNoChange -and $stillMissing.Count -gt 0 -and -not ($NoAutoClick -or $ReadOpen)) {
        # 2026-11-17：兜底读的是**整窗屏幕截图**。QQ 被别的窗口盖住时，截到的是别人窗口的内容
        #   （实测：把 DSH 里"…验证班级群能否被读到"这句当成 QQ 列表行，还照着坐标去点）。
        #   所以截屏前先确认 QQ 在最上面；不在就临时置顶，截完（含点击）立刻还原。
        $frontForShot = $false
        try { if (-not (Test-QqWheelAllowed -Area 'list')) { $frontForShot = $true } } catch { }
        if ($frontForShot) {
          Log '  兜底截屏前：QQ 不在最上面 → 临时提到最前（截完立刻还原）'
          $frontForShot = ($null -ne (Enter-QqTempFront -Ctx $ctx))
          Start-Sleep -Milliseconds 120
        }
        try {
          # 兜底用**屏幕截图**（已验证：19:43 那次靠它把 示例群B 和示例群I都补上了）。
          # 为什么不用 Maa 抓图：968x720 的抓图 OCR 会漏行（实测"第 一 次 月 视 频"
          # 整行不存在），屏幕截图 OCR 行数约多一倍，能读到。
          # 坐标换算：屏幕截图坐标 × (抓图/窗口) = 抓图坐标，Maa 点击要抓图坐标。
          $winF = $ctx.win
          $scrF = Get-ScreenRows -Left $winF.x -Top $winF.y -W $winF.w -H $winF.h -Tag 'fallback'
          $raw7 = @($scrF.rows | Sort-Object y)
          $syF = [double]$ctx.captureH / [double]$winF.h
          foreach ($g in $stillMissing) {
            $cands = @($raw7 | Where-Object {
                $t7 = [string]$_.text
                if (($t7 -replace '\s', '').Length -lt 2) { return $false }
                if ($_.y -lt ($winF.h * 0.10) -or $_.y -gt ($winF.h * 0.92)) { return $false }
                if (Test-QqCandidateLikelyPreview -Name $t7 -Guess ([string]$g) -Whitelist @($wl)) { return $false }
                (Test-QqPrefix -name $t7 -pattern $g)
              })
            foreach ($c7 in $cands) {
              if (Test-QqLogicalGroupFound -Alias $g -Groups $coverageGroups -Found $foundGroups) { break }
              # 2026-10-27 修：点击 y 原来固定 +18，实测点在「群名文字」下沿、常常点到空隙，
              #   结果是进了群但读到的是空的/头部认不出（10-26 示例群B 那 13 条记录 10 条正文为空）。
              #   改成 30px（按抓图高度等比：抓图 1065 时实测 +30 能稳定进群并读到内容）。
              $cy = [int][math]::Round($c7.y * $syF) + [int][Math]::Round([double]$ctx.captureH * 0.028)
              # 用兜底专用去重集合：允许再点一次正常路径点过的行（网格错位时那一行会被误判丢弃）
              if (@($script:QqFallbackYs | Where-Object { [Math]::Abs($_ - $cy) -lt 22 }).Count -gt 0) { continue }
              $script:QqFallbackYs += $cy
              Log ("    兜底：原始行 '{0}'（y={1}）→ 点开读" -f $c7.text, $c7.y)
              # guess 传**整个白名单**而不是单个 $g：这样"26示例部门小组"能取到更具体的
              # 「示例部门小组」，不会被「示例部门」抢走（实测两者会撞成同一个群）。
              $r7 = Read-QqTarget -Target ([pscustomobject]@{ index = 0; y = $cy; which = '原始行兜底'; name = $c7.text; guess = ($wl -join '/') }) -Settle $settle
              if ($r7.hit) {
                $rec7 = Add-QqResult -Result $r7
                if ($rec7) { $script:QqPendingRecords += , $rec7 }
              }
            }
          }
        } catch { Log ('    兜底点击失败：' + $_.Exception.Message) }
        finally { if ($frontForShot) { Restore-QqFront } }   # 兜底结束（含失败/异常）一定还原窗口层次
        $stillMissing = @(Get-QqMissingAliases -Groups $coverageGroups -Found $foundGroups)
      }
      if ($stillMissing.Count -gt 0) { Log ("  本轮没读到的逻辑群：" + ((Get-QqMissingLogicalGroups -Groups $coverageGroups -Found $foundGroups | ForEach-Object { Format-QqLogicalGroup $_ }) -join '、')) }
    }

    # 收尾（2026-10-26 用户要求）：采集完如果还停在「群助手」子列表，自动点「返回」回群聊列表；
    # 点完再截一张验证，未见效就如实记日志（不假装成功）。
    # 2026-10-26 后台无感改造：**优先用 Maa 抓图 + Maa 后台点击**（不抢焦点、不动鼠标）。
    #   之前用"屏幕截图 + 真实鼠标"是因为 968x720 的抓图读不到「〈 返回」那一行；
    #   现在抓图是原始分辨率，顶部那行能读到，所以整条收尾链路都能后台完成。
    #   只有抓图完全没看到返回标记、且窗口恰好已在前台时，才补一次屏幕截图（不为它抢焦点）。
    try {
      $winE = $ctx.win
      $endBack = $null; $endSrc = ''
      try {
        $sE = Get-QqShot -Ctx $ctx -Path (Join-Path $shotDir 'qq-end-maa.png')
        $endCapH = [double]$ctx.captureH
        foreach ($r in ($sE.rows | Sort-Object y)) {
          if ($r.y -gt ($endCapH * 0.35)) { continue }
          if ((([string]$r.text) -replace '\s', '') -like '*返回*') { $endBack = $r; $endSrc = '抓图'; break }
        }
      } catch { }
      if (-not $endBack -and [WxNative]::GetForegroundWindow() -eq $winE.hwnd) {
        try {
          $endPass = Get-ScreenRows -Left $winE.x -Top $winE.y -W $winE.w -H $winE.h -Tag 'end'
          foreach ($r in ($endPass.rows | Sort-Object y)) {
            if ($r.y -gt ($winE.h * 0.35)) { continue }
            if ((([string]$r.text) -replace '\s', '') -like '*返回*') { $endBack = $r; $endSrc = '屏幕'; break }
          }
        } catch { }
      }
      if ($endBack) {
        if ($endSrc -eq '抓图') {
          # 抓图坐标 = Maa 点击坐标（两个控制器都设了原始尺寸，1:1）
          $pxE = [int]$endBack.x + 20
          $pyE = [int]$endBack.y + 8
          Log ('  收尾：还停在子列表 → Maa 后台点「返回」({0},{1})' -f $pxE, $pyE)
          [void](Invoke-QqClickRow -Ctx $ctx -Row ([pscustomobject]@{ index = 0; y = $pyE; clickX = $pxE }) -SettleMs 1400)
        } else {
          $pxE = [int]($winE.x + $endBack.x + 20)
          $pyE = [int]($winE.y + $endBack.y + 8)
          Log ('  收尾：还停在子列表 → 真实鼠标点「返回」({0},{1})' -f $pxE, $pyE)
          $savedE = $null
          try { Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue; $savedE = [System.Windows.Forms.Cursor]::Position } catch { }
          [WxNative]::Click($pxE, $pyE)
          Start-Sleep -Milliseconds 150
          if ($savedE) { [void][WxNative]::SetCursorPos($savedE.X, $savedE.Y) }
          Start-Sleep -Milliseconds 1400
        }
        # 验证：再用抓图看还有没有返回标记
        $stillE = 0
        try {
          $sE2 = Get-QqShot -Ctx $ctx -Path (Join-Path $shotDir 'qq-end-maa2.png')
          $stillE = @($sE2.rows | Where-Object { ((([string]$_.text) -replace '\s', '') -like '*返回*') -and $_.y -le ([double]$ctx.captureH * 0.35) }).Count
        } catch { }
        if ($stillE -gt 0) { Log '  收尾：点了「返回」但仍读到返回标记 → 未退回' }
        else { Log '  收尾：已退回群聊列表' }
      }
    } catch { Log ('  收尾自动返回失败：' + $_.Exception.Message) }

    # 收集到的记录是在嵌套函数里产生的（那里不能直接 append 外层数组）→ 这里合并
    # 收尾：把采集前的前台窗口还回去（别让 QQ 一直压着用户的窗口）
    if ($prevFg -and $prevFg -ne [IntPtr]::Zero -and ([WxNative]::GetForegroundWindow() -ne $prevFg)) {
      [void][WxNative]::SetForegroundWindow($prevFg)
      Start-Sleep -Milliseconds 300
    }
    foreach ($pr in @($script:QqPendingRecords)) { if ($pr) { [void]$records.Add($pr) } }
    $script:QqPendingRecords = @()
    $script:QqAbortRecs = $null      # 正常路径已经落盘，别让异常兜底再写一遍
    $script:QqAbortState = $null
    $md5.Dispose()

    if (-not $Peek) {
      foreach ($r in $records) { [void](Write-Record $r) }
      foreach ($k in $newState.Keys) { $state[$k] = $newState[$k] }
      Save-StateMap $state $stateFile
      Log ("本轮写出 {0} 条记录" -f $records.Count)
    } else { Log ("（-Peek：不写；本轮本来会写 {0} 条）" -f $records.Count) }
    return $records.Count
  } finally {
    # ⚠️ 还原 QQ 窗口位置：只要挪过就一定要还原（哪怕中间抛了异常）。
    #    放在 finally 里而不是正常出口，就是为了"采集失败也不会把你的 QQ 留在屏幕外"。
    if ($null -ne $offSaved) {
      try {
        Clear-QqMoveState
        Restore-QqPosition -Hwnd $ctx.win.hwnd -Saved $offSaved
        Log ("  已还原 QQ 窗口位置到 ({0},{1})" -f $offSaved.left, $offSaved.top)
      } catch {
        Log ('  ⚠️ 还原 QQ 窗口位置失败：' + $_.Exception.Message + '（请手动把 QQ 拖回来）')
      }
    }
    Stop-QqRead -Ctx $ctx
    if (-not $SaveShots) {
      foreach ($t in 'qq-maa-list', 'qq-maa-read') {
        Remove-Item -LiteralPath (Join-Path $shotDir ($t + '.png')) -Force -ErrorAction SilentlyContinue
      }
    }
  }
}

# ============ 屏幕截取模式（老办法，兜底） ============
function Get-QqWindowInfo {
  <# QQ 专用窗口信息。
     ⚠️ Get-WxWindowInfo 是微信专用：它内部调 Test-WxTargetWindowIdentity，
     要求进程名是 Weixin/WeChat —— 对 QQ 窗口永远返回 $null。
     2026-12-03 前，QQ 屏幕兜底因此每轮都误判"窗口不可见"，整条兜底等于死了。 #>
  param([Parameter(Mandatory = $true)][IntPtr]$Hwnd)
  try { $rp = Get-WxPhysicalRect -Hwnd $Hwnd } catch { return $null }
  if ($null -eq $rp) { return $null }
  return [pscustomobject]@{
    hwnd = $Hwnd; left = $rp.left; top = $rp.top; width = $rp.width; height = $rp.height
    minimized = [WxNative]::IsMin($Hwnd); visible = [WxNative]::IsWindowVisible($Hwnd)
    dpi = $rp.dpi; dpiAware = [bool]$script:WxDpiAware
  }
}

function Invoke-QqScreenPass {
  # 2026-12-03：屏幕兜底也要用「聊天头部严格匹配」（Test-QqHeaderExact），
  #   而它定义在 maafw-probe\qqread.ps1 里，只有 Maa 模式会加载 → 屏幕模式一走到白名单
  #   判定就报 "无法将 Test-QqHeaderExact 项识别为 cmdlet"。这里按需补载（纯函数定义，无副作用）。
  if (-not (Get-Command Test-QqHeaderExact -ErrorAction SilentlyContinue)) {
    $qr = Join-Path $maaDir 'qqread.ps1'
    if (Test-Path -LiteralPath $qr) { . $qr }
  }
  Log '===== QQ 采集 第 1 轮（屏幕截取模式）====='
  $w = Find-QqMainWindow
  if (-not $w) {
    # 2026-11-06：原来一律写"QQ 未运行"，但实测经常是**进程在跑、只是主面板收进托盘**（vis=False）——
    #   用户看到"QQ 未运行"会说"我 QQ 明明开着"。这里分开说，自检推送才准确。
    $qqProcs = @(Get-Process -Name $cfg.processName -ErrorAction SilentlyContinue)
    $why = if ($qqProcs.Count -gt 0) { 'QQ 主面板没打开（进程在跑，可能收进托盘了）' } else { 'QQ 没运行' }
    # 顺手把候选窗口的可见性打出来：下次再出问题，能一眼看出是"收托盘"(vis=False) 还是"类名/标题变了"(根本没匹配)。
    try {
      $pidsQ = @($qqProcs | ForEach-Object { [UInt32]$_.Id })
      $visCnt = 0; $hidCnt = 0; $otherCnt = 0
      foreach ($ln in [WxNative]::ListQqWindows($pidsQ)) {
        $pp = $ln -split '\|'
        if ($pp[7] -eq $cfg.windowClass -and $pp[8] -eq $cfg.windowTitle) {
          if ($pp[1] -eq 'True') { $visCnt++ } else { $hidCnt++ }
        } else { $otherCnt++ }
      }
      Log ("  [诊断] 匹配类名/标题的窗口：可见 {0} 个、隐藏 {1} 个；其它窗口 {2} 个（进程 {3} 个）" -f $visCnt, $hidCnt, $otherCnt, $qqProcs.Count)
    } catch { }
    Log ('跳过：找不到可采集的 QQ 窗口 —— ' + $why)
    $script:skipNote = $why + '，本轮跳过'
    return 0
  }

  $info = Get-QqWindowInfo -Hwnd $w.hwnd
  $hidden = ($null -eq $info) -or ($info.minimized) -or ($info.width -lt 300) -or ($info.height -lt 250)
  if ($hidden -and $cfg.restoreIfMinimized) {
    Log 'QQ 窗口不可见 → 尝试恢复'
    [void](Restore-WxWindow -Hwnd $w.hwnd)
    Start-Sleep -Milliseconds 1800
    $info = Get-QqWindowInfo -Hwnd $w.hwnd
    $hidden = ($null -eq $info) -or ($info.minimized) -or ($info.width -lt 300) -or ($info.height -lt 250)
  }
  if ($hidden) {
    if ($null -eq $info) {
      Log 'QQ 窗口信息读取失败（窗口可能已销毁）'
    } else {
      Log ("QQ 窗口不可见/过小：visible={0} min={1} {2}x{3}" -f $info.visible, $info.minimized, $info.width, $info.height)
    }
    Log '跳过：QQ 窗口不可见（点托盘图标打开主面板）'
    $script:skipNote = 'QQ 窗口不可见，本轮跳过'; return 0
  }
  Log ("窗口 {0}x{1} @ ({2},{3}) hwnd={4}" -f $info.width, $info.height, $info.left, $info.top, $w.hwnd)

  if ($cfg.topmostWhileCapture) { [void][WxNative]::SetWindowPos($w.hwnd, [IntPtr]::new(-1), 0, 0, 0, 0, 0x0043) }
  Start-Sleep -Milliseconds 1200

  $pass = Get-ScreenRows -Left $info.left -Top $info.top -W $info.width -H $info.height -Tag 'list'
  $rows = $pass.rows
  Log ("窗口内 OCR {0} 行" -f $rows.Count)
  if ($DumpRows) { foreach ($r in ($rows | Sort-Object y)) { Write-Host ("  y={0,4} x={1,4} | {2}" -f $r.y, $r.x, $r.text) } }
  if ($rows.Count -eq 0) {
    if ($cfg.topmostWhileCapture) { [void][WxNative]::SetWindowPos($w.hwnd, [IntPtr]::new(-2), 0, 0, 0, 0, 0x0043) }
    $script:skipNote = 'QQ OCR 为空，本轮环境跳过'
    Log 'OCR 为空，跳过'; return 0
  }

  # ---------- 只读"当前已打开的那个群" ----------
  if ($ReadOpen -or $cfg.openChatOnly) {
    # 2026-10-29：边界改走布局档案（像素常数 × DPI 系数），比例只做兜底 —— 见 wxlib 的 Get-QqLayoutProfile
    $qp = Get-QqLayoutProfile -Win $info -Cfg $cfg
    $header = ''
    foreach ($r in $rows) { if ($r.x -ge $qp.chatX -and $r.y -lt $qp.headerY) { $header = $r.text; break } }
    $chatLines = @($rows | Where-Object { $_.x -ge $qp.chatX -and $_.y -ge ($info.height * [double]$cfg.chatYFrom) } | Sort-Object y)
    $msgText = (($chatLines | ForEach-Object { $_.text }) -join "`n").Trim()
    $wl0 = @($cfg.groupWhitelist | Where-Object { $_ })
    $hit = ''
    foreach ($g in $wl0) { if (Test-QqHeaderExact -Name $header -Pattern $g) { $hit = $g } }
    Log ("当前打开的会话头部='" + $header + "' 命中白名单=" + $(if ($hit) { $hit } else { '否' }) + " 正文 " + $msgText.Length + " 字")
    if ($cfg.topmostWhileCapture) { [void][WxNative]::SetWindowPos($w.hwnd, [IntPtr]::new(-2), 0, 0, 0, 0, 0x0043) }
    if (-not $hit -or $msgText.Length -lt 4) {
      if (-not $Peek -and -not $SaveShots) { Remove-Item -LiteralPath (Join-Path $shotDir 'qq-list.png') -Force -ErrorAction SilentlyContinue }
      $script:skipNote = 'QQ 当前打开会话未确认或正文不足，本轮环境跳过'
      return 0
    }
    $logicalKey0 = Get-QqLogicalKey -Alias $hit -Groups @($script:QqRoundGroups)
    $script:QqRoundFound[$logicalKey0] = $true
    $st0 = Get-StateMap $stateFile
    $md5 = [System.Security.Cryptography.MD5]::Create()
    $h = [BitConverter]::ToString($md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($msgText))) -replace '-', ''
    $md5.Dispose()
    if ($st0.ContainsKey(('open|' + $hit)) -and $st0[('open|' + $hit)] -eq $h) { Log '（这个群的内容没变化，跳过）'; return 0 }
    $rec = [ordered]@{
      kind = 'chat'; ts = (Get-Date).ToString('o'); source = 'qq-screen'
      chat = $(if ($header) { $header } else { $hit }); expected = $hit; verified = $true; changed = $true
      text = ($(if ($header) { $header } else { $hit }) + "`n" + $msgText)
      lines = @($chatLines | ForEach-Object { [ordered]@{ x = $_.x; y = $_.y; t = $_.text } })
    }
    if (-not $Peek) {
      [void](Write-Record $rec)
      $st0[('open|' + $hit)] = $h
      Save-StateMap $st0 $stateFile
      Log '已写出 1 条聊天记录'
    } else { Log '（-Peek：不写）' }
    if (-not $SaveShots) { Remove-Item -LiteralPath (Join-Path $shotDir 'qq-list.png') -Force -ErrorAction SilentlyContinue }
    return 1
  }

  # ---------- 会话列表：粗筛候选 → 点击 → 头部判定 ----------
  $x1 = $info.width * [double]$cfg.sessionXFrom
  $x2 = $info.width * [double]$cfg.sessionXTo
  $qprof = Get-QqLayoutProfile -Win $info -Cfg $cfg
  $y0 = $qprof.listY
  $inList = @($rows | Where-Object { $_.x -ge $x1 -and $_.x -le $x2 -and $_.y -ge $y0 })
  Log ("列表区域内 {0} 行" -f $inList.Count)

  $yTol = if ($cfg.yTol) { [int]$cfg.yTol } else { 40 }
  $clusters = @()
  $cur = $null
  foreach ($r in ($inList | Sort-Object y)) {
    if ($null -eq $cur -or ($r.y - $cur.lastY) -gt $yTol) {
      if ($cur) { $clusters += $cur }
      $cur = [pscustomobject]@{ lines = @($r); lastY = $r.y }
    } else {
      $cur.lines += $r
      if ($r.y -gt $cur.lastY) { $cur.lastY = $r.y }
    }
  }
  if ($cur) { $clusters += $cur }
  Log ("识别到 {0} 个会话" -f $clusters.Count)

  $state = Get-StateMap $stateFile
  $wl = @($cfg.groupWhitelist | Where-Object { $_ })
  $records = @()
  $newState = @{}
  Initialize-QqRoundCoverage
  foreach ($c in $clusters) {
    $byY = @($c.lines | Sort-Object y)
    $nameLine = $byY[0]
    $name = $nameLine.text.Trim()
    if ([string]::IsNullOrWhiteSpace($name)) { continue }
    $preview = (($byY | Select-Object -Skip 1 | Where-Object { $_.x -lt ($nameLine.x + 80) } | ForEach-Object { $_.text }) -join ' ').Trim()
    $key = Norm $name

    $maybe = ($wl.Count -eq 0)
    foreach ($g in $wl) { if (Test-QqPrefix -name $name -pattern $g) { $maybe = $true } }
    $newState[$key] = $preview
    Log ("    · " + $name + $(if ($maybe) { '  [候选]' } else { '' }))
    if (-not $maybe) { continue }

    $changed = (-not $state.ContainsKey($key)) -or (Norm $state[$key]) -ne (Norm $preview)
    if (-not $changed) { continue }

    $rec = $null
    if (-not $NoRead -and $cfg.readChat -ne $false) {
      $clickX = [int]($info.left + $nameLine.x - 30)
      $clickY = [int]($info.top + $nameLine.y)
      [void][WxNative]::SetForegroundWindow($w.hwnd)
      Start-Sleep -Milliseconds 250
      $under = [WxNative]::TopAt($clickX, $clickY)
      if ($under -ne $w.hwnd) {
        Log ("  [跳过·点不到QQ] 目标点 (" + $clickX + "," + $clickY + ") 下面是 hwnd=" + $under)
      } else {
        [WxNative]::Click($clickX, $clickY)
        Start-Sleep -Milliseconds ([int]$cfg.clickSettleMs)
        $pane = Get-ScreenRows -Left $info.left -Top $info.top -W $info.width -H $info.height -Tag 'read'
        $header = ''
        foreach ($x in $pane.rows) { if ($x.x -ge $qprof.chatX -and $x.y -lt $qprof.headerY) { $header = $x.text; break } }
        $hitGroup = ''
        foreach ($g in $wl) { if (Test-QqHeaderExact -Name $header -Pattern $g) { $hitGroup = $g } }
        $chatLines = @($pane.rows | Where-Object { $_.x -ge $qprof.chatX -and $_.y -ge ($info.height * [double]$cfg.chatYFrom) } | Sort-Object y)
        $msgText = (($chatLines | ForEach-Object { $_.text }) -join "`n").Trim()
        Log ("  → 聊天头部'" + $header + "' 命中白名单=" + $(if ($hitGroup) { $hitGroup } else { '否' }) + " 正文 " + $msgText.Length + " 字")
        if ($hitGroup -and $msgText.Length -ge 4) {
          $logicalKey = Get-QqLogicalKey -Alias $hitGroup -Groups @($script:QqRoundGroups)
          $script:QqRoundFound[$logicalKey] = $true
          $realName = if ($header) { $header } else { $name }
          $rec = [ordered]@{
            kind = 'chat'; ts = (Get-Date).ToString('o'); source = 'qq-screen'
            chat = $realName; expected = $hitGroup; verified = $true; changed = $true
            text = ($realName + "`n" + $msgText)
            lines = @($chatLines | ForEach-Object { [ordered]@{ x = $_.x; y = $_.y; t = $_.text } })
          }
          $newState[(Norm $realName)] = $preview
        } elseif (-not $hitGroup) {
          Log ("  [忽略·头部不属于白名单] " + $header)
        }
      }
    }
    if (-not $rec) {
      Log ('  [跳过·未确认正文] ' + $name)
      if ($state.ContainsKey($key)) { $newState[$key] = $state[$key] } else { $newState.Remove($key) }
      continue
    }
    $records += $rec
    Log ("  [收下] " + $name + "  kind=" + $rec.kind)
  }

  if ($cfg.topmostWhileCapture) { [void][WxNative]::SetWindowPos($w.hwnd, [IntPtr]::new(-2), 0, 0, 0, 0, 0x0043) }

  if (-not $Peek) {
    if ($records.Count -gt 0) {
      foreach ($r in $records) { [void](Write-Record $r) }
      Log ("本轮写出 {0} 条记录" -f $records.Count)
    } else { Log '本轮写出 0 条记录（白名单会话没有变化）' }
    Save-StateMap $newState $stateFile
  } else { Log '（-Peek：不写 spool、不更新状态）' }

  if (-not $SaveShots) {
    foreach ($t in 'list', 'read') { Remove-Item -LiteralPath (Join-Path $shotDir ("qq-" + $t + ".png")) -Force -ErrorAction SilentlyContinue }
  }
  return $records.Count
}

function Invoke-QqPass {
  Initialize-QqRoundCoverage
  $script:QqWheelObstructed = $false
  $script:QqListReady = $true
  $toTopRequested = if ($cfg -and $cfg.PSObject.Properties['normalizeListToTop']) { [bool]$cfg.normalizeListToTop } else { $true }
  if (-not $toTopRequested) { $script:QqListReady = $false }
  $script:QqStopScreenOnClickNoChange = $false
  $script:QqCurrentHeader = ''
  # R1（2026-10-27 用户要求）：记录**本轮命令执行时间**，整轮只取一次。
  #   后面所有"昨天/今天/前天"的时间解析都以它为准（锚点时间判据也靠它）。
  $script:PassNow = Get-Date
  Log ('本轮执行时间 {0:yyyy-MM-dd HH:mm:ss}（相对时间以它为准）' -f $script:PassNow)
  # 2026-12-02：QQ 收进托盘 → 整轮 env-skip。11-25~12-01 的 60 轮里 49 轮都是这样，QQ 那几路等于断了。
  #   这里先尝试把主面板唤出来；唤不出（QQ 没开、或被策略挡住）就照旧走环境跳过，不假装成功。
  #   -Peek 是空跑，不许动用户的桌面。
  if (-not $Peek) { [void](Invoke-QqSummonFromTray) }
  $mode = 'auto'
  if ($MaaMode) { $mode = 'maa' } elseif ($ScreenMode) { $mode = 'screen' } elseif ($cfg.captureMode) { $mode = [string]$cfg.captureMode }
  if ($mode -eq 'maa') { return (Invoke-QqMaaPass) }
  if ($mode -eq 'screen') { return (Invoke-QqScreenPass) }
  # auto：先试 Maa（后台、不抢前台）；不可用再退回屏幕截取
  $script:MaaInitUnavailable = $false
  $script:MaaFailed = $false
  $n = Invoke-QqMaaPass
  if (-not $script:MaaFailed) { return $n }
  Log 'Maa 模式不可用 → 回退屏幕截取模式'
  if ($script:MaaInitUnavailable) { $script:skipNote = 'Maa 不可用，回退到屏幕模式（当前会话范围有限）' }
  return (Invoke-QqScreenPass)
}

# ⚠️ 2026-10-15：`exit` 会跳过 Invoke-QqMaaPass 里的 finally，所以"挪出屏幕"的还原**
  # 不能只靠 finally**（实测漏过一次：QQ 被留在屏幕外 (2760,327)，只能手动拖回）。
  # 这里在 exit 之前显式检查并还原；另外启动时还会读状态文件自愈（即使被强杀也救得回来）。
# 启动自愈：上次若被强杀（状态文件还在），先把 QQ 拖回原位再干活
if (Get-Command Restore-QqIfMoved -ErrorAction SilentlyContinue) {
  if (Restore-QqIfMoved) { Write-Host '  [自愈] 检测到上次未还原，已把 QQ 窗口拖回原位' }
}
# ================= QQ 布局标定（-Calibrate，2026-10-29）=================
# 与微信同一套思路：量出「列表宽度」和「列表上沿」的像素值（按 96DPI 折算存盘），
# 之后无论系统缩放到 100%/125%/150%…，都按 像素常数 × DPI系数 换算，不再靠 chatXFrom=0.3 这种比例假设。
function Invoke-QqCalibrate {
  $mw = Find-QqMainWindow
  if (-not $mw) { Write-Host '找不到 QQ 主窗口 —— 请先打开 QQ（主面板）再标定。'; return 1 }
  $w = Get-QqWindowInfo -Hwnd $mw.hwnd
  if ($null -eq $w -or $w.width -lt 200) { Write-Host 'QQ 窗口当前不可见/最小化，先恢复再标定。'; return 1 }
  $f = Get-WxDpiFactorOf $w
  Write-Host ''
  Write-Host '=== QQ 布局标定 ==='
  Write-Host ("窗口        : {0}x{1} @ ({2},{3})" -f $w.width, $w.height, $w.left, $w.top)
  Write-Host ("DPI         : {0}（系数 {1:N2}）  感知={2}" -f $w.dpi, $f, $w.dpiAware)
  $rows = @((Get-ScreenRows -Left $w.left -Top $w.top -W $w.width -H $w.height -Tag 'calibrate').rows)
  Write-Host ("OCR 行数    : {0}" -f $rows.Count)
  if ($rows.Count -eq 0) { Write-Host '⚠️ 一行都没认出来 → 确认 QQ 停在会话列表页再试'; return 1 }
  # 列表上沿：列表区域内最靠上的一行（跳过顶部搜索框/标签栏）
  $prof0 = Get-QqLayoutProfile -Win $w -Cfg $cfg
  $listRows = @($rows | Where-Object { $_.y -ge [int]($w.height * 0.06) -and $_.x -le $prof0.chatX })
  $listTop = if ($listRows.Count -gt 0) { [int](($listRows | Measure-Object -Property y -Minimum).Minimum) } else { $prof0.listY }
  # 列表宽度：优先用"聊天区最靠左的那一簇"（打开着群时才有）；否则用列表行最右边界 + 余量
  $chatRows = @($rows | Where-Object { $_.x -ge [int]($w.width * 0.25) -and $_.y -le $prof0.headerY -and -not [string]::IsNullOrWhiteSpace($_.text) })
  $measured = 0; $how = '没打开群，按列表行最右边界估计'
  if ($chatRows.Count -gt 0) {
    $minY = [int](($chatRows | Measure-Object -Property y -Minimum).Minimum)
    $cluster = @($chatRows | Where-Object { ([int]$_.y - $minY) -le 8 })
    $measured = [int](($cluster | Measure-Object -Property x -Minimum).Minimum) - 6
    $how = ('按聊天区群名左边界 x={0} 反推' -f ($measured + 6))
  } else {
    $right = 0
    foreach ($r in $listRows) {
      $len = (Format-OcrText $r.text).Length
      $rw = [int]$r.x + ([int]$r.w * [Math]::Max($len, 1))
      if ($rw -gt $right) { $right = $rw }
    }
    if ($right -gt 0) { $measured = $right + 8 }
  }
  if ($measured -le 0) { Write-Host '⚠️ 量不到列表宽度（列表区没认出内容）'; return 1 }
  Write-Host ("列表宽度    : {0}px（96DPI 折算 {1}px；{2}）" -f $measured, [int][Math]::Round($measured / $f), $how)
  Write-Host ("列表上沿    : {0}px（96DPI 折算 {1}px）" -f $listTop, [int][Math]::Round($listTop / $f))
  $path = Get-QqLayoutProfilePath
  $lines = @(
    '# QQ 采集器 布局档案（由 采集器-QQ.ps1 -Calibrate 生成）'
    ('# 生成时间 {0:yyyy-MM-dd HH:mm:ss}；窗口 {1}x{2}；DPI {3}（系数 {4:N2}）' -f (Get-Date), $w.width, $w.height, $w.dpi, $f)
    '# 数值都是"96DPI 下的像素"，运行时按 当前DPI/96 换算 —— 换缩放不用重新标定。'
    ('listWidthPx={0}' -f [int][Math]::Round($measured / $f))
    ('listTopPx={0}' -f [int][Math]::Round($listTop / $f))
    ('titleStripPx=110')
    ('calibratedAt={0}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
    ('calibratedWin={0}x{1}' -f $w.width, $w.height)
    ('calibratedDpi={0}' -f $w.dpi)
  )
  [System.IO.File]::WriteAllLines($path, $lines, (New-Object System.Text.UTF8Encoding($true)))
  $script:QqLayoutProfileCache = $null
  Write-Host ''
  Write-Host ("✅ 已写入布局档案：{0}" -f $path)
  return 0
}

if ($Calibrate) {
  $rc = Invoke-QqCalibrate
  exit $rc
}

function Test-QqEnvSkip([string]$msg) {
  <#
    .SYNOPSIS  这个异常是"环境不满足 → 本轮跳过"，还是"代码崩了"
    .DESCRIPTION
      2026-11-04：为了不把滚轮发给别的应用，滚轮前要求 QQ 在前台（后台滚动还会先用截图验证）。
      QQ 不在前台时必然停在这里 —— 那是**用户当时没把 QQ 切到前台**，不是脚本坏了。
      原来一律记 code=1「本轮崩溃」，自检于是每小时红一次，真正的故障反而被淹掉。
      只把"我们主动拒绝发输入"这两条算跳过，其余（截图无效/点击未完成/标题突变）仍按崩溃记。
  #>
  if ([string]::IsNullOrWhiteSpace($msg)) { return $false }
  if ($msg -match 'QQ 无法取得前台') { return $true }
  if ($msg -match '滚动点不在目标窗口上') { return $true }
  if ($msg -match '滚轮候选点均被遮挡') { return $true }
  # 2026-11-17：两个采集任务原来都定在 :04:12，**同一分钟启动**，抢 wxlib 的鼠标输入锁：
  #   微信采集器先拿到锁，QQ 侧就抛 INPUT_BUSY。这本来是"我们主动不发输入"（和遮挡同类），
  #   却按"崩溃"记了 code=1 → 自检每小时红一次，真故障反而被淹（11-17 09:04 实测 3/9）。
  if ($msg -match 'INPUT_BUSY') { return $true }
  # 2026-11-17：INPUT_ABORTED = 滚动途中用户动了鼠标（或目标被遮），采集器主动停手。
  #   这和 INPUT_BUSY 一样是"我们主动不发输入"，不是代码故障，不该亮红灯。
  if ($msg -match 'INPUT_ABORTED') { return $true }
  return $false
}

if ($Once) {
  # 2026-12-05：一次性锚点重建。旧锚点（最旧 3 行/2 列）先备份再清空；
  #   本轮 Read-QqTarget 会强制 histN=0（只读当前屏），随后按"最新 6 行 + 最新时间"写新锚点。
  #   ⚠️ 只跑一次；不要写进计划任务。
  if ($RebaselineAnchors) {
    if ($Peek) {
      Log '锚点重建：-Peek 模式不修改锚点文件（去掉 -Peek 才会真的重建）'
    } else {
      $af = Join-Path $stateDir 'seen-anchors.txt'
      if (Test-Path -LiteralPath $af) {
        $bak = $af + '.bak-v2-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
        Copy-Item -LiteralPath $af -Destination $bak -Force
        # 2026-12-28：只清 QQ 锚点，保留 wx|（微信侧锚点不受影响）
        $keepWx = @([System.IO.File]::ReadAllLines($af, [System.Text.Encoding]::UTF8) | Where-Object { $_ -like 'wx|*' })
        if ($keepWx.Count -gt 0) {
          [System.IO.File]::WriteAllLines($af, $keepWx, (New-Object System.Text.UTF8Encoding($false)))
        } else {
          Remove-Item -LiteralPath $af -Force
        }
        Log ('锚点重建：旧 QQ 锚点已备份到 ' + $bak + '，本轮只读当前屏')
      } else {
        Log '锚点重建：没有旧锚点，本轮只读当前屏'
      }
    }
  }
  $script:skipNote = ''
  # 入口层兜底：Invoke-QqPass 里**任何**没被处理的异常都要留下 code=1 的运行状态（否则"崩了"和"没跑"在数据上一样，自检看不见）
  try { [void](Invoke-QqPass) } catch {
    $msg = $_.Exception.Message
    if (Test-QqEnvSkip $msg) {
      Log ('本轮跳过（环境条件不满足，不是代码故障）：' + $msg)
      $script:skipNote = if ($msg -match 'INPUT_BUSY') { '另一采集器正在操作鼠标（输入被占用）→ 本轮跳过，不是故障' } else { 'QQ 窗口被其他窗口遮挡 → 本轮跳过滚动（把 QQ 露出来即可恢复）' }
    } else {
      Log ('本轮崩溃：' + $msg); $script:skipNote = '本轮崩溃：' + $msg
    }
    # 2026-11-24：中断前把本轮**已经确认**的记录照常落盘（否则读到的全白读）
    try { [void](Write-QqAbortRecords -Peek:$Peek) } catch { Log ('  兜底写记录失败：' + $_.Exception.Message) }
  }
  if (Get-Command Restore-QqIfMoved -ErrorAction SilentlyContinue) { [void](Restore-QqIfMoved) }
  # 兜底：万一某条提前 return / 抛异常把 QQ 留在了置顶状态，这里一定还原回来
  if (Get-Command Restore-QqFront -ErrorAction SilentlyContinue) { Restore-QqFront }
  $crash = ($script:skipNote -match '^本轮崩溃')
  $roundStatus = if ($crash) { 'failure' } elseif ($script:QqWheelObstructed -or $script:skipNote) { 'env-skip' } else { 'complete' }
  $round = Finish-QqRoundObservation -Status $roundStatus
  $note = (($script:skipNote + ' ' + $round.note).Trim())
  if (-not $Peek) { Write-RunStatus -Name '采集器-QQ' -Code $(if ($crash) { 1 } else { 0 }) -Note $note }
  exit $(if ($crash) { 1 } else { 0 })
}
while ($true) {
  $script:skipNote = ''
  try { [void](Invoke-QqPass) } catch {
    $msg = $_.Exception.Message
    if (Test-QqEnvSkip $msg) {
      Log ('本轮跳过（环境条件不满足，不是代码故障）：' + $msg)
      $script:skipNote = if ($msg -match 'INPUT_BUSY') { '另一采集器正在操作鼠标（输入被占用）→ 本轮跳过，不是故障' } else { 'QQ 窗口被其他窗口遮挡 → 本轮跳过滚动（把 QQ 露出来即可恢复）' }
    } else {
      Log ('本轮崩溃：' + $msg); $script:skipNote = '本轮崩溃：' + $msg
    }
    # 2026-11-24：中断前把本轮**已经确认**的记录照常落盘（与 -Once 分支一致）
    try { [void](Write-QqAbortRecords -Peek:$Peek) } catch { Log ('  兜底写记录失败：' + $_.Exception.Message) }
  }
  # 兜底：每轮结束都把"临时置顶"还原（-Once 分支另有一处）
  if (Get-Command Restore-QqFront -ErrorAction SilentlyContinue) { Restore-QqFront }
  $crash = ($script:skipNote -match '^本轮崩溃')
  $roundStatus = if ($crash) { 'failure' } elseif ($script:QqWheelObstructed -or $script:skipNote) { 'env-skip' } else { 'complete' }
  $round = Finish-QqRoundObservation -Status $roundStatus
  $note = (($script:skipNote + ' ' + $round.note).Trim())
  if (-not $Peek) { Write-RunStatus -Name '采集器-QQ' -Code $(if ($crash) { 1 } else { 0 }) -Note $note }
  Start-Sleep -Seconds $Interval
}
# ↑ 写在**入口这一层**：不管走 Maa / 屏幕模式 / Maa 失败回退 / 崩溃，每轮都会留下状态记录
#   （1550 版只写在 Maa 成功分支里 → 没装 Maa 的用户永远没有记录，自检看不到它。）
