param(
    [string]$PluginDirectory = (Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'MuseScore4/Plugins'),
    [string]$ExtensionConfig = (Join-Path $env:LOCALAPPDATA 'MuseScore/MuseScore4/extensions/config.json')
)
$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path $PSScriptRoot -Parent
$backupDirectory = Join-Path $projectRoot ('.runtime/install-backup-' + [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfff'))
$pluginUri = 'musescore://extensions/v1/musescore-mcp-multi.qml'
$autostartUri = 'action://extensions/mcp-autostart'
$extensionDirectory = Join-Path (Split-Path $ExtensionConfig -Parent) 'mcp-autostart'
$configEntries = @()
if (Test-Path -LiteralPath $ExtensionConfig) {
    $rawConfig = Get-Content -LiteralPath $ExtensionConfig -Encoding UTF8 -Raw
    if ($rawConfig -notmatch '^\s*\[') { throw "Expected a JSON array in $ExtensionConfig" }
    $configEntries = @($rawConfig | ConvertFrom-Json | ForEach-Object { $_ })
}
New-Item -ItemType Directory -Force -Path $PluginDirectory,$backupDirectory | Out-Null
foreach ($name in @('musescore-mcp-websocket.qml','mcp-dock-panel.qml','MuseScoreBridgeState.js')) {
    $installedName = if ($name -eq 'musescore-mcp-websocket.qml') { 'musescore-mcp-multi.qml' } else { $name }
    $destination = Join-Path $PluginDirectory $installedName
    if (Test-Path -LiteralPath $destination) {
        Copy-Item -LiteralPath $destination -Destination (Join-Path $backupDirectory $installedName)
    }
    Copy-Item -LiteralPath (Join-Path $projectRoot $name) -Destination $destination
}
if (Test-Path -LiteralPath $ExtensionConfig) {
    Copy-Item -LiteralPath $ExtensionConfig -Destination (Join-Path $backupDirectory 'extensions-config.json')
}
New-Item -ItemType Directory -Force -Path $extensionDirectory | Out-Null
foreach ($name in @('manifest.json','main.js')) {
    $destination = Join-Path $extensionDirectory $name
    if (Test-Path -LiteralPath $destination) {
        Copy-Item -LiteralPath $destination -Destination (Join-Path $backupDirectory ('autostart-' + $name))
    }
    Copy-Item -LiteralPath (Join-Path $projectRoot ('autostart/' + $name)) -Destination $destination
}
$oldEntry = $configEntries | Where-Object { $_.uri -eq 'musescore://extensions/v1/musescore-mcp-websocket.qml' } | Select-Object -First 1
if ($oldEntry) { $oldEntry.actions = @($oldEntry.actions | Where-Object { $_.code -ne 'main' }) }
foreach ($setting in @(
    @{uri=$pluginUri; point='manually'}
    @{uri=$autostartUri; point='onpost_project_opened'}
)) {
    $entry = $configEntries | Where-Object { $_.uri -eq $setting.uri } | Select-Object -First 1
    if (-not $entry) {
        $entry = [PSCustomObject]@{uri=$setting.uri; actions=@()}
        $configEntries += $entry
    }
    $action = @($entry.actions) | Where-Object { $_.code -eq 'main' } | Select-Object -First 1
    if ($action) {
        $action | Add-Member -NotePropertyName exec_point -NotePropertyValue $setting.point -Force
    } else {
        $entry.actions = @($entry.actions) + [PSCustomObject]@{code='main'; exec_point=$setting.point}
    }
}
$configJson = ConvertTo-Json -InputObject @($configEntries) -Depth 20
$tempPath = "$ExtensionConfig.$([Guid]::NewGuid()).tmp"
try {
    [IO.File]::WriteAllText($tempPath, $configJson, [Text.UTF8Encoding]::new($false))
    if (Test-Path -LiteralPath $ExtensionConfig) {
        [IO.File]::Replace($tempPath, $ExtensionConfig, [NullString]::Value)
    } else {
        [IO.File]::Move($tempPath, $ExtensionConfig)
    }
} finally {
    if (Test-Path -LiteralPath $tempPath) { Remove-Item -LiteralPath $tempPath }
}
Write-Output "Installed multi-score plugin and dock bridge configuration. Backup: $backupDirectory"
Write-Output 'Open a score in a new MuseScore process and start the bridge from the MCP panel.'
