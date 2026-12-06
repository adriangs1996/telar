pragma ComponentBehavior: Bound

import QtQuick
import Telar.Gui

// One comment of a review thread, in the panel beside the code: who wrote it and where it
// stands, its Markdown as a native document, and the buttons its keys run.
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
    // A thread not open: the first lines of its comment and no buttons.
    property bool compact: false

    readonly property color accent: record.authorKind === "you" ? colors.mauve ?? colors.accent : colors.peach ?? colors.accent
    // Each button carries the key that runs the same thing in the editor (␣ is the leader).
    readonly property var labels: ({
        "open": "Open ]t", "reply": "Reply ␣rc", "edit": "Edit ␣re", "remove": "Delete ␣rd",
        "accept": "Accept ␣ry", "dismiss": "Dismiss ␣rn", "apply": "Apply ␣rp",
        "resolve": "Resolve ␣ro", "reopen": "Reopen ␣ro"
    })

    // The chip of a comment's first alert, in the colour the document draws that alert in.
    readonly property color severityColor: theme.calloutColor(record.severity === "blocker" ? "caution" : record.severity === "should fix" ? "warning" : "note")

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

            Rectangle {
                objectName: "reviewCardSeverity"
                visible: (card.record.severity ?? "").length > 0
                anchors.verticalCenter: parent.verticalCenter
                width: severity.implicitWidth + 10 * card.ratio
                height: severity.implicitHeight + 4 * card.ratio
                radius: 3 * card.ratio
                color: Qt.alpha(card.severityColor, 0.18)
                border.width: 1
                border.color: card.severityColor

                ChromeText {
                    id: severity
                    anchors.centerIn: parent
                    text: card.record.severity ?? ""
                    pixelSize: card.typography.small
                    emphasized: true
                    color: card.severityColor
                }
            }

            ChromeText {
                anchors.verticalCenter: parent.verticalCenter
                text: [card.record.state, card.record.anchor, card.record.detail].filter(part => (part ?? "").length > 0).join(" · ")
                pixelSize: card.typography.small
                color: card.colors.subtext0 ?? card.colors.text
            }
        }

        // The agent the thread was sent to: its state and for how long, which counts once a
        // second while it works, its last event and its pane; what its turn changed once it ends.
        Flow {
            id: agentRow
            objectName: "reviewCardAgent"
            readonly property var agent: card.record.agent
            readonly property bool working: agent !== undefined && !agent.ended && agent.known
            width: parent.width
            spacing: 6 * card.ratio
            visible: !card.reply && agent !== undefined

            NativeAgentStatus {
                id: agentStatus
                objectName: "reviewCardAgentStatus"
                visible: agentRow.working
                record: agentRow.agent ?? ({})
                displayMode: NativeAgentStatus.DisplayMode.pane_chip
                running: visible
                width: statusLabel.implicitWidth + 10 * card.ratio
                height: statusLabel.implicitHeight + 4 * card.ratio
                readonly property color tone: card.colors[(agentRow.agent ?? {}).statusColor ?? "overlay1"] ?? card.colors.text

                Rectangle {
                    anchors.fill: parent
                    radius: 3 * card.ratio
                    color: Qt.alpha(agentStatus.tone, 0.14)
                }

                ChromeText {
                    id: statusLabel
                    anchors.centerIn: parent
                    text: (agentRow.agent?.provider ?? "") + " " + agentStatus.statusText
                    pixelSize: card.typography.small
                    color: agentStatus.tone
                }
            }

            ChromeText {
                objectName: "reviewCardAgentChanged"
                visible: agentRow.agent?.ended ?? false
                text: {
                    const agent = agentRow.agent ?? {};
                    return agent.changed > 0 ? "✎ " + agent.provider + " changed " + agent.changed + (agent.changed === 1 ? " hunk  ]c" : " hunks  ]c") : "✓ " + agent.provider + " finished"
                }
                pixelSize: card.typography.small
                color: card.theme.colorOf("green", "#a6da95")
            }

            ChromeText {
                objectName: "reviewCardAgentEvent"
                visible: agentRow.working && text.length > 0
                width: Math.min(implicitWidth, agentRow.width)
                text: agentRow.agent?.event ?? ""
                elide: Text.ElideRight
                pixelSize: card.typography.small
                color: card.colors.subtext0 ?? card.colors.text
            }

            Rectangle {
                id: goTo
                objectName: "reviewCardGoToAgent"
                visible: !card.compact && (agentRow.agent?.known ?? false)
                width: goToLabel.implicitWidth + 16 * card.ratio
                height: goToLabel.implicitHeight + 8 * card.ratio
                radius: 4 * card.ratio
                color: goToHover.hovered ? card.colors.surface1 ?? "#494d64" : "transparent"
                border.width: 1
                border.color: card.colors.surface1 ?? "#494d64"

                ChromeText {
                    id: goToLabel
                    anchors.centerIn: parent
                    text: "Go to agent ␣rg"
                    pixelSize: card.typography.small
                    color: card.colors.text
                }

                HoverHandler {
                    id: goToHover
                    cursorShape: Qt.PointingHandCursor
                }

                TapHandler {
                    onTapped: card.editor.goToAgent(agentRow.agent.pane)
                }

                Accessible.role: Accessible.Button
                Accessible.name: "Go to agent, leader rg"
                Accessible.onPressAction: card.editor.goToAgent(agentRow.agent.pane)
            }
        }

        Column {
            width: parent.width
            height: card.compact ? Math.min(implicitHeight, card.theme.bodySize * 4.5) : implicitHeight
            clip: card.compact
            visible: !card.record.collapsed && !card.record.plain

            Repeater {
                model: document.blocks
                // A `suggestion` block is drawn as the diff it proposes, in the review's colours and
                // its file's language.
                delegate: Loader {
                    id: part
                    required property var modelData
                    required property int index

                    objectName: "reviewCardBlock"
                    width: body.width
                    sourceComponent: modelData.kind === "code" && modelData.info === "suggestion" ? suggestion : block

                    Component {
                        id: block
                        DocumentBlock {
                            width: body.width
                            modelData: part.modelData
                            index: part.index
                            theme: card.theme
                            document: document
                        }
                    }

                    Component {
                        id: suggestion
                        Column {
                            objectName: "reviewSuggestion"
                            width: body.width
                            topPadding: part.index === 0 ? 0 : card.theme.bodySize * 0.8

                            Repeater {
                                model: (card.record.removed.length > 0 ? document.highlighted(card.record.removed, card.record.language).map(line => ["-", line]) : []).concat(part.modelData.text.length > 0 ? document.highlighted(part.modelData.text, card.record.language).map(line => ["+", line]) : [])

                                delegate: Rectangle {
                                    id: line
                                    required property var modelData
                                    readonly property color tone: modelData[0] === "+" ? card.theme.colorOf("green", "#a6da95") : card.theme.colorOf("red", "#ed8796")

                                    width: body.width
                                    height: code.implicitHeight
                                    color: Qt.alpha(line.tone, 0.11)

                                    Rectangle {
                                        width: Math.max(2, 3 * card.ratio)
                                        height: parent.height
                                        color: line.tone
                                    }

                                    Text {
                                        id: code
                                        x: 8 * card.ratio
                                        width: parent.width - x
                                        wrapMode: Text.WrapAnywhere
                                        textFormat: Text.RichText
                                        text: line.modelData[0] + "&nbsp;" + line.modelData[1]
                                        color: card.colors.text
                                        font.family: card.theme.monoFamily
                                        font.pixelSize: card.theme.bodySize * 0.9
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        // A comment whose render failed or was too large: its source, said so.
        ChromeText {
            objectName: "reviewCardUnrendered"
            visible: !card.record.collapsed && card.record.plain
            text: "could not render"
            pixelSize: card.typography.small
            color: card.colors.subtext0 ?? card.colors.text
        }

        Text {
            width: parent.width
            visible: !card.record.collapsed && card.record.plain
            text: card.record.text
            textFormat: Text.PlainText
            wrapMode: Text.Wrap
            maximumLineCount: card.compact ? 3 : 10000
            elide: Text.ElideRight
            font.family: card.theme.bodyFamily
            font.pixelSize: card.theme.bodySize
            color: card.colors.text
        }

        // A question the agent is answering: its reply comes here.
        ChromeText {
            objectName: "reviewCardWriting"
            visible: !card.compact && agentRow.working && (agentRow.agent?.asked ?? false)
            text: (agentRow.agent?.provider ?? "") + " is writing…"
            pixelSize: card.typography.small
            color: card.colors.subtext0 ?? card.colors.text
        }

        Flow {
            width: parent.width
            spacing: 6 * card.ratio
            visible: !card.compact && !card.reply && card.record.actions.length > 1

            // Open is what a click on a thread in brief does.
            Repeater {
                model: card.record.actions.filter(action => action !== "open")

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
