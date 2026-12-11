// The version 2 pane: five modes, auto and the review toggle, drawn from the state the files gave this render.
import type { EngineInterface } from 'claude-code'

import { LEDGER_SWITCH_NOTE, MODES_V2, type ConfigV2, type ModeChoice, type State, statusText } from './mode-core'

type Ui = ReturnType<EngineInterface['ui']['resolve']>
export type PaneActions = {
  pickMode: (choice: ModeChoice) => void
  confirmSwitch: (choice: ModeChoice) => void
  keepLedger: () => void
  toggleReview: () => void
}
// A pick that waits for a yes: the mode asked for and the question to show.
export type Confirm = { choice: ModeChoice; text: string }

function setupLines(config: ConfigV2): string[] {
  return [
    `Project default: ${config.defaultMode ?? 'unset'}, review ${config.review ?? 'unset'}`,
    ...Object.entries(config.models ?? {}).map(([slot, alias]) => `${slot}: ${alias}`),
  ]
}

export function paneV2(
  { Box, Button, Text }: Pick<Ui, 'Box' | 'Button' | 'Text'>,
  state: State,
  config: ConfigV2,
  error: string | null,
  info: string | null,
  confirm: Confirm | null,
  ledger: string[],
  actions: PaneActions,
) {
  return (
    <Box flexDirection="column">
      <Text dimColor>Pick how the main session runs this task.</Text>
      <Text>{statusText(state)}</Text>
      {MODES_V2.map(m => (
        <Box key={`row-${m.id}`}>
          <Button
            key={`mode-${m.id}`}
            hotkey={String(MODES_V2.indexOf(m) + 1)}
            variant={m.id === state.mode ? 'primary' : undefined}
            label={m.id === state.mode ? `${m.id} (current)` : m.id}
            onPress={() => actions.pickMode(m.id)}
          />
          <Text dimColor> {m.hint}</Text>
        </Box>
      ))}
      <Box key="row-auto">
        <Button
          key="mode-auto"
          hotkey="0"
          variant={state.mode === 'auto' ? 'primary' : undefined}
          label={state.mode === 'auto' ? 'auto (current)' : 'auto'}
          onPress={() => actions.pickMode('auto')}
        />
        <Text dimColor> the session proposes a mode</Text>
      </Box>
      {state.lockedTo ? <Text>{LEDGER_SWITCH_NOTE}</Text> : null}
      {error ? <Text color="red">{error}</Text> : null}
      {info ? <Text>{info}</Text> : null}
      {confirm ? <Text key="confirm-text">{confirm.text}</Text> : null}
      {confirm ? (
        <Button
          key="confirm-switch"
          hotkey="y"
          label={`Close the ledger and switch to ${confirm.choice}`}
          onPress={() => actions.confirmSwitch(confirm.choice)}
        />
      ) : null}
      {confirm ? <Button key="keep-ledger" hotkey="n" label="Keep the ledger" onPress={actions.keepLedger} /> : null}
      <Button
        key="review"
        hotkey="r"
        label={`review: ${state.review} (press to turn ${state.review === 'on' ? 'off' : 'on'})`}
        onPress={actions.toggleReview}
      />
      <Text> </Text>
      {ledger.map(line => (
        <Text key={line}>{line}</Text>
      ))}
      {setupLines(config).map(line => (
        <Text key={line} dimColor>
          {line}
        </Text>
      ))}
    </Box>
  )
}
