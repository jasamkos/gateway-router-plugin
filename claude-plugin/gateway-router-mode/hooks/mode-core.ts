// Version 2 of the mode picker: what the files say, as plain values and plain sentences. No I/O here.
import type { TaskMode } from '../types'

export const MODE_FILE = '.claude/briefs/MODE'
export const REVIEW_FILE = '.claude/briefs/REVIEW'
export const ACTIVE_FILE = '.claude/briefs/ACTIVE'
// Each Claude Code session keeps its own MODE, REVIEW and ACTIVE here; the files above are what a session
// without its own file reads (gateway-router/hooks/common.mjs stateFile).
export const SESSIONS_DIR = '.claude/briefs/sessions'
const SESSION_ID = /^[A-Za-z0-9_-]{1,128}$/
export const TASK_MODES: readonly TaskMode[] = ['direct', 'quick', 'design', 'build', 'research']
const MAX_CHOICE_BYTES = 64
// The modes a ledger runs in, and the suffix of a ledger file: as the core hooks check them.
const LEDGER_MODES = ['design', 'build', 'research'] as const
const LEDGER_SUFFIX = '.ledger.json'
const CONFIG_FILE = '.claude/gateway-router.json'

export type ModeChoice = TaskMode | 'auto'
export type Review = 'on' | 'off'
export type FileRead = { kind: 'absent' } | { kind: 'error' } | { kind: 'ok'; text: string }
type LedgerTask = { id: string; status: string; goal?: string; effort?: string | null }
export type Ledger = { mode?: string; goal?: string; tasks?: LedgerTask[] }
export type ConfigV2 = {
  version?: number
  defaultMode?: string
  review?: string
  gates?: string
  models?: Record<string, string>
  providers?: { codex?: { approved?: boolean; model?: string | null } }
  budget?: Partial<BudgetSettings>
}

// limit-router: the plan's usage, as the core's status line mirrors it into the project (the pane reads project
// files only). The thresholds match budget.mjs's DEFAULT_BUDGET; contract.check.mjs keeps them equal.
export const USAGE_FILE = '.claude/briefs/USAGE.json'
type Thresholds = { tight: number; low: number; exhausted: number }
export type BudgetSettings = { five_hour: Thresholds; seven_day: Thresholds; grace_minutes: number; stale_minutes: number }
export const BUDGET_DEFAULTS: BudgetSettings = {
  five_hour: { tight: 70, low: 85, exhausted: 98 },
  seven_day: { tight: 80, low: 90, exhausted: 98 },
  grace_minutes: 30,
  stale_minutes: 10,
}
export type BudgetLevel = 'ok' | 'tight' | 'low' | 'exhausted' | 'unknown'
type Win = { pct: number; resets_at: number | null }
export type Budget = { level: BudgetLevel; five_hour: Win | null; seven_day: Win | null; codex: boolean }
const LEVEL_ORDER: BudgetLevel[] = ['ok', 'tight', 'low', 'exhausted']

const winOf = (raw: unknown): Win | null => {
  if (!raw || typeof raw !== 'object') return null
  const w = raw as { pct?: unknown; resets_at?: unknown }
  if (typeof w.pct !== 'number' || !Number.isFinite(w.pct)) return null
  return { pct: Math.max(0, Math.min(100, w.pct)), resets_at: typeof w.resets_at === 'number' && w.resets_at > 0 ? w.resets_at : null }
}

function levelOfWin(w: Win | null, t: Thresholds, graceMinutes: number, nowS: number): BudgetLevel {
  if (!w || (w.resets_at && w.resets_at <= nowS)) return 'ok'
  const level: BudgetLevel = w.pct >= t.exhausted ? 'exhausted' : w.pct >= t.low ? 'low' : w.pct >= t.tight ? 'tight' : 'ok'
  return level === 'low' && w.resets_at && w.resets_at - nowS <= graceMinutes * 60 ? 'tight' : level
}

