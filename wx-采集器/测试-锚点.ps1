# 测试-锚点.ps1 —— 锚点/翻屏边界专项回归（2026-12-05）
# 覆盖：模糊匹配、重叠校验、最新 6 行 + 最新时间、旧 2 列兼容、原子写、同群旧 key 清理。
$ErrorActionPreference = 'Stop'
$fail = 0
function Check($name, $ok) {
  if ($ok) { Write-Host ("  PASS  " + $name) }
  else { Write-Host ("  FAIL  " + $name); $script:fail++ }
}
$here = $PSScriptRoot
. (Join-Path $here 'wxlib.ps1')

# 从采集器里按 AST 抽 Test-QqHistoryTextBoundary（不执行主流程）
$collector = Join-Path $here '采集器-QQ.ps1'
$tokens = $null; $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($collector, [ref]$tokens, [ref]$errors)
Check '采集器能解析（0 个语法错误）' ($errors.Count -eq 0)
$fn = $ast.Find({ param($x) $x -is [Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq 'Test-QqHistoryTextBoundary' }, $true)
Check '存在 Test-QqHistoryTextBoundary' ($null -ne $fn)
if ($fn) { . ([scriptblock]::Create($fn.Extent.Text)) }

$temp = Join-Path ([IO.Path]::GetTempPath()) ('anchor-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $temp | Out-Null
$af = Join-Path $temp 'seen-anchors.txt'

try {
  Write-Host ''
  Write-Host '=== 1. 文本相似度：容忍 1-2 字 OCR 抖动 ==='
  Check '完全相同 → true' (Test-ChatTextSimilar -A '请大家带上电脑和充电器' -B '请大家带上电脑和充电器')
  Check '只差一个句号 → true' (Test-ChatTextSimilar -A '请大家带上电脑和充电器' -B '请大家带上电脑和充电器。')
  Check '差两个字（80% 内）→ true' (Test-ChatTextSimilar -A '今天下午三点在普照楼231开会' -B '今天下午三点在普照楼231开会。')
  Check '完全无关 → false' (-not (Test-ChatTextSimilar -A '今天下午三点开会' -B '明天早上八点体检'))
  Check '编辑距离 abc/abd = 1' ((Get-ChatTextEditDistance -A 'abc' -B 'abd') -eq 1)

  Write-Host ''
  Write-Host '=== 2. 两屏重叠：有一条相同消息就算接上 ==='
  $prev = @('今天下午三点在普照楼231开会，请带电脑', '收到请回复，谢谢大家配合工作')
  $cur = @('今天下午三点在普照楼231开会，请带电脑。', '这是新消息，前面那条已经出现过')
  Check '同一条消息 OCR 差一个句号 → 命中' ((Test-ChatScreenOverlap -Previous $prev -Current $cur) -ge 1)
  Check '两屏完全无关 → 0' ((Test-ChatScreenOverlap -Previous $prev -Current @('另一件完全不同的事情', '第二行也完全无关')) -eq 0)

  Write-Host ''
  Write-Host '=== 3. 锚点命中：至少 2 行、短行不算 ==='
  $anchors = @('今天下午三点在普照楼231开会', '请大家带上电脑和充电器', '收到请回复')
  $lines = @('今天下午三点在普照楼231开会（OCR变体）', '请大家带上电脑和充电器')
  Check '2 行命中（含 1 行 OCR 抖动）→ true' (Test-QqHistoryTextBoundary -Lines $lines -Anchors $anchors)
  Check '只命中 1 行 → false' (-not (Test-QqHistoryTextBoundary -Lines @('今天下午三点在普照楼231开会') -Anchors $anchors))
  Check '只有短锚点 → false' (-not (Test-QqHistoryTextBoundary -Lines @('收到', '好的') -Anchors @('的', '收到')))
  Check '空锚点 → false' (-not (Test-QqHistoryTextBoundary -Lines $lines -Anchors @()))

  Write-Host ''
  Write-Host '=== 4. 保存/读取：最新 6 行 + 最新时间 ==='
  $t = [datetime]'2026-12-05T20:09:00'
  $six = @('第一行消息内容足够长', '第二行消息内容足够长', '第三行消息内容足够长', '第四行消息内容足够长', '第五行消息内容足够长', '第六行消息内容足够长')
  Save-ChatAnchors -AnchorFile $af -Key 'qq|测试群' -Lines $six -Take 6 -Time $t
  $recs = @(Get-ChatAnchorRecords -AnchorFile $af -Key 'qq|测试群')
  Check '写入 6 行' ($recs.Count -eq 6)
  Check '6 行都带时间' (@($recs | Where-Object { $null -ne $_.time }).Count -eq 6)
  Check '时间 = 2026-12-05 20:09' ($recs[0].time -eq $t)
  Check '没有残留 .tmp 文件' (@(Get-ChildItem -LiteralPath $temp -Filter '*.tmp-*').Count -eq 0)

  Write-Host ''
  Write-Host '=== 5. 再写一次：同 key 只保留一份（原子替换）==='
  Save-ChatAnchors -AnchorFile $af -Key 'qq|测试群' -Lines @('新的第一行消息内容', '新的第二行消息内容') -Take 2 -Time $t
  $recs2 = @(Get-ChatAnchorRecords -AnchorFile $af -Key 'qq|测试群')
  Check '同 key 覆盖后只保留 2 行' ($recs2.Count -eq 2)
  Check '第二次写后没有 .tmp 文件' (@(Get-ChildItem -LiteralPath $temp -Filter '*.tmp-*').Count -eq 0)

  Write-Host ''
  Write-Host '=== 6. 旧 2 列格式兼容（time = null）==='
  $legacy = Join-Path $temp 'legacy.txt'
  [IO.File]::WriteAllLines($legacy, @("qq|测试群`t旧格式第一行消息内容", "qq|测试群`t旧格式第二行消息内容"), (New-Object Text.UTF8Encoding($false)))
  $old = @(Get-ChatAnchorRecords -AnchorFile $legacy -Key 'qq|测试群')
  Check '能读旧 2 列' ($old.Count -eq 2)
  Check '旧记录没有时间' (@($old | Where-Object { $null -eq $_.time }).Count -eq 2)

  Write-Host ''
  Write-Host '=== 7. 同群旧 key 清理（避免 3-4 份锚点）==='
  $clean = Join-Path $temp 'clean.txt'
  [IO.File]::WriteAllLines($clean, @("qq|示例群B（159）`t2026-11-28T19:45:00+08:00`t旧 key 的锚点行内容", "qq|示例群B`t2026-12-05T20:09:00+08:00`t新 key 的锚点行内容"), (New-Object Text.UTF8Encoding($false)))
  Save-ChatAnchors -AnchorFile $clean -Key 'qq|示例群B' -Lines @('新的锚点行内容足够长', '第二行锚点内容足够长') -Take 2 -ConsolidateFuzzy '示例群B' -ConsolidateWhitelist @('示例群B') -Time $t
  $cleanText = [IO.File]::ReadAllText($clean)
  Check '旧 key 被清掉' (-not $cleanText.Contains('示例群B'))
  Check '新 key 仍在' ($cleanText.Contains('qq|示例群B'))

  Write-Host ''
  Write-Host '=== 8. 时间行 OCR 容错（P1-12）==='
  $now = [datetime]'2026-12-05T20:00:00'
  $fmt = { param($d) if ($d) { $d.ToString('MM-dd HH:mm') } else { 'null' } }
  Check '昨天19:22' ((& $fmt (ConvertFrom-ChatTimeText -Text '昨天19:22' -Now $now)) -eq '12-04 19:22')
  Check '昨天2333（丢冒号）' ((& $fmt (ConvertFrom-ChatTimeText -Text '昨天2333' -Now $now)) -eq '12-04 23:33')
  Check '星期五19℃8（℃ 当冒号）' ((& $fmt (ConvertFrom-ChatTimeText -Text '星期五19℃8' -Now $now)) -eq '12-04 19:08')
  Check '10月26日19:22' ((& $fmt (ConvertFrom-ChatTimeText -Text '10月26日19:22' -Now $now)) -eq '10-26 19:22')
  Check '今天 9：05（全角冒号）' ((& $fmt (ConvertFrom-ChatTimeText -Text '今天 9：05' -Now $now)) -eq '12-05 09:05')
  Check '不是时间 → null' ((& $fmt (ConvertFrom-ChatTimeText -Text '今天下午三点开会' -Now $now)) -eq 'null')

  Write-Host ''
  Write-Host '=== 9. 微信滚回校验：标题 + 末 2 行（模糊，P1-10）==='
  $exp = @('第一行历史消息内容', '第二行历史消息内容', '最后一条消息内容')
  $act = @('完全不同的第一行', '第二行历史消息内容。', '最后一条消息内容。')
  Check '整屏不同但末 2 行对得上 → true' (Test-WxHistoryPageMatches -ExpectedTitle '测试群' -ExpectedLines $exp -ActualTitle '测试群' -ActualLines $act -TailLines 2)
  Check '标题不符 → false' (-not (Test-WxHistoryPageMatches -ExpectedTitle '测试群' -ExpectedLines $exp -ActualTitle '别的群' -ActualLines $act -TailLines 2))
  Check '末 2 行都对不上 → false' (-not (Test-WxHistoryPageMatches -ExpectedTitle '测试群' -ExpectedLines $exp -ActualTitle '测试群' -ActualLines @('无关一', '无关二') -TailLines 2))

  Write-Host ''
  Write-Host '=== 10. 微信锚点路径：Save-ChatAnchors 用 Records 模式（和采集器.ps1 一致）==='
  $wxFile = Join-Path $temp 'wx-anchor.txt'
  $recs = @(
    [pscustomobject]@{ line = '请大家明天前提交报名表'; time = [datetime]'2026-12-09T18:00:00' }
    [pscustomobject]@{ line = '收到请回复确认'; time = [datetime]'2026-12-09T18:05:00' }
    [pscustomobject]@{ line = '会议时间改为周五下午三点'; time = [datetime]'2026-12-09T19:00:00' }
  )
  Save-ChatAnchors -AnchorFile $wxFile -Key 'wx|测试群' -Records $recs -Take 6 -ConsolidateFuzzy '测试群' -ConsolidateWhitelist @('测试群')
  $wxOut = @(Get-ChatAnchorRecords -AnchorFile $wxFile -Key 'wx|测试群')
  Check '微信 Records 模式写入 3 行' ($wxOut.Count -eq 3)
  Check '最后一行时间 = 19:00' ($wxOut[2].time -eq ([datetime]'2026-12-09T19:00:00'))
  Check '微信锚点原子写无残留 .tmp' (@(Get-ChildItem -LiteralPath $temp -Filter '*.tmp-*').Count -eq 0)
}
finally {
  Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
if ($fail -eq 0) { Write-Host '===== 全部通过 ====='; exit 0 }
Write-Host ("===== 失败 {0} 项 =====" -f $fail); exit 1
