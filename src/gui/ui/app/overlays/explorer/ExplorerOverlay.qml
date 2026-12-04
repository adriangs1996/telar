pragma ComponentBehavior: Bound

import Telar.Gui
import QtQuick

// The explorer over the panes of the tab: the lenses and what a window follows, then its windows
// side by side with the preview of the selected row, the line that says what happened or takes
// what is typed, and the keys that apply now. Names, paths and diffs are set in the terminal's
// font; the controller gives every row its text, so QML only places it.
FocusScope {
    id: root

    required property ExplorerController controller
    required property var colors
    required property var typography
    // The area of the panes, which the explorer takes whole; or, as a pane of the tab, the room
    // of that pane.
    required property rect area
    // Where the panes are, to say which one is under rows the pointer drags out of the explorer.
    property Item paneArea: null
    // Beside the panes it shows no preview, is as wide as the room, and takes the keys only
    // while it was given them.
    readonly property bool pinned: controller.pinned
    readonly property bool active: controller.focused
    // The pane that would take the rows dragged over it, and its frame in the explorer's own
    // coordinates; none while the pointer is over no pane.
    property string dropPane: ""
    property rect dropPaneFrame: Qt.rect(0, 0, 0, 0)
    // The design this is drawn from measures its boxes for a font of 12px, whose cell is 7.2px
    // wide. Each box takes the size of the terminal's font, as the text in it does, so the
    // explorer keeps its proportions whatever the font.
    readonly property real ratio: (grid.cellWidth ?? 7.2) / 7.2
    // How far inside the area it stands: that margin hides the panes too.
    readonly property real inset: pinned ? 0 : Math.round(6 * ratio)

    readonly property var windows: controller.windows
    readonly property var line: controller.line
    readonly property var preview: controller.preview
    readonly property var menu: controller.menu
    // Rows the pointer drags: how many, where it is in the explorer, whether Alt asks for a
    // copy or Shift for a move, whether they would be copied where the pointer is, and the
    // window and row whose directory would take them there, if one would.
    property bool dragCopy: false
    property bool dragMove: false
    property bool dragging: false
    // Whether what is dragged came from outside the window: files, which a pane takes none of.
    property bool draggingIn: false
    property int dragCount: 0
    property real dragX: 0
    property real dragY: 0
    property bool dropCopy: false
    property int dropWindow: -1
    property int dropRow: -1
    readonly property string mode: line.mode ?? "normal"
    readonly property bool typing: mode === "insert" || mode === "search" || mode === "command"
    // How many times `<Tab>` completed the command line: the field takes what it completed.
    readonly property int completed: line.completed ?? 0
    // The terminal's font, and the same a step smaller for what a row says beside its name.
    readonly property var grid: typography.grid ?? ({})
    readonly property var smallGrid: scaled(grid, 0.92)
    readonly property var tinyGrid: scaled(grid, 0.84)
    // How long ago a file was touched, between the two.
    readonly property var agoGrid: scaled(grid, 0.875)
    // The sizes of what is written in the window's own font: a label, and a heading over a part.
    readonly property real labelSize: 11.5 * ratio
    readonly property real headingSize: 10 * ratio
    readonly property real hairline: 1 / Screen.devicePixelRatio
    // A frame's line: whole pixels, so it is drawn sharp at any size of the font.
    readonly property real edge: Math.max(hairline, Math.round(ratio))
    // A row's pitch is seldom a whole number of pixels: each row starts on the pixel nearest
    // its place, so a long list does not drift from the pitch.
    readonly property real rowPitch: 22 * ratio
    readonly property real rowHeight: Math.round(rowPitch)
    // The cells the longest machine's label takes in a plan that goes to more than one, so the
    // paths of its lines start in one column.
    readonly property int planMachineCells: controller.plan.reduce((longest, step) => Math.max(longest, (step.machine ?? "").length), 0)
    // The cells the longest size of the plan takes, none in a plan that knows no size.
    readonly property int planSizeCells: controller.plan.reduce((longest, step) => Math.max(longest, (step.size ?? "").length), 0)
    readonly property real listPadding: 4 * ratio
    // With the line above it.
    readonly property real statusHeight: Math.round(20 * ratio)
    readonly property real headHeight: Math.round(36 * ratio)
    readonly property real barHeight: Math.round(35.2 * ratio)
    readonly property real commandHeight: Math.round(24 * ratio)
    readonly property real hintsHeight: Math.round(30.4 * ratio)
    readonly property real scrollTrack: Math.round(12.8 * ratio)
    readonly property real previewWidth: pinned || windows.length > 1 ? 0 : Math.round(Math.max(300 * ratio, body.width * 0.38))
    readonly property real indent: 14 * ratio
    readonly property real gutter: 10 * ratio
    // The color of a change: the yellow the terminal draws with, which the design keeps apart
    // from the accent.
    readonly property color changed: colors.terminalYellow ?? colors.yellow
    // The font of a line of the plan, of the title of the preview and of a key in the help.
    readonly property var planGrid: scaled(grid, 11.5 / 12)
    readonly property var titleGrid: scaled(grid, 13 / 12)
    readonly property var keyGrid: scaled(grid, 9.9 / 12)
    // The row of a window under the pointer, by the window's place and the row's in its page.
    property int hoverWindow: -1
    property int hoverRow: -1
    // How deep in the tree the row being named is, which its field starts after, and the room
    // from there to what the row says at its end.
    property int editDepth: 0
    property real editRoom: 0

    // A heading over a part: capitals a little apart, as the design sets them. Each letter is
    // set on its own, since the window's text has no spacing to give.
    component Heading: Row {
        id: heading

        property string text
        property real pixelSize: root.headingSize
        property real tracking: 0.08
        property color color: root.colors.subtext0

        spacing: tracking * pixelSize

        Repeater {
            model: heading.text.length

            delegate: ChromeText {
                required property int index

                width: implicitWidth
                height: heading.height
                text: heading.text.charAt(index)
                pixelSize: heading.pixelSize
                emphasized: true
                color: heading.color
                elide: Text.ElideNone
            }
        }
    }

    // A key as the design draws one in a line of text: a cap with a thicker lower edge.
    component Keycap: Item {
        id: keycap

        property string text
        property var grid: root.tinyGrid

        width: Math.max(Math.round(1.5 * (grid.cellHeight ?? 14)), keycapText.implicitWidth + 8 * root.ratio)
        height: Math.round((grid.cellHeight ?? 14) + 4 * root.ratio)

        NativeRoundedRectangle {
            y: 1 * root.ratio
            width: parent.width
            height: parent.height
            radius: 4 * root.ratio
            color: root.colors.surface1
        }

        NativeRoundedRectangle {
            width: parent.width
            height: parent.height
            radius: 4 * root.ratio
            color: root.colors.surface_dim
            borderWidth: root.edge
            borderColor: root.colors.surface1
            borderAlpha: 1
        }

        CellText {
            id: keycapText
            x: Math.round((parent.width - width) / 2)
            width: implicitWidth
            height: parent.height
            text: keycap.text
            grid: keycap.grid
            color: root.colors.text
        }
    }

    // The chip of who touched a file: `you`, or the place in the tab of its agent's pane, in the
    // color of whose hand it was.
    component ActorChip: Rectangle {
        property var actor: ({})
        // In a row it is written in the terminal's font, as the row is; in the preview, in the
        // window's own.
        property bool cell: true
        readonly property real written: cell ? cellText.implicitWidth : chromeText.implicitWidth

        width: Math.max(Math.floor(16 * root.ratio), Math.floor(written + 6 * root.ratio))
        height: Math.floor(15 * root.ratio)
        radius: 3 * root.ratio
        color: root.actorColor(actor.tone ?? "agent")

        CellText {
            id: cellText
            x: Math.round((parent.width - width) / 2)
            width: implicitWidth
            // A pixel above the middle, where a browser sets it.
            y: -Math.round(0.5 * root.ratio)
            height: parent.height
            visible: parent.cell
            text: actor.chip ?? ""
            grid: root.tinyGrid
            color: root.colors.panel_bg
            bold: true
        }

        ChromeText {
            id: chromeText
            x: Math.round((parent.width - width) / 2)
            width: implicitWidth
            height: parent.height
            visible: !parent.cell
            text: actor.chip ?? ""
            pixelSize: root.headingSize
            emphasized: true
            color: root.colors.panel_bg
        }
    }

    objectName: "explorerOverlay"
    x: area.x + inset
    y: area.y + inset
    width: Math.max(0, area.width - 2 * inset)
    height: Math.max(0, area.height - 2 * inset)
    visible: controller.showing
    z: 40

    // Where a row is drawn that starts `offset` below the first one its list shows. `offset` is
    // in hundredths of one of the design's pixels, as the rows say theirs; a list of entries
    // alone falls on the pitch of a row, to the pixel.
    function rowTop(offset) {
        return Math.round(listPadding + offset / 2200 * rowPitch);
    }

    // Where the row `place` of those a window shows starts in its list, and where it ends.
    function placeTop(window, place) {
        const item = panes.itemAt(window)?.rowItem(place) ?? null;

        return item ? item.y : rowTop(place * 2200);
    }

    function placeBottom(window, place) {
        const item = panes.itemAt(window)?.rowItem(place) ?? null;

        return item ? item.y + item.height : rowTop((place + 1) * 2200);
    }

    // `grid` at `factor` of its size. A cell is a whole number of the screen's pixels, as the text
    // drawn in it takes: what is measured in cells here then fits what is drawn.
    function scaled(grid, factor) {
        const pixels = Screen.devicePixelRatio;
        const snapped = value => Math.max(1, Math.round(value * factor * pixels)) / pixels;

        return {
            family: grid.family ?? "",
            style: grid.style ?? "",
            pixelHeight: Math.max(1, (grid.pixelHeight ?? 13) * factor),
            cellWidth: snapped(grid.cellWidth ?? 8),
            cellHeight: snapped(grid.cellHeight ?? 16),
            baseline: (grid.baseline ?? 12) * factor
        };
    }

    // The end of `text` that fits `width` in cells of `grid`, with a mark where it was cut.
    function tail(text, width, grid) {
        const cells = Math.max(1, Math.floor(width / Math.max(1, grid.cellWidth ?? 8)));

        return text.length <= cells ? text : "…" + text.slice(text.length - cells + 1);
    }

    // `text` in `width` of cells of `grid`: what does not fit is left out at its end, with a mark.
    function cut(text, width, grid) {
        const cells = Math.max(1, Math.floor(width / Math.max(1, grid.cellWidth ?? 8)));

        return text.length <= cells ? text : text.slice(0, cells - 1) + "…";
    }

    // `text` with a space wherever `hit` has a letter, `hit` read from its place `offset`: the
    // row draws those letters again over it, lit.
    function blanked(text, hit, offset) {
        if (hit.length === 0)
            return text;

        let result = "";

        for (let index = 0; index < text.length; ++index)
            result += offset + index < hit.length && hit.charAt(offset + index) !== " " ? " " : text.charAt(index);
        return result;
    }

    // The letters a filter found, as far as `width` shows them in cells of `grid`; the cell a
    // cut name ends with a mark in is left to the mark.
    function shownHits(hit, width, grid) {
        const cells = Math.max(1, Math.floor(width / Math.max(1, grid.cellWidth ?? 8)));

        return hit.length <= cells ? hit : hit.slice(0, cells - 1);
    }

    function actorColor(tone) {
        return tone === "you" ? colors.teal : tone === "claude" ? colors.peach : tone === "codex" ? colors.mauve : colors.subtext0;
    }

    // `text` on two lines of `width` in cells of `grid`, broken at a space where one is near, the
    // second cut with a mark when it does not fit either.
    function folded(text, width, grid) {
        const cells = Math.max(1, Math.floor(width / Math.max(1, grid.cellWidth ?? 8)));
        if (text.length <= cells)
            return [text, ""];

        const space = text.lastIndexOf(" ", cells);
        const cut = space > cells / 2 ? space : cells;
        const rest = text.slice(cut).trim();

        return [text.slice(0, cut), rest.length <= cells ? rest : rest.slice(0, cells - 1) + "…"];
    }

    // `text` broken into the lines `width` holds in `grid`, at any letter, as the design breaks a
    // path of the plan. A path longer than `most` lines ends in an ellipsis there.
    function broken(text, width, grid, most) {
        const cells = Math.max(1, Math.floor(width / Math.max(1, grid.cellWidth ?? 8)));
        const letters = Array.from(text);
        const lines = [];

        for (let start = 0; start < letters.length && lines.length < most; start += cells)
            lines.push(letters.slice(start, start + cells).join(""));
        if (letters.length > most * cells)
            lines[most - 1] = lines[most - 1].slice(0, -1) + "…";

        return lines.length > 0 ? lines : [""];
    }

    // The window and the row of its listing under a point of the explorer; none outside the rows
    // of every window, and row -1 below the last one.
    function rowsAt(x, y) {
        for (let index = 0; index < panes.count; ++index) {
            const pane = panes.itemAt(index);
            if (!pane)
                continue;

            const point = pane.rowsArea.mapFromItem(root, x, y);
            if (point.x < 0 || point.y < 0 || point.x >= pane.rowsArea.width || point.y >= pane.rowsArea.height)
                continue;

            const row = pane.modelData.top + pane.rowAt(point.y);

            return {window: index, row: row >= 0 && row < pane.modelData.rows ? row : -1};
        }

        return null;
    }

    // The pointer drags the rows to a point of the explorer: what is there says whether it takes
    // them, and which directory does.
    function dragTo(x, y, copy, move) {
        const at = rowsAt(x, y);
        const aimed = at === null ? ({}) : controller.aim(at.window, at.row, copy, move);
        // Out of the explorer, beside the panes, a pane takes the rows as Enter gives them.
        const over = at === null && pinned && !draggingIn && paneArea !== null ? paneArea.paneAt(paneArea.mapFromItem(root, x, y)) : null;

        dropPane = over === null ? "" : String(over.key);
        dropPaneFrame = over === null ? Qt.rect(0, 0, 0, 0) : root.mapFromItem(paneArea, over.x, over.y, over.width, over.height);

        dragX = x;
        dragY = y;
        dragCopy = copy;
        dragMove = move;
        // On another machine rows are copied unless a move is asked for.
        dropCopy = aimed.copy ?? copy;
        dropWindow = (aimed.count ?? 0) > 0 ? at.window : -1;
        dropRow = aimed.row ?? -1;
    }

    // The pointer lets the rows go where it is, or the drag ends with nothing to take them.
    function endDrag(letGo) {
        const at = letGo ? rowsAt(dragX, dragY) : null;
        const pane = letGo ? dropPane : "";

        dragging = false;
        draggingIn = false;
        dropWindow = -1;
        dropRow = -1;
        dropPane = "";
        if (at !== null)
            controller.drop(at.window, at.row, dragCopy, dragMove);
        else if (pane.length > 0)
            controller.dropOnPane(pane);
        else
            controller.release();
        settleFocus();
    }

    // The pointer took the rows out of the window: another program takes them from there, as
    // paths and as files, and the explorer shows no drag of its own.
    function leaveWindow() {
        dragging = false;
        dropWindow = -1;
        dropRow = -1;
        dropPane = "";
        controller.dragOut(root.Window.window);
        settleFocus();
    }

    // The rows a key moves the selection by while a filter is typed: the arrows, and Control
    // with n or p, whichever modifier the system reports Control as.
    function stepOf(event) {
        const control = (event.modifiers & (Qt.ControlModifier | Qt.MetaModifier)) !== 0;

        if (event.key === Qt.Key_Down || (control && event.key === Qt.Key_N))
            return 1;
        if (event.key === Qt.Key_Up || (control && event.key === Qt.Key_P))
            return -1;
        return 0;
    }

    // The directory of the root's path under a place of the head, counted in cells from where
    // the path is drawn: the path as far as the name there; none past its end.
    function crumbAt(path, shown, cell) {
        const index = path.length - (shown.length - cell);
        if (cell < 0 || cell >= shown.length || index < 0)
            return "";

        const slash = path.charAt(index) === "/" ? index : path.indexOf("/", index);

        return slash < 0 ? path : slash === 0 ? "/" : path.slice(0, slash);
    }

    function toneColor(tone) {
        return tone === "added" ? colors.green : tone === "removed" ? colors.red : tone === "hunk" ? colors.blue : colors.subtext0;
    }

    function modeColor(kind) {
        return kind === "visual" ? colors.mauve : kind === "insert" ? colors.teal : kind === "search" || kind === "command" ? colors.accent : colors.green;
    }

    // The field of the mode takes the keys while something is typed; the windows otherwise.
    // A press in the explorer gives it the keys, which as a pane it may not have.
    function claim() {
        controller.claimFocus();
        settleFocus();
    }

    // Where the caret stands in the name that starts being typed: on the name up to its
    // extension, on all of it, or before or after it.
    function placeCaret() {
        const name = nameField.text;
        const dot = name.lastIndexOf(".");

        if (line.caret === "all") {
            nameField.selectAll();
        } else if (line.caret === "start" || line.caret === "end") {
            nameField.deselect();
            nameField.cursorPosition = line.caret === "start" ? 0 : name.length;
        } else {
            nameField.select(0, dot > 0 ? dot : name.length);
        }
    }

    // What ends the typing of a name: the name is what was typed, as Enter leaves it; a filter
    // or a command line is left as Escape leaves it.
    function endTyping() {
        if (mode === "insert")
            controller.submit(nameField.text);
        else
            controller.cancel();
    }

    function settleFocus() {
        if (!visible || !active)
            return;
        if (mode === "search" || mode === "command") {
            commandField.text = line.prefill ?? "";
            commandField.forceActiveFocus();
        } else if (mode === "insert") {
            nameField.text = line.prefill ?? "";
            nameField.forceActiveFocus();
            placeCaret();
        } else {
            keys.forceActiveFocus();
        }
    }

    onVisibleChanged: settleFocus()
    onModeChanged: settleFocus()
    onActiveChanged: settleFocus()

    onCompletedChanged: {
        if (mode === "command")
            commandField.text = line.completion ?? "";
    }

    // What is behind the explorer takes no pointer while it shows. A press where nothing else
    // takes it ends a name that is being typed, as one on a row does.
    MouseArea {
        anchors.fill: parent
        acceptedButtons: Qt.AllButtons
        onPressed: mouse => {
            mouse.accepted = true;
            if (root.mode === "insert")
                root.endTyping();
            root.claim();
        }
        onWheel: wheel => wheel.accepted = true
    }

    // Files dragged in from the desktop or a file manager: they are let go on a directory as rows
    // are, and are copied there by the plan.
    DropArea {
        anchors.fill: parent
        onEntered: drag => {
            const held = drag.hasUrls ? root.controller.grabFiles(drag.urls) : 0;

            drag.accepted = held > 0;
            if (held === 0)
                return;

            root.dragCount = held;
            root.draggingIn = true;
            root.dragging = true;
            root.dragTo(drag.x, drag.y, true, false);
        }
        onPositionChanged: drag => {
            if (root.draggingIn)
                root.dragTo(drag.x, drag.y, true, false);
        }
        onExited: {
            if (root.draggingIn)
                root.endDrag(false);
        }
        onDropped: drop => {
            if (!root.draggingIn)
                return;

            drop.accept(Qt.CopyAction);
            root.endDrag(true);
        }
    }

    Item {
        id: keys
        anchors.fill: parent
        focus: true
        Keys.onPressed: event => {
            event.accepted = root.controller.key(event.key, event.text, event.modifiers);
        }
    }

    // The panes and the frame of the focused one stay behind: the explorer takes their area.
    // Beside the panes it covers none of them.
    NativeRoundedRectangle {
        x: -root.inset
        y: -root.inset
        width: root.width + 2 * root.inset
        height: root.height + 2 * root.inset
        visible: !root.pinned
        color: root.colors.workbenchBackground
    }

    // As a pane the frame around it is its pane's, which says whether it has the focus: it
    // draws none of its own.
    NativeRoundedRectangle {
        x: -root.hairline
        y: -root.hairline
        width: root.width + 2 * root.hairline
        height: root.height + 2 * root.hairline
        radius: 8 * root.ratio + root.hairline
        visible: !root.pinned
        color: Qt.rgba(0, 0, 0, 0.27)
    }

    NativeRoundedRectangle {
        id: surface
        anchors.fill: parent
        radius: root.pinned ? 0 : 8 * root.ratio
        color: root.colors.surface_dim
        borderWidth: root.pinned ? 0 : root.edge
        borderColor: root.colors.overlay0
        borderAlpha: 1
    }

    // The lenses of the current window, and what it follows.
    Item {
        id: bar
        // A line of the bar, and whether what the window follows goes on a second one: beside
        // the panes the lenses leave it no room on theirs.
        readonly property real line: Math.round(23.2 * root.ratio)
        readonly property real inset: Math.round((root.barHeight - line) / 2)
        readonly property bool wrapped: lensRow.width + scopeRow.width + 8 * root.ratio > width

        x: root.gutter
        // Inside the frame's line, as everything below it.
        y: root.edge
        width: root.width - 2 * root.gutter
        height: wrapped ? 2 * inset + 2 * line + Math.round(8 * root.ratio) : root.barHeight

        Row {
            id: lensRow
            y: bar.inset
            height: bar.line
            spacing: 2 * root.ratio

            Repeater {
                model: root.controller.lenses

                delegate: Item {
                    id: lens

                    required property var modelData
                    required property int index
                    readonly property bool on: modelData.current
                    readonly property real pad: 8 * root.ratio

                    width: number.implicitWidth + 4 * root.ratio + name.implicitWidth + (count.visible ? 3 * root.ratio + count.implicitWidth : 0) + 2 * pad
                    height: parent.height

                    NativeRoundedRectangle {
                        y: Math.round((parent.height - height) / 2)
                        width: parent.width
                        height: Math.round(root.typography.smallRow + 6 * root.ratio)
                        radius: 4 * root.ratio
                        color: root.colors.surface0
                        visible: lens.on
                    }

                    CellText {
                        id: number
                        x: lens.pad
                        width: implicitWidth
                        height: parent.height
                        text: String(lens.index + 1)
                        grid: root.tinyGrid
                        color: root.colors.overlay1
                    }

                    ChromeText {
                        id: name
                        x: number.x + number.width + 4 * root.ratio
                        width: implicitWidth
                        height: parent.height
                        text: lens.modelData.name
                        pixelSize: root.labelSize
                        color: lens.on ? root.colors.text : root.colors.subtext0
                        elide: Text.ElideNone
                    }

                    CellText {
                        id: count
                        x: name.x + name.width + 3 * root.ratio
                        y: -2 * root.ratio
                        width: implicitWidth
                        height: parent.height
                        visible: lens.modelData.counted
                        text: String(lens.modelData.count)
                        grid: root.tinyGrid
                        color: root.colors.overlay1
                    }

                    ActionPointer {
                        anchors.fill: parent
                        identity: "lens:" + lens.modelData.name
                        onActivated: root.controller.run(lens.modelData.name)
                    }
                }
            }
        }

        Row {
            id: scopeRow
            x: bar.wrapped ? 0 : parent.width - width
            y: bar.wrapped ? bar.inset + bar.line + Math.round(8 * root.ratio) : bar.inset
            height: bar.line
            spacing: 2 * root.ratio

            Repeater {
                model: [
                    {
                        keys: "gp",
                        name: "pane"
                    },
                    {
                        keys: "gw",
                        name: "workspace"
                    },
                    {
                        keys: "gh",
                        name: "machine"
                    }
                ]

                delegate: Item {
                    id: scope

                    required property var modelData
                    readonly property bool on: root.controller.scope === modelData.name
                    readonly property real pad: 8 * root.ratio

                    width: scopeKeys.implicitWidth + 4 * root.ratio + scopeName.implicitWidth + 2 * pad
                    height: parent.height

                    NativeRoundedRectangle {
                        y: Math.round((parent.height - height) / 2)
                        width: parent.width
                        height: Math.round(root.typography.smallRow + 6 * root.ratio)
                        radius: 4 * root.ratio
                        color: root.colors.surface0
                        visible: scope.on
                    }

                    CellText {
                        id: scopeKeys
                        x: scope.pad
                        width: implicitWidth
                        height: parent.height
                        text: scope.modelData.keys
                        grid: root.tinyGrid
                        color: root.colors.overlay1
                    }

                    ChromeText {
                        id: scopeName
                        x: scopeKeys.x + scopeKeys.width + 4 * root.ratio
                        width: implicitWidth
                        height: parent.height
                        text: scope.modelData.name
                        pixelSize: root.labelSize
                        color: scope.on ? root.colors.accent : root.colors.subtext0
                        elide: Text.ElideNone
                    }

                    ActionPointer {
                        anchors.fill: parent
                        identity: "scope:" + scope.modelData.name
                        onActivated: root.controller.type(scope.modelData.keys)
                    }
                }
            }
        }
    }

    Rectangle {
        y: bar.y + bar.height
        width: root.width
        height: root.hairline
        color: root.colors.surface1
    }

    // The windows, each on a directory of a machine, and beside them the preview.
    Item {
        id: body
        // Inside the frame: a row's mark stands beside its line, not on it.
        x: surface.borderWidth
        y: bar.y + bar.height + root.hairline
        width: root.width - 2 * x
        height: Math.max(0, root.height - y - command.height - hints.height - root.edge)

        Repeater {
            id: panes
            // A window keeps its items while what it shows changes.
            model: root.windows.length

            delegate: Item {
                id: pane

                required property int index
                readonly property var modelData: root.windows[index] ?? ({})
                readonly property int count: root.windows.length
                readonly property bool sideBySide: root.controller.sideBySide
                readonly property real room: body.width - root.previewWidth
                readonly property bool current: modelData.current && root.active
                // How tall the list is, in hundredths of one of the design's pixels: the rows that
                // fit in it are the explorer's to say, since they are not all as tall.
                readonly property int listRoom: Math.max(2200, Math.round((list.height - root.listPadding) / root.ratio * 100))
                readonly property Item rowsArea: list

                x: sideBySide ? Math.round(index * room / count) : 0
                y: sideBySide ? 0 : Math.round(index * body.height / count)
                width: sideBySide ? Math.round(room / count) : room
                height: sideBySide ? body.height : Math.round(body.height / count)
                clip: true

                // Told once the frame that measured it ends, not while it is being laid out.
                onListRoomChanged: Qt.callLater(root.controller.setViewport, index, listRoom)
                Component.onCompleted: Qt.callLater(root.controller.setViewport, index, listRoom)

                // The row of those shown that a place down the list is in: the first for one
                // above them all, and one past the last for one below them.
                function rowAt(y) {
                    for (let place = 0; place < shownRows.count; ++place) {
                        const item = shownRows.itemAt(place);

                        if (item && y < item.y + item.height)
                            return place;
                    }

                    return shownRows.count;
                }

                function rowItem(place) {
                    return place >= 0 && place < shownRows.count ? shownRows.itemAt(place) : null;
                }

                // Between two windows.
                Rectangle {
                    visible: pane.index > 0
                    width: pane.sideBySide ? root.edge : parent.width
                    height: pane.sideBySide ? parent.height : root.edge
                    color: root.colors.overlay0
                    z: 2
                }

                // The machine, the root and the branch.
                Item {
                    id: head
                    x: root.gutter
                    width: parent.width - 2 * root.gutter
                    height: root.headHeight

                    NativeRoundedRectangle {
                        id: chip
                        y: Math.round((parent.height - height) / 2) + 1 * root.ratio
                        width: dot.width + 6 * root.ratio + machine.implicitWidth + 6 * root.ratio + where.implicitWidth + 16 * root.ratio
                        height: Math.round(22.5 * root.ratio)
                        radius: height / 2
                        color: root.colors.surface0

                        Rectangle {
                            id: dot
                            x: 8 * root.ratio
                            y: Math.round((parent.height - height) / 2)
                            width: 6 * root.ratio
                            height: width
                            radius: width / 2
                            // A machine that is not connected lists what it last said.
                            color: pane.modelData.away ? root.colors.red : pane.modelData.local ? root.colors.green : root.colors.blue
                        }

                        CellText {
                            id: machine
                            x: dot.x + dot.width + 6 * root.ratio
                            width: implicitWidth
                            height: parent.height
                            text: pane.modelData.machine
                            grid: root.smallGrid
                            color: root.colors.text
                        }

                        CellText {
                            id: where
                            x: machine.x + machine.width + 6 * root.ratio
                            width: implicitWidth
                            height: parent.height
                            text: pane.modelData.away ? "away" : pane.modelData.local ? "local" : "remote"
                            grid: root.tinyGrid
                            color: root.colors.subtext0
                        }

                        // A click takes the window to the next machine, as `gm` does.
                        ActionPointer {
                            anchors.fill: parent
                            identity: "machine:" + pane.index
                            onActivated: root.controller.nextMachine(pane.index)
                        }
                    }

                    // What git says of the repository, at the head's end.
                    Row {
                        id: git
                        // What the branch's name may take: a narrow window keeps the machine's
                        // chip and the counts whole, and cuts the name.
                        readonly property real room: head.width - chip.width - 8 * root.ratio - gitIcon.width - (distance.visible ? distance.width + spacing : 0) - staged.width - unstaged.width - untracked.width - 4 * spacing

                        anchors.right: parent.right
                        height: parent.height
                        spacing: 6 * root.ratio
                        visible: pane.modelData.repository

                        Item {
                            // The mark of a branch, drawn and not typed: the design's page took
                            // it from whichever font the system had, so no font here gives its
                            // shape at its size. `unit` is one pixel of the design's picture.
                            id: gitIcon
                            readonly property real unit: root.ratio / 1.25
                            readonly property real stroke: Math.max(1, Math.round(unit))

                            y: Math.round((parent.height - height) / 2 + 1.5 * unit)
                            width: Math.round(13 * unit)
                            height: Math.round(10 * unit)

                            Rectangle {
                                y: parent.height - height
                                width: 4.2 * gitIcon.unit
                                height: gitIcon.stroke
                                color: root.colors.text
                            }

                            Rectangle {
                                x: 8.2 * gitIcon.unit
                                y: parent.height - height
                                width: 4.6 * gitIcon.unit
                                height: gitIcon.stroke
                                color: root.colors.text
                            }

                            Rectangle {
                                x: 7.4 * gitIcon.unit
                                width: 4.6 * gitIcon.unit
                                height: gitIcon.stroke
                                color: root.colors.text
                            }

                            Rectangle {
                                // From the end of the lower stroke up to the start of the upper one.
                                x: 6.1 * gitIcon.unit - width / 2
                                y: (parent.height - height) / 2
                                width: 1.4 * gitIcon.unit
                                height: 9.4 * gitIcon.unit
                                rotation: 22
                                antialiasing: true
                                color: root.colors.text
                            }
                        }

                        CellText {
                            width: implicitWidth
                            height: parent.height
                            text: root.cut(pane.modelData.branch ?? "", git.room, root.smallGrid)
                            grid: root.smallGrid
                            color: root.colors.text
                            bold: true
                        }

                        CellText {
                            // How far the branch is from its base: `↑6 main`.
                            id: distance
                            width: implicitWidth
                            height: parent.height
                            visible: text.length > 0
                            text: pane.modelData.distance ?? ""
                            grid: root.tinyGrid
                            color: root.colors.subtext0
                        }

                        CellText {
                            id: staged
                            width: implicitWidth
                            height: parent.height
                            text: String(pane.modelData.staged)
                            grid: root.smallGrid
                            color: root.colors.green
                            bold: true
                        }

                        CellText {
                            id: unstaged
                            width: implicitWidth
                            height: parent.height
                            text: String(pane.modelData.unstaged)
                            grid: root.smallGrid
                            color: root.changed
                            bold: true
                        }

                        CellText {
                            id: untracked
                            width: implicitWidth
                            height: parent.height
                            text: String(pane.modelData.untracked)
                            grid: root.smallGrid
                            color: root.colors.blue
                            bold: true
                        }
                    }

                    // The root, its last directory apart; a long one keeps its end.
                    Row {
                        id: crumbs
                        x: chip.width + 8 * root.ratio
                        width: Math.max(0, parent.width - x - (git.visible ? git.width + 8 * root.ratio : 0))
                        height: parent.height
                        clip: true

                        CellText {
                            id: crumbsLead
                            width: implicitWidth
                            height: parent.height
                            text: root.tail(pane.modelData.lead ?? "", crumbs.width - (pane.modelData.last ?? "").length * (root.smallGrid.cellWidth ?? 8), root.smallGrid)
                            grid: root.smallGrid
                            color: root.colors.subtext0
                        }

                        CellText {
                            width: implicitWidth
                            height: parent.height
                            text: pane.modelData.last
                            grid: root.smallGrid
                            color: pane.current ? root.colors.text : root.colors.subtext0
                            bold: true
                        }
                    }

                    // A click on a directory of the path roots the window there.
                    ActionPointer {
                        id: crumbsPointer
                        objectName: "explorerCrumbs"
                        property real pressedX: 0

                        x: crumbs.x
                        width: Math.min(crumbs.width, (crumbsLead.text.length + (pane.modelData.last ?? "").length) * (root.smallGrid.cellWidth ?? 8))
                        height: parent.height
                        identity: "crumbs:" + pane.index
                        onCaptureStarted: pressedX = mouseX
                        onActivated: {
                            const shown = crumbsLead.text + (pane.modelData.last ?? "");
                            const directory = root.crumbAt(pane.modelData.rootPath ?? "", shown, Math.floor(pressedX / Math.max(1, root.smallGrid.cellWidth ?? 8)));

                            if (directory.length > 0)
                                root.controller.climb(pane.index, directory);
                            root.claim();
                        }
                    }
                }

                // The rows the window shows, and nothing past them.
                Item {
                    id: list
                    objectName: "explorerRows"
                    y: head.height
                    width: parent.width
                    height: Math.max(0, parent.height - head.height - root.statusHeight)
                    clip: true

                    Repeater {
                        id: shownRows
                        model: root.controller.rows(pane.index)

                        delegate: Item {
                            id: row

                            required property var record
                            required property int index
                            readonly property bool entry: record.kind === "entry" || record.kind === "added" || record.kind === "change" || record.kind === "pane" || record.kind === "worktree" || record.kind === "match" || record.kind === "review"
                            readonly property real leading: root.gutter + record.depth * root.indent
                            // A heading or a note, which the list says in the window's own font.
                            readonly property bool said: record.kind === "header" || record.kind === "note"
                            readonly property string hit: record.hit ?? ""
                            readonly property color nameColor: record.removed ? root.colors.red : record.added ? root.colors.green : record.renamed ? root.changed : record.ignored ? root.colors.overlay1 : record.directory ? root.colors.accent : root.colors.text

                            y: root.rowTop(record.offset ?? index * 2200)
                            width: list.width - (scrollbar.visible ? scrollbar.width : 0)
                            height: root.rowTop((record.offset ?? index * 2200) + (record.tall ?? 2200)) - y

                            // The row a name is being typed on says how deep it is.
                            Binding {
                                target: root
                                property: "editDepth"
                                value: row.record.depth
                                when: row.record.editing ?? false
                            }

                            Binding {
                                target: root
                                property: "editRoom"
                                value: notes.x - 8 * root.ratio - row.leading - 38 * root.ratio
                                when: row.record.editing ?? false
                            }

                            // The row under the pointer.
                            Rectangle {
                                anchors.fill: parent
                                visible: row.entry && root.hoverWindow === pane.index && root.hoverRow === row.index && !root.dragging
                                color: root.colors.surface0
                            }

                            // The directory that would take the rows dragged.
                            Rectangle {
                                anchors.fill: parent
                                visible: root.dragging && root.dropWindow === pane.index && root.dropRow === pane.modelData.top + row.index
                                color: Qt.alpha(root.colors.accent, 0.16)
                                border.width: root.edge
                                border.color: root.colors.accent
                            }

                            // The selection: the row lit, and the accent at its edge.
                            Rectangle {
                                anchors.fill: parent
                                visible: row.record.selected || row.record.marked
                                color: row.record.marked ? Qt.alpha(root.colors.mauve, 0.17) : pane.current ? root.colors.surface1 : root.colors.surface0
                            }

                            Rectangle {
                                width: 2 * root.ratio
                                height: parent.height
                                visible: row.record.selected
                                color: row.record.marked ? root.colors.mauve : pane.current ? root.colors.accent : root.colors.overlay1
                            }

                            // A line of a diff, tinted by what it does.
                            Rectangle {
                                anchors.fill: parent
                                visible: row.record.kind === "diff" && (row.record.tone === "added" || row.record.tone === "removed")
                                color: Qt.alpha(row.record.tone === "added" ? root.colors.green : root.colors.red, 0.1)
                            }

                            CellText {
                                x: row.leading
                                width: 10 * root.ratio
                                height: parent.height
                                visible: row.entry
                                text: row.record.kind === "added" ? "+" : !row.record.directory || row.record.kind === "match" || row.record.kind === "worktree" ? "" : row.record.expanded ? "▾" : "▸"
                                grid: root.grid
                                color: row.record.kind === "added" ? root.colors.green : root.colors.overlay1
                            }

                            ChromeIcon {
                                id: icon
                                x: row.leading + 16 * root.ratio
                                y: Math.round((parent.height - height) / 2)
                                // The design's glyph of 13px, in a box 1.25 times as wide. The
                                // window draws an icon a fifth smaller than a browser does at the
                                // same size, so it asks for one that much larger.
                                width: Math.round(1.25 * 13 * root.ratio)
                                height: width
                                visible: row.entry && (row.record.icon ?? "").length > 0
                                glyph: row.record.icon ?? ""
                                pixelSize: 15.75 * root.ratio
                                color: root.colors[row.record.iconTone ?? "subtext0"] ?? root.colors.subtext0
                                opacity: row.record.removed || row.record.ignored ? 0.45 : 1
                            }

                            // The pane's place in the tab, in the panes lens: in a frame, as
                            // the mark of a pane on a directory's row.
                            Item {
                                id: paneChip
                                x: row.leading + 16 * root.ratio
                                y: Math.round((parent.height - height) / 2)
                                width: visible ? paneNumber.implicitWidth + 8 * root.ratio : 0
                                height: Math.round((root.tinyGrid.cellHeight ?? 14) + 2 * root.ratio)
                                visible: row.record.kind === "pane"

                                NativeRoundedRectangle {
                                    anchors.fill: parent
                                    radius: 3 * root.ratio
                                    color: "transparent"
                                    borderWidth: root.edge
                                    borderColor: root.colors.overlay1
                                    borderAlpha: 1
                                }

                                CellText {
                                    id: paneNumber
                                    x: 4 * root.ratio
                                    width: implicitWidth
                                    height: parent.height
                                    text: String((row.record.panes ?? [])[0] ?? "")
                                    grid: root.tinyGrid
                                    color: root.colors.accent
                                }
                            }

                            // What the row says after its name, from the right: its size and its
                            // share, what git holds of it, the panes in it and its marks.
                            Row {
                                id: notes
                                anchors.right: parent.right
                                anchors.rightMargin: root.gutter
                                height: parent.height
                                spacing: 6 * root.ratio
                                visible: row.entry

                                CellText {
                                    width: implicitWidth
                                    height: parent.height
                                    visible: (row.record.note ?? "").length > 0
                                    text: row.record.note ?? ""
                                    grid: root.tinyGrid
                                    color: row.record.removed ? root.colors.red : row.record.added ? root.colors.green : root.changed
                                }

                                CellText {
                                    width: implicitWidth
                                    height: parent.height
                                    visible: (row.record.marks ?? "").length > 0
                                    text: row.record.marks ?? ""
                                    grid: root.tinyGrid
                                    color: root.colors.accent
                                }

                                Repeater {
                                    model: row.record.kind === "pane" ? [] : (row.record.panes ?? [])

                                    delegate: Item {
                                        id: here

                                        required property var modelData

                                        // Made before the row takes it, as the chips of who touched it are.
                                        y: Math.round(((parent?.height ?? height) - height) / 2)
                                        width: hereText.implicitWidth + 8 * root.ratio
                                        height: Math.round((root.tinyGrid.cellHeight ?? 14) + 2 * root.ratio)

                                        NativeRoundedRectangle {
                                            anchors.fill: parent
                                            radius: 3 * root.ratio
                                            color: "transparent"
                                            borderWidth: root.edge
                                            borderColor: root.colors.overlay1
                                            borderAlpha: 1
                                        }

                                        CellText {
                                            id: hereText
                                            x: 4 * root.ratio
                                            width: implicitWidth
                                            height: parent.height
                                            text: "◂ " + here.modelData
                                            grid: root.tinyGrid
                                            color: root.colors.accent
                                        }
                                    }
                                }

                                CellText {
                                    width: implicitWidth
                                    height: parent.height
                                    visible: (row.record.kind === "change" || row.record.kind === "review") && (row.record.linesAdded > 0 || row.record.linesRemoved > 0)
                                    text: "+" + row.record.linesAdded
                                    grid: root.tinyGrid
                                    color: root.colors.green
                                    bold: true
                                }

                                CellText {
                                    width: implicitWidth
                                    height: parent.height
                                    visible: (row.record.kind === "change" || row.record.kind === "review") && (row.record.linesAdded > 0 || row.record.linesRemoved > 0)
                                    text: "−" + row.record.linesRemoved
                                    grid: root.tinyGrid
                                    color: root.colors.red
                                }

                                // In the review lens: its open blockers, how many of its hunks
                                // were viewed, and a bar.
                                CellText {
                                    objectName: "explorerReviewBlockers"
                                    width: implicitWidth
                                    height: parent.height
                                    visible: row.record.kind === "review" && row.record.blockers > 0
                                    text: row.record.blockers + (row.record.blockers === 1 ? " blocker" : " blockers")
                                    grid: root.tinyGrid
                                    color: root.colors.red
                                }

                                // The flags the runtime's configuration raised on it.
                                Repeater {
                                    model: row.record.kind === "review" && (row.record.flags ?? "").length > 0 ? row.record.flags.split(" ") : []

                                    delegate: Item {
                                        id: flagChip

                                        required property var modelData

                                        objectName: "explorerReviewFlag"
                                        y: Math.round(((parent?.height ?? height) - height) / 2)
                                        width: flagText.implicitWidth + 8 * root.ratio
                                        height: Math.round((root.tinyGrid.cellHeight ?? 14) + 2 * root.ratio)

                                        NativeRoundedRectangle {
                                            anchors.fill: parent
                                            radius: 3 * root.ratio
                                            color: "transparent"
                                            borderWidth: root.edge
                                            borderColor: root.colors.yellow
                                            borderAlpha: 1
                                        }

                                        CellText {
                                            id: flagText
                                            x: 4 * root.ratio
                                            width: implicitWidth
                                            height: parent.height
                                            text: flagChip.modelData.replace(/_/g, " ")
                                            grid: root.tinyGrid
                                            color: root.colors.yellow
                                        }
                                    }
                                }

                                CellText {
                                    objectName: "explorerReviewViewed"
                                    width: implicitWidth
                                    height: parent.height
                                    visible: row.record.kind === "review" && row.record.hunks > 0
                                    text: row.record.viewed + " of " + row.record.hunks + " viewed"
                                    grid: root.tinyGrid
                                    color: row.record.viewed >= row.record.hunks ? root.colors.green : root.colors.subtext0
                                }

                                Item {
                                    width: Math.round(28 * root.ratio)
                                    height: parent.height
                                    visible: row.record.kind === "review" && row.record.hunks > 0

                                    Rectangle {
                                        y: Math.round((parent.height - height) / 2)
                                        width: parent.width
                                        height: Math.max(2, Math.round(3 * root.ratio))
                                        radius: height / 2
                                        color: root.colors.surface1

                                        Rectangle {
                                            width: parent.width * Math.min(1, row.record.viewed / Math.max(1, row.record.hunks))
                                            height: parent.height
                                            radius: parent.radius
                                            color: root.colors.green
                                        }
                                    }
                                }

                                // An editor of its machine has it in a buffer: a ring, and a
                                // dot of the color of a change while that buffer has changes
                                // that were not written.
                                CellText {
                                    objectName: "explorerEditorMark"
                                    width: implicitWidth
                                    height: parent.height
                                    visible: (row.record.editor ?? "").length > 0
                                    text: row.record.editor === "unsaved" ? "●" : "○"
                                    grid: root.tinyGrid
                                    color: row.record.editor === "unsaved" ? root.changed : root.colors.overlay1
                                }

                                // In the lens of touches: how the file was touched last.
                                CellText {
                                    width: implicitWidth
                                    height: parent.height
                                    visible: (row.record.verb ?? "").length > 0
                                    text: row.record.verb ?? ""
                                    grid: root.smallGrid
                                    color: root.colors.subtext0
                                }

                                // Who touched it, the last one first.
                                Repeater {
                                    model: row.record.actors ?? []

                                    delegate: ActorChip {
                                        required property var modelData

                                        y: Math.round(((parent?.height ?? height) - height) / 2)
                                        actor: modelData
                                    }
                                }

                                // And how long ago, at the right of a column any of them fits.
                                Item {
                                    width: Math.round(33.6 * root.ratio)
                                    height: parent.height
                                    visible: (row.record.ago ?? "").length > 0

                                    CellText {
                                        x: parent.width - width
                                        width: implicitWidth
                                        height: parent.height
                                        text: row.record.ago ?? ""
                                        grid: root.agoGrid
                                        color: root.colors.overlay1
                                    }
                                }

                                // What git says: the index's column, then the working tree's, as
                                // `git status -s`; of a directory, how many paths changed below it.
                                Item {
                                    width: Math.max(Math.round(2.4 * (root.smallGrid.cellWidth ?? 8)), below.visible ? below.implicitWidth : 0)
                                    height: parent.height
                                    // A pane, a worktree and a file of the review are no paths git says something of here.
                                    visible: row.record.kind !== "pane" && row.record.kind !== "worktree" && row.record.kind !== "review"

                                    CellText {
                                        id: below
                                        x: parent.width - width
                                        width: implicitWidth
                                        height: parent.height
                                        visible: row.record.below > 0
                                        text: "●" + row.record.below
                                        grid: root.tinyGrid
                                        color: root.changed
                                        bold: true
                                    }

                                    CellText {
                                        width: implicitWidth
                                        height: parent.height
                                        visible: !below.visible
                                        text: row.record.staged ?? ""
                                        grid: root.smallGrid
                                        color: row.record.staged === "?" ? root.colors.blue : root.colors.green
                                        bold: true
                                    }

                                    CellText {
                                        x: Math.round(1.2 * (root.smallGrid.cellWidth ?? 8))
                                        width: implicitWidth
                                        height: parent.height
                                        visible: !below.visible
                                        text: row.record.unstaged ?? ""
                                        grid: root.smallGrid
                                        color: row.record.unstaged === "?" ? root.colors.blue : row.record.unstaged === "!" ? root.colors.red : root.changed
                                        bold: true
                                    }
                                }

                                // Its share of the largest beside it, and its size.
                                Item {
                                    width: 82 * root.ratio
                                    height: parent.height
                                    // A file a pane touched says its size too, as in its directory.
                                    readonly property bool touched: (row.record.ago ?? "").length > 0
                                    // A change keeps the column, so what git says of it stands
                                    // where it does in the tree; git gives no size to say in it.
                                    visible: row.record.kind === "entry" || row.record.kind === "added" || row.record.kind === "change" || row.record.kind === "match" || touched

                                    Rectangle {
                                        id: track
                                        // Beside the size, which is four letters wide at most.
                                        x: Math.round(parent.width - (4 * 7.2 + 6 + 32) * root.ratio)
                                        y: Math.round((parent.height - height) / 2)
                                        width: 32 * root.ratio
                                        height: 4 * root.ratio
                                        radius: height / 2
                                        color: root.colors.surface0
                                        // A file that arrives from another machine fills it as it does.
                                        visible: row.record.kind === "entry" || parent.touched || (row.record.arriving ?? false)

                                        Rectangle {
                                            width: Math.round(parent.width * Math.min(1, row.record.share ?? 0))
                                            height: parent.height
                                            radius: parent.radius
                                            color: (row.record.arriving ?? false) ? root.colors.blue : Qt.alpha(root.colors.peach, 0.7)
                                        }
                                    }

                                    CellText {
                                        x: parent.width - width
                                        width: implicitWidth
                                        height: parent.height
                                        visible: row.record.kind !== "change"
                                        text: row.record.measured ? (row.record.size ?? "") + (row.record.partial ? "+" : "") : "…"
                                        grid: root.smallGrid
                                        color: (row.record.arriving ?? false) ? root.colors.blue : row.record.measured ? root.colors.subtext0 : root.colors.overlay1
                                    }
                                }
                            }

                            // The name: in a flat list, the path that leads to it first.
                            Row {
                                id: label
                                x: row.record.kind === "pane" ? paneChip.x + paneChip.width + (root.grid.cellWidth ?? 8) : row.entry ? row.leading + 38 * root.ratio : row.leading + 16 * root.ratio
                                width: Math.max(0, (row.entry ? notes.x - 8 * root.ratio : parent.width - root.gutter) - x)
                                height: parent.height
                                clip: true
                                visible: !row.record.editing && !row.said

                                CellText {
                                    id: lead
                                    width: implicitWidth
                                    height: parent.height
                                    visible: (row.record.lead ?? "").length > 0
                                    text: root.blanked(row.record.lead ?? "", row.hit, 0)
                                    grid: root.grid
                                    // A path a filter found is read whole, as the design sets it.
                                    color: row.hit.length > 0 ? row.nameColor : root.colors.overlay1
                                }

                                CellText {
                                    width: implicitWidth
                                    height: parent.height
                                    text: root.cut(root.blanked(row.record.name ?? "", row.hit, (row.record.lead ?? "").length) + (row.record.directory && row.entry && row.record.kind !== "pane" && !(row.record.name ?? "").endsWith("/") ? "/" : ""), label.width - (lead.visible ? lead.width : 0), grid)
                                    grid: row.record.kind === "diff" ? root.smallGrid : root.grid
                                    color: row.record.kind === "diff" ? root.toneColor(row.record.tone) : row.nameColor
                                }
                            }

                            // The letters a filter found in the path, lit where they stand.
                            CellText {
                                x: label.x
                                width: label.width
                                height: parent.height
                                visible: label.visible && row.hit.length > 0
                                text: root.shownHits(row.hit, label.width, root.grid)
                                grid: root.grid
                                color: root.changed
                                bold: true
                                clip: true
                            }

                            // The heading of a group of the list, in capitals at the list's edge.
                            Heading {
                                x: root.gutter
                                // Eight of the design's pixels above its line and two below.
                                y: Math.round(8 * root.ratio)
                                height: Math.round(15.75 * root.ratio)
                                visible: row.record.kind === "header"
                                text: row.record.kind === "header" ? (row.record.name ?? "").toUpperCase() : ""
                                pixelSize: 10.5 * root.ratio
                                tracking: 0.07
                            }

                            // What the list says that is no entry: what it leaves out, or that
                            // it is being read.
                            ChromeText {
                                x: row.record.depth > 0 ? row.leading + 16 * root.ratio : root.gutter
                                width: Math.max(0, parent.width - x - root.gutter)
                                height: parent.height
                                visible: row.record.kind === "note"
                                text: row.record.kind === "note" ? (row.record.name ?? "") : ""
                                pixelSize: 11 * root.ratio
                                // The review's evidence is green when it passed and red when not.
                                color: (row.record.tone ?? "context") === "context" ? root.colors.overlay1 : root.toneColor(row.record.tone)
                            }

                            // A removed row's name is struck through.
                            Rectangle {
                                x: label.x
                                y: Math.round(parent.height / 2)
                                width: Math.min(label.width, label.implicitWidth)
                                height: root.edge
                                visible: row.record.removed && !row.record.editing
                                color: root.colors.red
                            }
                        }
                    }

                    // What the listing leaves out, or that it is still being read.
                    ChromeText {
                        x: root.gutter
                        y: 8 * root.ratio
                        width: parent.width - 2 * root.gutter
                        height: root.rowHeight
                        visible: pane.modelData.rows === 0
                        text: pane.modelData.loading ? "Reading…" : "Nothing listed here"
                        pixelSize: root.labelSize
                        color: root.colors.subtext0
                    }

                    // The window's root would take the rows dragged.
                    Rectangle {
                        anchors.fill: parent
                        visible: root.dragging && root.dropWindow === pane.index && root.dropRow < 0
                        color: "transparent"
                        border.width: root.edge
                        border.color: root.colors.accent
                    }

                    MouseArea {
                        anchors.fill: parent
                        acceptedButtons: Qt.LeftButton | Qt.RightButton
                        hoverEnabled: true
                        onExited: {
                            if (root.hoverWindow === pane.index)
                                root.hoverRow = -1;
                        }
                        // The row the button went down on and where, to tell a click from a drag;
                        // and whether choosing it waits for the button to come up, as it does on
                        // a row of the selection, which a drag takes whole.
                        property int pressedRow: -1
                        property point pressedAt: Qt.point(0, 0)
                        property bool waiting: false
                        // The rows it held left the window: when the button comes up they are
                        // let go, if the system does not have them yet.
                        property bool gone: false

                        function rowOf(mouse) {
                            return pane.modelData.top + pane.rowAt(mouse.y);
                        }

                        onPressed: mouse => {
                            const at = rowOf(mouse);
                            const extend = (mouse.modifiers & Qt.ShiftModifier) !== 0;
                            const pick = (mouse.modifiers & (Qt.ControlModifier | Qt.MetaModifier)) !== 0;

                            if (root.typing)
                                root.endTyping();
                            else if (root.mode === "menu")
                                root.controller.cancel();
                            if (mouse.button === Qt.RightButton) {
                                const place = mapToItem(root, mouse.x, mouse.y);

                                root.controller.openMenu(pane.index, at < pane.modelData.rows ? at : -1, Qt.point(place.x, place.y));
                                root.claim();
                                return;
                            }

                            pressedRow = at;
                            pressedAt = Qt.point(mouse.x, mouse.y);
                            waiting = !extend && !pick && root.controller.isChosen(pane.index, at);
                            if (!waiting)
                                root.controller.select(pane.index, at, extend, pick);
                            root.claim();
                        }
                        onPositionChanged: mouse => {
                            root.hoverWindow = pane.index;
                            root.hoverRow = pane.rowAt(mouse.y);
                            if ((mouse.buttons & Qt.LeftButton) === 0 || pressedRow < 0)
                                return;

                            const place = mapToItem(root, mouse.x, mouse.y);

                            if (!root.dragging) {
                                if (Math.abs(mouse.x - pressedAt.x) + Math.abs(mouse.y - pressedAt.y) < 6 * root.ratio)
                                    return;

                                root.dragCount = root.controller.grab(pane.index, pressedRow);
                                if (root.dragCount === 0) {
                                    pressedRow = -1;
                                    return;
                                }

                                root.dragging = true;
                            }

                            const scene = mapToItem(null, mouse.x, mouse.y);

                            if (scene.x < 0 || scene.y < 0 || scene.x >= root.Window.width || scene.y >= root.Window.height) {
                                waiting = false;
                                pressedRow = -1;
                                gone = true;
                                root.leaveWindow();
                                return;
                            }

                            root.dragTo(place.x, place.y, (mouse.modifiers & Qt.AltModifier) !== 0, (mouse.modifiers & Qt.ShiftModifier) !== 0);
                        }
                        onReleased: mouse => {
                            if (root.dragging)
                                root.endDrag(true);
                            else if (gone)
                                root.controller.release();
                            else if (waiting && mouse.button === Qt.LeftButton)
                                root.controller.select(pane.index, pressedRow, false, false);
                            waiting = false;
                            gone = false;
                            pressedRow = -1;
                        }
                        onCanceled: {
                            if (root.dragging)
                                root.endDrag(false);
                            else if (gone)
                                root.controller.release();
                            waiting = false;
                            gone = false;
                            pressedRow = -1;
                        }
                        onDoubleClicked: mouse => {
                            // It is no second click on the row: Enter is what it asks for.
                            waiting = false;
                            if (mouse.button === Qt.LeftButton)
                                root.controller.activate(pane.index, rowOf(mouse));
                        }
                        onWheel: wheel => {
                            root.controller.scroll(pane.index, wheel.angleDelta.y > 0 ? -3 : 3);
                            wheel.accepted = true;
                        }
                    }

                    // Where the rows shown stand in the listing: a track the rows leave free, as
                    // wide as the design's, and in it the part that shows.
                    Rectangle {
                        id: scrollbar
                        // By how tall the rows are, not by how many: they are not all as tall.
                        readonly property real extent: pane.modelData.extent ?? 0
                        readonly property real share: extent > 0 ? Math.min(1, (pane.modelData.room ?? 0) / extent) : 1

                        x: parent.width - width
                        width: root.scrollTrack
                        height: parent.height
                        color: root.colors.panel_bg
                        visible: share < 1

                        Rectangle {
                            x: Math.round((parent.width - width) / 2)
                            y: 4 * root.ratio + (scrollbar.extent > 0 ? (parent.height - 8 * root.ratio) * (pane.modelData.above ?? 0) / scrollbar.extent : 0)
                            width: Math.round(6.4 * root.ratio)
                            height: Math.max(16 * root.ratio, (parent.height - 8 * root.ratio) * scrollbar.share)
                            radius: width / 2
                            color: Qt.alpha(root.colors.text, 0.3)
                        }
                    }
                }

                // The status line, as Neovim's.
                Rectangle {
                    id: status
                    y: parent.height - height
                    width: parent.width
                    height: root.statusHeight
                    color: pane.current ? root.colors.surface0 : root.colors.surface_dim

                    Rectangle {
                        width: parent.width
                        height: root.hairline
                        color: root.colors.surface1
                    }

                    Rectangle {
                        id: modeChip
                        width: modeText.implicitWidth + 18 * root.ratio
                        height: parent.height
                        color: pane.current ? root.modeColor(pane.modelData.modeKind) : root.colors.surface0

                        CellText {
                            id: modeText
                            x: 9 * root.ratio
                            width: implicitWidth
                            height: parent.height
                            text: pane.modelData.mode
                            grid: root.smallGrid
                            color: pane.current ? root.colors.panel_bg : root.colors.subtext0
                            bold: pane.current
                        }
                    }

                    Row {
                        id: statusEnd
                        anchors.right: parent.right
                        anchors.rightMargin: root.gutter
                        height: parent.height
                        spacing: 10 * root.ratio

                        CellText {
                            width: implicitWidth
                            height: parent.height
                            visible: (pane.modelData.flags ?? "").length > 0
                            text: pane.modelData.flags ?? ""
                            grid: root.smallGrid
                            color: root.colors.accent
                        }

                        // The filter, and how many paths below the root it found.
                        CellText {
                            width: implicitWidth
                            height: parent.height
                            visible: (pane.modelData.filter ?? "").length > 0
                            text: pane.modelData.filter ?? ""
                            grid: root.smallGrid
                            color: root.colors.accent
                        }

                        CellText {
                            width: implicitWidth
                            height: parent.height
                            text: pane.modelData.total ?? ""
                            grid: root.smallGrid
                            color: root.colors.peach
                        }

                        CellText {
                            width: implicitWidth
                            height: parent.height
                            visible: (pane.modelData.keys ?? "").length > 0
                            text: pane.modelData.keys ?? ""
                            grid: root.smallGrid
                            color: root.colors.accent
                        }

                        // The files on their way to or from the window's machine.
                        CellText {
                            objectName: "explorerCarried"
                            width: implicitWidth
                            height: parent.height
                            visible: (pane.modelData.carried ?? 0) > 0
                            text: (pane.modelData.carried ?? 0) + " in transit"
                            grid: root.smallGrid
                            color: root.colors.accent
                        }

                        CellText {
                            width: implicitWidth
                            height: parent.height
                            visible: pane.modelData.chosen > 0
                            text: pane.modelData.chosen + " sel"
                            grid: root.smallGrid
                            color: root.colors.subtext0
                        }

                        CellText {
                            width: implicitWidth
                            height: parent.height
                            text: pane.modelData.position + "/" + pane.modelData.count
                            grid: root.smallGrid
                            color: root.colors.subtext0
                        }
                    }

                    Row {
                        id: statusStart
                        x: modeChip.width + 10 * root.ratio
                        width: Math.max(0, statusEnd.x - x - 10 * root.ratio)
                        height: parent.height
                        spacing: 10 * root.ratio
                        clip: true

                        CellText {
                            id: following
                            width: implicitWidth
                            height: parent.height
                            text: pane.modelData.following ?? ""
                            grid: root.smallGrid
                            // `[stale]`, of a machine that is not connected, in the color its dot has.
                            color: pane.modelData.away ? root.colors.red : pane.modelData.follows ? root.colors.green : root.colors.subtext0

                            // A click follows the focused pane, or stops following it, as `F` does.
                            ActionPointer {
                                anchors.fill: parent
                                identity: "follow:" + pane.index
                                onActivated: root.controller.toggleFollow(pane.index)
                            }
                        }

                        // The root, with `box:` before it in a window on another machine, as one
                        // word.
                        Row {
                            height: parent.height

                            CellText {
                                id: rootMachine
                                width: visible ? implicitWidth : 0
                                height: parent.height
                                visible: (pane.modelData.rootMachine ?? "").length > 0
                                text: pane.modelData.rootMachine ?? ""
                                grid: root.smallGrid
                                color: root.colors.blue
                            }

                            CellText {
                                width: implicitWidth
                                height: parent.height
                                text: root.tail(pane.modelData.root ?? "", statusStart.width - following.width - rootMachine.width - unwritten.width - statusStart.spacing, root.smallGrid)
                                grid: root.smallGrid
                                color: root.colors.text
                            }

                            // Changes typed here and not written yet.
                            CellText {
                                id: unwritten
                                width: visible ? implicitWidth : 0
                                height: parent.height
                                visible: pane.modelData.pending ?? false
                                text: " [+]"
                                grid: root.smallGrid
                                color: root.colors.accent
                            }
                        }
                    }
                }
            }
        }

        // The preview of the selected row.
        Rectangle {
            id: previewPane
            x: body.width - width
            width: root.previewWidth
            height: parent.height
            visible: width > 0
            color: root.colors.panel_bg
            clip: true

            Rectangle {
                width: root.edge
                height: parent.height
                color: root.colors.surface1
            }

            // What does not fit is reached with the wheel; another selection starts at its top.
            Flickable {
                id: previewBody
                objectName: "explorerPreview"
                readonly property string shownPath: root.preview.path ?? ""

                anchors.fill: parent
                contentWidth: width
                contentHeight: previewColumn.height + 20 * root.ratio
                boundsBehavior: Flickable.StopAtBounds
                interactive: contentHeight > height
                clip: true
                onShownPathChanged: contentY = 0
                onContentHeightChanged: contentY = Math.max(0, Math.min(contentY, contentHeight - height))

                Column {
                    id: previewColumn
                    x: 12 * root.ratio
                    y: 10 * root.ratio
                    width: previewBody.width - 24 * root.ratio
                    spacing: 10 * root.ratio
                    visible: root.preview.shown ?? false

                    Item {
                        width: parent.width
                        height: Math.round((root.grid.cellHeight ?? 16) + 4 * root.ratio)

                        ChromeIcon {
                            id: previewIcon
                            y: Math.round((parent.height - height) / 2)
                            width: (root.preview.icon ?? "").length > 0 ? Math.round((root.grid.cellHeight ?? 16) * 1.05) : 0
                            height: Math.round((root.grid.cellHeight ?? 16) * 1.05)
                            visible: width > 0
                            glyph: root.preview.icon ?? ""
                            pixelSize: width
                            color: root.colors[root.preview.iconTone ?? "subtext0"] ?? root.colors.subtext0
                        }

                        CellText {
                            x: previewIcon.visible ? previewIcon.width + 6 * root.ratio : 0
                            width: parent.width - x
                            height: parent.height
                            text: (root.preview.name ?? "") + (root.preview.directory ? "/" : "")
                            grid: root.titleGrid
                            color: root.colors.text
                            // The design's weight is between the two the terminal's font has here;
                            // the heavier is the nearer.
                            bold: true
                            clip: true
                        }
                    }

                    CellText {
                        width: parent.width
                        height: Math.round(root.tinyGrid.cellHeight ?? 14)
                        text: root.tail(root.preview.path ?? "", width, root.tinyGrid)
                        grid: root.tinyGrid
                        color: root.colors.overlay1
                        clip: true
                    }

                    // What is known of it, a line's height apart from what is above and below.
                    Column {
                        width: parent.width
                        topPadding: root.labelSize + 1.6 * root.ratio
                        bottomPadding: root.labelSize
                        spacing: 2 * root.ratio

                        Repeater {
                            model: root.preview.facts ?? []

                            delegate: Item {
                                id: fact

                                required property var modelData
                                readonly property real labelWidth: 87 * root.ratio
                                readonly property real line: Math.round(17.6 * root.ratio)
                                readonly property bool detailed: (modelData.detail ?? "").length > 0 && modelData.label === "Last commit"
                                // The subject of a commit takes a second line when it is long.
                                readonly property var subject: detailed ? root.folded(modelData.detail ?? "", width - labelWidth, root.smallGrid) : ["", ""]

                                // The lines of the subject are set as close as a browser sets the
                                // lines of one text, which is closer than two facts are.
                                readonly property real subjectLine: Math.round(15.2 * root.ratio)
                                readonly property real subjectTop: line - Math.round(0.8 * root.ratio)

                                width: parent.width
                                height: detailed ? subjectTop + (subject[1].length > 0 ? 2 : 1) * subjectLine + Math.round(3.2 * root.ratio) : line

                                ChromeText {
                                    width: fact.labelWidth
                                    height: fact.line
                                    text: fact.modelData.label
                                    pixelSize: root.labelSize
                                    color: root.colors.subtext0
                                }

                                Row {
                                    x: fact.labelWidth
                                    width: parent.width - x
                                    height: fact.line
                                    spacing: 6 * root.ratio
                                    clip: true

                                    CellText {
                                        width: implicitWidth
                                        height: parent.height
                                        text: fact.modelData.value ?? ""
                                        grid: root.smallGrid
                                        color: root.colors.text
                                    }

                                    CellText {
                                        width: implicitWidth
                                        height: parent.height
                                        visible: !fact.detailed && (fact.modelData.detail ?? "").length > 0
                                        text: fact.modelData.detail ?? ""
                                        grid: root.smallGrid
                                        color: root.colors.overlay1
                                    }

                                    CellText {
                                        width: implicitWidth
                                        height: parent.height
                                        visible: fact.modelData.added > 0 || fact.modelData.removed > 0
                                        text: "+" + fact.modelData.added
                                        grid: root.smallGrid
                                        color: root.colors.green
                                        bold: true
                                    }

                                    CellText {
                                        width: implicitWidth
                                        height: parent.height
                                        visible: fact.modelData.added > 0 || fact.modelData.removed > 0
                                        text: "−" + fact.modelData.removed
                                        grid: root.smallGrid
                                        color: root.colors.red
                                    }
                                }

                                CellText {
                                    x: fact.labelWidth
                                    y: fact.subjectTop
                                    width: parent.width - x
                                    height: fact.subjectLine
                                    visible: fact.detailed
                                    text: fact.subject[0]
                                    grid: root.smallGrid
                                    color: root.colors.overlay1
                                    clip: true
                                }

                                CellText {
                                    x: fact.labelWidth
                                    y: fact.subjectTop + fact.subjectLine
                                    width: parent.width - x
                                    height: fact.subjectLine
                                    visible: fact.detailed && fact.subject[1].length > 0
                                    text: fact.subject[1]
                                    grid: root.smallGrid
                                    color: root.colors.overlay1
                                    clip: true
                                }
                            }
                        }
                    }

                    // Who touched it lately.
                    Column {
                        width: parent.width
                        spacing: 4 * root.ratio
                        visible: (root.preview.activity ?? []).length > 0

                        Heading {
                            height: root.typography.smallRow
                            text: "ACTIVITY"
                        }

                        // A line for each, as tall as its chip and as far from the heading and from
                        // what follows as a browser sets them.
                        Column {
                            width: parent.width
                            topPadding: Math.round(0.5 * root.ratio)
                            bottomPadding: Math.round(0.5 * root.ratio)
                            spacing: 4 * root.ratio

                            Repeater {
                                model: root.preview.activity ?? []

                                delegate: Row {
                                    id: touch

                                    required property var modelData

                                    height: Math.round(17.25 * root.ratio)
                                    spacing: 6 * root.ratio

                                    ActorChip {
                                        anchors.verticalCenter: parent.verticalCenter
                                        actor: (touch.modelData.actors ?? [])[0] ?? ({})
                                        cell: false
                                    }

                                    ChromeText {
                                        width: implicitWidth
                                        height: parent.height
                                        text: touch.modelData.who ?? ""
                                        pixelSize: root.labelSize
                                        color: root.colors.text
                                    }

                                    ChromeText {
                                        width: implicitWidth
                                        height: parent.height
                                        text: touch.modelData.verb ?? ""
                                        pixelSize: 11 * root.ratio
                                        color: root.colors.subtext0
                                    }

                                    Item {
                                        width: Math.round(33.6 * root.ratio)
                                        height: parent.height

                                        ChromeText {
                                            x: parent.width - width
                                            width: implicitWidth
                                            height: parent.height
                                            text: touch.modelData.ago ?? ""
                                            pixelSize: 10.5 * root.ratio
                                            color: root.colors.overlay1
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // The panes whose shell is in it.
                    Column {
                        width: parent.width
                        spacing: 4 * root.ratio
                        visible: (root.preview.panes ?? []).length > 0

                        Heading {
                            height: root.typography.smallRow
                            text: "PANES HERE"
                        }

                        Repeater {
                            model: root.preview.panes ?? []

                            delegate: CellText {
                                required property var modelData

                                width: implicitWidth
                                height: Math.round(root.smallGrid.cellHeight ?? 16)
                                text: "◂ pane " + modelData
                                grid: root.smallGrid
                                color: root.colors.accent
                            }
                        }
                    }

                    // The heaviest of what a directory holds, each with its part of the whole.
                    Column {
                        width: parent.width
                        spacing: 4 * root.ratio
                        visible: (root.preview.heavy ?? []).length > 0

                        Heading {
                            height: root.typography.smallRow
                            text: "HEAVIEST"
                        }

                        Column {
                            width: parent.width
                            spacing: 3 * root.ratio

                            Repeater {
                                model: root.preview.heavy ?? []

                                delegate: Item {
                                    id: heavy

                                    required property var modelData

                                    width: parent.width
                                    height: Math.round(16.5 * root.ratio)

                                    CellText {
                                        id: heavyName
                                        width: Math.min(implicitWidth, heavyTrack.x - 8 * root.ratio - (heavyTag.visible ? heavyTag.width + 6 * root.ratio : 0))
                                        height: parent.height
                                        text: heavy.modelData.name ?? ""
                                        grid: root.smallGrid
                                        color: root.colors.text
                                        clip: true
                                    }

                                    // Why the window does not list it unless asked: hidden, or ignored.
                                    ChromeText {
                                        id: heavyTag
                                        x: heavyName.x + heavyName.width + 6 * root.ratio
                                        width: implicitWidth
                                        height: parent.height
                                        visible: (heavy.modelData.tag ?? "").length > 0
                                        text: heavy.modelData.tag ?? ""
                                        pixelSize: root.headingSize
                                        color: root.colors.overlay1
                                    }

                                    // As the bar of a row, before a column the size ends.
                                    Rectangle {
                                        id: heavyTrack
                                        x: Math.round(parent.width - (40 + 8 + 32) * root.ratio)
                                        y: Math.round((parent.height - height) / 2)
                                        width: 32 * root.ratio
                                        height: 4 * root.ratio
                                        radius: height / 2
                                        color: root.colors.surface0

                                        Rectangle {
                                            width: Math.round(parent.width * Math.min(1, heavy.modelData.share ?? 0))
                                            height: parent.height
                                            radius: parent.radius
                                            color: Qt.alpha(root.colors.peach, 0.7)
                                        }
                                    }

                                    CellText {
                                        x: parent.width - width
                                        width: implicitWidth
                                        height: parent.height
                                        text: heavy.modelData.size ?? ""
                                        grid: root.smallGrid
                                        color: root.colors.subtext0
                                    }
                                }
                            }
                        }
                    }

                    // What is worth knowing of a row that is a pane, or no file yet: on two lines.
                    Column {
                        id: previewNote
                        readonly property var lines: root.folded(root.preview.note ?? "", width, root.tinyGrid)

                        width: parent.width
                        visible: (root.preview.note ?? "").length > 0

                        Repeater {
                            model: previewNote.lines

                            delegate: CellText {
                                required property string modelData

                                width: previewNote.width
                                height: Math.round((root.tinyGrid.cellHeight ?? 14) * 1.25)
                                visible: modelData.length > 0
                                text: modelData
                                grid: root.tinyGrid
                                color: root.colors.overlay1
                            }
                        }
                    }

                    // Its diff, or the head of its text, under what says which it is.
                    Column {
                        id: snippetGroup
                        width: parent.width
                        spacing: 4 * root.ratio
                        visible: (root.preview.title ?? "").length > 0 || snippet.total > 0

                        Heading {
                            height: root.typography.smallRow
                            visible: (root.preview.title ?? "").length > 0
                            text: root.preview.title ?? ""
                        }

                        Rectangle {
                            id: snippet
                            readonly property real line: Math.round((root.tinyGrid.cellHeight ?? 14) * 1.25)
                            readonly property int total: (root.preview.lines ?? []).length
                            // It is as tall as all its lines, and the ones drawn are those the
                            // preview's room shows of them: `first` and the `shown` after it.
                            readonly property real above: previewBody.contentY - (previewColumn.y + snippetGroup.y + y + 8 * root.ratio)
                            readonly property int first: Math.max(0, Math.min(total, Math.floor(above / line)))
                            readonly property int shown: Math.max(0, Math.min(total - first, Math.ceil(previewBody.height / line) + 1))

                            width: parent.width
                            height: total * line + 16 * root.ratio
                            visible: total > 0
                            radius: 4 * root.ratio
                            color: root.colors.surface_dim
                            border.width: root.edge
                            border.color: root.colors.surface1
                            clip: true

                            Repeater {
                                model: snippet.shown

                                delegate: CellText {
                                    required property int index
                                    readonly property int place: snippet.first + index
                                    readonly property var entry: (root.preview.lines ?? [])[place] ?? ({})

                                    x: 8 * root.ratio
                                    y: 8 * root.ratio + place * snippet.line
                                    width: snippet.width - 16 * root.ratio
                                    height: snippet.line
                                    text: entry.text ?? ""
                                    grid: root.tinyGrid
                                    color: root.toneColor(entry.tone ?? "context")
                                    clip: true
                                }
                            }
                        }
                    }
                }
            }

            // How much of the preview shows, when not all of it does: the list's thumb.
            Rectangle {
                readonly property real share: previewBody.contentHeight > 0 ? Math.min(1, previewBody.height / previewBody.contentHeight) : 1

                x: parent.width - width - Math.round(3.2 * root.ratio)
                y: 4 * root.ratio + (previewBody.height - 8 * root.ratio) * (previewBody.contentHeight > 0 ? previewBody.contentY / previewBody.contentHeight : 0)
                width: Math.round(6.4 * root.ratio)
                height: Math.max(16 * root.ratio, (previewBody.height - 8 * root.ratio) * share)
                radius: width / 2
                visible: share < 1
                color: Qt.alpha(root.colors.text, 0.3)
            }
        }
    }

    // What the explorer says, or the field of the mode.
    Item {
        id: command
        y: body.y + body.height
        width: root.width
        height: root.commandHeight

        CellText {
            id: prompt
            x: root.gutter
            width: implicitWidth
            height: parent.height
            visible: root.mode === "search" || root.mode === "command"
            text: root.mode === "search" ? "/" : ":"
            grid: root.grid
            color: root.colors.accent
        }

        FormTextField {
            id: commandField
            objectName: "explorerCommand"
            x: prompt.x + prompt.width + 1 * root.ratio
            y: Math.round((parent.height - height) / 2)
            width: parent.width - x - root.gutter - (said.visible ? said.width + root.gutter : 0)
            height: Math.max(root.grid.cellHeight ?? 0, 18 * root.ratio)
            visible: prompt.visible
            colors: root.colors
            typography: root.typography
            ratio: root.ratio
            formControl: false
            maximumBytes: 4096
            Accessible.name: root.mode === "search" ? "Filter" : "Command"
            onTextEdited: {
                if (root.mode === "search")
                    root.controller.typed(text);
            }
            Keys.onPressed: event => {
                if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
                    root.controller.submit(text);
                    event.accepted = true;
                } else if (event.key === Qt.Key_Escape) {
                    root.controller.cancel();
                    event.accepted = true;
                } else if (root.mode === "search" && root.stepOf(event) !== 0) {
                    root.controller.step(root.stepOf(event));
                    event.accepted = true;
                } else if (event.key === Qt.Key_Tab && root.mode === "command") {
                    // The path a command goes to is completed; what it completes arrives in `line`.
                    root.controller.complete(text);
                    event.accepted = true;
                }
            }
        }

        // What the explorer says while a line is typed: the names `<Tab>` found.
        CellText {
            id: said
            x: parent.width - width - root.gutter
            width: Math.min(implicitWidth, parent.width * 0.6)
            height: parent.height
            visible: prompt.visible && (root.line.said ?? "").length > 0
            text: root.line.said ?? ""
            grid: root.smallGrid
            color: root.line.tone === "error" ? root.colors.red : root.colors.overlay1
            clip: true
        }

        CellText {
            x: root.gutter
            width: parent.width - 2 * root.gutter
            height: parent.height
            visible: !prompt.visible
            text: root.line.message ?? ""
            grid: root.grid
            color: root.line.tone === "error" ? root.colors.red : root.line.tone === "ask" ? root.colors.accent : root.colors.subtext0
            clip: true
        }
    }

    // The keys that apply now.
    Item {
        id: hints
        y: root.height - height - root.edge
        width: root.width
        height: Math.max(root.hintsHeight, flow.implicitHeight + 20 * root.ratio)

        Rectangle {
            width: parent.width
            height: root.hairline
            color: root.colors.surface1
        }

        Flow {
            id: flow
            // A hint stands 12 from the next of its line and its line 4 from the next: each is
            // given 8 less than its height, which it draws past by 4 above and below.
            readonly property real tuck: 8 * root.ratio

            x: root.gutter
            y: 6 * root.ratio + tuck / 2
            width: parent.width - 2 * root.gutter
            spacing: 12 * root.ratio

            Repeater {
                model: root.controller.hints

                delegate: Item {
                    id: hint

                    required property var modelData
                    readonly property real line: Math.round(Math.max(root.typography.smallRow, (root.tinyGrid.cellHeight ?? 14) + 6 * root.ratio))

                    width: cap.width + 5 * root.ratio + word.implicitWidth
                    height: line - flow.tuck
                    opacity: modelData.enabled ? 1 : 0.35

                    // The cap's lower edge, a line thicker than the others, as a key's.
                    NativeRoundedRectangle {
                        x: cap.x
                        y: cap.y + 1 * root.ratio
                        width: cap.width
                        height: cap.height
                        radius: cap.radius
                        color: root.colors.surface1
                    }

                    NativeRoundedRectangle {
                        id: cap
                        y: Math.round((parent.height - height) / 2)
                        width: Math.max(Math.round(1.5 * (root.tinyGrid.cellHeight ?? 14)), capText.implicitWidth + 8 * root.ratio)
                        height: Math.round((root.tinyGrid.cellHeight ?? 14) + 4 * root.ratio)
                        radius: 4 * root.ratio
                        color: root.colors.surface_dim
                        borderWidth: root.edge
                        borderColor: root.colors.surface1
                        borderAlpha: 1

                        CellText {
                            id: capText
                            x: Math.round((parent.width - width) / 2)
                            width: implicitWidth
                            height: parent.height
                            text: hint.modelData.keys
                            grid: root.tinyGrid
                            color: root.colors.text
                        }
                    }

                    ChromeText {
                        id: word
                        x: cap.width + 5 * root.ratio
                        y: -flow.tuck / 2
                        width: implicitWidth
                        height: hint.line
                        text: hint.modelData.label
                        pixelSize: root.labelSize
                        color: root.colors.subtext0
                        elide: Text.ElideNone
                    }

                    ActionPointer {
                        y: -flow.tuck / 2
                        width: parent.width
                        height: hint.line
                        enabled: hint.modelData.enabled
                        identity: "hint:" + hint.modelData.keys
                        onActivated: root.controller.type(hint.modelData.keys === ":w" ? ":" : hint.modelData.keys)
                    }
                }
            }
        }
    }

    // The box the name is typed in.
    NativeRoundedRectangle {
        x: nameField.boxX
        y: nameField.y - root.edge
        z: 5
        width: nameField.boxWidth
        height: nameField.height + 2 * root.edge
        visible: nameField.visible
        radius: 3 * root.ratio
        color: root.colors.panel_bg
        borderWidth: root.edge
        borderColor: root.colors.teal
        borderAlpha: 1
    }

    // The name of a row while it is typed: a rename, or a new entry.
    FormTextField {
        id: nameField
        objectName: "explorerName"

        readonly property var owner: root.windows[root.line.window ?? 0] ?? ({})
        readonly property int place: (root.line.cursor ?? 0) - (owner.top ?? 0)
        readonly property real paneX: (root.controller.sideBySide ? Math.round((root.line.window ?? 0) * (body.width - root.previewWidth) / Math.max(1, root.windows.length)) : 0)
        readonly property real paneY: (root.controller.sideBySide ? 0 : Math.round((root.line.window ?? 0) * body.height / Math.max(1, root.windows.length)))

        // Where the name stood: after the row's indent and its icon, inside the box's line and
        // its room at each side.
        readonly property real boxX: body.x + paneX + root.gutter + root.editDepth * root.indent + 38 * root.ratio
        readonly property real boxWidth: Math.max(12 * (root.grid.cellWidth ?? 8) + 10 * root.ratio, root.editRoom)

        x: boxX + root.edge + 4 * root.ratio
        y: body.y + paneY + root.headHeight + root.placeTop(root.line.window ?? 0, place) + Math.round((root.rowHeight - height) / 2)
        z: 5
        width: boxWidth - 2 * (root.edge + 4 * root.ratio)
        height: Math.max(root.grid.cellHeight ?? 0, 18 * root.ratio)
        visible: root.mode === "insert"
        colors: root.colors
        typography: root.typography
        ratio: root.ratio
        formControl: false
        maximumBytes: 255
        Accessible.name: "Name"
        // Enter and Escape both end the name: it is the change, unless it is empty.
        Keys.onPressed: event => {
            if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter || event.key === Qt.Key_Escape) {
                root.controller.submit(text);
                event.accepted = true;
            }
        }
    }

    // The plan `:w` shows before anything is touched, and the help: a sheet over the windows,
    // which stay in view around it.
    Item {
        id: sheet
        readonly property real radius: 6 * root.ratio

        x: root.edge + Math.round(10 * root.ratio)
        y: root.edge + Math.round(44 * root.ratio)
        z: 6
        width: root.width - 2 * x
        height: Math.max(0, root.height - y - root.edge - Math.round(76 * root.ratio))
        visible: root.mode === "plan" || root.mode === "help"

        ElevationShadow {
            anchors.fill: parent
            ratio: root.ratio
            cornerRadius: sheet.radius
            layers: 4
            step: 4 * root.ratio
            offset: 10 * root.ratio
            strength: 0.08
        }

        NativeRoundedRectangle {
            anchors.fill: parent
            radius: sheet.radius
            color: root.colors.surface_dim
            borderWidth: root.edge
            borderColor: root.colors.overlay0
            borderAlpha: 1
        }

        // What is under the sheet takes no pointer through it.
        MouseArea {
            anchors.fill: parent
            acceptedButtons: Qt.AllButtons
            onPressed: mouse => mouse.accepted = true
            onWheel: wheel => wheel.accepted = true
        }

        // What does not fit is reached with the wheel, as the design's sheet scrolls.
        Flickable {
            id: sheetBody
            anchors.fill: parent
            anchors.margins: root.edge
            contentWidth: width
            contentHeight: (root.mode === "plan" ? planColumn.height : helpGrid.height) + 24 * root.ratio
            boundsBehavior: Flickable.StopAtBounds
            clip: true
            onVisibleChanged: contentY = 0

            Column {
                id: planColumn
                x: 14 * root.ratio
                y: 12 * root.ratio
                width: sheetBody.width - 28 * root.ratio
                spacing: 10 * root.ratio
                visible: root.mode === "plan"

                Heading {
                    height: Math.round(15 * root.ratio)
                    text: "PLAN OF :w · " + root.controller.plan.length + (root.controller.plan.length === 1 ? " OPERATION" : " OPERATIONS") + ((root.line.overwrite ?? false) ? " · OVERWRITES WHAT EXISTS" : "")
                }

                Column {
                    width: parent.width
                    spacing: 6 * root.ratio

                    Repeater {
                        model: root.controller.plan

                        delegate: Column {
                            id: step

                            required property var modelData
                            readonly property color verbColor: modelData.verb === "CREATE" ? root.colors.green : modelData.verb === "MOVE" ? root.changed : modelData.verb === "COPY" ? root.colors.blue : root.colors.red
                            readonly property real line: Math.round(17.25 * root.ratio)
                            // What a line says below its paths, in the window's own font.
                            readonly property real noteLine: Math.round(16.5 * root.ratio)
                            // Where the paths start: after the verb's eight cells and their gap,
                            // and the machine's in a plan that goes to more than one.
                            readonly property real pathsX: Math.round(8 * (root.planGrid.cellWidth ?? 8) + 10 * root.ratio) + stepMachine.width
                            readonly property string paths: (modelData.source ?? "") + ((modelData.source ?? "").length > 0 && (modelData.target ?? "").length > 0 ? " → " : "") + (modelData.target ?? "") + (modelData.directory && (modelData.target ?? "").length > 0 && !(modelData.target ?? "").endsWith("/") ? "/" : "")
                            // The paths on as many lines as they need, broken at any letter.
                            readonly property var pathLines: root.broken(paths, stepSize.x - pathsX - 10 * root.ratio, root.planGrid, 8)

                            width: parent.width
                            spacing: 1 * root.ratio

                            Item {
                                width: parent.width
                                height: step.line * step.pathLines.length

                                CellText {
                                    width: implicitWidth
                                    height: step.line
                                    text: step.modelData.verb
                                    grid: root.planGrid
                                    color: step.verbColor
                                    bold: true
                                }

                                // The machine of the step, in a plan that goes to more than one.
                                CellText {
                                    id: stepMachine
                                    x: step.pathsX - width
                                    width: root.planMachineCells > 0 ? Math.round((root.planMachineCells + 1) * (root.planGrid.cellWidth ?? 8)) : 0
                                    height: step.line
                                    visible: width > 0
                                    text: step.modelData.machine ?? ""
                                    grid: root.planGrid
                                    color: root.colors.blue
                                }

                                Repeater {
                                    model: step.pathLines

                                    delegate: CellText {
                                        required property string modelData
                                        required property int index

                                        x: step.pathsX
                                        y: index * step.line
                                        width: Math.max(0, stepSize.x - x - 10 * root.ratio)
                                        height: step.line
                                        text: modelData
                                        grid: root.planGrid
                                        color: root.colors.text
                                        clip: true
                                    }
                                }

                                // The size of what it changes, when the window knows it.
                                CellText {
                                    id: stepSize
                                    x: parent.width - width
                                    width: root.planSizeCells > 0 ? Math.round(root.planSizeCells * (root.planGrid.cellWidth ?? 8)) : 0
                                    height: step.line
                                    visible: width > 0
                                    text: (step.modelData.size ?? "").padStart(root.planSizeCells, " ")
                                    grid: root.planGrid
                                    color: root.colors.subtext0
                                }
                            }

                            // What to know before a yes: a name taken, an agent that touched it,
                            // what a directory takes with it.
                            ChromeText {
                                x: step.pathsX
                                width: parent.width - x
                                height: step.noteLine
                                visible: (step.modelData.warning ?? "").length > 0
                                text: step.modelData.warning ?? ""
                                pixelSize: 11 * root.ratio
                                color: root.changed
                            }

                            // Where it travels, the trash it goes to, what a restore discards.
                            ChromeText {
                                x: step.pathsX
                                width: parent.width - x
                                height: step.noteLine
                                visible: (step.modelData.note ?? "").length > 0
                                text: step.modelData.note ?? ""
                                pixelSize: 11 * root.ratio
                                color: root.colors.subtext0
                            }
                        }
                    }
                }

                // The keys that answer it, and what keeps a yes safe.
                Flow {
                    id: planFoot
                    readonly property real line: Math.round(17.25 * root.ratio)

                    width: parent.width
                    spacing: 14 * root.ratio

                    Repeater {
                        model: [
                            {
                                keys: "y",
                                label: "apply"
                            },
                            {
                                keys: "n",
                                label: "cancel"
                            }
                        ]

                        delegate: Row {
                            id: answer

                            required property var modelData

                            height: planFoot.line
                            spacing: 4 * root.ratio

                            Keycap {
                                anchors.verticalCenter: parent.verticalCenter
                                text: answer.modelData.keys
                                grid: root.keyGrid
                            }

                            ChromeText {
                                width: implicitWidth
                                height: parent.height
                                text: answer.modelData.label
                                pixelSize: root.labelSize
                                color: root.colors.subtext0
                                elide: Text.ElideNone
                            }
                        }
                    }

                    ChromeText {
                        width: Math.min(implicitWidth, planFoot.width)
                        height: planFoot.line
                        text: "Before each operation the runtime checks that its source still is the file it listed, by inode and modification time."
                        pixelSize: root.labelSize
                        color: root.colors.subtext0
                    }
                }
            }

            Grid {
                id: helpGrid
                // As many columns as fit, 20 apart: each 220 at least, and as wide as the
                // longest line of the help, which is set on one line here and not folded.
                readonly property real room: sheetBody.width - 28 * root.ratio
                readonly property real widest: {
                    let most = 220 * root.ratio;

                    for (let index = 0; index < helpGroups.count; ++index) {
                        const group = helpGroups.itemAt(index);
                        if (group)
                            most = Math.max(most, group.wanted);
                    }

                    return most;
                }
                readonly property int fitted: Math.max(1, Math.floor((room + 20 * root.ratio) / (widest + 20 * root.ratio)))
                readonly property real column: (room - (fitted - 1) * 20 * root.ratio) / fitted

                x: 14 * root.ratio
                y: 12 * root.ratio
                columns: fitted
                columnSpacing: 20 * root.ratio
                rowSpacing: 12 * root.ratio
                visible: root.mode === "help"

                Repeater {
                    id: helpGroups
                    model: root.controller.help

                    delegate: Column {
                        id: group

                        required property var modelData
                        // The keys take the width of the longest of the group.
                        readonly property int keyCells: modelData.keys.reduce((longest, binding) => Math.max(longest, (binding.keys ?? "").length), 0)
                        readonly property real keysWidth: Math.round(keyCells * (root.keyGrid.cellWidth ?? 8))
                        // The room its longest line asks for.
                        readonly property real wanted: {
                            let most = 0;

                            for (let index = 0; index < bindings.count; ++index) {
                                const line = bindings.itemAt(index);
                                if (line)
                                    most = Math.max(most, line.said);
                            }

                            return keysWidth + 10 * root.ratio + most;
                        }

                        width: helpGrid.column
                        spacing: 2 * root.ratio

                        Item {
                            width: parent.width
                            // The heading's line, and its room below less the row's own.
                            height: Math.round(19 * root.ratio)

                            Heading {
                                height: Math.round(15 * root.ratio)
                                text: group.modelData.title.toUpperCase()
                            }
                        }

                        Repeater {
                            id: bindings
                            model: group.modelData.keys

                            delegate: Item {
                                id: binding

                                required property var modelData
                                readonly property real said: bindingLabel.implicitWidth

                                width: group.width
                                height: Math.round(17.25 * root.ratio)

                                CellText {
                                    width: group.keysWidth
                                    height: parent.height
                                    text: binding.modelData.keys
                                    grid: root.keyGrid
                                    color: root.colors.accent
                                }

                                ChromeText {
                                    id: bindingLabel
                                    x: group.keysWidth + 10 * root.ratio
                                    width: parent.width - x
                                    height: parent.height
                                    text: binding.modelData.label
                                    pixelSize: root.labelSize
                                    color: root.colors.subtext0
                                }
                            }
                        }
                    }
                }
            }
        }

        // How much of the sheet shows, when not all of it does.
        Rectangle {
            readonly property real share: sheetBody.contentHeight > 0 ? Math.min(1, sheetBody.height / sheetBody.contentHeight) : 1

            x: parent.width - width - root.edge - Math.round(3 * root.ratio)
            y: root.edge + 4 * root.ratio + (sheetBody.height - 8 * root.ratio) * (sheetBody.contentHeight > 0 ? sheetBody.contentY / sheetBody.contentHeight : 0)
            width: Math.round(6.4 * root.ratio)
            height: Math.max(16 * root.ratio, (sheetBody.height - 8 * root.ratio) * share)
            radius: width / 2
            visible: share < 1
            color: Qt.alpha(root.colors.text, 0.3)
        }
    }

    // A click anywhere but on the menu closes it.
    MouseArea {
        anchors.fill: parent
        z: 7
        visible: root.mode === "menu"
        acceptedButtons: Qt.AllButtons
        onPressed: root.controller.cancel()
        onWheel: wheel => wheel.accepted = true
    }

    ElevationShadow {
        x: menuBox.x
        y: menuBox.y
        z: 8
        width: menuBox.width
        height: menuBox.height
        visible: menuBox.visible
        ratio: root.ratio
        cornerRadius: menuBox.radius
        layers: 4
        step: 4 * root.ratio
        offset: 10 * root.ratio
        strength: 0.09
    }

    // The menu of a row: what applies to it, each line with the keys that do the same.
    NativeRoundedRectangle {
        id: menuBox

        readonly property real pad: 4 * root.ratio
        readonly property real lineHeight: Math.round(26 * root.ratio)
        readonly property real ruleHeight: 9 * root.ratio
        // Where the pointer asked for it, or below the selected row when the keys did.
        readonly property point asked: {
            if ((root.menu.x ?? -1) >= 0)
                return Qt.point(root.menu.x, root.menu.y);

            const pane = panes.itemAt(root.menu.window ?? 0);

            return pane ? pane.rowsArea.mapToItem(root, root.gutter + 40 * root.ratio, root.placeBottom(root.menu.window ?? 0, root.menu.row ?? 0)) : Qt.point(0, 0);
        }
        readonly property real wanted: {
            let widest = 250 * root.ratio;

            for (let index = 0; index < menuLines.count; ++index) {
                const line = menuLines.itemAt(index);
                if (line)
                    widest = Math.max(widest, line.wanted + 2 * pad);
            }

            return widest;
        }

        z: 8
        visible: root.mode === "menu" && (root.menu.lines ?? []).length > 0
        x: Math.round(Math.max(pad, Math.min(asked.x, root.width - width - pad)))
        y: Math.round(Math.max(pad, Math.min(asked.y, root.height - height - pad)))
        width: Math.min(wanted, root.width - 2 * pad)
        height: menuColumn.height + 2 * pad
        radius: 7 * root.ratio
        color: root.colors.surface0
        borderWidth: root.edge
        borderColor: root.colors.overlay0
        borderAlpha: 1

        Column {
            id: menuColumn
            x: menuBox.pad
            y: menuBox.pad
            width: parent.width - 2 * menuBox.pad

            Repeater {
                id: menuLines
                model: root.menu.lines ?? []

                delegate: Item {
                    id: menuLine

                    required property var modelData
                    required property int index
                    readonly property real wanted: modelData.rule ? 0 : menuLabel.implicitWidth + menuKeys.implicitWidth + 34 * root.ratio

                    width: menuColumn.width
                    height: modelData.rule ? menuBox.ruleHeight : menuBox.lineHeight

                    Rectangle {
                        x: 6 * root.ratio
                        y: Math.round((parent.height - height) / 2)
                        width: parent.width - 2 * x
                        height: root.edge
                        visible: menuLine.modelData.rule
                        color: root.colors.surface1
                    }

                    HoverHandler {
                        id: menuHover
                    }

                    NativeRoundedRectangle {
                        anchors.fill: parent
                        visible: !menuLine.modelData.rule && (menuLine.modelData.current || (menuHover.hovered && menuLine.modelData.enabled))
                        radius: 4 * root.ratio
                        color: root.colors.surface1
                    }

                    ChromeText {
                        id: menuLabel
                        x: 8 * root.ratio
                        width: implicitWidth
                        height: parent.height
                        visible: !menuLine.modelData.rule
                        text: menuLine.modelData.label ?? ""
                        pixelSize: 12 * root.ratio
                        color: menuLine.modelData.enabled ? root.colors.text : root.colors.overlay1
                        elide: Text.ElideNone
                    }

                    CellText {
                        id: menuKeys
                        x: parent.width - width - 8 * root.ratio
                        width: implicitWidth
                        height: parent.height
                        visible: !menuLine.modelData.rule
                        text: menuLine.modelData.keys ?? ""
                        grid: root.smallGrid
                        color: root.colors.subtext0
                    }

                    ActionPointer {
                        anchors.fill: parent
                        enabled: !menuLine.modelData.rule && menuLine.modelData.enabled
                        identity: "menu:" + menuLine.index
                        onActivated: root.controller.chooseMenu(menuLine.index)
                    }
                }
            }
        }
    }

    // The pane that would take the rows dragged over it.
    NativeRoundedRectangle {
        z: 8
        visible: root.dragging && root.dropPane.length > 0
        x: root.dropPaneFrame.x
        y: root.dropPaneFrame.y
        width: root.dropPaneFrame.width
        height: root.dropPaneFrame.height
        radius: 6 * root.ratio
        color: Qt.alpha(root.colors.accent, 0.12)
        borderWidth: root.edge
        borderColor: root.colors.accent
        borderAlpha: 1
    }

    // What the pointer drags, said beside it: what letting go would do, and to how many rows.
    NativeRoundedRectangle {
        z: 9
        visible: root.dragging
        x: Math.round(Math.min(root.dragX + 12 * root.ratio, root.width - width - 4 * root.ratio))
        y: Math.round(Math.min(root.dragY + 8 * root.ratio, root.height - height - 4 * root.ratio))
        width: dragLabel.implicitWidth + 18 * root.ratio
        height: Math.round((root.smallGrid.cellHeight ?? 16) + 8 * root.ratio)
        radius: 4 * root.ratio
        color: root.colors.surface0
        borderWidth: root.edge
        borderColor: root.dropWindow >= 0 || root.dropPane.length > 0 ? root.colors.accent : root.colors.overlay0
        borderAlpha: 1

        CellText {
            id: dragLabel
            x: 9 * root.ratio
            width: implicitWidth
            height: parent.height
            text: (root.dropPane.length > 0 ? "to the pane · " : root.dropCopy ? "copy " : "move ") + root.dragCount
            grid: root.smallGrid
            color: root.dropWindow >= 0 || root.dropPane.length > 0 ? root.colors.text : root.colors.overlay1
        }
    }
}
