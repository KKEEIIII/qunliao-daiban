// 改状态.mjs —— 微信"完成反馈"的确定性执行器（群聊待办）
//
// 为什么存在：用户在微信里说"第3条做完了"时，DSH agent 会来改 todos.json。
// 但如果让 agent 自己（用 PowerShell 或任何方式）重写这个 JSON，历史坑很多：
//   · PS 5.1 ConvertTo-Json 会写 UTF-8 BOM + 把单元素数组写成对象 → 插件读成空 → 待办被清空（实测丢过 2 条）
//   · agent 手写 JSON 可能丢字段/改错状态
// 所以把"改状态"收敛成这一个脚本：只做一件事，安全地读改写 + 用插件自己的 renderMemo 重建 MEMO.md。
//
// 用法（node 绝对路径，见 dsh-接入\提醒配置.json 的 wechat.nodePath）：
//   node 改状态.mjs list               列出未完成待办（编号 = "第N条"的 N）
//   node 改状态.mjs done    <查询词>    标记完成
//   node 改状态.mjs ignored <查询词>    忽略
//   node 改状态.mjs deleted <查询词>    删除（软删除：隐藏 + 写墓碑，不会复活）
//   node 改状态.mjs open    <查询词>    重新打开（撤销完成/忽略/删除）
//   node 改状态.mjs add     <标题> [--due <ISO时间>]   新增待办（2026-10-16 起支持，手动加提醒用）
// <查询词> 三种写法：
//   数字（如 3）        = list 里的第 N 条（1 起）
//   id 或 id 前缀       = 如 tg-20261014-001
//   标题关键词          = 标题包含该词；命中多条时列候选退出码 2，绝不猜
//
// 退出码：0 成功 / 2 有歧义（打印候选）/ 1 没找到或出错（打印原因）
// 改动前自动备份 todos.json / MEMO.md → *.bak-wx-<时间戳>（和看板一致的习惯）
// 测试可用环境变量 DSH_TODO_DIR 指向一个临时目录（真实数据零风险）。
import { copyFileSync, existsSync, readFileSync, unlinkSync, writeFileSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import vm from 'node:vm'

const here = dirname(fileURLToPath(import.meta.url))
const ws = resolve(here, '..')
// 默认就在 群聊待办\ 目录里；测试时用 DSH_TODO_DIR 覆盖
const todoDir = process.env.DSH_TODO_DIR || here
const todosPath = join(todoDir, 'todos.json')
const memoPath = join(todoDir, 'MEMO.md')
const suppressedPath = join(todoDir, 'suppressed.json')
const lockPath = join(todoDir, '改状态.lock')
const pluginIndex = join(ws, 'dsh-msg-memo', 'lib', 'index.js')
const SUPPRESS_TTL_DAYS = 90

// 2026-12-05：墓碑。物理删除/忽略/完成时写一条 chat+evidence+title，
// 插件合并前先查它 → 同一段历史再被采集时不会把删掉的待办"长回来"。
function normText(s) { return String(s ?? '').replace(/\s+/g, '').replace(/[：:，。、．（）()]/g, '') }
function loadSuppressed() {
  try {
    if (!existsSync(suppressedPath)) return []
    const d = JSON.parse(readFileSync(suppressedPath, 'utf8').replace(/^\uFEFF/, ''))
    const arr = Array.isArray(d) ? d : (Array.isArray(d?.items) ? d.items : [])
    const cut = Date.now() - SUPPRESS_TTL_DAYS * 86400000
    return arr.filter((x) => { const at = Date.parse(String(x?.at ?? '')); return !Number.isFinite(at) || at >= cut })
  } catch { return [] }
}
function saveSuppressed(items) {
  writeFileSync(suppressedPath, JSON.stringify({ version: 1, items }, null, 2), 'utf8')
}
function sameChatLoose(a, b) {
  const x = normText(a), y = normText(b)
  if (!x || !y) return false
  if (x === y) return true
  return x.length >= 2 && y.includes(x) || y.length >= 2 && x.includes(y)
}
function sameTodo(x, target) {
  const chat = String(target?.source?.chat ?? target?.chat ?? '')
  if (!sameChatLoose(x?.chat, chat)) return false
  const title = normText(target?.title), oldTitle = normText(x?.title)
  if (title && oldTitle && title === oldTitle) return true
  const ev = normText(target?.evidence), oldEv = normText(x?.evidence)
  return !!(ev && oldEv && (ev === oldEv || (ev.length >= 8 && oldEv.includes(ev)) || (oldEv.length >= 8 && ev.includes(oldEv))))
}
function addTombstone(target, status) {
  const items = loadSuppressed().filter((x) => !sameTodo(x, target))
  items.push({
    chat: String(target?.source?.chat ?? target?.chat ?? ''),
    title: String(target?.title ?? ''),
    evidence: String(target?.evidence ?? ''),
    due: target?.due ?? null,
    status,
    at: new Date().toISOString(),
  })
  saveSuppressed(items)
}
function removeTombstone(target) {
  saveSuppressed(loadSuppressed().filter((x) => !sameTodo(x, target)))
}

const argv = process.argv.slice(2)
const CMD = (argv[0] || '').toLowerCase()
const QUERY = (argv.slice(1).join(' ')).trim()   // 允许"报名表"或"示例学校新闻 示例机构"这类带空格的
const VALID_CMDS = new Set(['list', 'done', 'ignored', 'deleted', 'open', 'add', 'due', 'rename'])

// add 的参数：标题允许空格；`--due <ISO时间>`（形如 2026-10-30T14:00:00+08:00）为可选截止时间
// due 的参数：<查询词> --due <ISO时间> —— 只改截止时间，不动状态（2026-11-13 用户要求"改成15号"）
let ADD_TITLE = ''
let ADD_DUE = null
let DUE_QUERY = ''
if (CMD === 'add') {
  const i = QUERY.lastIndexOf(' --due ')
  if (i >= 0) { ADD_TITLE = QUERY.slice(0, i).trim(); ADD_DUE = QUERY.slice(i + ' --due '.length).trim() }
  else ADD_TITLE = QUERY
}
if (CMD === 'due') {
  const i = QUERY.lastIndexOf(' --due ')
  if (i >= 0) { DUE_QUERY = QUERY.slice(0, i).trim(); ADD_DUE = QUERY.slice(i + ' --due '.length).trim() }
  else DUE_QUERY = QUERY
}
// rename 的参数：<查询词> --to <新标题>（补充地点、改措辞用，不动状态和时间）
let RENAME_NEW = ''
let RENAME_QUERY = ''
if (CMD === 'rename') {
  const i = QUERY.lastIndexOf(' --to ')
  if (i >= 0) { RENAME_QUERY = QUERY.slice(0, i).trim(); RENAME_NEW = QUERY.slice(i + ' --to '.length).trim() }
  else RENAME_QUERY = QUERY
}

const nowIso = () => {
  const d = new Date()
  const off = -d.getTimezoneOffset()
  const pad = (n) => String(Math.abs(n)).padStart(2, '0')
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}T${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}${off >= 0 ? '+' : '-'}${pad(off / 60)}:${pad(off % 60)}`
}

function readTodos() {
  const raw = readFileSync(todosPath, 'utf8').replace(/^\uFEFF/, '')   // 去 BOM
  const doc = JSON.parse(raw)
  // 容忍"单元素数组被写成对象"（PowerShell 老坑）
  const items = Array.isArray(doc?.items) ? doc.items : doc?.items && typeof doc.items === 'object' ? [doc.items] : []
  return { doc, items }
}

/** 用插件自己的 renderMemo 重建 MEMO.md（vm 抽真实源码，格式和插件一致） */
function renderMemoLikePlugin(items) {
  const src = readFileSync(pluginIndex, 'utf8')
  const start = src.indexOf('function renderMemo(items) {')
  if (start < 0) throw new Error('插件源码里找不到 renderMemo(items)')
  let depth = 0
  let end = -1
  for (let i = src.indexOf('{', start); i < src.length; i += 1) {
    if (src[i] === '{') depth += 1
    else if (src[i] === '}') { depth -= 1; if (depth === 0) { end = i + 1; break } }
  }
  const fnSrc = src.slice(start, end)
  // ⚠️ renderMemo 依赖的模块级变量也要塞进沙箱：插件 2026-11-16 加了 confirmBelow（置信度闸门），
  // 漏了它 → "confirmBelow is not defined" → 改状态/新增全部失败。
  const sandbox = { console, Date, Number, String, Array, Object, JSON, Boolean, confirmBelow: 0.6 }
  vm.createContext(sandbox)
  vm.runInContext(`${fnSrc}\nthis.renderMemo = renderMemo`, sandbox)
  return sandbox.renderMemo(items)
}

const CLOSED = new Set(['done', 'ignored', 'deleted', 'expired'])
const isActive = (it) => it && !CLOSED.has(String(it.status))

/** 未完成列表的编号顺序 = list 命令打印的顺序（due 升序，无 due 排后；再按 createdAt） */
function activeSorted(items) {
  return items.filter(isActive).sort((a, b) => {
    const ta = a.due ? Date.parse(a.due) : Infinity
    const tb = b.due ? Date.parse(b.due) : Infinity
    if (ta !== tb) return ta - tb
    const ca = a.createdAt ? Date.parse(a.createdAt) : 0
    const cb = b.createdAt ? Date.parse(b.createdAt) : 0
    return ca - cb
  })
}

function fmtDue(it) {
  if (!it.due) return '无截止'
  const d = new Date(it.due)
  if (Number.isNaN(d.getTime())) return String(it.due)
  const pad = (n) => String(n).padStart(2, '0')
  return `${d.getMonth() + 1}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`
}

/** 相对今天的天数提示（自动取本机日期，2026-10-16 用户要求"显示还有几天"） */
function daysHint(it) {
  if (!it.due) return ''
  const d = new Date(it.due)
  if (Number.isNaN(d.getTime())) return ''
  const now = new Date()
  const day0 = (x) => new Date(x.getFullYear(), x.getMonth(), x.getDate())
  const diff = Math.round((day0(d) - day0(now)) / 86400000)
  if (diff > 0) return `｜还有 ${diff} 天`
  if (diff === 0) return '｜今天到期'
  return `｜已过期 ${-diff} 天`
}

function clip(s, n) {
  s = String(s ?? '')
  return s.length > n ? s.slice(0, n - 1) + '…' : s
}

/** 截断展示；但"请假/去不了"类标题不省略（2026-10-16 用户要求） */
function clipSmart(s, n) {
  s = String(s ?? '')
  if (/请假|去不了|无法到场|缺席/.test(s)) return s
  return clip(s, n)
}

function lineOf(it, idx) {
  const src = it.source && it.source.chat ? `（${it.source.chat}）` : ''
  return `${idx !== undefined ? idx + 1 + '. ' : ''}${clipSmart(it.title, 36)}｜${fmtDue(it)}${daysHint(it)}${src}`
}

// ── 单实例锁：改状态是"读-改-写"，两个并发实例可能互相覆盖 ──
// 与 提醒器.ps1 的 reminder.lock 同一思路；>60 秒视为上次崩了，接管。
// ⚠️ 只在拿到锁之后才允许 process.exit 之外的正常路径；释放锁必须发生在退出之前
//   （Node 的 process.exit 不执行 finally，所以锁的释放靠 run() 返回 + 外层 finally）。
function acquireLock() {
  try {
    writeFileSync(lockPath, `${Date.now()}\n`, { flag: 'wx' })
    return true
  } catch (e) {
    if (e.code === 'EEXIST' && existsSync(lockPath)) {
      try {
        const ageMs = Date.now() - Number(String(readFileSync(lockPath, 'utf8')).trim())
        if (Number.isFinite(ageMs) && ageMs > 60000) {
          writeFileSync(lockPath, `${Date.now()}\n`, { flag: 'w' })
          return true
        }
      } catch { /* fallthrough */ }
      console.error('另一个改状态实例还在跑（改状态.lock）→ 稍等几秒再试')
      process.exit(1)
    }
    throw e
  }
}
function releaseLock() {
  try { if (existsSync(lockPath)) unlinkSync(lockPath) } catch { /* 不致命 */ }
}

if (!VALID_CMDS.has(CMD)) {
  console.error('用法：\n  node 改状态.mjs list\n  node 改状态.mjs done <编号|id|关键词>\n  node 改状态.mjs ignored <编号|id|关键词>\n  node 改状态.mjs deleted <编号|id|关键词>\n  node 改状态.mjs open <编号|id|关键词>\n  node 改状态.mjs add <标题> [--due <ISO时间>]\n  node 改状态.mjs due <编号|id|关键词> --due <ISO时间>')
  process.exit(1)
}
if (CMD !== 'list' && !QUERY) {
  console.error(`${CMD} 需要一个查询词：编号（list 里的第 N 条）/ id / 标题关键词`)
  process.exit(1)
}

/** 返回退出码；锁的获取/释放都在外面，保证 process.exit 之前一定已释放 */
function run() {
  const { doc, items } = readTodos()
  const act = activeSorted(items)

  // ── list：只读，不拿锁 ──
  if (CMD === 'list') {
    if (act.length === 0) {
      console.log(`没有未完成的待办。（共 ${items.length} 条，${items.length - act.length} 条已关闭）`)
      return 0
    }
    console.log(`未完成 ${act.length} 条：`)
    act.forEach((it, i) => console.log(lineOf(it, i)))
    const doneN = items.length - act.length
    if (doneN > 0) console.log(`另外 ${doneN} 条已完成/已忽略。`)
    console.log('回复"完成+编号"（如"完成 3"）或"完成+关键词"标记完成；"忽略+编号"表示这条不算。')
    return 0
  }

  // ── add：新增待办（手动加提醒；与下方改状态一样走 备份→渲染→Node 落盘，不带 BOM）──
  if (CMD === 'add') {
    if (!ADD_TITLE) { console.error('add 需要标题：node 改状态.mjs add <标题> [--due <ISO时间>]'); return 1 }
    if (ADD_DUE && Number.isNaN(Date.parse(ADD_DUE))) {
      console.error(`--due 时间解析不了："${ADD_DUE}"（建议形如 2026-10-30T14:00:00+08:00）`)
      return 1
    }
    const same = act.find((x) => String(x.title || '').trim() === ADD_TITLE)
    if (same) { console.error(`已经有一条未完成的同名待办：${clipSmart(same.title, 50)}（编号见 list）`); return 1 }
    const pad2 = (n) => String(n).padStart(2, '0')
    const dNow = new Date()
    const prefix = `tg-${dNow.getFullYear()}${pad2(dNow.getMonth() + 1)}${pad2(dNow.getDate())}-`
    let maxSeq = 0
    for (const x of items) {
      if (x.id && x.id.startsWith(prefix)) {
        const n = Number(x.id.slice(prefix.length))
        if (Number.isInteger(n) && n > maxSeq) maxSeq = n
      }
    }
    const newItem = {
      id: `${prefix}${String(maxSeq + 1).padStart(3, '0')}`,
      title: ADD_TITLE,
      who: '我',
      due: ADD_DUE || null,
      due_kind: ADD_DUE ? 'absolute' : 'none',
      priority: 'normal',
      confidence: 0.9,
      status: 'open',
      source: { chat: '待办管家', sender: '<用户名>', ts: nowIso(), msgId: '' },
      evidence: '微信「待办管家」手动添加（用户要求设提醒）',
      createdAt: nowIso()
    }
    items.push(newItem)
    doc.updatedAt = nowIso()
    const stamp2 = new Date().toISOString().replace(/[:.]/g, '-')
    copyFileSync(todosPath, `${todosPath}.bak-wx-${stamp2}`)
    if (existsSync(memoPath)) copyFileSync(memoPath, `${memoPath}.bak-wx-${stamp2}`)
    const memoText2 = renderMemoLikePlugin(items)
    writeFileSync(todosPath, JSON.stringify(doc, null, 2), 'utf8')
    writeFileSync(memoPath, memoText2, 'utf8')
    console.log(`已添加 ✅：${clipSmart(newItem.title, 50)}`)
    console.log(`（截止 ${fmtDue(newItem)}；MEMO.md 已同步重建）`)
    return 0
  }

  // ── 解析查询词 ──
  const Q = CMD === 'due' ? DUE_QUERY : CMD === 'rename' ? RENAME_QUERY : QUERY
  let target = null
  if (/^\d+$/.test(Q)) {
    const idx = Number(Q) - 1
    if (idx >= 0 && idx < act.length) target = act[idx]
    else {
      console.error(`编号 ${Q} 超出范围：当前未完成只有 ${act.length} 条。当前列表：`)
      act.forEach((it, i) => console.error(lineOf(it, i)))
      return 1
    }
  } else {
    // 先精确 id，再 id 前缀，再标题包含
    const byId = items.find((x) => x.id === Q)
    const byPrefix = byId ? [] : items.filter((x) => x.id && x.id.startsWith(Q))
    const byTitle = (byId || byPrefix.length)
      ? []
      : items.filter((x) => String(x.title || '').toLowerCase().includes(Q.toLowerCase()))
    const cands = byId ? [byId] : byPrefix.length ? byPrefix : byTitle
    if (cands.length === 0) {
      console.error(`没找到和"${Q}"匹配的待办。当前未完成：`)
      act.forEach((it, i) => console.error(lineOf(it, i)))
      return 1
    }
    if (cands.length > 1) {
      console.error(`"${Q}"匹配到 ${cands.length} 条，请说具体一点：`)
      cands.forEach((it, i) => console.error(lineOf(it, i)))
      return 2
    }
    target = cands[0]
  }

  // ── due：只改截止时间，不动状态 ──
  if (CMD === 'due') {
    if (!ADD_DUE) { console.error('due 需要 --due：node 改状态.mjs due <编号|id|关键词> --due 2026-11-15T19:00:00+08:00'); return 1 }
    if (Number.isNaN(Date.parse(ADD_DUE))) {
      console.error(`--due 时间解析不了："${ADD_DUE}"（建议形如 2026-11-15T19:00:00+08:00）`)
      return 1
    }
    const oldDue = fmtDue(target)
    const stampD = new Date().toISOString().replace(/[:.]/g, '-')
    copyFileSync(todosPath, `${todosPath}.bak-wx-${stampD}`)
    if (existsSync(memoPath)) copyFileSync(memoPath, `${memoPath}.bak-wx-${stampD}`)
    target.due = ADD_DUE
    target.due_kind = 'absolute'
    doc.updatedAt = nowIso()
    const memoTextD = renderMemoLikePlugin(items)
    writeFileSync(todosPath, JSON.stringify(doc, null, 2), 'utf8')
    writeFileSync(memoPath, memoTextD, 'utf8')
    console.log(`已改截止时间 ✅：${clipSmart(target.title, 50)}`)
    console.log(`（${oldDue} → ${fmtDue(target)}；MEMO.md 已同步重建）`)
    return 0
  }

  // ── rename：只改标题，不动状态和时间 ──
  if (CMD === 'rename') {
    if (!RENAME_NEW) { console.error('rename 需要 --to：node 改状态.mjs rename <编号|id|关键词> --to <新标题>'); return 1 }
    const oldTitle = String(target.title || '')
    const stampR = new Date().toISOString().replace(/[:.]/g, '-')
    copyFileSync(todosPath, `${todosPath}.bak-wx-${stampR}`)
    if (existsSync(memoPath)) copyFileSync(memoPath, `${memoPath}.bak-wx-${stampR}`)
    target.title = RENAME_NEW
    doc.updatedAt = nowIso()
    const memoTextR = renderMemoLikePlugin(items)
    writeFileSync(todosPath, JSON.stringify(doc, null, 2), 'utf8')
    writeFileSync(memoPath, memoTextR, 'utf8')
    console.log(`已改标题 ✅：${clipSmart(oldTitle, 40)} → ${clipSmart(RENAME_NEW, 40)}`)
    console.log('（MEMO.md 已同步重建）')
    return 0
  }

  const newStatus = CMD === 'open' ? 'open' : CMD   // done / ignored / deleted / open
  if (String(target.status) === newStatus) {
    console.log(`这条已经是该状态：${clipSmart(target.title, 50)}`)
    return 0
  }

  // ── 备份 → 改 → 写回（全程 Node，不带 BOM）──
  const stamp = new Date().toISOString().replace(/[:.]/g, '-')
  copyFileSync(todosPath, `${todosPath}.bak-wx-${stamp}`)
  if (existsSync(memoPath)) copyFileSync(memoPath, `${memoPath}.bak-wx-${stamp}`)

  target.status = newStatus
  if (newStatus === 'open') delete target.closedAt
  else target.closedAt = nowIso()
  doc.updatedAt = nowIso()
  // ⚠️ 2026-10-15 深夜修（外部审查 F17）：先渲染 MEMO、再落盘——渲染失败时 todos 不会被改一半
  const memoText = renderMemoLikePlugin(items)
  writeFileSync(todosPath, JSON.stringify(doc, null, 2), 'utf8')
  writeFileSync(memoPath, memoText, 'utf8')
  // 2026-12-05：删除/忽略/完成写墓碑；open 撤销时把墓碑删掉。
  if (newStatus === 'open') removeTombstone(target)
  else addTombstone(target, newStatus)

  const label = { done: '已完成 ✅', ignored: '已忽略', deleted: '已删除（隐藏）', open: '已重新打开' }[newStatus]
  console.log(`${label}：${clipSmart(target.title, 50)}`)
  console.log(`（原截止 ${fmtDue(target)}；MEMO.md 已同步重建）`)
  return 0
}

// 结构化退出：先放锁，再 process.exit（Node 的 process.exit 不跑 finally）
let code = 1
if (CMD === 'list') {
  try { code = run() } catch (e) { console.error('list 失败：' + (e && e.message ? e.message : e)); code = 1 }
} else {
  acquireLock()   // 抢不到锁时在这里 process.exit(1)（此时还没拿到锁，不需要释放）
  try { code = run() } catch (e) { console.error('改状态失败：' + (e && e.message ? e.message : e)); code = 1 } finally { releaseLock() }
}
process.exit(code)
