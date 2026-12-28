$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot -Parent
. (Join-Path $root 'maafw-probe/qqread.ps1')
function Assert($ok,$msg){if(-not $ok){throw $msg}}
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '采集器-QQ.ps1'),[ref]$tokens,[ref]$errors)
Assert ($errors.Count -eq 0) 'Collector parse failed'
foreach($name in @('Norm','Get-QqClickStateDecision','Get-QqLogicalKey','Test-QqHistoryTextBoundary','Read-QqTarget','Invoke-QqScreen','Test-QqListClickAllowed')){
 $fn=$ast.Find({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$true)
 Assert ($null -ne $fn) ('Missing '+$name)
 . ([scriptblock]::Create($fn.Extent.Text))
}
function Log {param($m)}
function Start-Sleep {param($Milliseconds)}
function Restore-QqFront { $script:frontRestores++ }
function Invoke-QqRowClick {param($Row,$SettleMs)$script:clicks++;return $true}
function Get-QqShot {param($Ctx,$Path,$NoOcr,[double]$OcrUpscale=1.0)return [pscustomobject]@{ok=$script:shotOk;rows=@()}}
# 2026-12-28：Read-QqTarget 现在会在点开后先滚到聊天底部 / 读首屏前滚到底
function Move-QqChatToBottom {param([int]$Notches=40,[int]$SettleMs=300)return $true}
function Get-QqListSignature {param($Ctx,$Tag)return 'list-stable'}
function Get-QqChatView {param($Ctx,$Rows)
 $script:frames++
 $h=$script:header
 if($script:viewQueue.Count -gt 0){$h=[string]$script:viewQueue[0];$script:viewQueue=@($script:viewQueue|Select-Object -Skip 1)}
 return [pscustomobject]@{header=$h;text='通知正文测试';chars=6;lines=@('通知正文测试')}}
function Get-ChatStableKey {param($Name,$Whitelist)return $Name}
function Get-ChatAnchorRecords {param($AnchorFile,$Key,$Fuzzy,$Whitelist)return @()}
function Test-ChatAnchorHit {param($Lines,$Anchors)return $false}
function Get-PassNow {return Get-Date}
function Get-ChatTimesFromLines {param($Lines,$Now)return [pscustomobject]@{newest=$null;oldest=$null}}
function Test-QqCandidateLikelyPreview {param($Name,$Guess,$Whitelist)return $false}
function Test-QqWheelAllowed {param($Area)return [bool]$script:chatWheel}
# Read-QqTarget 里调的这两个 helper 定义在同一个外层函数（Invoke-QqMaaPass）里，
# 单独抽函数测试时它们不在作用域 → 这里补桩，行为与线上一致（遮挡就 false）。
function Test-QqWheelAllowedWithFront {param([string]$Area='list')return [bool]$script:chatWheel}
function Enter-QqTempFront {param($Ctx)return $false}
# wxlib.ps1 里的文本归一化，本测试不加载 wxlib，按原文补上
function Get-ChatLineText($Line) {
  if ($null -eq $Line) { return '' }
  if ($Line -is [string]) { return $Line }
  if ($Line.PSObject -and $Line.PSObject.Properties['text']) { return [string]$Line.text }
  return [string]$Line
}
# 2026-12-28：Add-QqResult 的 lines 里调用 Format-OcrText（wxlib 函数）；本测试不加载 wxlib，补桩
function Format-OcrText([string]$Text) { return $Text }
function Invoke-QqChatWheel {param($Ctx,$Notches,$SettleMs)$script:histScrolls++;return $Notches}
function Merge-ChatScreens {param($Screens,$Header,$MaxLines,$Log)return @('merged-line-1','merged-line-2','merged-line-3')}
function Save-ChatAnchors {param($AnchorFile,$Key,$Lines,$Take,$ConsolidateFuzzy,$ConsolidateWhitelist,$Time)$script:anchorSaves++}
$ctx=[pscustomobject]@{}
$cfg=[pscustomobject]@{qqHistoryScreens=0;qqHistoryUntilAnchor=$false}
$shotDir=$env:TEMP;$stateDir=$env:TEMP;$rowClickX=200
$wl=@('示例群A','示例群F','某学校-智能体开发比赛')
$coverageGroups=@([pscustomobject]@{key='<示例群号>';aliases=@('示例群A')},[pscustomobject]@{key='示例群F';aliases=@('示例群F')},[pscustomobject]@{key='比赛';aliases=@('某学校-智能体开发比赛')})
$NoAutoClick=$false;$ReadOpen=$false
function Reset-Test {
 $script:QqListReady=$true;$script:QqStopScreenOnClickNoChange=$false;$script:QqCurrentHeader='';$script:shotOk=$true;$script:frames=0;$script:clicks=0
 $script:viewQueue=@();$script:histScrolls=0;$script:anchorSaves=0;$script:chatWheel=$false
}
Reset-Test
$script:header='示例群A（官方）'
$r=Read-QqTarget -Target ([pscustomobject]@{index=1;y=180;name='090某同学：通知';guess='示例群F'}) -Settle 0
Assert ($r.hit -eq '示例群A') 'Actual whitelist class title must override wrong preview guess'
Reset-Test
$script:header='某学校·智能体开发比赛（62）'
$r=Read-QqTarget -Target ([pscustomobject]@{index=1;y=180;name='某学校一智能体开。';guess='示例群F'}) -Settle 0
Assert ($r.hit -eq '某学校-智能体开发比赛') 'Actual competition title must override truncated preview'
Reset-Test
$script:header='不相关的私人聊天'
$r=Read-QqTarget -Target ([pscustomobject]@{index=1;y=180;name='示例群F';guess='示例群F'}) -Settle 0
Assert ($null -eq $r) 'Non-whitelist title must not be collected'
Reset-Test
$script:QqCurrentHeader='示例群F';$script:header='示例群F'
$r=Read-QqTarget -Target ([pscustomobject]@{index=1;y=180;name='班级预览';guess='示例群A'}) -Settle 0
Assert ($r.noStateChange -and $script:QqStopScreenOnClickNoChange -and $script:frames -eq 2) 'Unchanged old title must stop after two frames'
$null=Read-QqTarget -Target ([pscustomobject]@{index=2;y=240;name='其他候选';guess=''}) -Settle 0
Assert ($script:clicks -eq 1) 'Stop latch must prevent next click'
Reset-Test
$script:shotOk=$false;$script:header='示例群F'
$r=Read-QqTarget -Target ([pscustomobject]@{index=1;y=180;name='示例群F';guess='示例群F'}) -Settle 0
Assert ($r.renderEmpty -and -not $r.hit -and $script:QqStopScreenOnClickNoChange) 'Failed screenshot must not accept recognized title'
$fn=$ast.Find({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Add-QqResult'},$true)
. ([scriptblock]::Create($fn.Extent.Text))
function Get-ChatRule {param($Name,$Rules,$DefaultMode,$DefaultKeywords)return [pscustomobject]@{mode='mention';keywords=@('全体')}}
function Test-BroadcastKeyword {param($Text,$ExtraKeywords)return $false}
function Get-BroadcastKeywords {return @('全体')}
$foundGroups=@{};$script:QqRoundFound=@{};$chatRules=@()
$r=Add-QqResult -Result ([pscustomobject]@{hit='示例群A';chars=6;text='普通消息正文'})
Assert ($null -eq $r -and $foundGroups.ContainsKey('<示例群号>') -and $script:QqRoundFound.ContainsKey('<示例群号>')) 'Verified but rule-filtered chat must count as observed without writing a record'
# 历史补扫遇到标题漂移时必须安全降级：保留首屏、不推进锚点、不抛异常。
$md5=[System.Security.Cryptography.MD5]::Create()
$newState=@{};$state=@{};$Peek=$false
function Get-ChatRule {param($Name,$Rules,$DefaultMode,$DefaultKeywords)return [pscustomobject]@{mode='all';keywords=@()}}
Reset-Test
$cfg.qqHistoryScreens=2
$script:header='示例群F';$script:chatWheel=$true
$script:viewQueue=@('示例群F','示例群D（156）')
$r=Read-QqTarget -Target ([pscustomobject]@{index=1;y=180;name='示例群F';guess='示例群F'}) -Settle 0
Assert ($null -ne $r -and $r.hit -eq '示例群F') 'Title drift during history scan must not discard the verified first screen'
Assert ($r.historyComplete -eq $false) 'Title drift must mark history as incomplete'
Assert ($script:histScrolls -ge 1) 'History scan should attempt a chat wheel before drifting'
$script:anchorSaves=0
$null=Add-QqResult -Result $r
Assert ($script:anchorSaves -eq 0) 'Incomplete history must not advance the anchor'
Reset-Test
$script:header='示例群F';$script:chatWheel=$true
$script:viewQueue=@('示例群F','示例群F')
$r=Read-QqTarget -Target ([pscustomobject]@{index=1;y=180;name='示例群F';guess='示例群F'}) -Settle 0
Assert ($null -ne $r -and $r.hit -eq '示例群F') 'Stable history scan must still return the group'
Assert ($r.historyComplete -eq $true) 'Stable history scan must be marked complete'
$script:anchorSaves=0
$null=Add-QqResult -Result $r
Assert ($script:anchorSaves -ge 1) 'Completed history scan should advance the anchor'
Write-Host 'PASS: actual QQ read flow and coverage before business-rule filtering.'