// null when nothing was ever reported: a session on an API key or a gateway, or before the first reply.
export function budgetFrom(usage: FileRead | undefined, config: ConfigV2 | null, nowMs: number): Budget | null {
  if (!usage || usage.kind !== 'ok') return null
  let claude: { five_hour?: unknown; seven_day?: unknown; ts?: unknown; exhausted?: unknown } | undefined
  try {
    claude = JSON.parse(usage.text)?.claude
  } catch {
    return null
  }
  if (!claude || typeof claude !== 'object') return null
  const own = config?.budget ?? {}
  const settings: BudgetSettings = {
    ...BUDGET_DEFAULTS,
    ...own,
    five_hour: { ...BUDGET_DEFAULTS.five_hour, ...(own.five_hour ?? {}) },
    seven_day: { ...BUDGET_DEFAULTS.seven_day, ...(own.seven_day ?? {}) },
  }
  const nowS = Math.floor(nowMs / 1000)
  const five_hour = winOf(claude.five_hour)
  const seven_day = winOf(claude.seven_day)
  const codex = config?.providers?.codex?.approved === true
  const stale = typeof claude.ts !== 'number' || nowS - claude.ts > settings.stale_minutes * 60
  if (stale && claude.exhausted !== true) return { level: 'unknown', five_hour, seven_day, codex }
  const a = levelOfWin(five_hour, settings.five_hour, settings.grace_minutes, nowS)
  const b = levelOfWin(seven_day, settings.seven_day, settings.grace_minutes, nowS)
  let level = LEVEL_ORDER.indexOf(a) >= LEVEL_ORDER.indexOf(b) ? a : b
  // The same rule as markEnd in gateway-router's budget.mjs: the first 5-hour reset after the mark, or one
  // 5-hour window when the recorded reset is older than the mark.
  if (claude.exhausted === true) {
    const at = typeof claude.ts === 'number' ? claude.ts : 0
    const reset = (five_hour ?? seven_day)?.resets_at
    const end = typeof reset === 'number' && reset > at ? reset : at + 5 * 3600
    if (nowS < end) level = 'exhausted'
  }
  return { level, five_hour, seven_day, codex }
}

const clock = (s: number) => new Date(s * 1000).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' })

export function budgetUsage(b: Budget): string {
  const parts = [
    ...(b.five_hour ? [`${Math.round(b.five_hour.pct)}% of 5h${b.five_hour.resets_at ? ` (resets ${clock(b.five_hour.resets_at)})` : ''}`] : []),
    ...(b.seven_day ? [`${Math.round(b.seven_day.pct)}% of week`] : []),
  ]
  return parts.length ? parts.join(', ') : 'usage not reported'
}

const BUDGET_ADVICE: Record<BudgetLevel, string> = {
  ok: 'Work normally.',
  tight: 'Prefer lower effort and smaller dispatches; keep your own turns short.',
  low: 'Checkpoint the ledger now; follow the budget gate (Codex if approved, else finish the current task and pause).',
  exhausted: 'Record state, run node .claude/ledger.mjs pause, and stop; Claude Code continues after the reset.',
  unknown: 'The last report is old (the status line has not run lately); plan conservatively.',
}

// The line each prompt carries.
export function budgetPrompt(b: Budget): string {
  return `Budget: Claude ${b.level}, ${budgetUsage(b)}. ${BUDGET_ADVICE[b.level]} Codex ${b.codex ? 'is approved: node .claude/ledger.mjs plan-budget shows the split' : 'is not approved'}.`
}

// The pane's lines under the ledger.
export function budgetPaneLines(b: Budget | null): string[] {
  if (!b) return ['Budget: not reported yet (it appears after the first reply on a Pro or Max plan)']
  return [`Budget: Claude ${b.level}, ${budgetUsage(b)}`, `Codex: ${b.codex ? 'approved, builds and reviews when the budget says' : 'not approved (rerun /gateway-router:init to approve it)'}`]
}

export type Inputs = {
  config: ConfigV2 | null
  mode: FileRead
  review: FileRead
  active: FileRead
  // The ledger the ACTIVE pointer names; null when there is no pointer to follow.
  ledger: FileRead | null
  // limit-router: the usage mirror and the time to judge it at; both optional so older callers keep working.
  usage?: FileRead
  now?: number
  // The files the three reads came from, when not the checkout's: a problem names the file to fix.
  files?: Partial<StateFiles>
}

