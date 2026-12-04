pragma ComponentBehavior: Bound

import QtQuick
import Telar.Gui

// The rows an editor keeps for its review, drawn by the window: each thread of comments as a
// card between the lines it is about, each hunk's header above it, and a thread shown whole over
// the pane. A card measures itself, and the editor keeps as many rows as it takes.
Item {
    id: root

    required property NvimEditor editor
    required property string paneId
    required property var colors
    required property var typography
    property DocumentsController documents: null
    property real ratio: 1

    DocumentTheme {
        id: theme
        colors: root.colors
        grid: root.typography.grid ?? ({})
        ratio: root.ratio
    }

    Repeater {
        model: root.editor.review

        delegate: Item {
            id: slot

            required property var modelData
            readonly property bool hunk: modelData.kind === "hunk"
            readonly property var first: modelData.cards.length > 0 ? modelData.cards[0] : null
            readonly property real cell: Math.max(1, root.editor.cellHeight)
            readonly property real pad: 6 * root.ratio
            // The rows the thread takes at this width: what the editor is told when it keeps others.
            readonly property int needed: Math.max(1, Math.ceil((thread.implicitHeight + 2 * pad + 2 * pad) / cell))
            // The rows the editor keeps, some of them past the grid's edges; past the bottom it
            // keeps at least the rows shown.
            readonly property int kept: modelData.rows + modelData.hiddenAbove
            readonly property int whole: modelData.cutBelow ? Math.max(kept, needed) : kept

            objectName: "reviewSlot_" + modelData.key
            x: modelData.x
            y: modelData.y
            width: modelData.width
            height: modelData.height
            clip: true
            z: 5

            function report() {
                if (typeof root === "undefined" || !root || slot.hunk || !slot.first) {
                    return;
                }
                // Past the bottom, only fewer rows than it shows are known to be too many.
                if (slot.modelData.cutBelow ? slot.needed < slot.kept : slot.needed !== slot.kept) {
                    root.editor.measureSlot(slot.modelData.kind, slot.modelData.id, slot.needed);
                }
            }

            onNeededChanged: Qt.callLater(slot.report)
            Component.onCompleted: Qt.callLater(slot.report)

            // A hunk's header: what it is in, who wrote it and when, and whether it was viewed.
            Rectangle {
                anchors.fill: parent
                visible: slot.hunk
                color: Qt.alpha(root.colors.surface0 ?? root.colors.background, 0.9)

                Rectangle {
                    width: 3 * root.ratio
                    height: parent.height
                    color: slot.first && slot.first.viewed ? root.colors.green ?? "#a6da95" : root.colors.mauve ?? root.colors.accent
                }

                Row {
                    x: 10 * root.ratio
                    height: parent.height
                    spacing: 8 * root.ratio

                    ChromeText {
                        anchors.verticalCenter: parent.verticalCenter
                        text: slot.first ? slot.first.anchor : ""
                        pixelSize: root.typography.small
                        emphasized: true
                        color: root.colors.text
                    }

                    ChromeText {
                        anchors.verticalCenter: parent.verticalCenter
                        text: slot.first ? [slot.first.author, slot.first.detail].filter(part => (part ?? "").length > 0).join(" · ") : ""
                        pixelSize: root.typography.small
                        color: root.colors.subtext0 ?? root.colors.text
                    }
                }

                ChromeText {
                    objectName: "reviewHunkViewed"
                    anchors.right: parent.right
                    anchors.rightMargin: 10 * root.ratio
                    anchors.verticalCenter: parent.verticalCenter
                    text: slot.first ? (slot.first.staged ? "staged · " : "") + (slot.first.viewed ? "viewed" : "not viewed") : ""
                    pixelSize: root.typography.small
                    color: slot.first && slot.first.viewed ? root.colors.green ?? "#a6da95" : root.colors.subtext0 ?? root.colors.text

                    TapHandler {
                        onTapped: root.editor.cardAction("hunk", slot.modelData.id, 0, "toggle_viewed")
                    }

                    Accessible.role: Accessible.Button
                    Accessible.name: (slot.first && slot.first.viewed ? "Mark not viewed" : "Mark viewed") + ", leader r v"
                    Accessible.onPressAction: root.editor.cardAction("hunk", slot.modelData.id, 0, "toggle_viewed")
                }
            }

            // A thread: its first comment, its replies under it, in all the rows the editor keeps
            // for it. The slot shows those in the grid: the bottom of a card the top cuts.
            Rectangle {
                objectName: "reviewCardFrame"
                visible: !slot.hunk && slot.first !== null
                x: 0
                y: slot.pad - slot.modelData.hiddenAbove * slot.cell
                width: Math.min(parent.width - slot.pad, theme.bodySize * 60)
                height: slot.whole * slot.cell - 2 * slot.pad
                radius: 5 * root.ratio
                color: root.colors.surface0 ?? root.colors.background
                border.width: slot.first && slot.first.open ? 2 : 1
                border.color: slot.first && slot.first.open ? root.colors.mauve ?? root.colors.accent : root.colors.surface1 ?? "#494d64"

                Rectangle {
                    width: 3 * root.ratio
                    height: parent.height
                    radius: parent.radius
                    color: slot.first && slot.first.authorKind === "you" ? root.colors.mauve ?? root.colors.accent : root.colors.peach ?? root.colors.accent
                }

                TapHandler {
                    onTapped: if (slot.first) root.editor.cardAction("card", slot.modelData.id, slot.first.comment, "open")
                }

                Column {
                    id: thread
                    x: 12 * root.ratio
                    y: slot.pad
                    width: parent.width - 24 * root.ratio
                    spacing: slot.pad

                    Repeater {
                        model: slot.modelData.cards

                        delegate: ReviewCard {
                            required property var modelData
                            required property int index

                            width: thread.width
                            record: modelData
                            reply: index > 0
                            editor: root.editor
                            theme: theme
                            documents: root.documents
                            paneId: root.paneId
                            colors: root.colors
                            typography: root.typography
                            ratio: root.ratio
                        }
                    }
                }
            }
        }
    }

    // `<leader>rO`: the whole thread over the pane, read as a document; q or Esc closes it.
    Rectangle {
        id: shown
        objectName: "reviewThread"
        anchors.fill: parent
        visible: root.editor.thread.length > 0
        z: 900
        color: Qt.alpha(root.colors.background, 0.97)
        focus: visible

        onVisibleChanged: if (visible) shown.forceActiveFocus()
        Keys.onPressed: event => {
            if (event.key === Qt.Key_Escape || event.text === "q") {
                root.editor.closeThread();
                root.editor.forceActiveFocus();
                event.accepted = true;
            } else if (event.key === Qt.Key_J || event.key === Qt.Key_Down) {
                flick.contentY = Math.min(Math.max(0, flick.contentHeight - flick.height), flick.contentY + theme.bodySize * 2);
                event.accepted = true;
            } else if (event.key === Qt.Key_K || event.key === Qt.Key_Up) {
                flick.contentY = Math.max(0, flick.contentY - theme.bodySize * 2);
                event.accepted = true;
            }
        }

        Flickable {
            id: flick
            anchors.fill: parent
            anchors.margins: 24 * root.ratio
            contentHeight: whole.implicitHeight
            clip: true

            Column {
                id: whole
                width: Math.min(flick.width, theme.bodySize * 46)
                spacing: 14 * root.ratio

                ChromeText {
                    text: "Thread · " + root.editor.thread.length + (root.editor.thread.length === 1 ? " comment" : " comments") + " · q closes"
                    pixelSize: root.typography.small
                    color: root.colors.subtext0 ?? root.colors.text
                }

                Repeater {
                    model: root.editor.thread

                    delegate: ReviewCard {
                        required property var modelData
                        required property int index

                        width: whole.width
                        record: modelData
                        reply: index > 0
                        editor: root.editor
                        theme: theme
                        documents: root.documents
                        paneId: root.paneId
                        colors: root.colors
                        typography: root.typography
                        ratio: root.ratio
                    }
                }
            }
        }
    }
}
