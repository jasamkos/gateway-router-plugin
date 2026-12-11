export type Mode = 'quick' | 'design' | 'build' | 'research'
export type TaskMode = 'direct' | Mode
// Display only: the last failed write, what the last press did to a ledger, a pick that waits for a yes, and a
// counter that redraws the pane after a pick.
export type PaneNotice = { error: string | null; info: string | null; pending: TaskMode | 'auto' | null; rev: number }

declare module 'claude-code' {
  interface PluginState {
    'gateway-router-mode': { mode: Mode | null; notice: PaneNotice }
  }
}
