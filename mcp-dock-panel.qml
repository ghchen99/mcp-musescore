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
                text: dockPanel.controller ? dockPanel.controller.connectionStatusText() : "桥接不可用"
            }

            Row {
                spacing: 8
                FlatButton {
                    width: 100
                    text: "启动桥接"
                    enabled: !!dockPanel.controller && !dockPanel.controller.bridgeRunning
                    onClicked: dockPanel.controller.startBridge("dock start button")
                }
                FlatButton {
                    width: 72
                    text: "重连"
                    enabled: !!dockPanel.controller && dockPanel.controller.bridgeRunning
                    onClicked: dockPanel.controller.restartBridge()
                }
                FlatButton {
                    width: 72
                    text: "停止"
                    enabled: !!dockPanel.controller && dockPanel.controller.bridgeRunning
                    onClicked: dockPanel.controller.shutdown()
                }
            }

            StyledTextLabel {
                width: parent.width
                horizontalAlignment: Text.AlignLeft
                opacity: 0.75
                text: "127.0.0.1:8766" + (dockPanel.controller && dockPanel.controller.connectionAttempts
                      ? "    ·    连接尝试 " + dockPanel.controller.connectionAttempts + " 次" : "")
            }

            StyledTextLabel {
                width: parent.width
                horizontalAlignment: Text.AlignLeft
                wrapMode: Text.WordWrap
                text: dockPanel.controller && dockPanel.controller.bridgeRunning
                      ? "关闭面板后桥接仍会运行。要断开连接，请点击“停止”。"
                      : "点击“启动桥接”即可连接当前窗口。"
            }
        }
    }
}
