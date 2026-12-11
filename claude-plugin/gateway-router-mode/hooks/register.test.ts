import { expect, test } from 'claude-code/testing'

import { blockedTasks, isChoice, isMode, keepsSavedMode, ledgerLines, MODES, promptText, setupLines } from './register'

test('knows exactly the four modes', () => {
  expect(MODES.map(m => m.id)).toEqual(['quick', 'design', 'build', 'research'])
  expect(isMode('design')).toBe(true)
  expect(isMode('Design')).toBe(false)
  expect(isMode('loop')).toBe(false)
})

test('the prompt names the picked mode and its flow', () => {
  const text = promptText('design')
  expect(text).toContain('Gateway-router mode: design')
  expect(text).toContain('--mode design')
  expect(text).toContain('/gateway-mode <mode>')
})

test('with no pick the session is told to propose one', () => {
  expect(promptText(null)).toContain('none picked yet')
})

test('the command sets the mode and every prompt then carries it', async ($, on) => {
  const written: Record<string, string> = {}
  let seen: readonly string[] = []
  on('prompt.submit', async (_$, e) => {
    seen = e.context ?? []
    return { text: e.text }
  })
  on('ui.status', async () => ({ value: undefined }) as never)
  on('fs.stat', async () => ({ value: { kind: 'file', size: 1, mtimeMs: 0, isLink: false } }) as never)
  on('fs.read', async (_$, e) =>
    (e.path.endsWith('gateway-router.json') ? { value: ROUTED } : { deny: 'ENOENT' }) as never,
  )
  on('fs.write', async (_$, e) => {
    written[e.path.split('/').slice(-3).join('/')] = e.text
    return { value: undefined } as never
  })
  on('command.register', async () => ({ value: undefined }) as never)
  on('ui.open', async () => ({ value: { isPlaced: true } }) as never)
  on('session.start', async (_$, e) => e as never)
  await $.session.start({ source: 'startup', cwd: '/tmp/proj' } as never)
  const ran = await $.command.run({ command: 'gateway-mode', args: 'build' } as never)
  expect(ran).toEqual({ text: 'Mode set to build.' })
  const refused = await $.command.run({ command: 'gateway-mode', args: 'loop' } as never)
  expect(JSON.stringify(refused)).toContain('Unknown mode')
  expect(written['.claude/briefs/MODE']).toBe('build\n')
  await $.prompt.submit({ text: 'add CSV export' } as never)
  expect(seen.join('\n')).toContain('Gateway-router mode: build')
})

test('auto is a choice but not a mode', () => {
  expect(isChoice('auto')).toBe(true)
  expect(isChoice('build')).toBe(true)
  expect(isChoice('loop')).toBe(false)
  expect(isMode('auto')).toBe(false)
})

test('a saved mode carries over only while its work is still going', () => {
  expect(keepsSavedMode('startup', false)).toBe(false)
  expect(keepsSavedMode('startup', true)).toBe(true)
  expect(keepsSavedMode('clear', false)).toBe(true)
  expect(keepsSavedMode('resume', false)).toBe(true)
  expect(keepsSavedMode('compact', false)).toBe(true)
  expect(keepsSavedMode(undefined, false)).toBe(true)
  expect(keepsSavedMode(undefined, true)).toBe(true)
})

test('the pane lists ledger progress, open tasks, effort and what waits on the user', () => {
  const lines = ledgerLines({
    goal: 'ship CSV export',
    tasks: [
      { id: 'T1', status: 'done', goal: 'parser' },
      { id: 'T2', status: 'doing', goal: 'writer', effort: 'high' },
      { id: 'T3', status: 'blocked', goal: 'delimiter choice' },
      { id: 'T4', status: 'abandoned', goal: 'dropped' },
    ],
  })
  expect(lines).toEqual([
    'Ledger: ship CSV export',
    '1 of 4 tasks done',
    'T2 [doing] effort high writer',
    'T3 [blocked] delimiter choice',
    'Waiting on you: T3',
  ])
  expect(ledgerLines(null)).toEqual(['No active ledger.'])
  expect(blockedTasks(null)).toEqual([])
})

test('the pane caps the open tasks it lists', () => {
  const tasks = Array.from({ length: 7 }, (_, i) => ({ id: `T${i}`, status: 'todo', goal: 'g' }))
  const lines = ledgerLines({ goal: 'big', tasks })
  expect(lines).toHaveLength(8)
  expect(lines.at(-1)).toBe('and 2 more: node .claude/ledger.mjs resume')
})

test('the pane shows the profile and each slot alias', () => {
  expect(setupLines({ profile: 'routed', models: { main: 'claude-haiku', builder: 'glm' } })).toEqual([
    'Profile: routed',
    'main: claude-haiku',
    'builder: glm',
  ])
  expect(setupLines(null)).toEqual([])
})