export type StateFiles = { mode: string; review: string; active: string }
const CHECKOUT_FILES: StateFiles = { mode: MODE_FILE, review: REVIEW_FILE, active: ACTIVE_FILE }

export const isSessionId = (id: unknown): id is string => typeof id === 'string' && SESSION_ID.test(id)

// Where a session writes each choice: its own directory, or the checkout's files when no session is known.
export function sessionFiles(sid: string | null): StateFiles {
  if (!sid) return CHECKOUT_FILES
  const dir = `${SESSIONS_DIR}/${sid}`
  return { mode: `${dir}/MODE`, review: `${dir}/REVIEW`, active: `${dir}/ACTIVE` }
}


export type State = {
  // null when the answer is unreadable; modeProblem then names what to fix.
  mode: ModeChoice | null
  modeProblem: string | null
  modeAbsent: boolean
  review: Review
  reviewProblem: string | null
  // The mode the active ledger holds; null when no ledger is active.
  lockedTo: TaskMode | null
  ledger: Ledger | null
  gatesOff: boolean
  budget: Budget | null
}

type ModeInfo = { id: TaskMode; hint: string; flow: string }

// The four modes version 1 offers; the order and the text are part of its behaviour.
export const MODES_V1: readonly ModeInfo[] = [
  {
    id: 'quick',
    hint: 'one dispatch, no ledger, no review',
    flow: 'Dispatch one builder or reasoner with the request verbatim. No ledger, no review unless the user asks.',
  },
  {
    id: 'design',
    hint: 'architect owns the doc, one capped review gate',
    flow: 'Write the brief, start the ledger with --mode design, and let architect own the document end to end; each claim it must hold is a ledger task, reviewed through a capped gate.',
  },
  {
    id: 'build',
    hint: 'spec + plan as ledger tasks, parallel builders',
    flow: 'Write the brief, start the ledger with --mode build; architect writes spec and plan as ledger tasks, independent tasks go to builders in one parallel turn, review gates the plan and the final diff.',
  },
  {
    id: 'research',
    hint: 'reasoner + bulk-reader, evidence-backed answer',
    flow: 'Dispatch reasoner with bulk-reader fan-out; every answer carries path:line or a re-runnable command. Start a ledger only if the answer feeds a high-stakes change.',
  },
]

const DIRECT: ModeInfo = {
  id: 'direct',
  hint: 'the session edits itself, no dispatch needed',
  flow: 'Do the work yourself in this session: read, edit and run the tests. Use subagents only for work that would flood this context.',
}
export const MODES_V2: readonly ModeInfo[] = [DIRECT, ...MODES_V1]

export const LEDGER_SWITCH_NOTE = 'A ledger is active. Picking another mode asks before it closes the ledger.'
export const PUSH_REVIEW_ON =
  "Before git push or gh pr create, dispatch cross-reviewer on the branch diff with a line 'Push-Review: yes' in its prompt."
export const PUSH_REVIEW_OFF = 'No review is required before a push.'

// What the pane puts in a choice file; the core hooks read it back.
export const choiceFileText = (choice: string): string => `${choice}\n`

export const isTaskMode = (value: string): value is TaskMode => (TASK_MODES as readonly string[]).includes(value)
export const isModeChoice = (value: string): value is ModeChoice => value === 'auto' || isTaskMode(value)

// A choice file holds one name and an optional newline; anything else is invalid.
const ABSENT = Symbol('absent')
function choiceText(file: FileRead): string | null | typeof ABSENT {
  if (file.kind === 'absent') return ABSENT
  if (file.kind === 'error' || new TextEncoder().encode(file.text).length > MAX_CHOICE_BYTES) return null
  // Trimmed, as the core hooks read it (gateway-router/hooks/common.mjs readChoice).
  return file.text.trim()
}

