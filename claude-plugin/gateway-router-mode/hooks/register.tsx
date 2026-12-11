// Mode picker for gateway-router: a pane with one button per task mode, a /gateway-mode command, and a
// status line entry. The pick rides along with every prompt so the main session follows that flow (prompt
// context, not prompt.compose: org-managed Claude Code skips compose hooks of user-installed plugins), and into
// .claude/briefs/MODE (outside git) so it survives /clear and the plugin's command hooks can read it.
// The pane also shows where the work stands: the active ledger and the project's setup.
// Version 1 configs (a profile): acts only for routed, four modes. Version 2 configs: five modes and a review
// toggle, read from the files each time (mode-core.ts); the core plugin's SessionStart hook resets the choice.
// Version 2 choices are the session's own, in .claude/briefs/sessions/<session id>/, so two chats in one
// checkout each keep their mode, review and ledger. A session without its own file reads the checkout's.
import { atom, read, update } from 'claude-code'
import type { EngineInterface, Register } from 'claude-code'

import type { Mode } from '../types'
import { paneV2 } from './pane-v2'
import {
  type ConfigV2,
  type FileRead,
  type ModeChoice,
  type Review,
  type State,
  type StateFiles,
  MODE_FILE,
  MODES_V1,
  MODES_V2,
  choiceFileText,
  REVIEW_FILE,
  isModeChoice,
  isSessionId,
  promptTextV2,
  askText,
  confirmText,
  leavesLedger,
  leftLedgerText,
  needsConfirm,
  tasksOf,
  resolveState,
  sessionFiles,
  statusText,
  USAGE_FILE,
  budgetPaneLines,
} from './mode-core'

const PANE = 'gateway-mode'
const ACTIVE_FILE = '.claude/briefs/ACTIVE'
const CONFIG_FILE = '.claude/gateway-router.json'
// What 0.7.0 init left, before the config file existed: its builder agent and its block in CLAUDE.local.md.
const LEGACY_AGENT = '.claude/agents/builder.md'
const LEGACY_BLOCK_FILE = 'CLAUDE.local.md'
const BLOCK_START = '<!-- gateway-router:start -->'
const OPEN_TASKS_SHOWN = 5
const notice = atom({ plugin: 'gateway-router-mode', key: 'notice' } as const, { error: null as string | null, info: null as string | null, pending: null as ModeChoice | null, rev: 0 })
const mode = atom({ plugin: 'gateway-router-mode', key: 'mode' } as const, null)

export const MODES = MODES_V1 as readonly { id: Mode; hint: string; flow: string }[]

export type Choice = Mode | 'auto'
type LedgerTask = { id: string; status: string; goal?: string; effort?: string | null }
type Ledger = { goal?: string; tasks?: LedgerTask[] }
type Config = { profile?: string; models?: Record<string, string> }

export const isMode = (value: string): value is Mode => MODES.some(m => m.id === value)
export const isChoice = (value: string): value is Choice => value === 'auto' || isMode(value)

export function promptText(current: Mode | null): string {
  if (!current) {
    return 'Gateway-router mode: none picked yet. Propose one in one line before the first dispatch, or ask the user to pick in the Gateway mode pane (/gateway-mode).'
  }
  const { flow } = MODES.find(m => m.id === current)!
  return [
    `Gateway-router mode: ${current}, picked by the user in the Gateway mode pane. Follow this flow without re-asking: ${flow}`,
    'If the request clearly does not fit this mode, say so in one line and suggest another; the user switches it with /gateway-mode <mode>.',
  ].join(' ')
}

// A saved mode belongs to the work it was picked for. It carries over while that work is still going
// (a ledger is active, or the session continues after /clear, a resume or a compaction); a fresh start
// without a ledger goes back to auto, so yesterday's build mode never runs today's one-line fix.
// A host that names no source (Claude Code 2.1.326) cannot tell a fresh start from a resume: the pick stays,
// since dropping it on a resume loses the user's choice and the status line shows it either way.
export function keepsSavedMode(source: string | undefined, hasActiveLedger: boolean): boolean {
  return hasActiveLedger || source !== 'startup'
}

