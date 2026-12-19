# Architecture and connection model

```text
MCP host → stdio → server.py → MultiMuseScoreClient → /client
                                                          ↘
                                                127.0.0.1:8766
                                                          ↗
MuseScore windows → musescore-mcp-multi.qml → /plugin
```

## Startup

1. Enable **MuseScore MCP (multi-score)** and **MCP panel on score open** in Home → Plugins.
2. Open a score and click **Start bridge** (启动桥接) in the **MCP** tab next to Properties, Layout and Palettes. Repeat in each window that should be connected.
3. Call `list_musescore_instances` through the stdio server. This can start the broker. Allow time for the plugin to reconnect.
4. Select the instance with `select_musescore_instance`, then verify it with `ping_musescore` and `get_score`.

Closing the tab leaves the bridge running. Reopen it from **Plugins → MuseScore MCP (multi-score)**. Click **Stop** (停止) to disconnect that window.

## Routing

- `src/client/multi_client.py` keeps instance and document IDs for the session. A read with an explicit instance ID leaves the selected editing target unchanged.
- `src/bridge/broker.py` tracks plugin connections. Each request carries a correlation ID. Commands for one window execute serially.
- The plugin checks the expected document ID before dispatching an action. Its source is `musescore-mcp-websocket.qml`. Windows installation uses the name `musescore-mcp-multi.qml` alongside `MuseScoreBridgeState.js` and `mcp-dock-panel.qml`.
- Upstream tools unwrap the plugin response. Some local tools expose the original `status` and `result` envelope. Check both top-level and nested errors.
- `src/client/websocket_client.py` also supports the direct transport used by the upstream regression tests.

## Diagnostics

- For an empty listing, check the MCP tab in the intended window and inspect `.runtime/broker.log`. Run the skill’s check script after the broker starts.
- After a disconnect or document change, list and select again. If an edit outcome is unknown, read the affected passage before taking further action.
- For unknown commands, verify that the server and installed QML files came from the same checkout. Restart MuseScore after updating the plugins and restart the MCP host after changing Python code.
