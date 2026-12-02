pragma ComponentBehavior: Bound

import QtQuick
import Telar.Gui

// One comment of a review thread, drawn where the editor keeps rows for it: who wrote it and
// where it stands, its Markdown as a native document, and the buttons its keys run.
Item {
    id: card

    required property var record
    required property NvimEditor editor
    required property DocumentTheme theme
    property DocumentsController documents: null
    required property string paneId
    required property var colors
    required property var typography
    property real ratio: 1
    // A reply under the thread's first comment: no frame of its own, a rule above it.
    property bool reply: false

    readonly property color accent: record.authorKind === "you" ? colors.mauve ?? colors.accent : colors.peach ?? colors.accent
    // Each button carries the key that runs the same thing in the editor (␣ is the leader).
    readonly property var labels: ({
        "open": "Open ]t", "reply": "Reply ␣rc", "edit": "Edit ␣re", "remove": "Delete ␣rd",
        "accept": "Accept ␣ry", "dismiss": "Dismiss ␣rn", "apply": "Apply",
        "expand": (record.collapsed ? "Expand" : "Collapse") + " ␣ro", "show_all": "Show all ␣rO",
        "toggle_viewed": "Viewed ␣rv"
    })

    implicitHeight: body.implicitHeight

    NativeDocument {
        id: document
        controller: card.documents
        paneId: card.paneId
        documentId: card.record.plain ? 0 : card.record.documentKey
        colors: card.colors
        monoFamily: card.theme.monoFamily
    }

    Column {
        id: body
        width: card.width
        spacing: 6 * card.ratio

        Rectangle {
            visible: card.reply
            width: parent.width
            height: 1
            color: card.colors.surface1 ?? "#494d64"
        }

        Row {
            spacing: 6 * card.ratio

            Rectangle {
                width: author.implicitWidth + 10 * card.ratio
                height: author.implicitHeight + 4 * card.ratio
                radius: 3 * card.ratio
                color: Qt.alpha(card.accent, 0.85)

                ChromeText {
                    id: author
                    anchors.centerIn: parent
                    text: card.record.author
                    pixelSize: card.typography.small
                    emphasized: true
                    color: card.colors.base ?? card.colors.background
                }
            }

            ChromeText {
                anchors.verticalCenter: parent.verticalCenter
                text: [card.record.state, card.record.anchor, card.record.detail].filter(part => (part ?? "").length > 0).join(" · ")
                pixelSize: card.typography.small
                color: card.colors.subtext0 ?? card.colors.text
            }
        }

        Column {
            width: parent.width
            visible: !card.record.collapsed && !card.record.plain

            Repeater {
                model: document.blocks
                delegate: DocumentBlock {
                    width: parent.width
                    theme: card.theme
                    document: document
                }
            }
        }

        Text {
            width: parent.width
            visible: !card.record.collapsed && card.record.plain
            text: card.record.text
            textFormat: Text.PlainText
            wrapMode: Text.Wrap
            font.family: card.theme.bodyFamily
            font.pixelSize: card.theme.bodySize
            color: card.colors.text
        }

        Flow {
            width: parent.width
            spacing: 6 * card.ratio
            visible: !card.reply && card.record.actions.length > 0

            Repeater {
                model: card.record.actions

                delegate: Rectangle {
                    id: button
                    required property string modelData

                    objectName: "reviewCardAction_" + modelData
                    width: label.implicitWidth + 16 * card.ratio
                    height: label.implicitHeight + 8 * card.ratio
                    radius: 4 * card.ratio
                    color: hover.hovered ? card.colors.surface1 ?? "#494d64" : "transparent"
                    border.width: 1
                    border.color: card.colors.surface1 ?? "#494d64"

                    ChromeText {
                        id: label
                        anchors.centerIn: parent
                        text: card.labels[button.modelData] ?? button.modelData
                        pixelSize: card.typography.small
                        color: card.colors.text
                    }

                    HoverHandler {
                        id: hover
                        cursorShape: Qt.PointingHandCursor
                    }

                    TapHandler {
                        onTapped: card.editor.cardAction(card.record.kind, card.record.id, card.record.comment, button.modelData)
                    }

                    Accessible.role: Accessible.Button
                    Accessible.name: label.text.replace("␣", "leader ")
                    Accessible.onPressAction: card.editor.cardAction(card.record.kind, card.record.id, card.record.comment, button.modelData)
                }
            }
        }
    }
}
