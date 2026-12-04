pragma ComponentBehavior: Bound

import QtQuick
import Telar.Gui

// Neovim's tab pages as a strip of telar's own over the editor: the current one lit, a click
// to go to another, each with the icon of the type of the file it shows. While Neovim has a
// single tab page the strip lists its buffers instead, as the buffer line of a configuration
// does. It takes no room while there is one of either.
Item {
    id: root
    objectName: "editorTabs"

    // The editor's tabs: currentTab, currentBuffer, and tabs and buffers, each
    // [{handle, name, icon, iconTone, modified, diagnostics}].
    required property var tabline
    required property var colors
    required property var typography
    property real ratio: 1
    readonly property var pages: tabline.tabs ?? []
    // Tab pages once there is more than one; with one, the buffers Neovim lists.
    readonly property bool paged: pages.length > 1
    readonly property var tabs: paged ? pages : (tabline.buffers ?? [])
    readonly property var currentHandle: paged ? tabline.currentTab : tabline.currentBuffer
    readonly property bool shown: tabs.length > 1
    // A click on an entry: its place, counted from one as Neovim counts its tab pages, and its
    // handle, the number Neovim knows a buffer by.
    signal chosen(int index, var handle)
    signal closed(int index, var handle)
    signal added()

    height: shown ? 30 * ratio : 0
    visible: shown
    clip: true

    function revealCurrent() {
        const index = tabs.findIndex(tab => tab.handle === currentHandle)
        const item = entries.itemAt(index)
        if (item === null)
            return

        const left = strip.x + item.x
        viewport.contentX = Math.max(0, Math.min(left, Math.max(viewport.contentX, left + item.width - viewport.width)))
    }

    onCurrentHandleChanged: Qt.callLater(revealCurrent)
    onTabsChanged: Qt.callLater(revealCurrent)

    Flickable {
        id: viewport
        width: Math.max(0, Math.min(contentWidth, root.width - addButton.width - 16 * root.ratio))
        height: parent.height
        contentWidth: strip.x + strip.width
        contentHeight: height
        flickableDirection: Flickable.HorizontalFlick
        boundsBehavior: Flickable.StopAtBounds
        interactive: contentWidth > width
        clip: true
        onWidthChanged: Qt.callLater(root.revealCurrent)

        WheelHandler {
            target: null
            enabled: viewport.interactive
            onWheel: event => {
                const delta = event.pixelDelta.y || event.angleDelta.y
                viewport.contentX = Math.max(0, Math.min(viewport.contentWidth - viewport.width, viewport.contentX - delta))
                event.accepted = true
            }
        }
    }

    Row {
        id: strip
        parent: viewport.contentItem
        x: 6 * root.ratio
        height: parent.height
        spacing: 2 * root.ratio
        onPositioningComplete: Qt.callLater(root.revealCurrent)

        Repeater {
            id: entries
            model: root.tabs

            delegate: Item {
                id: tab

                required property var modelData
                required property int index
                readonly property bool current: modelData.handle === root.currentHandle
                // A file is named by the last part of its path.
                readonly property string name: (modelData.name ?? "").split("/").pop()

                // The room of the mark that closes it is kept, so the names do not move.
                readonly property int diagnostics: modelData.diagnostics ?? 0
                readonly property real noted: diagnostics > 0 ? count.width + 8 * root.ratio : 0
                readonly property real iconSide: Math.round(root.typography.small * 1.2)

                width: Math.min(label.implicitWidth + iconSide + noted + 48 * root.ratio, 260 * root.ratio)
                height: parent.height

                HoverHandler {
                    id: hover
                }

                TapHandler {
                    onTapped: root.chosen(tab.index + 1, tab.modelData.handle)
                }

                NativeRoundedRectangle {
                    y: 4 * root.ratio
                    width: parent.width
                    height: parent.height - 8 * root.ratio
                    radius: ChromeStyle.controlRadius * root.ratio
                    color: Qt.alpha(root.colors.text, tab.current ? ChromeStyle.selectionAlpha : hover.hovered ? ChromeStyle.hoverAlpha : 0)
                }

                ChromeIcon {
                    id: kind
                    x: 10 * root.ratio
                    y: Math.round((parent.height - height) / 2)
                    width: tab.iconSide
                    height: tab.iconSide
                    glyph: tab.modelData.icon ?? ""
                    pixelSize: tab.iconSide
                    color: root.colors[tab.modelData.iconTone ?? "subtext0"] ?? root.colors.subtext0
                    opacity: tab.current ? 1 : 0.7
                }

                Text {
                    id: label
                    x: kind.x + kind.width + 6 * root.ratio
                    height: parent.height
                    verticalAlignment: Text.AlignVCenter
                    width: Math.min(implicitWidth, parent.width - x - tab.noted - 26 * root.ratio)
                    text: tab.name.length > 0 ? tab.name : "[No Name]"
                    color: tab.current ? root.colors.text : Qt.alpha(root.colors.text, 0.6)
                    font.pixelSize: root.typography.small
                    textFormat: Text.PlainText
                    elide: Text.ElideMiddle
                }

                // The warnings and the errors of what it shows, after its name.
                Row {
                    id: count
                    x: label.x + label.width + 8 * root.ratio
                    height: parent.height
                    spacing: 3 * root.ratio
                    visible: tab.diagnostics > 0

                    ChromeIcon {
                        y: Math.round((parent.height - height) / 2)
                        width: Math.round(root.typography.small * 1.05)
                        height: width
                        glyph: "\uea6c"
                        pixelSize: width
                        color: root.colors.yellow
                    }

                    Text {
                        height: parent.height
                        verticalAlignment: Text.AlignVCenter
                        text: tab.diagnostics
                        color: root.colors.yellow
                        font.pixelSize: root.typography.small
                    }
                }

                // Changes that were not written, where the mark that closes it would be.
                Rectangle {
                    x: parent.width - width - 13 * root.ratio
                    y: Math.round((parent.height - height) / 2)
                    width: 6 * root.ratio
                    height: width
                    radius: width / 2
                    color: root.colors.yellow
                    visible: (tab.modelData.modified ?? false) && !hover.hovered
                }

                // Closes the tab page or the buffer: shown on the one in use and on the one
                // pointed at.
                ChromeIcon {
                    x: parent.width - width - 9 * root.ratio
                    y: Math.round((parent.height - height) / 2)
                    width: Math.round(root.typography.small * 0.85)
                    height: width
                    glyph: "\uea76"
                    pixelSize: width
                    color: closing.hovered ? root.colors.text : Qt.alpha(root.colors.text, 0.45)
                    visible: hover.hovered || (tab.current && !(tab.modelData.modified ?? false))

                    HoverHandler {
                        id: closing
                        cursorShape: Qt.PointingHandCursor
                    }

                    TapHandler {
                        onTapped: root.closed(tab.index + 1, tab.modelData.handle)
                    }
                }
            }
        }
    }

    // Another tab page, or another buffer.
    ChromeIcon {
        id: addButton
        x: viewport.width + 10 * root.ratio
        y: Math.round((parent.height - height) / 2)
        width: Math.round(root.typography.small * 1.1)
        height: width
        glyph: "\uea60"
        pixelSize: width
        color: adding.hovered ? root.colors.text : Qt.alpha(root.colors.text, 0.5)
        visible: root.shown

        HoverHandler {
            id: adding
            cursorShape: Qt.PointingHandCursor
        }

        TapHandler {
            onTapped: root.added()
        }
    }

    Rectangle {
        y: parent.height - height
        width: parent.width
        height: Math.max(1, root.ratio) / Screen.devicePixelRatio
        color: Qt.alpha(root.colors.text, ChromeStyle.outlineAlpha)
    }
}
