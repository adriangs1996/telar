pragma ComponentBehavior: Bound

import QtQuick
import Telar.Gui

// An editor pane: a Neovim the runtime runs, each of its grids drawn natively where Neovim
// places it. What a terminal would draw with characters is drawn here with telar's own
// surfaces: floats, the command line, the completion menu, the messages, the tabs and what
// vim.ui asks.
FocusScope {
    id: root

    required property NvimController controller
    required property string paneId
    required property var colors
    required property var typography
    property real ratio: 1
    // What draws the Markdown of the review's cards.
    property DocumentsController documents: null
    // The last command line run and when it closed: the output a command prints right after
    // is titled by it.
    property string lastCommand: ""
    property double lastCommandAt: 0
    // How far a float's surface reaches past its cells.
    readonly property real floatInset: 6 * ratio
    // The review's threads stand in a panel beside the code. Where the pane leaves the code 80
    // columns beside it the code makes room; otherwise the panel covers the code's right side,
    // only while the cursor is on the open thread's lines.
    readonly property bool reviewing: view.threads.length > 0
    readonly property real panelWidth: Math.min(Math.max(300 * ratio, width * 0.34), 460 * ratio)
    readonly property bool panelBeside: reviewing && view.cellWidth > 0 && (width - panelWidth) / view.cellWidth >= 80
    readonly property var openPlace: {
        const open = view.threads.find(thread => thread.open);

        return open === undefined ? undefined : view.places[String(open.id)];
    }
    readonly property alias editor: view
    // A button was pressed on the editor: its pane takes the focus.
    signal pressed()

    NvimTabline {
        id: tabs
        width: parent.width
        tabline: view.tabline
        colors: root.colors
        typography: root.typography
        ratio: root.ratio
        // Without entering the command line, which would flash its surface. A buffer with
        // changes is not closed without asking: Neovim says why, or asks, as 'confirm' has it.
        onChosen: (index, handle) => view.send(tabs.paged ? "<Cmd>tabnext " + index + "<CR>" : "<Cmd>buffer " + handle + "<CR>")
        onClosed: (index, handle) => view.send(tabs.paged ? "<Cmd>" + index + "tabclose<CR>" : "<Cmd>bdelete " + handle + "<CR>")
        onAdded: view.send(tabs.paged ? "<Cmd>tabnew<CR>" : "<Cmd>enew<CR>")
    }

    NvimEditor {
        id: view
        objectName: "paneEditor"
        y: tabs.height
        width: parent.width - (root.panelBeside ? root.panelWidth : 0)
        height: parent.height - tabs.height
        focus: true
        controller: root.controller
        paneId: root.paneId
        onPressed: root.pressed()

        ReviewPanel {
            objectName: "reviewPanel"
            x: root.panelBeside ? view.width : view.width - width
            width: root.panelWidth
            height: view.height
            z: 5
            visible: root.reviewing && (root.panelBeside || (root.openPlace !== undefined && view.cursorRect.y + view.cursorRect.height / 2 >= root.openPlace.y && view.cursorRect.y < root.openPlace.y + root.openPlace.height))
            editor: view
            paneId: root.paneId
            documents: root.documents
            colors: root.colors
            typography: root.typography
            ratio: root.ratio
        }

        Repeater {
            model: view.grids

            delegate: Item {
                id: cell

                required property var record
                readonly property bool floating: record.kind === "float"
                readonly property bool windowed: record.kind === "window"
                readonly property bool preview: record.preview ?? false
                // The room the picker leaves its preview, which the preview never draws past:
                // not while a new size is on its way to Neovim, nor while the picker moves.
                readonly property rect room: preview ? pick.previewArea : Qt.rect(0, 0, 0, 0)

                // The preview stands where the picker's column leaves it room, to the pixel; the
                // rest on their cells. A float shows at once: a fade would hold its first frames.
                x: preview ? room.x : record.x
                y: preview ? room.y : record.y
                // The picker's preview is a float of Neovim's, drawn over the picker's surface.
                z: preview ? 995 : record.layer
                width: record.width
                height: record.height

                // The sides of a float Neovim borders with characters: the window frames it
                // itself, and writes its title and its footer where those rows were.
                readonly property int border: floating ? (record.border ?? 0) : 0
                readonly property real cutTop: (border & 1) ? view.cellHeight : 0
                readonly property real cutRight: (border & 2) ? view.cellWidth : 0
                readonly property real cutBottom: (border & 4) ? view.cellHeight : 0
                readonly property real cutLeft: (border & 8) ? view.cellWidth : 0
                // A float without a border of its own gets room around its cells.
                readonly property real inset: border === 0 ? root.floatInset : 0

                NvimSurface {
                    visible: cell.floating && !cell.preview
                    x: -cell.inset
                    y: -cell.inset
                    width: cell.width + 2 * cell.inset
                    height: cell.height + 2 * cell.inset
                    colors: root.colors
                    ratio: root.ratio
                }

                Item {
                    id: shown

                    x: cell.preview ? Math.max(0, cell.room.x - cell.x) : cell.cutLeft
                    y: cell.preview ? Math.max(0, cell.room.y - cell.y) : cell.cutTop
                    width: Math.max(0, (cell.preview ? Math.min(cell.width, cell.room.x + cell.room.width - cell.x) : cell.width - cell.cutRight) - x)
                    height: Math.max(0, (cell.preview ? Math.min(cell.height, cell.room.y + cell.room.height - cell.y) : cell.height - cell.cutBottom) - y)
                    clip: cell.border !== 0 || cell.preview

                    NvimGrid {
                        x: -shown.x
                        y: -shown.y
                        width: cell.width
                        height: cell.height
                        editor: view
                        gridId: cell.record.gridId
                    }

                    // A line longer than the preview fades out at its edge, rather than stop in
                    // the middle of a word against the picker's border.
                    Rectangle {
                        id: fade

                        readonly property color base: root.colors.terminalBackground

                        visible: cell.preview
                        x: parent.width - width
                        width: Math.min(parent.width / 4, 3 * view.cellWidth)
                        height: parent.height
                        gradient: Gradient {
                            orientation: Gradient.Horizontal

                            GradientStop {
                                position: 0
                                color: Qt.rgba(fade.base.r, fade.base.g, fade.base.b, 0)
                            }

                            GradientStop {
                                position: 1
                                color: Qt.rgba(fade.base.r, fade.base.g, fade.base.b, 1)
                            }
                        }
                    }
                }

                ChromeText {
                    visible: cell.cutTop > 0 && text.length > 0
                    x: cell.cutLeft + 4 * root.ratio
                    width: cell.width - 2 * x
                    height: cell.cutTop
                    text: cell.record.title ?? ""
                    pixelSize: root.typography.small
                    emphasized: true
                    color: root.colors.text
                }

                ChromeText {
                    visible: cell.cutBottom > 0 && text.length > 0
                    x: cell.cutLeft + 4 * root.ratio
                    y: cell.height - cell.cutBottom
                    width: cell.width - 2 * x
                    height: cell.cutBottom
                    text: cell.record.footer ?? ""
                    pixelSize: root.typography.small
                    color: Qt.alpha(root.colors.text, 0.6)
                }

                // How far down its buffer a window is, from what Neovim says of its viewport:
                // shown while the text moves, then gone.
                Rectangle {
                    id: scrollbar

                    readonly property real lines: Math.max(1, cell.record.lineCount)
                    readonly property real span: Math.max(1, cell.record.bottomLine - cell.record.topLine)
                    readonly property real track: cell.height - cell.record.marginTop - cell.record.marginBottom - 4 * root.ratio
                    readonly property int moved: cell.record.scrolledLines

                    visible: cell.windowed && lines > span && opacity > 0
                    x: cell.width - width - 2 * root.ratio
                    y: cell.record.marginTop + 2 * root.ratio + (track - height) * Math.min(1, cell.record.topLine / Math.max(1, lines - span))
                    width: 3 * root.ratio
                    height: Math.max(18 * root.ratio, track * Math.min(1, span / lines))
                    radius: width / 2
                    color: Qt.alpha(root.colors.text, 0.32)
                    opacity: 0

                    onMovedChanged: {
                        opacity = 1;
                        rest.restart();
                    }

                    Behavior on opacity {
                        NumberAnimation { duration: 220; easing.type: Easing.OutCubic }
                    }

                    Timer {
                        id: rest
                        interval: 900
                        onTriggered: scrollbar.opacity = 0
                    }
                }
            }
        }

        // Between two windows Neovim fills cells with a separator's character, which the default
        // grid leaves undrawn: a line of the window's own stands over each. The cells stay
        // Neovim's to drag.
        Repeater {
            model: view.separators

            delegate: Item {
                id: separator

                required property var modelData

                x: modelData.x
                y: modelData.y
                z: 0.5
                width: modelData.width
                height: modelData.height

                Rectangle {
                    x: separator.modelData.vertical ? Math.round((parent.width - width) / 2) : 0
                    y: separator.modelData.vertical ? 0 : Math.round((parent.height - height) / 2)
                    width: separator.modelData.vertical ? 1 : parent.width
                    height: separator.modelData.vertical ? parent.height : 1
                    color: root.colors.border
                }
            }
        }

        // The status line of the whole editor, natively, over the row Neovim draws it on.
        NvimStatusLine {
            id: bar
            objectName: "editorStatusLine"
            z: 0.6
            width: view.width
            reserved: status.visible ? status.width : 0
            status: view.statusLine
            mode: view.mode
            colors: root.colors
            typography: root.typography
            cellHeight: view.cellHeight
            ratio: root.ratio
        }

        // Letters typed in insert mode over a slow link, shown where they will be before the
        // frame that carries them arrives. The frame replaces them, right or wrong.
        Item {
            id: ahead

            readonly property string letters: view.prediction
            visible: letters.length > 0
            x: view.predictionOrigin.x
            y: view.predictionOrigin.y
            z: 850
            width: letters.length * view.cellWidth
            height: view.cellHeight

            Rectangle {
                readonly property color base: root.colors.terminalBackground

                anchors.fill: parent
                color: Qt.rgba(base.r, base.g, base.b, 1)
            }

            CellText {
                anchors.fill: parent
                text: ahead.letters
                grid: root.typography.grid
                color: Qt.alpha(root.colors.text, 0.72)
            }

            // The mark of a guess: a line under the letters, gone when they are the editor's.
            Rectangle {
                y: parent.height - height
                width: parent.width
                height: Math.max(1, Math.round(root.ratio))
                color: Qt.alpha(root.colors.accent, 0.55)
            }
        }

        // The cursor, in a layer of its own over the cells, in the shape the mode Neovim is in
        // gives it. It slides along its row to where a jump takes it, with telar's curve; a step
        // to the next cell, as typing makes, and a change of row are taken at once, so the cursor
        // is never behind what is typed nor behind the row Neovim highlights. Moving or blinking
        // it draws none of the cells again. Without the keyboard it is hollow.
        Item {
            id: caret

            objectName: "editorCaret"
            readonly property rect target: view.cursorRect
            readonly property var look: view.caret ?? ({})
            readonly property string shape: look.shape ?? "block"
            readonly property real share: Math.max(0.1, (look.percentage ?? 100) / 100)
            readonly property bool focused: view.activeFocus
            readonly property color tint: look.color ?? root.colors.text

            z: 900
            width: target.width * ((look.wide ?? false) ? 2 : 1)
            height: target.height
            visible: (look.visible ?? false) && target.width > 0 && ((look.on ?? true) || !focused)

            onTargetChanged: {
                // A change of row is taken at once, with the row Neovim highlights under the
                // cursor, which the cursor would otherwise chase; so is a step to the next cell,
                // which is typing's. Only a jump along its row slides.
                const along = Math.abs(target.y - y) < 0.5 * target.height;
                const step = Math.abs(target.x - x) <= 1.5 * target.width;

                glide.stop();
                y = target.y;
                if (along && !step && width > 0 && glide.ready) {
                    // Both ends are set here: a binding to the target may not have been read
                    // again when this runs.
                    glide.from = x;
                    glide.to = target.x;
                    glide.start();
                } else {
                    x = target.x;
                }
            }

            NumberAnimation {
                id: glide

                // The first place it takes has nowhere to come from.
                property bool ready: false

                target: caret
                property: "x"
                duration: 60
                easing.type: Easing.OutCubic
            }

            Component.onCompleted: {
                x = target.x;
                y = target.y;
                glide.ready = true;
            }

            // A block covers its cell and draws the cell's text again in the cursor's text color;
            // a bar and an underline cover the share of it the mode asks for.
            Rectangle {
                visible: caret.focused
                x: 0
                y: caret.shape === "underline" ? caret.height * (1 - caret.share) : 0
                width: caret.shape === "bar" ? Math.max(1, Math.round(caret.width * caret.share)) : caret.width
                height: caret.shape === "underline" ? Math.max(1, Math.round(caret.height * caret.share)) : caret.height
                color: caret.tint

                CellText {
                    anchors.fill: parent
                    visible: caret.shape === "block" && (caret.look.text ?? "").length > 0
                    text: caret.look.text ?? ""
                    grid: root.typography.grid
                    color: caret.look.textColor ?? root.colors.background
                }
            }

            Rectangle {
                visible: !caret.focused
                anchors.fill: parent
                color: "transparent"
                border.width: Math.max(1, root.ratio) / Screen.devicePixelRatio
                border.color: caret.tint
            }
        }

        // What Neovim shows of its mode, of a command half typed and of the ruler, and what it
        // says of what was just done, as a file written. Neovim keeps no row for them under the
        // windows: they go on the status line of the whole editor, in the room it leaves before
        // its last side, and without that line at the end of the last row, over the cells there,
        // on a ground of their own.
        Item {
            id: status

            objectName: "editorSaid"
            readonly property var shown: view.messages
            readonly property bool docked: bar.visible
            // The count of the last search, as Neovim says it after one: `/obs [3/4]`, until
            // Neovim clears it. Its pattern and where the match is among them; a `W` before the
            // count says the search wrapped.
            readonly property var searched: {
                const said = (shown.items ?? []).filter(item => item.kind === "search");
                const found = said.length > 0 ? /^\s*([/?])?(.*?)(?:\s{2,}W)?\s*\[([^\]]+)\]\s*$/.exec(said[said.length - 1].text) : null;

                return found ? {pattern: found[2].trim(), count: found[3].replace("/", " of ")} : null;
            }
            // The last echo, while it is new: a line, as Neovim's message row is, gone after a
            // while. It shows again only as another message.
            // shortcut: the same echo said twice in a row (a file written twice, unchanged) shows once; the runtime would have to number what it says to show it again.
            readonly property var echo: {
                const said = (shown.items ?? []).filter(item => item.kind === "echo" && item.text.length > 0);

                return said.length > 0 ? said[said.length - 1] : null;
            }
            readonly property string echoKey: echo?.key ?? ""
            property string echoed: ""

            onEchoKeyChanged: {
                echoed = echo?.text.replace(/\s*\n\s*/g, " ") ?? "";
                echoLife.restart();
            }

            Timer {
                id: echoLife
                interval: 4000
                onTriggered: status.echoed = ""
            }

            z: 5
            x: docked ? bar.reservedX : view.width - width - 8 * root.ratio
            y: docked ? bar.y : view.height - height
            width: words.width
            height: view.cellHeight
            visible: !line.shown && width > 0

            Rectangle {
                readonly property color base: root.colors.terminalBackground

                visible: !status.docked
                x: -8 * root.ratio
                width: parent.width + 16 * root.ratio
                height: parent.height
                color: Qt.rgba(base.r, base.g, base.b, 1)
            }

            Row {
                id: words

                height: parent.height
                spacing: 14 * root.ratio

                ChromeText {
                    objectName: "editorEcho"
                    visible: text.length > 0
                    width: Math.min(implicitWidth, view.width * 0.4)
                    height: parent.height
                    text: status.echoed
                    pixelSize: root.typography.small
                    color: Qt.alpha(root.colors.text, 0.75)
                }

                // The search being walked: its pattern and which of its matches the cursor is on.
                Item {
                    objectName: "editorSearchCount"
                    readonly property string label: status.searched ? status.searched.count : ""
                    visible: status.searched !== null
                    width: searchRow.implicitWidth + 16 * root.ratio
                    height: parent.height

                    Rectangle {
                        y: Math.round((parent.height - height) / 2)
                        width: parent.width
                        height: Math.min(parent.height - 2 * root.ratio, 20 * root.ratio)
                        radius: 6 * root.ratio
                        color: Qt.alpha(root.colors.yellow, 0.14)
                    }

                    Row {
                        id: searchRow
                        x: 8 * root.ratio
                        height: parent.height
                        spacing: 8 * root.ratio

                        Text {
                            visible: text.length > 0
                            height: parent.height
                            verticalAlignment: Text.AlignVCenter
                            text: status.searched?.pattern ?? ""
                            color: root.colors.text
                            font.family: root.typography.primaryFamily || "Telar Forma"
                            font.pixelSize: root.typography.small
                            textFormat: Text.PlainText
                            renderType: Text.NativeRendering
                            elide: Text.ElideRight
                            width: Math.min(implicitWidth, 160 * root.ratio)
                        }

                        ChromeText {
                            width: implicitWidth
                            height: parent.height
                            text: status.searched?.count ?? ""
                            pixelSize: root.typography.small
                            emphasized: true
                            color: root.colors.yellow
                        }
                    }
                }

                ChromeText {
                    visible: text.length > 0
                    width: implicitWidth
                    height: parent.height
                    text: status.shown.mode ?? ""
                    pixelSize: root.typography.small
                    emphasized: true
                    color: root.colors.accent
                }

                ChromeText {
                    visible: text.length > 0
                    width: implicitWidth
                    height: parent.height
                    text: [status.shown.command ?? "", status.shown.ruler ?? ""].filter(part => part.length > 0).join("   ")
                    pixelSize: root.typography.small
                    color: Qt.alpha(root.colors.text, 0.6)
                }
            }
        }

        // What a command that lists printed, at the foot of the editor over its last rows.
        NvimOutput {
            z: 945
            // A picker has the pane: the output waits behind it, out of sight.
            visible: reveal > 0 && !(view.picker.open ?? false)
            ground: bar.visible ? bar.y : view.height
            messages: view.messages
            command: root.lastCommand
            commandAt: root.lastCommandAt
            cellHeight: view.cellHeight
            colors: root.colors
            typography: root.typography
            ratio: root.ratio
            onDismissed: key => view.dismissMessage(key)
        }

        NvimMessages {
            z: 950
            // A picker has the pane: notices wait behind it, out of sight.
            visible: !(view.picker.open ?? false)
            objectName: "editorMessages"
            messages: view.messages
            onHistory: view.pick("messages")
            onDismissed: key => view.dismissMessage(key)
            colors: root.colors
            typography: root.typography
            ratio: root.ratio
        }

        // The command line the person ran last: the text it had as it closed.
        Connections {
            target: line

            function onWrittenChanged() {
                // As it closes the line is emptied: what it held before is what ran. The line as
                // Neovim sent it says whether it is open, whichever of its parts changed first.
                if ((view.cmdline.visible ?? false) && (view.cmdline.first ?? "") === ":" && line.written.length > 0)
                    root.lastCommand = ":" + line.written;
            }

            function onShownChanged() {
                if (!line.shown)
                    root.lastCommandAt = Date.now();
            }
        }

        NvimCmdline {
            id: line
            z: 960
            line: view.cmdline
            cellHeight: view.cellHeight
            // The completions of the line are part of its surface.
            menuHeight: completion.embedded && completion.shown ? completion.fullHeight : 0
            menuChosen: completion.embedded && completion.shown && completion.selected >= 0
            colors: root.colors
            typography: root.typography
            ratio: root.ratio
        }

        NvimPopupMenu {
            id: completion
            z: 970
            menu: view.popupMenu
            // Under the cell Neovim names, or inside the command line it completes.
            embedded: (view.popupMenu.onCmdline ?? false) && line.shown
            dock: Qt.rect(line.x, line.y + line.menuTop, line.width, 0)
            tone: line.tone
            anchor: Qt.point(view.popupMenu.x ?? 0, view.popupMenu.y ?? 0)
            cellHeight: view.cellHeight
            colors: root.colors
            typography: root.typography
            ratio: root.ratio
            onPicked: index => {
                view.chooseMenu((view.popupMenu.first ?? 0) + index);
                view.forceActiveFocus();
            }
        }

        // Under the picker the editor recedes, so the panel stands in front of it: its surface
        // is the editor's own color, and the preview inside it a float of the editor's.
        Rectangle {
            z: 985
            anchors.fill: parent
            visible: pick.reveal > 0
            color: Qt.rgba(0, 0, 0, 0.32 * pick.reveal)
        }

        NvimPicker {
            id: pick
            z: 990
            picker: view.picker
            colors: root.colors
            typography: root.typography
            ratio: root.ratio
            cellWidth: view.cellWidth
            cellHeight: view.cellHeight
            onSearched: query => view.searchPicker(query)
            onSourceChosen: source => view.pick(source)
            onAccepted: (index, where) => {
                view.acceptPicker(index, where);
                view.forceActiveFocus();
            }
            onListed: indices => {
                view.listPicker(indices);
                view.forceActiveFocus();
            }
            onPreviewed: (index, area) => view.previewPicker(index, area)
            onCopied: text => {
                view.copyText(text);
                view.closePicker();
                view.forceActiveFocus();
            }
            onForgotten: keys => view.forgetMessages(keys)
            onClosed: {
                view.closePicker();
                view.forceActiveFocus();
            }
            // Closed from elsewhere: the keys go back to the editor.
            onShownChanged: {
                if (!shown && activeFocus) {
                    view.forceActiveFocus();
                }
            }
        }

        NvimPrompt {
            id: ask
            z: 980
            prompt: view.prompt
            anchor: view.cursorRect
            colors: root.colors
            typography: root.typography
            ratio: root.ratio
            onAnswered: (accepted, index, text) => {
                view.answer(accepted, index, text);
                view.forceActiveFocus();
            }
            // Answered from another window, or withdrawn: the keys go back to the editor.
            onShownChanged: {
                if (!shown && activeFocus) {
                    view.forceActiveFocus();
                }
            }
        }
    }
}
