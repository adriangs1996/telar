pragma ComponentBehavior: Bound

import QtQuick
import Telar.Gui
import "components/ComponentFit.js" as ComponentFit

NativeRoundedRectangle {
    id: root

    required property var metrics
    required property var colors
    required property var typography
    // The components the bar shows in its slots, with the machine chrome they may place; without
    // them, it shows the host metrics.
    property ComponentsController components: null
    property MachineChromeController machineChrome: null
    // The tabs of the workspace in front, drawn in the slot that holds `telar.bar.tabs()`.
    property TabsController tabs: null
    property var tabModel: null
    property bool prefixPending: false
    property real textScale: 1
    // A mod's bottom bar, which replaces the components and the tabs; mode, TLS and diagnostics
    // stay native.
    property var drawn: null
    property string diagnostic
    property var mode: ({kind: 0, hints: []})
    property string tlsColor
    property real ratio: 1
    signal diagnosticDismissed()
    signal tabSelected(string key)
    signal tabClosed(string key)
    signal tabRenamed()
    signal tabCreated()
    // A click on an element a mod drew in the bar.
    signal elementActivated(string slot, string key, string revision, int element)

    readonly property real capsuleInset: 8 * ratio
    readonly property real margin: capsuleInset
    readonly property real trailingMargin: 2 * capsuleInset
    readonly property real capsuleHeight: 22 * ratio
    readonly property real badgeGap: 10 * ratio
    // The tabs keep tabsFloor, and the new-tab button beside them, before the components compact.
    readonly property real createSide: Math.round(height * 0.74)
    readonly property real createGap: 4 * ratio
    readonly property real tabsFloor: 220 * ratio + createSide + createGap
    readonly property real diagnosticShare: 0.5
    readonly property real contentWidth: Math.max(0, width - margin - trailingMargin)
    readonly property real metricsWidth: Math.max(0, contentWidth - (tlsChip.visible ? tlsChip.width + badgeGap : 0))
    readonly property real density: Screen.devicePixelRatio

    color: colors.bottombarBackground
    replaceBackground: true

    Item {
        id: row

        x: root.margin
        width: Math.max(0, root.metricsWidth - (diagnosticChip.visible ? diagnosticChip.width + root.badgeGap : 0))
        height: parent.height

        MetricsGroup {
            width: parent.width
            height: parent.height
            metrics: root.metrics
            colors: root.colors
            typography: root.typography
            ratio: root.ratio
            visible: root.mode.kind === 0 && root.components === null
        }

        Item {
            id: componentRow
            anchors.fill: parent
            visible: root.mode.kind === 0 && root.components !== null && root.drawn === null
            readonly property var slots: root.components?.bars ?? ({})
            readonly property real gap: 24 * root.ratio
            readonly property var fitted: ComponentFit.allocate([
                {nodes: leftSlot.fitNodes, gap: leftSlot.gap, width: leftSlot.implicitWidth, minimumWidth: leftSlot.errorWidth, tabs: leftSlot.tabs, overflowWidth: leftSlot.overflowWidth},
                {nodes: centerSlot.fitNodes, gap: centerSlot.gap, width: centerSlot.implicitWidth, minimumWidth: centerSlot.errorWidth, tabs: centerSlot.tabs, overflowWidth: centerSlot.overflowWidth},
                {nodes: rightSlot.fitNodes, gap: rightSlot.gap, width: rightSlot.implicitWidth, minimumWidth: rightSlot.errorWidth, tabs: rightSlot.tabs, overflowWidth: rightSlot.overflowWidth},
            ], width, gap, root.tabsFloor, overflow.implicitWidth)
            readonly property real leftEnd: leftSlot.width + (leftSlot.width > 0 ? gap : 0)
            readonly property real contentEnd: width - (fitted.overflowWidth > 0 ? fitted.overflowWidth + gap : 0)
            readonly property real rightStart: rightSlot.width > 0 ? rightSlot.x - gap : contentEnd
            readonly property Item tabsSlot: leftSlot.tabs ? leftSlot : centerSlot.tabs ? centerSlot : rightSlot.tabs ? rightSlot : null
            readonly property var views: [
                {surface: slots.left, roots: leftSlot.hiddenRoots},
                {surface: slots.center, roots: centerSlot.hiddenRoots},
                {surface: slots.right, roots: rightSlot.hiddenRoots},
            ]
            readonly property var hiddenEntries: {
                let result = [];
                for (const view of views) {
                    for (const index of view.roots) {
                        result.push({surface: view.surface, index: index});
                    }
                }
                return result;
            }
            readonly property int maximumOverflowCount: [leftSlot.fitNodes, centerSlot.fitNodes, rightSlot.fitNodes].reduce((total, nodes) => total + nodes.filter(node => node.parent < 0).length, 0)

            ComponentSlot {
                id: leftSlot
                controller: root.components
                hostMetrics: root.metrics
                machineChrome: root.machineChrome
                surface: componentRow.slots.left ?? ({kind: "empty"})
                colors: root.colors
                typography: root.typography
                ratio: root.ratio
                width: componentRow.fitted.widths[0]
                sharedOverflow: true
                fittedLevels: componentRow.fitted.levels[0]
                height: parent.height
            }

            ComponentSlot {
                id: centerSlot
                x: Math.max(componentRow.leftEnd, Math.min((componentRow.width - width) / 2, componentRow.rightStart - width))
                controller: root.components
                hostMetrics: root.metrics
                machineChrome: root.machineChrome
                surface: componentRow.slots.center ?? ({kind: "empty"})
                colors: root.colors
                typography: root.typography
                ratio: root.ratio
                width: componentRow.fitted.widths[1]
                sharedOverflow: true
                fittedLevels: componentRow.fitted.levels[1]
                height: parent.height
            }

            ComponentSlot {
                id: rightSlot
                x: componentRow.contentEnd - width
                controller: root.components
                hostMetrics: root.metrics
                machineChrome: root.machineChrome
                surface: componentRow.slots.right ?? ({kind: "empty"})
                colors: root.colors
                typography: root.typography
                ratio: root.ratio
                width: componentRow.fitted.widths[2]
                sharedOverflow: true
                fittedLevels: componentRow.fitted.levels[2]
                height: parent.height
            }

            ComponentOverflow {
                id: overflow
                controller: root.components
                hostMetrics: root.metrics
                machineChrome: root.machineChrome
                colors: root.colors
                typography: root.typography
                ratio: root.ratio
                entries: componentRow.hiddenEntries
                maximumCount: componentRow.maximumOverflowCount
                x: componentRow.width - width
                width: componentRow.fitted.overflowWidth
                height: parent.height
            }
        }

        // The strip and its button sit over the tabs slot, outside the component row so a mode
        // keeps them; nothing is built while no slot holds the tabs.
        Loader {
            id: tabsRoom
            readonly property Item slot: componentRow.tabsSlot
            readonly property real tabsStart: item ? x + item.wellLeft : 0
            readonly property real tabsEnd: item ? x + item.end : 0
            active: slot !== null && root.components !== null && root.drawn === null
            x: slot?.x ?? 0
            width: slot?.width ?? 0
            height: parent.height
            sourceComponent: Item {
                readonly property real wellLeft: strip.wellLeft
                readonly property real end: createTab.x + createTab.width

                TabStrip {
                    id: strip
                    width: Math.max(0, parent.width - root.createSide - root.createGap)
                    height: parent.height
                    centered: tabsRoom.slot === centerSlot
                    createBounds: Qt.rect(createTab.x - x, createTab.y, createTab.width, createTab.height)
                }

                NewTab {
                    id: createTab
                    objectName: "createTabButton"
                    x: strip.x + strip.wellRight + root.createGap
                    y: (parent.height - height) / 2
                }
            }
        }

        ElementHost {
            objectName: "bottomBarElements"
            anchors.fill: parent
            visible: root.mode.kind === 0 && root.drawn !== null
            content: root.drawn
            colors: root.colors
            typography: root.typography
            ratio: root.ratio
            onElementActivated: (slot, key, revision, element) => root.elementActivated(slot, key, revision, element)
            builtins: ({metrics: metricsPiece, bar_left: leftPiece, bar_center: centerPiece, bar_right: rightPiece, tabs: tabsPiece, new_tab: newTabPiece})
        }

        Component {
            id: tabsPiece
            TabStrip {
                implicitHeight: root.height
                createBounds: Qt.rect(0, 0, 0, 0)
            }
        }

        Component {
            id: newTabPiece
            NewTab {}
        }

        component BarPiece: ComponentSlot {
            implicitHeight: root.capsuleHeight
            controller: root.components
            hostMetrics: root.metrics
            machineChrome: root.machineChrome
            colors: root.colors
            typography: root.typography
            ratio: root.ratio
        }

        Component {
            id: metricsPiece
            MetricsGroup {
                implicitHeight: root.capsuleHeight
                metrics: root.metrics
                colors: root.colors
                typography: root.typography
                ratio: root.ratio
            }
        }

        Component {
            id: leftPiece
            BarPiece {
                surface: componentRow.slots.left ?? ({kind: "empty"})
            }
        }

        Component {
            id: centerPiece
            BarPiece {
                surface: componentRow.slots.center ?? ({kind: "empty"})
            }
        }

        Component {
            id: rightPiece
            BarPiece {
                surface: componentRow.slots.right ?? ({kind: "empty"})
            }
        }

        // A mode's keys take the wider side beside the tabs, which stay to show their numbers.
        ModeBar {
            readonly property bool after: parent.width - tabsRoom.tabsEnd >= tabsRoom.tabsStart
            x: after && tabsRoom.item ? tabsRoom.tabsEnd + componentRow.gap : 0
            width: Math.max(0, after ? parent.width - x : tabsRoom.tabsStart - componentRow.gap)
            height: parent.height
            mode: root.mode
            colors: root.colors
            typography: root.typography
            ratio: root.ratio
            visible: root.mode.kind !== 0
        }
    }

    component TabStrip: TerminalTabs {
        controller: root.tabs
        model: root.tabModel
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

    component NewTab: ChromeButton {
        width: root.createSide
        height: root.createSide
        implicitWidth: root.createSide
        implicitHeight: root.createSide
        colors: root.colors
        pixelSize: root.typography.body + 4 * root.ratio
        emphasized: true
        cornerRadius: ChromeStyle.controlRadius * root.ratio
        text: "+"
        Accessible.name: "New tab"
        onClicked: root.tabCreated()
    }

    BarBadge {
        id: tlsChip

        x: root.width - root.trailingMargin - width
        y: Math.round((root.height - height) * root.density / 2) / root.density
        width: Math.min(implicitWidth, root.contentWidth)
        height: implicitHeight
        text: "TLS"
        ink: root.tlsColor.length > 0 ? root.colors[root.tlsColor] : "transparent"
        pixelSize: root.typography.small
        ratio: root.ratio
        visible: root.tlsColor.length > 0 && width > 0
    }

    BarBadge {
        id: diagnosticChip

        x: root.margin + root.metricsWidth - width
        y: Math.round((root.height - height) * root.density / 2) / root.density
        width: Math.min(implicitWidth, root.metricsWidth * root.diagnosticShare)
        height: implicitHeight
        text: root.diagnostic
        ink: root.colors.red
        pixelSize: root.typography.small
        ratio: root.ratio
        visible: root.diagnostic.length > 0 && width > 0

        MouseArea {
            anchors.fill: parent
            cursorShape: Qt.PointingHandCursor
            onClicked: root.diagnosticDismissed()
        }

        Accessible.role: Accessible.Button
        Accessible.name: root.diagnostic
        Accessible.onPressAction: root.diagnosticDismissed()
    }
}