function parseLedger(file: FileRead | null): Ledger | null {
  if (file?.kind !== 'ok') return null
  try {
    const parsed: unknown = JSON.parse(file.text)
    if (typeof parsed !== 'object' || parsed === null) return null
    const ledger = parsed as Ledger
    // A task list that is no list cannot be shown or resumed: the ledger counts as unreadable.
    const usable = ledger.mode && (LEDGER_MODES as readonly string[]).includes(ledger.mode) && Array.isArray(ledger.tasks ?? [])
    return usable ? ledger : null
  } catch {
    return null
  }
}

type ModeAnswer = Pick<State, 'mode' | 'modeProblem' | 'modeAbsent' | 'lockedTo' | 'ledger'>

function fileMode(file: FileRead, config: ConfigV2 | null, name: string): ModeAnswer {
  const base = { lockedTo: null, ledger: null }
  const text = choiceText(file)
  if (text === ABSENT) {
    const wanted = config?.defaultMode
    const ok = wanted !== undefined && isModeChoice(wanted)
    return { ...base, mode: ok ? wanted : null, modeProblem: ok ? null : '.claude/gateway-router.json', modeAbsent: true }
  }
  if (text === null || (text !== '' && !isModeChoice(text))) {
    return { ...base, mode: null, modeProblem: name, modeAbsent: false }
  }
  return { ...base, mode: text === '' ? 'auto' : (text as ModeChoice), modeProblem: null, modeAbsent: false }
}

function modeAnswer(i: Inputs): ModeAnswer {
  const files = { ...CHECKOUT_FILES, ...i.files }
  const pointer = i.active.kind === 'ok' ? i.active.text.trim() : ''
  if (i.active.kind === 'absent' || (i.active.kind === 'ok' && pointer === '')) return fileMode(i.mode, i.config, files.mode)
  // The file's name, never its content: this text reaches the model with every prompt.
  const label = `active ledger pointer ${files.active}`
  const ledger = pointer.endsWith(LEDGER_SUFFIX) ? parseLedger(i.ledger) : null
  if (!ledger) return { mode: null, modeProblem: label, modeAbsent: false, lockedTo: null, ledger: null }
  return { mode: ledger.mode as TaskMode, modeProblem: null, modeAbsent: false, lockedTo: ledger.mode as TaskMode, ledger }
}

function reviewAnswer(file: FileRead, config: ConfigV2 | null, name: string): Pick<State, 'review' | 'reviewProblem'> {
  const text = choiceText(file)
  if (text === ABSENT) {
    const wanted = config?.review
    return wanted === 'on' || wanted === 'off'
      ? { review: wanted, reviewProblem: null }
      : { review: 'on', reviewProblem: '.claude/gateway-router.json' }
  }
  if (text === 'on' || text === 'off') return { review: text, reviewProblem: null }
  return { review: 'on', reviewProblem: name }
}

// What the core hooks accept as a version 2 config (gateway-router/hooks/common.mjs isPerTask).
function configOk(config: ConfigV2 | null): boolean {
  if (!config || 'profile' in config) return false
  return (config.defaultMode === 'direct' || config.defaultMode === 'auto') && (config.review === 'on' || config.review === 'off')
}

// A config the hooks reject is unreadable here too, whatever the choice files say: the hooks hold the push.
export function resolveState(i: Inputs): State {
  const gatesOff = i.config?.gates === 'off'
  if (!configOk(i.config)) {
    return { mode: null, modeProblem: CONFIG_FILE, modeAbsent: false, review: 'on', reviewProblem: CONFIG_FILE, lockedTo: null, ledger: null, gatesOff, budget: null }
  }
  const budget = budgetFrom(i.usage, i.config, i.now ?? Date.now())
  return { ...modeAnswer(i), ...reviewAnswer(i.review, i.config, i.files?.review ?? REVIEW_FILE), gatesOff, budget }
}

