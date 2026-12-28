# 离线回归：仅加载函数 AST，所有输入/截图均为替身。
$ErrorActionPreference = 'Stop'
$env:WX_LAYOUT_PROFILE_QQ = 'none'
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root 'maafw-probe/qqread.ps1')
. (Join-Path $PSScriptRoot 'wxlib.ps1')
function Assert($ok, $message) { if (-not $ok) { throw $message } }
$source = Join-Path $PSScriptRoot '采集器-QQ.ps1'
$tokens=$null; $errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($source,[ref]$tokens,[ref]$errors)
Assert ($errors.Count -eq 0) 'Collector syntax errors'
foreach ($name in @('Norm','Test-QqClickStateDecision','Test-QqListClickAllowed','Test-QqCandidateLikelyPreview','ConvertTo-QqListSignature','Get-QqListResetDecision','Get-QqLogicalGroups','Get-QqLogicalKey','Test-QqLogicalGroupFound','Get-QqMissingLogicalGroups','Get-QqMissingAliases','Format-QqLogicalGroup','Test-QqMatch')) {
  $fn=$ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$true)
  Assert ($null -ne $fn) ('Missing collector helper: ' + $name)
  . ([scriptblock]::Create($fn.Extent.Text))
}
$logicalWhitelist = @('<示例群号>','示例群A前缀','示例群A','示例群A','示例群F','示例部门小组')
$logicalRules = @([pscustomobject]@{ match = @('<示例群号>','示例群A前缀','示例群A','示例群A') })
$logicalGroups = @(Get-QqLogicalGroups -Whitelist $logicalWhitelist -Rules $logicalRules)
Assert (@($logicalGroups | Where-Object { $_.key -eq '<示例群号>' -and $_.aliases.Count -eq 4 }).Count -eq 1) 'QQ alias rule should create one logical group'
Assert ((Get-QqLogicalKey -Alias '示例群A' -Groups $logicalGroups) -eq '<示例群号>') 'QQ alias should resolve to canonical logical key'
$logicalFound = @{'<示例群号>' = $true}
Assert (Test-QqMatch -name '26示例部门小组' -pattern '示例部门小组') 'QQ collector must accept numeric title prefix'
Assert (-not (Test-QqMatch -name '26示例部门小组' -pattern '示例群F')) 'QQ collector must reject cross-group title'
Assert (Test-QqLogicalGroupFound -Alias '示例群A' -Groups $logicalGroups -Found $logicalFound) 'Alias should count as found after one confirmed read'
Assert (@(Get-QqMissingLogicalGroups -Groups $logicalGroups -Found $logicalFound | Where-Object { $_.key -eq '<示例群号>' }).Count -eq 0) 'Found logical group should not be reported missing'

