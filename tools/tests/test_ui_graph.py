"""Verify the folder graph of src/gui/ui that tools/ui-graph.py reads from git, and its rules."""
import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location('ui_graph', ROOT / 'tools/ui-graph.py')
graph = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(graph)

UI = 'src/gui/ui/'


def imports(*folders):
    """A C++ unit that imports the module of each folder."""
    return ''.join(f'import telar.gui.ui.{folder.replace("/", ".")};\n' for folder in folders)


def registered(name, qml_name=None):
    """A module interface that registers the class `name` for QML, under `qml_name` when given."""
    attribute = f'qt_qml_named("{qml_name}")' if qml_name else 'qt::qml_element'
    return f'class [[qt::object, {attribute}]] {name} final : public QObject {{}};\n'


class UiGraph(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='telar-ui-graph-')
        self.addCleanup(temporary.cleanup)
        self.repository = Path(temporary.name)
        self.git('init', '-q')

    def git(self, *args):
        return subprocess.run(['git', *args], cwd=self.repository, check=True, text=True,
                              stdout=subprocess.PIPE).stdout.strip()

    def tree(self, files):
        """Write `files` below ui/ and return the id of a git tree that holds them."""
        for name, text in files.items():
            path = self.repository / UI / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)

        self.git('add', '-A')
        return self.git('write-tree')

    def run_report(self, files, verbose=False, rules=False):
        rev = self.tree(files)
        lines, code = graph.report(rev, graph.load_sources(rev, self.repository), verbose, rules)
        return lines[1:], code

    def test_a_node_is_a_directory_at_any_depth(self):
        rev = self.tree({
            'main.cpp': imports('app/chrome/activity'),
            'app/app.cppm': imports('app/chrome'),
            'app/chrome/chrome.cppm': imports('app/chrome/activity'),
            'app/chrome/activity/activity.cppm': imports('app/chrome/activity'),
            'app/chrome/README.md': imports('kit/models'),
        })

        sources = graph.load_sources(rev, self.repository)

        self.assertNotIn(UI + 'main.cpp', sources)
        self.assertNotIn(UI + 'app/chrome/README.md', sources)
        self.assertEqual(dict(graph.import_graph(sources)), {
            'app': {'app/chrome'},
            'app/chrome': {'app/chrome/activity'},
        })

    def test_a_tests_folder_is_no_node(self):
        rev = self.tree({
            'app/chrome/chrome.cppm': '',
            'app/chrome/activity/tests/agent_card_test.cpp': imports('app/chrome'),
            'app/tests/window_test.cpp': imports('app/chrome/activity'),
        })

        sources = graph.load_sources(rev, self.repository)

        self.assertEqual(list(sources), [UI + 'app/chrome/chrome.cppm'])
        self.assertEqual(dict(graph.import_graph(sources)), {})

    def test_reports_edges_and_cycles(self):
        lines, code = self.run_report({
            'app/app.cppm': imports('chrome', 'kit/models'),
            'chrome/chrome.cppm': imports('app'),
            'chrome/chrome.cpp': imports('kit/models'),
            'panes/Pane.qml': 'Item { Sidebar {} }\n',
            'chrome/Sidebar.qml': 'Item {}\n',
        }, verbose=True)

        self.assertEqual(code, 0)
        self.assertEqual(lines, [
            "C++ edges 4 cycles: [(2, ['app', 'chrome'])]",
            'QML edges 1 cycles: []',
            'C++ edges:',
            "   app -> ['chrome', 'kit/models']",
            "   chrome -> ['app', 'kit/models']",
            'QML edges:',
            "   panes -> ['chrome']",
        ])

    def test_qml_edges_follow_instantiated_types(self):
        lines, _ = self.run_report({
            'activity/AgentCard.qml': 'Item {\n    ElementHost {}\n}\n',
            'components/ElementHost.qml': 'Item {\n    BarPill { }\n    Sidebar\n}\n',
            'design/BarPill.qml': 'Rectangle {}\n',
            'chrome/Sidebar.qml': 'Item { ActivityList{} }\n',
            'activity/ActivityList.qml': 'ListView { AgentCard {} }\n',
        })

        self.assertEqual(lines[-1], "QML edges 3 cycles: []")

    def test_qml_edges_follow_relative_imports(self):
        rev = self.tree({
            'app/chrome/StatusBar.qml': 'import QtQuick\nimport "../../components/Fit.js" as Fit\nItem {}\n',
            'app/chrome/Sidebar.qml': 'import "Local.js" as Local\nimport "activity"\nItem {}\n',
            'app/chrome/Local.js': '',
            'components/Tree.qml': 'import "../../../assets/icons"\nimport "qrc:/telar/x"\nimport "/abs/path"\nItem {}\n',
            'components/Fit.js': '',
            'kit/models/Row.qml': 'import "../../design/Pill.qml"\nItem {}\n',
            'design/Pill.qml': 'Item {}\n',
        })

        qml = graph.qml_graph(graph.load_sources(rev, self.repository))
        lines, code = self.run_report({}, rules=True)

        self.assertEqual({node: sorted(targets) for node, targets in qml.items()}, {
            'app/chrome': ['app/chrome/activity', 'components'],
            'kit/models': ['design'],
        })
        self.assertEqual(code, 1)
        self.assertEqual(lines[lines.index('rule violations: 3'):], [
            'rule violations: 3',
            '   components is outside app, design, kit',
            '   QML app/chrome -> components',
            '   QML kit/models -> design',
        ])

    def test_registered_types_take_the_attribute_argument_or_the_class_name(self):
        rev = self.tree({
            'kit/store/store.cppm': registered('Store', 'Store'),
            'design/controls/controls-chrome_style.cppm':
                'class [[qt::object, qt::qml_element, qt::qml_singleton]] ChromeStyle final : public QObject {};\n',
            'terminal/terminal.cppm': registered('TerminalItem', 'TerminalView'),
            'kit/input/input-window_actions.cppm': 'namespace [[qt::ns, qt_qml_named("Action")]] window_actions {};\n',
            # Only module interfaces register types.
            'store/store.cpp': registered('Hidden'),
        })

        self.assertEqual(graph.registered_types(graph.load_sources(rev, self.repository)), {
            'Store': 'kit/store',
            'ChromeStyle': 'design/controls',
            'TerminalView': 'terminal',
            'Action': 'kit/input',
        })

    def test_qml_edges_follow_every_use_of_a_registered_type(self):
        rev = self.tree({
            'app/app.cppm': registered('ApplicationController'),
            'store/store.cppm': registered('Store'),
            'terminal/terminal.cppm': registered('TerminalItem', 'TerminalView'),
            'peek/peek.cppm': registered('PeekController'),
            'controls/controls.cppm': registered('ChromeStyle'),
            'scene/scene.cppm': registered('Clock'),
            # Enum scope, property type, instantiation, attached property, parameter type.
            'palette/PalettePanel.qml': 'Item {\n    onX: execute(ApplicationController.Action.cancel)\n}\n',
            'paths/PathPanel.qml': 'Item {\n    required property PeekController peek\n}\n',
            'panes/PaneArea.qml': 'Item {\n    TerminalView {}\n}\n',
            'history/HistoryRow.qml': 'Item {\n    ChromeStyle.weight: 2\n}\n',
            'prompt/PromptPanel.qml': 'Item {\n    function pick(value: Store): bool { return true }\n}\n',
            # Comments, strings, members after a dot and the type's own folder are not edges.
            'links/LinkStatus.qml': 'Item {\n    // Clock {}\n    /* PeekController */\n'
                                    '    property string a: "TerminalView {"\n    property string b: \'Store.x\'\n'
                                    '    property var c: root.Clock\n}\n',
            'store/StoreView.qml': 'Item {\n    property int a: Store.Dialog.none\n}\n',
        })

        qml = graph.qml_graph(graph.load_sources(rev, self.repository))

        self.assertEqual({node: sorted(targets) for node, targets in qml.items() if targets}, {
            'palette': ['app'],
            'paths': ['peek'],
            'panes': ['terminal'],
            'history': ['controls'],
            'prompt': ['store'],
        })

    def test_rules_judge_registered_type_edges(self):
        lines, code = self.run_report({
            'app/app.cppm': registered('ApplicationController'),
            'kit/input/input.cppm': registered('ActionId', 'Action'),
            'app/panes/PaneActions.qml': 'Item {\n    property int a: ApplicationController.Action.copy\n'
                                         '    property int b: Action.copy\n}\n',
        }, verbose=True, rules=True)

        self.assertEqual(code, 1)
        self.assertEqual(lines[lines.index('QML edges:'):], [
            'QML edges:',
            "   app/panes -> ['app', 'kit/input']",
            'rule violations: 1',
            '   QML app/panes -> app',
        ])

    def test_long_cycles_print_their_size_only(self):
        names = [f'f{index}' for index in range(9)]
        lines, _ = self.run_report({
            f'{name}/a.cppm': imports(names[(index + 1) % len(names)]) for index, name in enumerate(names)
        })

        self.assertEqual(lines[0], "C++ edges 9 cycles: [(9, '...')]")

    def test_rules_allow_kit_design_and_descendants(self):
        lines, code = self.run_report({
            # kit/ uses its own subfolders; design/ uses those and kit/.
            'kit/models/models.cppm': imports('kit/text'),
            'kit/text/text.cppm': '',
            'design/BarPill.qml': 'Item { ElementHost {} }\n',
            'design/elements/ElementHost.qml': 'Item { ChromeText {} }\n',
            'design/controls/ChromeText.qml': 'Item {}\n',
            'design/design.cppm': imports('kit/models'),
            # A directory of app/ is reachable from its parent and from any further ancestor.
            'app/app.cppm': imports('app/chrome', 'design', 'app/chrome/activity'),
            'app/chrome/chrome.cppm': imports('app/chrome/activity', 'kit/models'),
            'app/chrome/activity/activity.cppm': imports('design'),
            'app/chrome/Sidebar.qml': 'Item { BarPill {} }\n',
            'app/Main.qml': 'Item { AgentCard {} }\n',
            'app/chrome/activity/AgentCard.qml': 'Item {}\n',
        }, rules=True)

        self.assertEqual(code, 0)
        self.assertEqual(lines[-1], 'rule violations: 0')

    def test_rules_reject_each_forbidden_edge(self):
        lines, code = self.run_report({
            # kit/ uses only kit/.
            'kit/models/models.cppm': imports('design', 'app/chrome'),
            # design/ uses only kit/ and design/.
            'design/design.cppm': imports('app/chrome'),
            # A widget may not use its parent, its grandparent, a sibling or a cousin.
            'app/chrome/chrome.cppm': imports('app', 'app/panes'),
            'app/chrome/activity/activity.cppm': imports('app', 'app/panes/terminal'),
            'app/app.cppm': '',
            'app/panes/panes.cppm': '',
            'app/panes/terminal/terminal.cppm': '',
            # Every folder lives in app/, design/ or kit/, and nobody may use one that does not.
            'scene/scene.cppm': imports('chrome'),
            'chrome/chrome.cppm': '',
            'app/panes/PaneArea.qml': 'Item { Sidebar {} }\n',
            'app/chrome/Sidebar.qml': 'Item {}\n',
        }, rules=True)

        self.assertEqual(code, 1)
        self.assertEqual(lines[lines.index('rule violations: 11'):], [
            'rule violations: 11',
            '   chrome is outside app, design, kit',
            '   scene is outside app, design, kit',
            '   C++ app/chrome -> app',
            '   C++ app/chrome -> app/panes',
            '   C++ app/chrome/activity -> app',
            '   C++ app/chrome/activity -> app/panes/terminal',
            '   C++ design -> app/chrome',
            '   C++ kit/models -> app/chrome',
            '   C++ kit/models -> design',
            '   C++ scene -> chrome',
            '   QML app/panes -> app/chrome',
        ])

    def test_rules_reject_cycles(self):
        lines, code = self.run_report({
            'kit/fonts/fonts.cppm': imports('kit/scene'),
            'kit/scene/scene.cppm': imports('kit/fonts'),
            'design/Pill.qml': 'Item { Ring {} }\n',
            'design/bars/Ring.qml': 'Item { Pill {} }\n',
        }, rules=True)

        self.assertEqual(code, 1)
        self.assertEqual(lines[lines.index('rule violations: 2'):], [
            'rule violations: 2',
            "   C++ cycle ['kit/fonts', 'kit/scene']",
            "   QML cycle ['design', 'design/bars']",
        ])


if __name__ == '__main__':
    unittest.main()
