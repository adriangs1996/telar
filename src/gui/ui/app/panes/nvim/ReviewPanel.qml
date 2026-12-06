pragma ComponentBehavior: Bound

import QtQuick
import Telar.Gui

// The threads of the file a review shows, beside the code and never between its lines: each
// card at the height of the lines it is about, the open one whole and the others in brief,
// pushed apart so none covers another. The code keeps its rows, so scrolling moves no line.
Item {
    id: root

    required property NvimEditor editor
    required property string paneId
    required property var colors
    required property var typography
    property DocumentsController documents: null
    property real ratio: 1

    readonly property real pad: 8 * ratio
    readonly property real gap: 6 * ratio
    // The top of each card, by its index: the open thread at its lines, the cards above it pushed
    // up and the cards below pushed down until none overlaps. A thread off screen has none.
    readonly property var tops: {
        const places = root.editor.places;
        const placed = [];

        for (let index = 0; index < cards.count; ++index) {
            const card = cards.itemAt(index);
            const place = card === null ? undefined : places[String(card.modelData.id)];

            if (place !== undefined) {
                placed.push({ index: index, want: place.y, height: card.height, open: card.modelData.open });
            }
        }

        placed.sort((a, b) => a.want - b.want);

        const tops = {};
        const pivot = Math.max(0, placed.findIndex(card => card.open));

        if (placed.length === 0) {
            return tops;
        }

        tops[placed[pivot].index] = placed[pivot].want;
        for (let below = pivot + 1, floor = placed[pivot].want + placed[pivot].height + root.gap; below < placed.length; ++below) {
            const top = Math.max(placed[below].want, floor);

            tops[placed[below].index] = top;
            floor = top + placed[below].height + root.gap;
        }

        for (let above = pivot - 1, ceiling = placed[pivot].want - root.gap; above >= 0; --above) {
            const top = Math.min(placed[above].want, ceiling - placed[above].height);

            tops[placed[above].index] = top;
            ceiling = top - root.gap;
        }

        return tops;
    }

    clip: true

    DocumentTheme {
        id: theme
        colors: root.colors
        grid: root.typography.grid ?? ({})
        ratio: root.ratio
    }

    Rectangle {
        anchors.fill: parent
        color: root.colors.mantle ?? root.colors.background
    }

    Rectangle {
        width: 1
        height: parent.height
        color: root.colors.surface0 ?? "#363a4f"
    }

    Repeater {
        id: cards
        model: root.editor.threads

        delegate: Rectangle {
            id: thread

            required property var modelData
            required property int index
            readonly property var first: modelData.cards.length > 0 ? modelData.cards[0] : null
            readonly property var place: root.editor.places[String(modelData.id)]
            readonly property color tone: first === null ? root.colors.surface1 ?? "#494d64"
                : first.severity === "blocker" ? root.colors.red ?? "#ed8796"
                : first.authorKind === "you" ? root.colors.mauve ?? root.colors.accent
                : root.colors.peach ?? root.colors.accent

            objectName: "reviewThread_" + modelData.id
            visible: place !== undefined && root.tops[index] !== undefined
            x: root.pad + 4 * root.ratio
            y: root.tops[index] ?? 0
            width: root.width - x - root.pad
            height: column.implicitHeight + 2 * root.pad
            radius: 5 * root.ratio
            color: root.colors.surface0 ?? root.colors.background
            border.width: modelData.open ? 2 : 1
            border.color: modelData.open ? tone : root.colors.surface1 ?? "#494d64"
            opacity: modelData.open ? 1 : 0.85

            // The height of the thread's first line, at the panel's edge: where the card belongs
            // when it was pushed away from it.
            Rectangle {
                visible: thread.place !== undefined
                x: -thread.x
                y: (thread.place?.y ?? 0) - thread.y + (root.editor.cellHeight - height) / 2
                width: 4 * root.ratio
                height: Math.max(2, root.editor.cellHeight * 0.6)
                radius: width / 2
                color: thread.tone
            }

            Rectangle {
                width: 3 * root.ratio
                height: parent.height
                radius: parent.radius
                color: thread.tone
            }

            TapHandler {
                enabled: !thread.modelData.open && thread.first !== null
                onTapped: root.editor.cardAction("card", thread.modelData.id, thread.first.comment, "open")
            }

            HoverHandler {
                enabled: !thread.modelData.open
                cursorShape: Qt.PointingHandCursor
            }

            Column {
                id: column
                x: 12 * root.ratio
                y: root.pad
                width: parent.width - 20 * root.ratio
                spacing: root.pad

                Repeater {
                    model: thread.modelData.open ? thread.modelData.cards : thread.modelData.cards.slice(0, 1)

                    delegate: ReviewCard {
                        required property var modelData
                        required property int index

                        width: column.width
                        record: modelData
                        reply: index > 0
                        compact: !thread.modelData.open
                        editor: root.editor
                        theme: theme
                        documents: root.documents
                        paneId: root.paneId
                        colors: root.colors
                        typography: root.typography
                        ratio: root.ratio
                    }
                }

                ChromeText {
                    objectName: "reviewThreadReplies"
                    visible: !thread.modelData.open && thread.modelData.cards.length > 1
                    text: (thread.modelData.cards.length - 1) + (thread.modelData.cards.length === 2 ? " reply" : " replies")
                    pixelSize: root.typography.small
                    color: root.colors.subtext0 ?? root.colors.text
                }
            }

            Accessible.role: Accessible.Grouping
            Accessible.name: thread.first === null ? "" : "Thread by " + thread.first.author + (thread.modelData.open ? "" : ", press to open")
        }
    }
}
