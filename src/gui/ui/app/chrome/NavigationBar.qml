import QtQuick
import Telar.Gui

NativeRoundedRectangle {
    id: root

    required property var colors
    required property var typography
    required property var workspace
    required property var tabModel
    property var workspaceModel: null
    required property real controlsInset
    // The tab strip's controller, which takes the strip that drags tabs.
    property TabsController tabs: null
    // The window's machine chrome: the switcher reads the machine it shows from it, and its menu
    // lists every machine.
    property MachineChromeController machineChrome: null
    readonly property var machine: machineChrome?.active ?? ({})
    // The components the bar's right slot shows, `bars.top.right`, and the host metrics they read.
    property ComponentsController components: null
    property var hostMetrics: ({})
    // A mod's top bar, which replaces every control; the window buttons keep their inset.
    property var drawn: null
    property real ratio: 1
    property real textScale: 1
    // How far the chrome's text is from its design size. The machine and workspace controls and
    // their menus measure by it, as the bar's height and the machine rows do, so they keep their
    // proportions at any font size.
    property real textRatio: 1
    property bool rail: false
    property bool prefixPending: false
    signal sidebarToggled()
    signal workspaceSelected(string key)
    signal workspaceCreated()
    signal tabSelected(string key)
    signal tabClosed(string key)
    signal tabRenamed()
    signal tabCreated()
    signal paletteRequested()
    // A click on an element a mod drew in the bar or a tab.
    signal elementActivated(string slot, string key, string revision, int element)

    readonly property real padding: 8 * ratio
    // Controls follow the bar's height, which follows the font size:
    // 28-point controls on the default 44-point bar.
    readonly property real toggleSide: Math.round(height * 0.635)
    readonly property real glyphSide: Math.round(toggleSide * 0.6)
    // One gap between controls, 8 points on the default bar, growing with it as they do.
    readonly property real controlGap: Math.round(height * 0.18)
    // The bar reads in the order of what holds what: the machine, then its workspaces; the
    // configured components sit on the right. The components keep their width while the
    // workspaces still fit with only the active one named, so a narrow window shortens the
    // machine's label down to labelFloor, then the workspaces' names, then the components.
    readonly property real labelFloor: 72 * ratio
    readonly property real rightRoom: Math.max(0, paletteButton.x - identity.x - 3 * controlGap - machineFloor - track.shortWidth)
    readonly property real sideEnd: (rightSlot.width > 0 ? rightSlot.x : paletteButton.x) - controlGap
    readonly property real sideRoom: Math.max(0, sideEnd - identity.x)
    readonly property real machineWanted: identity.preferredWidth
    readonly property real machineFloor: Math.min(machineWanted, identity.minimumWidth + labelFloor)
    // Every workspace's name while they fit beside the machine's shortest label, else only the
    // active one's.
    readonly property real trackWanted: sideRoom - controlGap - machineFloor >= track.namedWidth ? track.namedWidth : track.shortWidth
    readonly property real machineRoom: Math.min(sideRoom, Math.max(machineFloor, Math.min(machineWanted, sideRoom - controlGap - trackWanted)))
    readonly property real trackRoom: Math.max(0, sideRoom - identity.width - controlGap)

    color: colors.topbarBackground
    replaceBackground: true
    clip: true

    ChromeButton {
        id: toggle
        objectName: "sidebarToggle"
        visible: root.drawn === null
        x: Math.max(root.padding, root.controlsInset)
        y: (parent.height - height) / 2
        width: Math.min(root.toggleSide, parent.height, Math.max(0, parent.width - root.padding - x))
        height: width
        colors: root.colors
        pixelSize: root.typography.body
        cornerRadius: ChromeStyle.controlRadius * root.ratio
        checked: !root.rail
        contentItem: ChromeIcon {
            glyph: "\uec02"
            color: root.colors.chromeText
            pixelSize: root.glyphSide
        }
        Accessible.name: "Toggle sidebar"
        onClicked: root.sidebarToggled()
    }

    MachineSwitch {
        id: identity
        objectName: "topBarIdentity"
        visible: root.drawn === null
        x: toggle.x + toggle.width + root.controlGap
        y: (parent.height - height) / 2
        width: root.machineRoom
        height: Math.min(parent.height, root.toggleSide)
        colors: root.colors
        typography: root.typography
        ratio: root.textRatio
        machine: root.machine
        open: machineMenu.visible
        onRequested: machineMenu.open()
    }

    WorkspaceTrack {
        id: track
        objectName: "workspaceTrack"
        visible: root.drawn === null && implicitWidth > 0
        x: identity.x + identity.width + root.controlGap
        y: (parent.height - height) / 2
        width: implicitWidth
        height: Math.min(parent.height, implicitHeight)
        room: root.drawn === null ? root.trackRoom : 0
        model: root.workspaceModel
        selectedIndex: root.workspace.index ?? -1
        colors: root.colors
        typography: root.typography
        ratio: root.textRatio
        controlHeight: root.toggleSide
        onSelected: key => root.workspaceSelected(key)
        onListRequested: workspaceMenu.open()
    }

    MachineMenu {
        id: machineMenu
        parent: root
        x: Math.max(root.padding, Math.min(identity.x + identity.anchor.x, root.width - width - root.padding))
        y: root.height - 2 * root.ratio
        controller: root.machineChrome
        colors: root.colors
        typography: root.typography
        ratio: root.textRatio
    }

    WorkspaceMenu {
        id: workspaceMenu
        parent: root
        x: Math.max(root.padding, Math.min(track.x, root.width - width - root.padding))
        y: root.height - 2 * root.ratio
        maximumHeight: Math.max(rowHeight, (root.Window.height ?? 600) - root.height - 24 * root.ratio)
        model: root.workspaceModel
        colors: root.colors
        typography: root.typography
        ratio: root.textRatio
        onSelected: key => root.workspaceSelected(key)
        onCreateRequested: root.workspaceCreated()
    }

    ChromeButton {
        id: paletteButton
        objectName: "paletteButton"
        visible: root.drawn === null
        x: root.width - root.padding - width
        y: (parent.height - height) / 2
        width: root.toggleSide
        height: width
        colors: root.colors
        pixelSize: root.typography.body
        cornerRadius: ChromeStyle.controlRadius * root.ratio
        contentItem: ChromeIcon {
            glyph: "\u{f0633}"
            color: root.colors.chromeText
            pixelSize: Math.round(root.glyphSide * 0.9)
        }
        Accessible.name: "Open command palette"
        onClicked: root.paletteRequested()
    }

    ComponentSlot {
        id: rightSlot
        objectName: "topBarRight"
        visible: root.drawn === null && width > 0
        x: paletteButton.x - root.controlGap - width
        width: root.drawn === null ? Math.min(implicitWidth, root.rightRoom) : 0
        height: root.height
        controller: root.components
        hostMetrics: root.hostMetrics
        machineChrome: root.machineChrome
        surface: root.components?.bars?.top ?? ({kind: "empty"})
        colors: root.colors
        typography: root.typography
        ratio: root.ratio
    }

    ElementHost {
        objectName: "topBarElements"
        x: Math.max(root.padding, root.controlsInset)
        width: Math.max(0, root.width - x - root.padding)
        height: root.height
        visible: root.drawn !== null
        content: root.drawn
        colors: root.colors
        typography: root.typography
        ratio: root.ratio
        onElementActivated: (slot, key, revision, element) => root.elementActivated(slot, key, revision, element)
        builtins: ({sidebar_toggle: togglePiece, workspace_identity: identityPiece, project_switcher: projectsPiece, tabs: tabsPiece, palette_button: palettePiece, new_tab: newTabPiece})
    }

    component Control: ChromeButton {
        implicitWidth: root.toggleSide
        implicitHeight: root.toggleSide
        colors: root.colors
        pixelSize: root.typography.body
        cornerRadius: ChromeStyle.controlRadius * root.ratio
    }

    Component {
        id: togglePiece
        Control {
            checked: !root.rail
            contentItem: ChromeIcon {
                glyph: "\uec02"
                color: root.colors.chromeText
                pixelSize: root.glyphSide
            }
            Accessible.name: "Toggle sidebar"
            onClicked: root.sidebarToggled()
        }
    }

    Component {
        id: identityPiece
        MachineSwitch {
            implicitHeight: root.toggleSide
            colors: root.colors
            typography: root.typography
            ratio: root.textRatio
            machine: root.machine
            open: machineMenu.visible
            onRequested: machineMenu.open()
        }
    }

    // A mod's bar keeps the name it was written with: its project switcher is the workspace
    // track, which asks for every name and draws what the width it is given holds.
    Component {
        id: projectsPiece
        WorkspaceTrack {
            room: width > 0 ? width : preferredWidth
            model: root.workspaceModel
            selectedIndex: root.workspace.index ?? -1
            colors: root.colors
            typography: root.typography
            ratio: root.textRatio
            controlHeight: root.toggleSide
            onSelected: key => root.workspaceSelected(key)
            onListRequested: workspaceMenu.open()
        }
    }

    Component {
        id: tabsPiece
        TerminalTabs {
            controller: root.tabs
            model: root.tabModel
            implicitHeight: root.height
            createBounds: Qt.rect(0, 0, 0, 0)
            colors: root.colors
            typography: root.typography
            ratio: root.ratio
            textScale: root.textScale
            prefixPending: root.prefixPending
            onSelected: key => root.tabSelected(key)
            onClosed: key => root.tabClosed(key)
            onRenamed: root.tabRenamed()
            onElementActivated: (slot, key, revision, element) => root.elementActivated(slot, key, revision, element)
        }
    }

    Component {
        id: palettePiece
        Control {
            contentItem: ChromeIcon {
                glyph: "\u{f0633}"
                color: root.colors.chromeText
                pixelSize: Math.round(root.glyphSide * 0.9)
            }
            Accessible.name: "Open command palette"
            onClicked: root.paletteRequested()
        }
    }

    Component {
        id: newTabPiece
        Control {
            emphasized: true
            pixelSize: root.typography.body + 4 * root.ratio
            text: "+"
            Accessible.name: "New tab"
            onClicked: root.tabCreated()
        }
    }
}