// One session against a fake project: `files` is what fs.read returns, by path suffix.
async function session(
  $: Parameters<Parameters<typeof test>[1]>[0],
  on: Parameters<Parameters<typeof test>[1]>[1],
  files: Record<string, string>,
  source: string | undefined,
  hasBuilderAgent = false,
) {
  const written: Record<string, string> = {}
  const opened: string[] = []
  let seen: readonly string[] = []
  on('prompt.submit', async (_$, e) => {
    seen = e.context ?? []
    return { text: e.text }
  })
  on('ui.status', async () => ({ value: undefined }) as never)
  on('fs.stat', async () =>
    (hasBuilderAgent ? { value: { kind: 'file', size: 1, mtimeMs: 0, isLink: false } } : { deny: 'ENOENT' }) as never,
  )
  on('fs.read', async (_$, e) => {
    const hit = Object.keys(files).find(path => e.path.endsWith(path))
    return (hit ? { value: files[hit] } : { deny: 'ENOENT' }) as never
  })
  on('fs.write', async (_$, e) => {
    written[e.path.split('/').slice(-3).join('/')] = e.text
    return { value: undefined } as never
  })
  on('command.register', async () => ({ value: undefined }) as never)
  on('ui.open', async (_$, e) => {
    opened.push(e.id)
    return { value: { isPlaced: true } } as never
  })
  on('session.start', async (_$, e) => e as never)
  await $.session.start({ source, cwd: '/tmp/proj' } as never)
  return { written, opened, context: () => seen }
}

const ROUTED = '{"version":1,"profile":"routed","models":{"main":"claude-haiku"}}'

test('a fresh start without a ledger clears yesterday\'s mode', async ($, on) => {
  const s = await session($, on, { 'gateway-router.json': ROUTED, 'briefs/MODE': 'build\n' }, 'startup')
  expect(s.written['.claude/briefs/MODE']).toBe('')
  expect(s.opened).toEqual([])
  await $.prompt.submit({ text: 'fix the typo' } as never)
  expect(s.context().join('\n')).toContain('none picked yet')
})

test('a host that names no start source keeps the saved mode', async ($, on) => {
  const s = await session($, on, { 'gateway-router.json': ROUTED, 'briefs/MODE': 'quick\n' }, undefined)
  expect(s.written['.claude/briefs/MODE']).toBeUndefined()
  await $.prompt.submit({ text: 'go on' } as never)
  expect(s.context().join('\n')).toContain('Gateway-router mode: quick')
})

test('/clear keeps the mode', async ($, on) => {
  const s = await session($, on, { 'gateway-router.json': ROUTED, 'briefs/MODE': 'build\n' }, 'clear')
  expect(s.written['.claude/briefs/MODE']).toBeUndefined()
  await $.prompt.submit({ text: 'go on' } as never)
  expect(s.context().join('\n')).toContain('Gateway-router mode: build')
})

test('an active ledger keeps the mode on a fresh start, and a blocked task opens the pane', async ($, on) => {
  const ledger = JSON.stringify({ goal: 'g', tasks: [{ id: 'T1', status: 'blocked' }] })
  const files = {
    'gateway-router.json': ROUTED,
    'briefs/MODE': 'design\n',
    'briefs/ACTIVE': '.claude/briefs/b.ledger.json\n',
    'b.ledger.json': ledger,
  }
  const s = await session($, on, files, 'startup')
  expect(s.opened).toEqual(['gateway-mode'])
  await $.prompt.submit({ text: 'continue' } as never)
  expect(s.context().join('\n')).toContain('Gateway-router mode: design')
})

test('the pane opens by itself the first time, and /gateway-mode auto clears a pick', async ($, on) => {
  const s = await session($, on, { 'gateway-router.json': ROUTED }, 'startup')
  expect(s.opened).toEqual(['gateway-mode'])
  // shown once: the next start, with the file there and no pick, does not open it again
  expect(s.written['.claude/briefs/MODE']).toBe('')
  expect(await $.command.run({ command: 'gateway-mode', args: 'build' } as never)).toEqual({ text: 'Mode set to build.' })
  expect(s.written['.claude/briefs/MODE']).toBe('build\n')
  expect(await $.command.run({ command: 'gateway-mode', args: 'auto' } as never)).toEqual({ text: 'Mode set to auto.' })
  expect(s.written['.claude/briefs/MODE']).toBe('')
  await $.prompt.submit({ text: 'what next' } as never)
  expect(s.context().join('\n')).toContain('none picked yet')
})

test('the mod stays out of solo and reviewed projects', async ($, on) => {
  const s = await session($, on, { 'gateway-router.json': '{"version":1,"profile":"solo"}', 'briefs/MODE': 'build\n' }, 'clear')
  await $.prompt.submit({ text: 'hello' } as never)
  expect(s.context()).toEqual([])
  expect(s.opened).toEqual([])
})

test('a 0.7.0 project, with its builder agent and its block in CLAUDE.local.md, still gets the pane', async ($, on) => {
  const s = await session($, on, { 'CLAUDE.local.md': '<!-- gateway-router:start -->\nblock\n' }, 'startup', true)
  expect(s.opened).toEqual(['gateway-mode'])
})

test('a project that only has its own builder agent does not', async ($, on) => {
  const s = await session($, on, {}, 'startup', true)
  expect(s.opened).toEqual([])
  await $.prompt.submit({ text: 'hello' } as never)
  expect(s.context()).toEqual([])
})
