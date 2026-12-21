# App settings and Keys

## Sub-features

Row order, permission choices and Settings-panel selection are unit-tested in [app_settings.zig](../../../../src/app_settings.zig).

## How to get to it (user POV)

On Overview press End then Enter, or click **Settings** beside a wide chat. From Model, press Down five times for **Profiling**, six for **Keys**, seven for **Connections** or eight for **MCP servers**. Memory is read-only and skipped. Press Enter to open the selected row. Esc returns from Keys to Settings. You can also type `/mcp` in a chat.

## Driving it with verify-rui

Run `$V frames FULLSHA --only settings,settings-profiling,settings-field-hover,mouse-settings,settings-key-hides-hover,keys,settings-connections,settings-connections-signed-in,settings-connections-signed-in-open,settings-connections-check,settings-connections-restart`.

The `settings-profiling` frame opens the Off, Timings and Timings + memory choices without changing the recording setting.

Frame states: `settings`, `settings-profiling`, `settings-field-hover`, `mouse-settings`, `settings-key-hides-hover`, `keys`, `settings-mcp`, `settings-mcp-target`, `settings-mcp-http`, `settings-mcp-stdio`, `settings-connections`, `settings-connections-signed-in`, `settings-connections-signed-in-open`, `settings-connections-check`, `settings-connections-restart`, `settings-connections-anthropic`, `settings-connections-editor`, `settings-connections-editor-choices`, `settings-connections-editor-formats`, `settings-connections-saved`, `settings-connections-edit`, `settings-connections-remove`, `settings-connections-removed`, `settings-connections-reauth`, `settings-connections-sign-out`, `settings-connections-signed-out`, `panels-settings`

To add a named endpoint, open **Connections › Add connection**, then press Down three times and Enter for **Custom connection**. Capture `settings-connections-editor,settings-connections-editor-choices,settings-connections-editor-formats,settings-connections-saved,settings-connections-edit,settings-connections-remove,settings-connections-removed` at 140×40 and 46×30. The fixture keeps the original Host running through save, edit and removal.

Hovering Notifications must leave the selection unchanged; no unit test covers this yet. Keys frames check both sizes: aligned pairs at 140 columns, one column at 46. Model captures belong to [Model choice](./model-choice.md).

## Gotchas

App defaults and an existing chat's settings have different scopes; use [Chat info](./status-navigation.md) to change the open chat. `/setup` prints defaults as command output and does not open this panel.

Source: [App settings](../../../../src/app_settings.zig), [Keys](../../../../src/keys_panel.zig), [key names and meanings](../../../../src/keymap.zig).
