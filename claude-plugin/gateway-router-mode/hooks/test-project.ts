import { MODE_FILE, REVIEW_FILE } from './mode-core'
import type { test } from 'claude-code/testing'

export type Test = Parameters<Extract<Parameters<typeof test>[1], (...args: never[]) => unknown>>
// One session against an in-memory project: reads see earlier writes, and a write can be made to fail:
// every write, or only the writes to the one file failWrite names.
// sid is the id the engine gives the session; without one the pane uses the checkout's files.
export async function project($: Test[0], on: Test[1], files: Record<string, string>, failWrite: boolean | string = false, sid?: string, root = '/tmp/proj') {
  const statuses: string[] = []
  const opened: string[] = []
  const writes: string[] = []
  const rawWrites: string[] = []
  let seen: readonly string[] = []
  // The engine hands the hook an absolute path; a file the test did not name is keyed from .claude/ on.
  // On Windows the engine hands over backslashed paths; the files are keyed with forward slashes.
  const key = (raw: string) => {
    const path = raw.replace(/\\/g, '/')
    return [...Object.keys(files), MODE_FILE, REVIEW_FILE].find(k => path.endsWith(k)) ?? path.slice(Math.max(0, path.indexOf('.claude/')))
  }
  on('prompt.submit', async (_$, e) => {
    seen = e.context ?? []
    return { text: e.text }
  })
  on('ui.status', async (_$, e) => {
    statuses.push(e.text ?? '')
    return { value: undefined } as never
  })
  on('fs.stat', async (_$, e) =>
    (key(e.path) in files ? { value: { kind: 'file', size: 1, mtimeMs: 0, isLink: false } } : { deny: 'ENOENT' }) as never,
  )
  on('fs.read', async (_$, e) =>
    (key(e.path) in files && files[key(e.path)] !== undefined ? { value: files[key(e.path)] } : { deny: 'ENOENT' }) as never,
  )
  on('fs.write', async (_$, e) => {
    if (failWrite === true || (typeof failWrite === 'string' && key(e.path) === failWrite)) return { deny: 'EACCES' } as never
    files[key(e.path)] = e.text
    writes.push(key(e.path))
    rawWrites.push(e.path)
    return { value: undefined } as never
  })
  on('session.id', async () => (sid ? { value: sid } : { deny: 'no session id' }) as never)
  on('session.root', async () => ({ value: root }) as never)
  on('command.register', async () => ({ value: undefined }) as never)
  on('ui.open', async (_$, e) => {
    opened.push(e.id)
    return { value: { isPlaced: true } } as never
  })
  on('session.start', async (_$, e) => e as never)
  await $.session.start({ source: 'startup', cwd: '/tmp/proj' } as never)
  return { files, statuses, opened, writes, rawWrites, context: () => seen.join('\n') }
}