export function blockedTasks(ledger: Ledger | null): string[] {
  return tasksOf(ledger).filter(t => t.status === 'blocked').map(t => t.id)
}

// The ledger as the pane shows it: goal, progress, the first open tasks, and what waits on the user.
export function ledgerLines(ledger: Ledger | null): string[] {
  if (!ledger) return ['No active ledger.']
  const tasks = tasksOf(ledger)
  const open = tasks.filter(t => t.status !== 'done' && t.status !== 'abandoned')
  const blocked = blockedTasks(ledger)
  return [
    `Ledger: ${ledger.goal ?? '(no goal)'}`,
    `${tasks.filter(t => t.status === 'done').length} of ${tasks.length} tasks done`,
    ...open
      .slice(0, OPEN_TASKS_SHOWN)
      .map(t => `${t.id} [${t.status}]${t.effort ? ` effort ${t.effort}` : ''} ${t.goal ?? ''}`.trimEnd()),
    ...(open.length > OPEN_TASKS_SHOWN
      ? [`and ${open.length - OPEN_TASKS_SHOWN} more: node .claude/ledger.mjs resume`]
      : []),
    ...(blocked.length ? [`Waiting on you: ${blocked.join(', ')}`] : []),
  ]
}

export function setupLines(config: Config | null): string[] {
  if (!config?.models) return []
  return [
    `Profile: ${config.profile ?? 'routed'}`,
    ...Object.entries(config.models).map(([slot, alias]) => `${slot}: ${alias}`),
  ]
}

// A name in this file is relative to the project root, not to where the session runs now: the hooks read the
// same files by the root, and a resumed session, /cd or a worktree move can leave the two apart. Where the
// engine names no root, the name stays relative, as before.
async function at($: EngineInterface, path: string): Promise<string> {
  if (path.startsWith('/')) return path
  try {
    const root = await $.session.root()
    return root ? `${root.replace(/\/$/, '')}/${path}` : path
  } catch {
    return path
  }
}

async function readText($: EngineInterface, path: string): Promise<string | null> {
  try {
    return await $.fs.read(await at($, path))
  } catch {
    return null
  }
}

async function readJson<T>($: EngineInterface, path: string): Promise<T | null> {
  const text = await readText($, path)
  if (text === null) return null
  try {
    return JSON.parse(text) as T
  } catch {
    return null
  }
}

async function exists($: EngineInterface, path: string): Promise<boolean> {
  try {
    await $.fs.stat(await at($, path))
    return true
  } catch {
    return false
  }
}

// Modes belong to the routed profile. A config that cannot be read counts as routed, as in the plugin's hooks.
async function isInitialised($: EngineInterface): Promise<boolean> {
  const text = await readText($, CONFIG_FILE)
  if (text === null) {
    if (!(await exists($, LEGACY_AGENT))) return false
    return ((await readText($, LEGACY_BLOCK_FILE)) ?? '').includes(BLOCK_START)
  }
  try {
    const profile = (JSON.parse(text) as Config).profile
    return profile !== 'solo' && profile !== 'reviewed'
  } catch {
    return true
  }
}

// The session the pane runs in, or null where the engine names none: the checkout's files apply then.
async function sessionId($: EngineInterface): Promise<string | null> {
  try {
    const id = await $.session.id()
    return isSessionId(id) ? id : null
  } catch {
    return null
  }
}

async function activeLedger($: EngineInterface): Promise<Ledger | null> {
  const own = sessionFiles(await sessionId($)).active
  const pointer = ((await readText($, own)) ?? (await readText($, ACTIVE_FILE)))?.trim()
  return pointer ? readJson<Ledger>($, pointer) : null
}

async function pick($: EngineInterface, next: Choice): Promise<void> {
  const picked = next === 'auto' ? null : next
  await update($, mode, () => picked)
  // An empty file means auto was chosen; a missing one means the pane was never used.
  await $.fs.write(await at($, MODE_FILE), picked ? `${picked}\n` : '')
  $.ui.status(`mode: ${next}`)
}

