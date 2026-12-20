import QtQuick
import Muse.Dock 1.0 as Dock
import Muse.UiComponents

Dock.DockPanelView {
    id: dockPanel

    required property var page
    required property var controller

    visible: false
    location: Dock.Location.Left
    width: page.verticalPanelDefaultWidth
    minimumWidth: page.verticalPanelDefaultWidth
    maximumWidth: page.verticalPanelDefaultWidth
    minimumHeight: page.panelMinDimension
    maximumHeight: page.panelMaxDimension
    groupName: page.verticalPanelsGroup
    dropDestinations: page.verticalPanelDropDestinations
    navigationSection: page.navigationPanelSec(location)

    // The controller chooses the language; without one, show English.
    function localized(chinese, english) {
        return controller ? controller.panelText(chinese, english) : english;
    }

    Item {
        anchors.fill: parent

        Column {
            anchors.fill: parent
            anchors.margins: 16
            spacing: 12

            StyledTextLabel {
                width: parent.width
                horizontalAlignment: Text.AlignLeft
                wrapMode: Text.WordWrap
                text: dockPanel.controller ? dockPanel.controller.connectionStatusText() : "Bridge unavailable"
            }

            Row {
                spacing: 8
                FlatButton {
                    width: 100
                    text: dockPanel.localized("启动桥接", "Start bridge")
                    enabled: !!dockPanel.controller && !dockPanel.controller.bridgeRunning
                    onClicked: dockPanel.controller.startBridge("dock start button")
                }
                FlatButton {
                    width: 88
                    text: dockPanel.localized("重连", "Reconnect")
                    enabled: !!dockPanel.controller && dockPanel.controller.bridgeRunning
                    onClicked: dockPanel.controller.restartBridge()
                }
                FlatButton {
                    width: 60
                    text: dockPanel.localized("停止", "Stop")
                    enabled: !!dockPanel.controller && dockPanel.controller.bridgeRunning
                    onClicked: dockPanel.controller.shutdown()
                }
            }

            StyledTextLabel {
                width: parent.width
                horizontalAlignment: Text.AlignLeft
                opacity: 0.75
                text: "127.0.0.1:8766" + (dockPanel.controller && dockPanel.controller.connectionAttempts
                      ? "    ·    " + dockPanel.localized("连接尝试 " + dockPanel.controller.connectionAttempts + " 次",
                                                          "Attempts: " + dockPanel.controller.connectionAttempts) : "")
            }

            StyledTextLabel {
                width: parent.width
                horizontalAlignment: Text.AlignLeft
                wrapMode: Text.WordWrap
                text: dockPanel.controller && dockPanel.controller.bridgeRunning
                      ? dockPanel.localized("关闭面板后桥接仍会运行。要断开连接，请点击“停止”。",
                                            "The bridge keeps running when you close this panel. To disconnect, click Stop.")
                      : dockPanel.localized("点击“启动桥接”即可连接当前窗口。",
                                            "Click Start bridge to connect this window.")
            }
        }
    }
}