# 2026-11-06: list sync and click-state fail-closed decisions are pure logic (no UI/input).
Assert (-not (Get-QqListResetDecision -Previous '' -Current '')) 'Empty OCR signatures must never prove list-top'
Assert (-not (Get-QqListResetDecision -Previous 'A|B' -Current 'A|C')) 'Different signatures must mean still moving'
Assert (Get-QqListResetDecision -Previous ([string]'row-alpha|row-beta') -Current ([string]'row-alpha|row-beta')) 'Same nonempty signature must certify top'
Assert ((Test-QqClickStateDecision -AlreadySameChat $true -ListReady $true -OldWasWhitelisted $true -OldHeader '目标甲群' -NewHeader '目标甲群' -StableCount 0 -HeaderValid $true) -eq 'SameChat') 'Same current chat should not be clicked again'
Assert ((Test-QqClickStateDecision -AlreadySameChat $false -ListReady $false -OldWasWhitelisted $false -OldHeader '' -NewHeader '' -StableCount 0 -HeaderValid $false) -eq 'StopListDesync') 'List desync must block list clicks'
Assert ((Test-QqClickStateDecision -AlreadySameChat $false -ListReady $true -OldWasWhitelisted $true -OldHeader '目标甲群' -NewHeader '目标甲群' -StableCount 1 -StableLimit 2 -HeaderValid $true) -eq 'Wait') 'One unchanged title should wait for rerender'
Assert ((Test-QqClickStateDecision -AlreadySameChat $false -ListReady $true -OldWasWhitelisted $true -OldHeader '目标甲群' -NewHeader '目标甲群' -StableCount 2 -StableLimit 2 -HeaderValid $true) -eq 'StopUnchanged') 'Repeated old title must stop screen clicks'
Assert ((Test-QqClickStateDecision -AlreadySameChat $false -ListReady $true -OldWasWhitelisted $false -OldHeader '' -NewHeader '' -StableCount 0 -HeaderValid $false -Attempt 4 -MaxAttempts 4) -eq 'StopUnknown') 'Repeated unrecognized state must stop screen clicks'
Assert (-not (Test-QqListClickAllowed -ListReady $false -StopScreen $false -NoAutoClick $false -ReadOpen $false)) 'List desync must deny list click'
Assert (-not (Test-QqListClickAllowed -ListReady $true -StopScreen $true -NoAutoClick $false -ReadOpen $false)) 'Click no-change latch must deny following list clicks'
Assert (-not (Test-QqListClickAllowed -ListReady $true -StopScreen $false -NoAutoClick $true -ReadOpen $false)) 'NoAutoClick mode must remain read-only'
Assert (Test-QqCandidateLikelyPreview -Name '联系人：收到' -Guess '' -Whitelist @('示例群B')) 'Contact preview should be classified as low-confidence'
Assert (-not (Test-QqCandidateLikelyPreview -Name '某学校-智能体开发比赛' -Guess '某学校-智能体开发比赛' -Whitelist @('某学校-智能体开发比赛'))) 'Whitelist-like candidate should remain high-confidence'