const MAX_POINTER_CHARS = 4096

async function readFileState($: EngineInterface, path: string): Promise<FileRead> {
  try {
    return { kind: 'ok', text: await $.fs.read(await at($, path)) }
  } catch {
    return (await exists($, path)) ? { kind: 'error' } : { kind: 'absent' }
  }
}

async function readConfigV2($: EngineInterface): Promise<ConfigV2 | null> {
  const config = await readJson<ConfigV2>($, CONFIG_FILE)
  return config?.version === 2 ? config : null
}

// A choice as this session reads it: its own file when it has one, else the checkout's.
async function readOwnOrCheckout($: EngineInterface, own: string, checkout: string): Promise<[FileRead, string]> {
  if (own !== checkout) {
    const read = await readFileState($, own)
    if (read.kind !== 'absent') return [read, own]
  }
  return [await readFileState($, checkout), checkout]
}

async function readState($: EngineInterface, config: ConfigV2, own: StateFiles): Promise<State> {
  const [[modeFile, mode], [review, reviewName], [active, activeName]] = await Promise.all([
    readOwnOrCheckout($, own.mode, MODE_FILE),
    readOwnOrCheckout($, own.review, REVIEW_FILE),
    readOwnOrCheckout($, own.active, ACTIVE_FILE),
  ])
  const pointer = active.kind === 'ok' ? active.text.trim() : ''
  // A pointer is a short path to a ledger file; anything else is not followed (the core hooks reject it too).
  const ledger = pointer && pointer.length <= MAX_POINTER_CHARS && pointer.endsWith('.ledger.json') ? await readFileState($, pointer) : null
  // limit-router: the plan's usage, mirrored into the project by the core's status line.
  const usage = await readFileState($, USAGE_FILE)
  return resolveState({ config, mode: modeFile, review, active, ledger, usage, files: { mode, review: reviewName, active: activeName } })
}

async function ownFiles($: EngineInterface): Promise<StateFiles> {
  return sessionFiles(await sessionId($))
}

async function showStatus($: EngineInterface, config: ConfigV2, own: StateFiles): Promise<void> {
  $.ui.status(statusText(await readState($, config, own)))
}

// left: what a pick that left a ledger did to it; the pane shows it, since a press has no reply.
// ask: the pick waits for a yes, since it would close a ledger.
type Outcome = { ok: boolean; text: string; left?: string; ask?: ModeChoice }

async function writeChoice($: EngineInterface, path: string, value: string, label: string): Promise<Outcome> {
  try {
    await $.fs.write(await at($, path), choiceFileText(value))
  } catch (error) {
    $.ui.status(`${label}: write failed (${path}), nothing changed`)
    return { ok: false, text: `Could not write ${path}: ${error instanceof Error ? error.message : String(error)}. Nothing changed.` }
  }
  return { ok: true, text: `${label === 'mode' ? 'Mode' : 'Review'} set to ${value}.` }
}

// Whatever changed a choice, the open pane draws it again: a command and a prompt do not press a button.
async function redraw($: EngineInterface): Promise<void> {
  await update($, notice, n => ({ ...n, rev: n.rev + 1 }))
}

async function applyMode($: EngineInterface, config: ConfigV2, wanted: ModeChoice, confirmed = false): Promise<Outcome> {
  const own = await ownFiles($)
  const state = await readState($, config, own)
  if (needsConfirm(state, wanted) && !confirmed) return { ok: true, text: askText(state, wanted, own.active === ACTIVE_FILE), ask: wanted }
  const leaves = leavesLedger(state, wanted)
  const done = await writeChoice($, own.mode, wanted, 'mode')
  if (!done.ok) return done
  if (leaves) {
    // The engine cannot remove a file. An empty pointer of the session's own is no ledger to the core hooks,
    // and the ledger's mode stops applying only once it is written.
    try {
      await $.fs.write(await at($, own.active), '')
    } catch (error) {
      return { ok: false, text: `Mode saved as ${wanted}, but could not write ${own.active}: ${error instanceof Error ? error.message : String(error)}. The ledger is still active and sets the mode until it is closed.` }
    }
  }
  await showStatus($, config, own)
  await redraw($)
  if (!leaves) return done
  const left = leftLedgerText(state, own.active === ACTIVE_FILE)
  return { ok: true, text: `${done.text} ${left}`, left }
}

