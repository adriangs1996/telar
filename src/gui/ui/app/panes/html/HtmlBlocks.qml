import QtQuick
import Telar.Gui

// The pages of agents' HTML documents over the rows their tags reserve in a terminal, moving with
// them, and the measure the runtime asks of this pane. A document's page outlives its rows a while:
// the pages shown, and the last few hidden, stay loaded, so scrolling back finds them as they were.
// A tag of a document the runtime does not keep stays text.
Item {
    id: root

    required property HtmlController controller
    required property string paneId
    required property var view
    property var colors: ({})
    property var grid: ({})

    // The hidden pages kept loaded, besides those shown.
    readonly property int kept: 4
    // The document whose page takes the keys, after a click on it; Esc gives them back.
    property string focusedId: ""
    property var pages: ({})
    property var slotItems: ({})
    // The hidden pages, most recently hidden first.
    property var hidden: []

    readonly property var asked: root.controller.measuring
    readonly property bool measuresHere: root.asked.pane !== undefined && root.asked.pane === root.paneId

    function pageFor(id) {
        let page = root.pages[id];
        if (!page) {
            page = pageComponent.createObject(root, { documentId: id });
            page.activeFocusChanged.connect(() => {
                if (!page.activeFocus && root.focusedId === id) {
                    root.focusedId = "";
                }
            });
            root.pages[id] = page;
        }
        root.hidden = root.hidden.filter((other) => other !== id);
        return page;
    }

    function hide(id) {
        const page = root.pages[id];
        if (!page) {
            return;
        }
        page.visible = false;
        page.parent = root;
        root.hidden = [id].concat(root.hidden.filter((other) => other !== id));
        while (root.hidden.length > root.kept) {
            const oldest = root.hidden.pop();
            root.pages[oldest].destroy();
            delete root.pages[oldest];
        }
    }

    function sync() {
        const shown = {};
        const cell = root.view ? root.view.cell : null;
        // A document printed twice, as an agent's tool output and its reply, shows at the last.
        const last = {};
        for (const found of (root.view ? root.view.htmlSlots : [])) {
            last[found.id] = found;
        }
        for (const id in last) {
            const found = last[id];
            root.controller.want(found.id);
            if (root.controller.document(found.id).ready !== true) {
                continue;
            }
            shown[found.id] = true;
            let item = root.slotItems[found.id];
            if (!item) {
                item = slotComponent.createObject(root, { documentId: found.id });
                root.slotItems[found.id] = item;
            }
            item.x = found.x;
            item.y = found.clipTop;
            item.width = Math.max(0, root.width - found.x - (cell ? cell.width * 2 : 0));
            item.height = Math.max(0, found.clipBottom - found.clipTop);
            item.pageTop = found.top - found.clipTop;
            item.pageHeight = found.height;
        }
        for (const id in root.slotItems) {
            if (!shown[id]) {
                root.slotItems[id].destroy();
                delete root.slotItems[id];
                root.hide(id);
                if (root.focusedId === id) {
                    root.focusedId = "";
                }
            }
        }
    }

    onWidthChanged: root.sync()

    Connections {
        target: root.view
        function onBlocksChanged() { root.sync(); }
    }

    Connections {
        target: root.controller
        function onChanged() { root.sync(); }
    }

    DocumentTheme {
        id: theme
        colors: root.colors
        grid: root.grid
    }

    Component {
        id: pageComponent

        HtmlPage {
            controller: root.controller
            colors: root.colors
            bodyFamily: theme.bodyFamily
            monoFamily: theme.monoFamily
            bodySize: theme.bodySize
            visible: false
        }
    }

    Component {
        id: slotComponent

        Item {
            id: slot

            required property string documentId
            property real pageTop: 0
            property real pageHeight: 0
            readonly property bool focusedHere: root.focusedId === slot.documentId
            readonly property var record: {
                root.controller.revision;
                return root.controller.document(slot.documentId);
            }
            property Item page: null

            clip: true
            Component.onCompleted: {
                slot.page = root.pageFor(slot.documentId);
                slot.page.parent = holder;
                slot.page.anchors.fill = holder;
                slot.page.visible = true;
                // Off until focused: the wheel then reaches the terminal under it, and keys the agent.
                slot.page.enabled = Qt.binding(() => slot.focusedHere);
            }
            Component.onDestruction: {
                if (slot.page) {
                    slot.page.enabled = false;
                    slot.page.anchors.fill = undefined;
                }
            }

            // Opaque, as the pane's background may not be: the tags under the page never show.
            Rectangle {
                anchors.fill: parent
                readonly property color base: root.colors.terminalBackground || theme.colorOf("background", "#24273a")
                color: Qt.rgba(base.r, base.g, base.b, 1)
            }

            Item {
                id: holder
                y: slot.pageTop
                width: slot.width
                height: slot.pageHeight
            }

            MouseArea {
                anchors.fill: parent
                z: 1
                visible: !slot.focusedHere
                cursorShape: Qt.PointingHandCursor
                onPressed: {
                    root.focusedId = slot.documentId;
                    slot.page.forceActiveFocus();
                }
                onWheel: (wheel) => { wheel.accepted = false; }
            }

            Rectangle {
                anchors.fill: parent
                z: 2
                color: "transparent"
                radius: 4
                border.width: slot.focusedHere ? 2 : 1
                border.color: slot.focusedHere ? theme.colorOf("accent", "#8aadf4") : theme.colorOf("border", "#5b6078")
                opacity: slot.focusedHere ? 1 : 0.6
            }

            // Who showed it: the pane the document came from, at the block's top.
            Rectangle {
                z: 3
                visible: (slot.record.origin || "") !== "" && slot.pageTop > -height
                anchors.right: parent.right
                anchors.rightMargin: 6
                y: Math.max(0, slot.pageTop) + 4
                width: origin.implicitWidth + 12
                height: origin.implicitHeight + 4
                radius: height / 2
                color: theme.colorOf("surface", "#363a4f")
                opacity: 0.9

                Text {
                    id: origin
                    anchors.centerIn: parent
                    text: "from " + (slot.record.origin || "")
                    color: theme.colorOf("muted", "#a5adcb")
                    font.family: theme.bodyFamily
                    font.pixelSize: Math.max(10, theme.bodySize * 0.75)
                }
            }
        }
    }

    Shortcut {
        sequence: "Esc"
        enabled: root.focusedId !== ""
        context: Qt.WindowShortcut
        onActivated: {
            root.focusedId = "";
            root.view.forceActiveFocus();
        }
    }

    // The page the runtime asked to measure, laid out unseen at the width a block of this pane takes.
    Loader {
        id: measure

        readonly property string documentId: root.measuresHere ? root.asked.id : ""
        readonly property var record: {
            root.controller.revision;
            return measure.documentId === "" ? ({}) : root.controller.document(measure.documentId);
        }

        active: measure.documentId !== "" && measure.record.ready === true
        x: 0
        y: 0
        width: Math.max(1, root.width - (root.view ? root.view.cell.width * 4 : 0))
        height: root.height
        onDocumentIdChanged: {
            if (measure.documentId !== "") {
                root.controller.want(measure.documentId);
            }
        }

        sourceComponent: HtmlPage {
            id: measured

            controller: root.controller
            documentId: measure.documentId
            colors: root.colors
            bodyFamily: theme.bodyFamily
            monoFamily: theme.monoFamily
            bodySize: theme.bodySize
            enabled: false
            opacity: 0
            onContentHeightChanged: settle.restart()

            // The fonts and the page's own scripts may grow it after it loads.
            Timer {
                id: settle
                interval: 150
                onTriggered: {
                    const cell = root.view ? root.view.cell.height : 0;
                    if (cell > 0 && measured.contentHeight > 0) {
                        root.controller.measured(Math.ceil((measured.contentHeight + 8) / cell));
                    }
                }
            }
        }
    }
}
