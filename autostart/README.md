# Show the MCP dock when a score opens

In MuseScore Studio 4.7.8 on Windows, **Home → Plugins → Enabled** lists two entries.

- **MCP panel on score open** runs after a score opens and dispatches the main plugin action.
- **MuseScore MCP (multi-score)** creates the **MCP** tab alongside Properties, Layout and Palettes or brings the existing panel back. Use **Plugins → MuseScore MCP (multi-score)** to reopen a closed panel.

Only **启动桥接** starts a connection, unless `autoConnect` is set in `MuseScoreBridgeState.js` (see [setup](../docs/setup.md#connect-without-a-click)). Closing the panel leaves the bridge running in this process. **停止** disconnects it. To open the panel manually every time, disable only **MCP panel on score open**.

## Installation

Run [install-windows.ps1](../scripts/install-windows.ps1) after saving your work and closing MuseScore. It places `musescore-mcp-multi.qml`, `mcp-dock-panel.qml` and `MuseScoreBridgeState.js` in the user Plugins directory and this hook's `manifest.json` and `main.js` in the user extensions directory under `mcp-autostart/`. The action in `main.js` depends on that main QML filename.

The installer merges these actions into `%LOCALAPPDATA%/MuseScore/MuseScore4/extensions/config.json`. It retains unrelated entries. [MuseScore's configuration reader](https://github.com/musescore/MuseScore/blob/v4.7.8/src/framework/extensions/internal/extensionsconfiguration.cpp#L118-L125) uses `plugins/plugins.json` only for legacy migration.

```json
[
  {
    "uri": "musescore://extensions/v1/musescore-mcp-multi.qml",
    "actions": [{"code": "main", "exec_point": "manually"}]
  },
  {
    "uri": "action://extensions/mcp-autostart",
    "actions": [{"code": "main", "exec_point": "onpost_project_opened"}]
  }
]
```

## Why the hook and the dock are separate

The wrapper uses an `action://` URI for [execution point lookup](https://github.com/musescore/MuseScore/blob/v4.7.8/src/framework/extensions/internal/extensionsprovider.cpp) and invokes the QML action through the [normal dispatcher](https://github.com/musescore/MuseScore/blob/v4.7.8/src/framework/extensions/internal/extensionsactioncontroller.cpp). The wrapper has no menu item or system startup task.

The [legacy loader](https://github.com/musescore/MuseScore/blob/v4.7.8/src/framework/extensions/internal/legacy/extpluginsloader.cpp) treats both `dock` and `dialog` as forms. The plugin instead runs a macro that creates a native dock panel. Following the [community Fretboard approach](https://musescore.org/en/node/338769), the macro temporarily uses the Palettes action to add a tab to the left vertical panel group. If the group is hidden, the plugin briefly opens Palettes to make a destination available. It restores the panel names and the previous visibility of Palettes in a `finally` block. This relies on internal UI components.

[NotationPage.onInited](https://github.com/musescore/MuseScore/blob/v4.7.8/src/appshell/qml/MuseScore/AppShell/NotationPage/NotationPage.qml#L89-L91) queues the page model initialization. The macro uses `Qt.callLater` to let the native dock actions register first. Calling them synchronously from Home can produce `not a registered action: toggle-palettes`.

## Verification

Test both starting MuseScore with a file and opening a recent file from Home. A saved layout can log `Couldn't find dock widget "MuseScoreMcpDockPanel"` before the hook creates it. Check that the **MCP** tab appears in the left sidebar in Score and initially shows **Bridge stopped** (桥接已停止). Click **Start bridge** (启动桥接), select the test instance, close the dock, and confirm a ping still succeeds. Reopen through Plugins and verify **Stop** (停止) removes the instance from the broker.