export function statusText(s: State): string {
  return [
    s.modeProblem ? `mode: unreadable (${s.modeProblem}), gates strict` : `mode: ${s.mode}`,
    s.reviewProblem ? `review: unreadable (${s.reviewProblem}), push review on` : `review: ${s.review}`,
    ...(s.gatesOff ? ['gates off'] : []),
    ...(s.budget ? [`budget: ${s.budget.level}`] : []),
  ].join(', ')
}

// A pick that leaves the active ledger: another mode than the ledger's, or any pick past an unreadable pointer.
export function leavesLedger(s: State, wanted: ModeChoice): boolean {
  return s.lockedTo !== null ? wanted !== s.lockedTo : Boolean(s.modeProblem?.startsWith('active ledger'))
}

// A ledger's tasks as a list of task records (an id and a status), whatever the file holds in that field.
export const tasksOf = (ledger: Ledger | null) =>
  (Array.isArray(ledger?.tasks) ? ledger.tasks : []).filter(
    (t): t is LedgerTask => t !== null && typeof t === 'object' && typeof t.id === 'string' && typeof t.status === 'string',
  )

// shared: the pointer a pick writes is the checkout's, which every session without one of its own reads.
const scopeText = (shared: boolean): string => (shared ? " for every session that reads the checkout's pointer" : '')

function progressText(ledger: Ledger | null): string {
  const tasks = tasksOf(ledger)
  return `${tasks.filter(t => t.status === 'done').length} of ${tasks.length} tasks done`
}

// A pick that would close a readable ledger asks first. A pointer to nothing readable has nothing to lose.
export const needsConfirm = (s: State, wanted: ModeChoice): boolean => s.lockedTo !== null && wanted !== s.lockedTo

// What the command replies instead of switching: what is in the ledger, and how to go ahead.
export function askText(s: State, wanted: ModeChoice, shared: boolean): string {
  return `A ledger is active in mode ${s.lockedTo}: ${s.ledger?.goal ?? '(no goal)'}, ${progressText(s.ledger)}. Switching to ${wanted} closes it${scopeText(shared)}; the ledger file stays. To go ahead: /gateway-mode ${wanted} --close`
}

// What the pane asks above its two buttons; the ledger's goal and open tasks are drawn below them.
export const confirmText = (s: State, wanted: ModeChoice, shared: boolean): string =>
  `Switching to ${wanted} closes this ledger${scopeText(shared)} (${progressText(s.ledger)}); the ledger file stays.`

// What a pick that left the ledger says after the mode.
export function leftLedgerText(s: State, shared: boolean): string {
  const scope = scopeText(shared)
  if (!s.ledger) return `The pointer led to no readable ledger and is cleared${scope}. No ledger file was deleted.`
  return `The ledger is closed${scope} (${progressText(s.ledger)}). ${
    tasksOf(s.ledger).length === (s.ledger.tasks ?? []).length
      ? `Its file stays: to continue it, pick ${s.lockedTo} again and ask the session to resume the ledger on its brief.`
      : 'Its file stays, but it holds entries that are no tasks: repair it before resuming.'
  }`
}

export function promptTextV2(s: State): string {
  const review = s.reviewProblem
    ? `Review is unreadable (${s.reviewProblem}), treated as on. ${PUSH_REVIEW_ON}`
    : s.review === 'on'
      ? `Review is on. ${PUSH_REVIEW_ON}`
      : `Review is off. ${PUSH_REVIEW_OFF}`
  return [modePromptV2(s), review, ...(s.budget ? [budgetPrompt(s.budget)] : [])].join(' ')
}

function modePromptV2(s: State): string {
  if (s.modeProblem) {
    return `Gateway-router mode: unreadable (${s.modeProblem}), gates strict. Tell the user; /gateway-mode <mode> rewrites it.`
  }
  if (s.mode === 'auto') {
    return 'Gateway-router mode: auto. Propose a mode in one line before the first dispatch, or ask the user to pick in the Gateway mode pane (/gateway-mode).'
  }
  return `Gateway-router mode: ${s.mode}. Follow this flow without re-asking: ${MODES_V2.find(m => m.id === s.mode)?.flow} If the request clearly does not fit this mode, say so in one line and suggest another; the user switches it with /gateway-mode <mode>.`
}