# Pure list-reset decision: only repeated nonempty list text certifies top; an empty OCR signature never does.
Assert (-not (Get-QqListResetDecision -Previous '' -Current '')) 'Empty signatures must not certify list top'
Assert (-not (Get-QqListResetDecision -Previous 'row-a' -Current 'row-b')) 'Different list signatures mean list is still moving'
Assert ((Test-QqClickStateDecision -AlreadySameChat $true -ListReady $true -OldWasWhitelisted $true -OldHeader '目标甲群' -NewHeader '目标甲群' -StableCount 0 -HeaderValid $true) -eq 'SameChat') 'Same current chat must not click again'
Assert ((Test-QqClickStateDecision -AlreadySameChat $false -ListReady $false -OldWasWhitelisted $false -OldHeader '' -NewHeader '' -StableCount 0 -HeaderValid $false) -eq 'StopListDesync') 'List desync must fail closed'
Assert ((Test-QqClickStateDecision -AlreadySameChat $false -ListReady $true -OldWasWhitelisted $true -OldHeader '目标甲群' -NewHeader '目标甲群' -StableCount 1 -StableLimit 2 -HeaderValid $true) -eq 'Wait') 'One unchanged frame should wait for a render'
Assert ((Test-QqClickStateDecision -AlreadySameChat $false -ListReady $true -OldWasWhitelisted $true -OldHeader '目标甲群' -NewHeader '目标甲群' -StableCount 2 -StableLimit 2 -HeaderValid $true) -eq 'StopUnchanged') 'Repeated unchanged old title must stop screen clicks'
Assert ((Test-QqClickStateDecision -AlreadySameChat $false -ListReady $true -OldWasWhitelisted $false -OldHeader '' -NewHeader '' -StableCount 0 -HeaderValid $false -Attempt 4 -MaxAttempts 4) -eq 'StopUnknown') 'Repeated empty title must stop screen clicks'
$ctx=[pscustomobject]@{captureW=1440;captureH=1080;win=[pscustomobject]@{hwnd=[IntPtr]123;x=1;y=2;w=10;h=10};cfg=[pscustomobject]@{rowHeight=57;firstRowY=120;sessionXFrom=.08;sessionXTo=.35;listYFrom=.15;chatXFrom=.3;chatXTo=.8;chatYFrom=.2}}
$rows=@([pscustomobject]@{x=200;y=130;text='顶部目标群'},[pscustomobject]@{x=200;y=170;text='预览消息'},[pscustomobject]@{x=200;y=215;text='第二目标群'})
$got=@(Get-QqSessionRows -Ctx $ctx -Rows $rows -RowHeightOverride 85 -FirstRowYOverride 180)
Assert ($got[0].name -eq '顶部目标群') 'Top name was clipped'
Assert ($got[0].y -eq 180) 'Override was scaled twice'
Assert ($got[1].y -eq 265) 'Pitch override was scaled twice'
# 配置值来自基准 720px 截图；换到 1080px 截图时应按比例变成 180/85.5，不能固定在 120/57。
$ctx1080=[pscustomobject]@{captureW=1920;captureH=1080;cfg=[pscustomobject]@{rowHeight=57;firstRowY=120;sessionXFrom=.08;sessionXTo=.35;listYFrom=.15}}
$rows1080=@([pscustomobject]@{x=250;y=180;text='顶部目标群'},[pscustomobject]@{x=250;y=266;text='预览消息'})
$scaled=@(Get-QqSessionRows -Ctx $ctx1080 -Rows $rows1080)
Assert ($scaled[0].y -eq 180 -and $scaled[1].y -eq 266) 'QQ default geometry did not scale with capture height'
function Get-WxPhysicalRect { param($Hwnd) return [pscustomobject]@{left=300;top=400;width=960;height=720} }
function Enable-QqFocus { param($Ctx) return $true }
function Invoke-QqScrollList { param($Ctx,$Direction,$Times,$SettleMs) return $false }
$script:qqShotN=0
function Get-QqShot { param($Ctx,$Path) $script:qqShotN++; return [pscustomobject]@{rows=@([pscustomobject]@{x=100;y=100;text=('scroll'+$script:qqShotN)});ok=$true} }
$script:sent=@()
function Test-QqWheelPoint { param($Ctx,[int]$X,[int]$Y) return $true }
function Invoke-TargetWindowWheel {param($Hwnd,$X,$Y,$Notches,$StepDelayMs) $script:sent+=,[pscustomobject]@{h=$Hwnd;x=$X;y=$Y;n=$Notches}; return $Notches}
Assert ((Invoke-QqWheel -Ctx $ctx -Notches -3 -SettleMs 0) -eq -3) 'List return sign'
Assert ($script:sent[0].n -eq 3 -and $script:sent[0].h -eq 123) 'List direction or hwnd'
Assert ($ctx.win.x -eq 300 -and $script:sent[0].x -eq 439 -and $script:sent[0].y -eq 667) 'Multi-point list candidate / stale rectangle'
Assert ((Invoke-QqChatWheel -Ctx $ctx -Notches 2 -SettleMs 0) -eq 2) 'Chat return sign'
Assert ($script:sent[1].n -eq -2 -and $script:sent[1].x -eq 694 -and $script:sent[1].y -eq 715) 'Chat multi-point candidate and direction'
function Invoke-TargetWindowWheel { throw 'INPUT_TARGET_LOST' }
$threw=$false; try { Invoke-QqWheel -Ctx $ctx -Notches 1 -SettleMs 0 } catch { $threw=$true }
Assert $threw 'Wheel swallowed safety failure'
# 纯状态机回归：不加载采集主流程、不发窗口/鼠标输入。
# 归位失败 + 自动点击模式必须拒绝列表行；显式只读模式仍可运行。
Assert (-not (Test-QqListClickAllowed -ListReady $false -StopScreen $false -NoAutoClick $false -ReadOpen $false)) 'List desync should reject click mode'
Assert (-not (Test-QqListClickAllowed -ListReady $false -StopScreen $true -NoAutoClick $true -ReadOpen $false)) 'NoAutoClick should never click'
Assert (-not (Test-QqListClickAllowed -ListReady $true -StopScreen $true -NoAutoClick $false -ReadOpen $false)) 'Stop latch should reject later rows'