async function applyReview($: EngineInterface, config: ConfigV2, wanted: Review): Promise<Outcome> {
  const own = await ownFiles($)
  const done = await writeChoice($, own.review, wanted, 'review')
  if (done.ok) {
    await showStatus($, config, own)
    await redraw($)
  }
  return done
}

// A pane press that fails shows its message in the pane; a success just redraws it.
async function pressed($: EngineInterface, done: Promise<Outcome>): Promise<void> {
  const { ok, text, left, ask } = await done
  await update($, notice, n => ({ error: ok ? null : text, info: ok ? (left ?? null) : null, pending: ask ?? null, rev: n.rev + 1 }))
}

const v2LedgerLines = (state: State): string[] => [
  ...(state.ledger ? ledgerLines(state.ledger) : state.modeProblem?.startsWith('active ledger') ? [] : ledgerLines(null)),
  ...budgetPaneLines(state.budget),
]

async function flipReview($: EngineInterface, config: ConfigV2): Promise<Outcome> {
  const state = await readState($, config, await ownFiles($))
  return applyReview($, config, state.review === 'on' ? 'off' : 'on')
}

async function startV2($: EngineInterface, config: ConfigV2): Promise<void> {
  await $.command.register({
    name: 'gateway-mode',
    description: 'Pick the gateway-router task mode, or open the mode pane',
    argumentHint: '[auto|direct|quick|design|build|research] [--close]',
  })
  await $.command.register({
    name: 'gateway-review',
    description: 'Turn the review before a push on or off',
    argumentHint: '[on|off]',
  })
  const state = await readState($, config, await ownFiles($))
  $.ui.status(statusText(state))
  if (state.modeAbsent || blockedTasks(state.ledger).length > 0) void $.ui.open({ id: PANE, title: 'Gateway mode' })
}

async function reviewCommand($: EngineInterface, args: string): Promise<{ text: string }> {
  const config = await readConfigV2($)
  if (!config) return { text: 'Review before a push needs a version 2 setup: rerun /gateway-router:init and choose Keep and refresh.' }
  const wanted = args.trim().toLowerCase()
  if (!wanted) {
    const state = await readState($, config, await ownFiles($))
    return { text: state.reviewProblem ? statusText(state) : `Review is ${state.review}.` }
  }
  if (wanted !== 'on' && wanted !== 'off') return { text: `Unknown value "${wanted}". Use on or off.` }
  return { text: (await applyReview($, config, wanted)).text }
}

const MODE_LIST = ['auto', ...MODES_V2.map(m => m.id)].join(', ')