# 点击前同群优化：不重复点击当前已打开会话；点击后哨兵区分变化/旧标题/持续未知。
Assert ((Test-QqClickStateDecision -AlreadySameChat $true -ListReady $true -OldWasWhitelisted $true -OldHeader '目标甲群' -NewHeader '' -StableCount 0 -HeaderValid $false) -eq 'SameChat') 'Same chat should not be clicked again'
Assert ((Test-QqClickStateDecision -AlreadySameChat $false -ListReady $true -OldWasWhitelisted $true -OldHeader '目标甲群' -NewHeader '目标乙群' -StableCount 0 -HeaderValid $true) -eq 'Continue') 'Changed title should continue verification'
Assert ((Test-QqClickStateDecision -AlreadySameChat $false -ListReady $true -OldWasWhitelisted $true -OldHeader '目标甲群' -NewHeader '目标甲群' -StableCount 1 -StableLimit 2 -HeaderValid $true) -eq 'Wait') 'First unchanged frame should wait'
Assert ((Test-QqClickStateDecision -AlreadySameChat $false -ListReady $true -OldWasWhitelisted $true -OldHeader '目标甲群' -NewHeader '目标甲群' -StableCount 2 -StableLimit 2 -HeaderValid $true) -eq 'StopUnchanged') 'Repeated old title should stop the screen'
Assert ((Test-QqClickStateDecision -AlreadySameChat $false -ListReady $true -OldWasWhitelisted $false -OldHeader '' -NewHeader '' -StableCount 0 -HeaderValid $false -Attempt 2 -MaxAttempts 4) -eq 'Wait') 'Early empty frame should retry'
Assert ((Test-QqClickStateDecision -AlreadySameChat $false -ListReady $true -OldWasWhitelisted $false -OldHeader '' -NewHeader '' -StableCount 0 -HeaderValid $false -Attempt 4 -MaxAttempts 4) -eq 'StopUnknown') 'Repeated empty state should stop the screen'

# OCR 列表签名：只取名字列表区域，忽略昵称/搜索头和右侧聊天消息。
$sigRows=@(
  [pscustomobject]@{x=20;y=20;text='顶部昵称'},
  [pscustomobject]@{x=140;y=180;text='A 群'},
  [pscustomobject]@{x=150;y=250;text='预览'},
  [pscustomobject]@{x=600;y=180;text='右侧聊天正文'}
)
$sig=ConvertTo-QqListSignature -Rows $sigRows -CaptureW 1000 -CaptureH 800 -XFrom .08 -XTo .42
Assert ($sig -eq 'A群|预览') ('List signature must isolate list text; got: ' + $sig)
Assert (-not (Get-QqListResetDecision -Previous '' -Current '')) 'Empty signatures must not certify top'
Assert (Get-QqListResetDecision -Previous $sig -Current $sig) 'Repeated nonempty list signature certifies top'
foreach($p in @($source,(Join-Path $root 'maafw-probe/qqread.ps1'),$PSCommandPath)) {$b=[IO.File]::ReadAllBytes($p);Assert ($b[0]-eq 239 -and $b[1]-eq 187 -and $b[2]-eq 191) 'Missing BOM'}
# 环境条件不满足 → 记"跳过"（code=0），不要记成"崩溃"（code=1）：
# 否则自检每小时红一次，真正的故障被淹掉。真实故障仍必须是崩溃。
$skipFn=$ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Test-QqEnvSkip'},$true)
Assert ($null -ne $skipFn) 'Test-QqEnvSkip not found'
. ([scriptblock]::Create($skipFn.Extent.Text))
Assert (Test-QqEnvSkip 'INPUT_TARGET_LOST: QQ 无法取得前台，后台滚动未生效，未发送真实滚轮') 'Foreground refusal must be a skip'
Assert (Test-QqEnvSkip 'INPUT_TARGET_LOST: 滚动点不在目标窗口上（被其他窗口遮挡），未发送滚轮') 'Occluded wheel point must be a skip'
Assert (-not (Test-QqEnvSkip 'INPUT_TARGET_LOST: QQ 窗口或截图尺寸无效')) 'Invalid capture size must stay a crash'
Assert (-not (Test-QqEnvSkip 'System.OutOfMemoryException')) 'Real exceptions must stay a crash'
Assert (-not (Test-QqEnvSkip '')) 'Empty message is not a skip'
Write-Host 'PASS: QQ top-row geometry, live rectangle, wheel direction/failure, page identity, click failure, skip-vs-crash (offline).'