export const register: Register = on => {
  let isActive = false

  on('session.start', async ($, e, next) => {
    const v2 = await readConfigV2($)
    if (v2) {
      isActive = false
      await startV2($, v2)
      return next(e)
    }
    isActive = await isInitialised($)
    if (!isActive) return next(e)
    await $.command.register({
      name: 'gateway-mode',
      description: 'Pick the gateway-router task mode, or open the mode pane',
      argumentHint: '[auto|quick|design|build|research]',
    })
    const ledger = await activeLedger($)
    const saved = (await readText($, MODE_FILE))?.trim() ?? null
    if (saved !== null && isMode(saved)) {
      const source = (e as { source?: string }).source
      if (keepsSavedMode(source, ledger !== null)) await update($, mode, () => saved)
      else await $.fs.write(await at($, MODE_FILE), '')
    }
    const current = await read($, mode)
    $.ui.status(`mode: ${current ?? 'auto'}`)
    // Open unasked only when it teaches something: the first time, or when a task waits on the user.
    if (saved === null || blockedTasks(ledger).length > 0) void $.ui.open({ id: PANE, title: 'Gateway mode' })
    // The file's presence records that the pane has been shown, pick or no pick.
    if (saved === null) await $.fs.write(await at($, MODE_FILE), '')

    return next(e)
  })

  on('command.run', { command: 'gateway-mode' }, async ($, e) => {
    const whole = e.args.trim().toLowerCase()
    const [wanted, flag, ...more] = whole.split(/\s+/)
    if (!wanted) {
      await $.ui.open({ id: PANE, title: 'Gateway mode', focus: true })
      return { text: 'Gateway mode pane opened.' }
    }
    const v2 = await readConfigV2($)
    if (v2) {
      // --close is the yes to closing an active ledger; the pane asks with two buttons instead.
      if (!isModeChoice(wanted) || more.length > 0 || (flag !== undefined && flag !== '--close')) {
        return { text: `Unknown mode "${whole}". Pick one of: ${MODE_LIST}.` }
      }
      return { text: (await applyMode($, v2, wanted, flag === '--close')).text }
    }
    if (!isChoice(whole)) {
      return { text: `Unknown mode "${whole}". Pick one of: auto, ${MODES.map(m => m.id).join(', ')}.` }
    }
    await pick($, whole)
    return { text: `Mode set to ${whole}.` }
  })

  on('command.run', { command: 'gateway-review' }, async ($, e) => reviewCommand($, e.args))

  on('prompt.submit', async ($, e, next) => {
    if (e.command) return next(e)
    const v2 = await readConfigV2($)
    if (v2) {
      const state = await readState($, v2, await ownFiles($))
      $.ui.status(statusText(state))
      await redraw($)
      return next({ ...e, context: [...(e.context ?? []), promptTextV2(state)] })
    }
    if (!isActive) return next(e)
    return next({ ...e, context: [...(e.context ?? []), promptText(await read($, mode))] })
  })

  on('ui.render', { component: 'Pane', requestId: PANE }, async ($, e) => {
    const { Box, Button, Text } = $.ui.resolve(e)
    const v2 = await readConfigV2($)
    if (v2) {
      const state = await readState($, v2, await ownFiles($))
      const { error, info, pending } = await read($, notice)
      const shared = (await ownFiles($)).active === ACTIVE_FILE
      // A question whose ledger is gone, or whose mode the ledger now has, is not asked again.
      const confirm = pending && needsConfirm(state, pending) ? { choice: pending, text: confirmText(state, pending, shared) } : null
      return paneV2({ Box, Button, Text }, state, v2, error, info, confirm, v2LedgerLines(state), {
        pickMode: choice => void pressed($, applyMode($, v2, choice)),
        confirmSwitch: choice => void pressed($, applyMode($, v2, choice, true)),
        keepLedger: () => void pressed($, Promise.resolve({ ok: true, text: '' })),
        toggleReview: () => void pressed($, flipReview($, v2)),
      })
    }
    const current = await read($, mode)
    const ledger = await activeLedger($)
    const config = await readJson<Config>($, CONFIG_FILE)

    return (
      <Box flexDirection="column">
        <Text dimColor>Pick how the main session runs this task.</Text>
        {MODES.map((m, i) => (
          <Box key={m.id}>
            <Button
              hotkey={String(i + 1)}
              variant={m.id === current ? 'primary' : undefined}
              label={m.id === current ? `${m.id} (current)` : m.id}
              onPress={() => pick($, m.id)}
            />
            <Text dimColor> {m.hint}</Text>
          </Box>
        ))}
        <Box key="auto">
          <Button
            hotkey="0"
            variant={current === null ? 'primary' : undefined}
            label={current === null ? 'auto (current)' : 'auto'}
            onPress={() => pick($, 'auto')}
          />
          <Text dimColor> the session proposes a mode</Text>
        </Box>
        <Text> </Text>
        {ledgerLines(ledger).map(line => (
          <Text key={line}>{line}</Text>
        ))}
        {setupLines(config).map(line => (
          <Text key={line} dimColor>
            {line}
          </Text>
        ))}
      </Box>
    )
  })
}
