"""Verify rules 4 and 6 of the module checker: no `export import` but that of an own partition,
and no import a unit does not use."""
import importlib.util
from pathlib import Path
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location('check_cpp_modules', ROOT / 'tools/check-cpp-modules.py')
checker = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(checker)


class StrictReexports(unittest.TestCase):
    def test_reexports_another_module_even_when_the_interface_names_its_type(self):
        text = '''export module telar.runtime.editors.remote_editor;
export import telar.platform.process;
export namespace telar {
struct RemoteEditor { ProcessInspector inspector; };
}
'''

        self.assertEqual(checker.reexports_of(text), {'telar.platform.process'})

    def test_reexports_std(self):
        self.assertEqual(checker.reexports_of('export module a;\nexport import std;\n'), {'std'})

    def test_leaves_out_own_partitions_and_plain_imports(self):
        text = '''export module telar.git;
export import :config;
export  import  :checkout ;
import telar.base.memory;
import std;
'''

        self.assertEqual(checker.reexports_of(text), set())

    def test_reads_code_only(self):
        text = '''export module a;
// export import b;
/* export import c; */
inline constexpr auto text = "export import d;";
export
    import e;
'''

        self.assertEqual(checker.reexports_of(text), {'e'})

    def test_rejects_a_reexport(self):
        with self.assertRaisesRegex(RuntimeError, 'lib/a/a.cppm re-exports std; import it where'):
            checker.check_reexports({'lib/a/a.cppm': 'export module a;\nexport import std;\n'})

    def test_accepts_own_partitions_and_plain_imports(self):
        checker.check_reexports({'lib/a/a.cppm': 'export module a;\nexport import :p;\nimport b;\n'})

    def test_applies_to_tests_and_tools(self):
        sources = {
            'src/gui/tests/fixture/fixture.cppm': 'export module fixture;\nexport import telar.wire.vocabulary;\n',
            'src/runtime/tools/probe/probe.cppm': 'export module probe;\nexport import std;\n',
        }

        with self.assertRaisesRegex(RuntimeError, 'src/gui/tests/fixture/fixture.cppm re-exports telar.wire.vocabulary'):
            checker.check_reexports(sources)
        with self.assertRaisesRegex(RuntimeError, 'src/runtime/tools/probe/probe.cppm re-exports std'):
            checker.check_reexports(sources)


GEOMETRY = (
    'telar.base.geometry',
    '''module;
#include "telar_base/geometry.hpp"

export module telar.base.geometry;

import std;

export namespace telar {
  struct Size { int width; int height; };
  template <typename Value>
  concept Measurable = requires(Value value) { value.width; };
  inline constexpr int default_width = 80;
  enum Corner { top_left, bottom_right };
  inline int area(Size size) noexcept { int local = size.width; return local * size.height; }
  namespace layout {}
}

namespace telar {
  inline int hidden() { return 0; }
}
''',
)
COLOR = ('telar.base.color', 'export module telar.base.color;\nexport namespace telar { struct Color {}; }\n')


def sites(units, interfaces, implicit=()):
    """The unused imports of `units`, with `interfaces` mapping each interface file to its module
    and text."""
    sources = {path: text for path, (_, text) in interfaces.items()}
    modules = {path: module for path, (module, _) in interfaces.items()}
    provided = checker.provided_names(sources, modules, list(implicit))

    return checker.unused_import_sites({path: text.encode() for path, text in units.items()}, provided)


def unit(body, *imports):
    return 'module telar.gui.view;\n\n' + ''.join(f'import {name};\n' for name in imports) + '\n' + body


class UnusedImports(unittest.TestCase):
    interfaces = {'lib/base/geometry/geometry.cppm': GEOMETRY}

    def test_naming_a_type_uses_the_import(self):
        units = {
            'src/gui/view/view.cpp': unit('telar::Size size{};\n', 'telar.base.geometry'),
            'src/gui/view/idle.cpp': unit('int idle = 0;\n', 'telar.base.geometry'),
        }

        self.assertEqual(sites(units, self.interfaces), {'src/gui/view/idle.cpp': {'telar.base.geometry'}})

    def test_naming_a_function_variable_concept_or_enumerator_uses_the_import(self):
        for body in ('return telar::area({});', 'int width = telar::default_width;',
                     'template <telar::Measurable T> void f(T);', 'auto corner = telar::top_left;'):
            with self.subTest(body=body):
                self.assertEqual(sites({'src/gui/view/view.cpp': unit(body, 'telar.base.geometry')}, self.interfaces), {})

    def test_members_locals_and_unexported_names_do_not_use_it(self):
        for body in ('int width = size.width;', 'int local = 0;', 'int value = hidden();', 'Value value;'):
            with self.subTest(body=body):
                self.assertEqual(sites({'src/gui/view/view.cpp': unit(body, 'telar.base.geometry')}, self.interfaces),
                                 {'src/gui/view/view.cpp': {'telar.base.geometry'}})

    def test_a_namespace_counts_when_named_by_itself_not_as_a_qualifier(self):
        # Every module declares telar, as telar.base.color does here.
        interfaces = {**self.interfaces, 'lib/base/color/color.cppm': COLOR}
        uses = {
            'src/gui/view/view.cpp': unit('using namespace telar::layout;\n', 'telar.base.geometry'),
            'src/gui/view/alias.cpp': unit('namespace shapes = telar::layout;\n', 'telar.base.geometry'),
            'src/gui/view/qualified.cpp': unit('namespace telar { int x = telar::other; }\n', 'telar.base.geometry'),
        }

        self.assertEqual(sites(uses, interfaces), {'src/gui/view/qualified.cpp': {'telar.base.geometry'}})

    def test_a_test_must_name_what_the_module_declares(self):
        # Where a test lives follows from its imports, so a using-directive of a namespace that
        # many modules share does not make an import of one of them used.
        units = {
            'src/gui/view/tests/view_test.cpp': unit('using namespace telar;\n', 'telar.base.geometry'),
            'src/gui/view/tests/size_test.cpp': unit('using namespace telar;\nSize size{};\n',
                                                     'telar.base.geometry'),
        }

        self.assertEqual(sites(units, self.interfaces), {'src/gui/view/tests/view_test.cpp': {'telar.base.geometry'}})

    def test_a_qualifier_counts_when_only_that_module_declares_the_namespace(self):
        cells = ('telar.runtime.terminal.grid', 'export module telar.runtime.terminal.grid;\n'
                 'export namespace telar::runtime::cell_layout {\n#include "cell_layout.inc"\n}\n')
        control = ('telar.runtime.terminal.control', 'export module telar.runtime.terminal.control;\n'
                   'export namespace telar::runtime { struct Parameters {}; }\n')
        interfaces = {'src/runtime/terminal/grid/grid.cppm': cells, 'src/runtime/terminal/control/control.cppm': control}
        units = {
            'src/gui/view/view.cpp': unit('auto wide = telar::runtime::cell_layout::wide(0);\n', 'telar.runtime.terminal.grid'),
            'src/gui/view/runtime.cpp': unit('auto value = telar::runtime::other;\n', 'telar.runtime.terminal.control'),
            'src/gui/view/local.cpp': unit('int cell_layout = 0;\n', 'telar.runtime.terminal.grid'),
        }

        self.assertEqual(sites(units, interfaces), {
            'src/gui/view/runtime.cpp': {'telar.runtime.terminal.control'},
            'src/gui/view/local.cpp': {'telar.runtime.terminal.grid'},
        })

    def test_the_items_of_an_exported_x_macro_list_are_names_of_the_module(self):
        signals = ('telar.sys.process', '''module;
#include <signal.h>
export module telar.sys.process;

#define SIGNALS(X) \\
  X(SIGINT)        \\
  X(SIGTERM)
#define WAITS(X) \\
  X(WNOHANG)     \\
  SIGNALS(X)
#define CONSTANT(name) inline constexpr auto name = captured::name##_;

export {
  SIGNALS(CONSTANT)
  WAITS(CONSTANT)
}
''')
        interfaces = {'lib/sys/process/process.cppm': signals}
        for body in ('int signal = SIGTERM;', 'int flags = WNOHANG;'):
            with self.subTest(body=body):
                self.assertEqual(sites({'src/gui/view/view.cpp': unit(body, 'telar.sys.process')}, interfaces), {})
        for body in ('int signal = SIGNALS;', 'int value = name;'):
            with self.subTest(body=body):
                self.assertEqual(sites({'src/gui/view/view.cpp': unit(body, 'telar.sys.process')}, interfaces),
                                 {'src/gui/view/view.cpp': {'telar.sys.process'}})

    def test_comments_and_literals_name_nothing(self):
        body = '''// telar::Size
/* area(size) */
auto text = "Size";
auto raw = R"x(default_width)x";
auto letter = 'a';
'''

        self.assertEqual(sites({'src/gui/view/view.cpp': unit(body, 'telar.base.geometry')}, self.interfaces),
                         {'src/gui/view/view.cpp': {'telar.base.geometry'}})

    def test_the_import_line_names_nothing(self):
        interfaces = {'lib/base/area/area.cppm': ('telar.base.area', 'export module telar.base.area;\nexport int area();\n')}

        self.assertEqual(sites({'src/gui/view/view.cpp': unit('int x;\n', 'telar.base.area')}, interfaces),
                         {'src/gui/view/view.cpp': {'telar.base.area'}})

    def test_leaves_out_std_reexports_and_unknown_modules(self):
        text = 'export module telar.gui.view;\nimport std;\nexport import telar.base.geometry;\nimport telar.elsewhere;\n'

        self.assertEqual(sites({'src/gui/view/view.cppm': text}, self.interfaces), {})

    def test_a_partition_provides_what_it_declares(self):
        interfaces = {'src/gui/view/view-cells.cppm': ('telar.gui.view:cells', 'export module telar.gui.view:cells;\nstruct Cell {};\n')}
        units = {
            'src/gui/view/view.cpp': unit('Cell cell;\n', ':cells'),
            'src/gui/view/idle.cpp': unit('int idle;\n', ':cells'),
        }

        self.assertEqual(sites(units, interfaces), {'src/gui/view/idle.cpp': {':cells'}})

    def test_a_declared_implicit_use_counts_when_the_unit_names_its_type(self):
        formatting = ('telar.base.formatting', 'export module telar.base.formatting;\n'
                      'export template <> struct std::formatter<telar::Size> {};\n')
        interfaces = {**self.interfaces, 'lib/base/formatting/formatting.cppm': formatting}
        implicit = [{'module': 'telar.base.formatting', 'names': ['Size'], 'reason': 'std::formatter<Size>'}]
        units = {'src/gui/view/view.cpp': unit('auto text = std::format("{}", telar::Size{});\n',
                                               'telar.base.geometry', 'telar.base.formatting')}

        self.assertEqual(sites(units, interfaces), {'src/gui/view/view.cpp': {'telar.base.formatting'}})
        self.assertEqual(sites(units, interfaces, implicit=implicit), {})
        with self.assertRaisesRegex(RuntimeError, 'needs a known module, the names it applies to and a reason'):
            sites(units, interfaces, implicit=[{'module': 'telar.base.formatting', 'names': ['Size']}])

    def test_rejects_an_unused_import(self):
        units = {'src/gui/view/idle.cpp': unit('int idle;\n', 'telar.base.geometry').encode()}
        provided = checker.provided_names({'g': GEOMETRY[1]}, {'g': GEOMETRY[0]}, [])

        with self.assertRaisesRegex(RuntimeError, 'src/gui/view/idle.cpp imports telar.base.geometry but names nothing'):
            checker.check_unused_imports(units, provided)

    def test_accepts_a_used_import(self):
        units = {'src/gui/view/view.cpp': unit('telar::Size size;\n', 'telar.base.geometry').encode()}
        provided = checker.provided_names({'g': GEOMETRY[1]}, {'g': GEOMETRY[0]}, [])

        checker.check_unused_imports(units, provided)


LAYERS = {'runtime': ['platform', 'terminal', 'http', 'proxy', 'tests']}


def domain_files(deps='', sources='', extra=None):
    """A proxy domain over the terminal and platform domains: its interface imports terminal,
    its implementation unit platform."""
    files = {
        'src/runtime/proxy/CMakeLists.txt': f'# The proxy.\ntelar_add_domain(runtime proxy\n  SOURCES {sources or "relay/relay.cpp"}\n  DEPS {deps} telar::config)\n',
        'src/runtime/proxy/relay/relay.cppm': 'export module telar.runtime.proxy.relay;\nimport telar.runtime.terminal.grid;\nimport telar.config;\n',
        'src/runtime/proxy/relay/relay.cpp': 'module telar.runtime.proxy.relay;\nimport telar.runtime.platform.socket;\n',
        'src/runtime/proxy/tests/probe.cppm': 'export module probe;\nimport telar.runtime.http.message;\n',
    }
    files.update(extra or {})
    return files


def check_domains(files):
    return checker.check_domain_targets(LAYERS, set(files), files.__getitem__)


class DomainTargets(unittest.TestCase):
    def test_accepts_deps_that_match_the_imports(self):
        self.assertEqual(check_domains(domain_files('platform terminal')), 1)

    def test_rejects_an_imported_domain_missing_from_deps(self):
        with self.assertRaisesRegex(RuntimeError, r'telar_add_domain\(runtime proxy\) does not depend on platform, but '
                                    'src/runtime/proxy/relay/relay.cpp imports telar.runtime.platform.socket'):
            check_domains(domain_files('terminal'))

    def test_rejects_a_dependency_no_file_imports(self):
        with self.assertRaisesRegex(RuntimeError, 'depends on http, which none of its files imports'):
            check_domains(domain_files('platform terminal http'))

    def test_reads_only_the_sources_the_domain_lists(self):
        # Without relay.cpp in SOURCES, its import of platform is another target's concern.
        files = domain_files('terminal', sources='MACOS_SOURCES relay/macos/relay.mm')
        files['src/runtime/proxy/relay/macos/relay.mm'] = '#include <Foundation/Foundation.h>\n'
        self.assertEqual(check_domains(files), 1)

    def test_rejects_a_domain_outside_its_folder_or_the_layers(self):
        with self.assertRaisesRegex(RuntimeError, 'belongs in src/runtime/proxy/CMakeLists.txt'):
            check_domains({'src/runtime/CMakeLists.txt': 'telar_add_domain(runtime proxy)\n'})
        with self.assertRaisesRegex(RuntimeError, 'depends on cache, which is no domain of runtime'):
            check_domains(domain_files('platform terminal cache'))


class ProcessLayers(unittest.TestCase):
    LISTS = {'src/runtime/http/CMakeLists.txt': 'telar_add_domain(runtime http)\n',
             'src/runtime/proxy/CMakeLists.txt': 'telar_add_domain(runtime proxy)\n'}

    def layers(self, imports):
        return checker.process_layers(set(self.LISTS), self.LISTS.get, {'runtime': ['tests']}, {}, imports)

    def test_a_domain_comes_after_what_it_imports_and_the_tops_last(self):
        self.assertEqual(self.layers({'telar.runtime.http.message': {'telar.runtime.proxy.relay'}})['runtime'],
                         ['proxy', 'http', 'tests'])

    def test_rejects_domains_that_import_each_other(self):
        with self.assertRaisesRegex(RuntimeError, 'Rule 2: domains of runtime import each other'):
            self.layers({'telar.runtime.http.message': {'telar.runtime.proxy.relay'},
                         'telar.runtime.proxy.relay:hosts': {'telar.runtime.http.parser'}})

    def test_rejects_a_domain_importing_a_top(self):
        layers = self.layers({})
        with self.assertRaisesRegex(RuntimeError, 'telar.runtime.http.message -> telar.runtime.tests.peer imports upward'):
            checker.check_process_layers(layers, {'telar.runtime.http.message': {'telar.runtime.tests.peer'}})


NESTED_LAYERS = {'gui': ['core', 'foundation/text', 'features/terminal/screen', 'features/terminal/links', 'tests']}


def nested_files(deps='foundation/text features/terminal/screen', exclude='EXCLUDE screen'):
    """A links feature nested below the terminal group: its interface imports a foundation module
    and a sibling feature, and the terminal group folder holds the screen feature below it."""
    return {
        'src/gui/features/terminal/links/CMakeLists.txt': f'telar_add_domain(gui features/terminal/links\n  DEPS {deps})\n',
        'src/gui/features/terminal/links/links.cppm': 'export module telar.gui.features.terminal.links;\n'
                                                       'import telar.gui.foundation.text;\nimport telar.gui.features.terminal.screen;\n',
        'src/gui/features/terminal/screen/CMakeLists.txt': f'telar_add_domain(gui features/terminal/screen\n  DEPS foundation/text)\n',
        'src/gui/features/terminal/screen/screen.cppm': 'export module telar.gui.features.terminal.screen;\nimport telar.gui.foundation.text;\n',
    }


class NestedDomains(unittest.TestCase):
    def test_a_module_belongs_to_the_longest_domain_that_holds_it(self):
        self.assertEqual(checker.component('telar.gui.features.terminal.links', NESTED_LAYERS), 'gui/features/terminal/links')
        self.assertEqual(checker.component('telar.gui.features.terminal.links:hover', NESTED_LAYERS), 'gui/features/terminal/links')
        self.assertEqual(checker.component('telar.gui.core.metrics', NESTED_LAYERS), 'gui/core')
        self.assertEqual(checker.component('telar.base.memory', NESTED_LAYERS), 'lib/base')

    def test_accepts_nested_deps_that_match_the_imports(self):
        files = nested_files()
        self.assertEqual(checker.check_domain_targets(NESTED_LAYERS, set(files), files.__getitem__), 2)

    def test_a_domain_leaves_out_the_domains_it_excludes(self):
        files = nested_files()
        files['src/gui/features/terminal/CMakeLists.txt'] = 'telar_add_domain(gui features/terminal\n  EXCLUDE links screen)\n'
        layers = {'gui': ['foundation/text', 'features/terminal', 'features/terminal/screen', 'features/terminal/links', 'tests']}
        files['src/gui/features/terminal/terminal.cppm'] = 'export module telar.gui.features.terminal;\n'
        self.assertEqual(checker.check_domain_targets(layers, set(files), files.__getitem__), 3)


ROOTS = ['src/gui/features', 'src/gui/foundation']


def namespaces(files):
    return checker.check_module_namespaces(set(files), ROOTS, files.__getitem__)


class ModuleNamespaces(unittest.TestCase):
    def test_accepts_exports_into_the_namespace_of_the_name_or_below_it(self):
        self.assertEqual(namespaces({
            'src/gui/features/history/history.cppm': 'export module telar.gui.features.history;\n'
                                                     'export namespace telar::gui::features::history {\n  struct Query {};\n}\n'
                                                     'export {\n  namespace telar::gui::features::history::detail {\n    int depth();\n  }\n}\n',
            'src/gui/features/history/history-browser.cppm': 'export module telar.gui.features.history:browser;\n'
                                                             'export namespace telar::gui::features::history {\n  struct Page {};\n}\n',
        }), 2)

    def test_rejects_an_export_outside_it(self):
        with self.assertRaisesRegex(RuntimeError, r'exports into telar::gui; telar.gui.features.history exports into telar::gui::features::history'):
            namespaces({'src/gui/features/history/history.cppm': 'export module telar.gui.features.history;\n'
                                                                 'export namespace telar::gui {\n  struct Query {};\n}\n'})

    def test_ignores_modules_outside_the_roots_and_unexported_declarations(self):
        self.assertEqual(namespaces({
            'src/gui/core/metrics/metrics.cppm': 'export module telar.gui.core.metrics;\nexport namespace telar::gui {\n  struct Rect {};\n}\n',
            'src/gui/features/peek/peek.cppm': 'export module telar.gui.features.peek;\nnamespace telar::gui::detail {\n  int hidden();\n}\n'
                                               'export namespace telar::gui::features::peek {\n  int open();\n}\n',
        }), 1)


class InterfaceNames(unittest.TestCase):
    def test_an_interface_unit_or_a_partition_the_module_does_not_export(self):
        self.assertEqual(checker.interface_name('export module telar.gui.application;\n'), 'telar.gui.application')
        self.assertEqual(checker.interface_name('export module telar.gui.application:session;\n'), 'telar.gui.application:session')
        self.assertEqual(checker.interface_name('module;\n#include "a.hpp"\nmodule telar.gui.application:access;\n'),
                         'telar.gui.application:access')

    def test_an_implementation_unit_declares_no_interface(self):
        self.assertFalse(checker.interface_name('module telar.gui.application;\n'))


RULES = {
    'src/gui/features': ['telar.gui.foundation'],
    'src/gui/foundation': ['telar.gui.foundation'],
    'src/gui/application': ['telar.gui.foundation', 'telar.gui.features'],
    'src/gui/ui': ['telar.gui.foundation', 'telar.gui.application'],
}


def import_rules(files):
    return checker.check_import_rules(set(files), RULES, files.__getitem__)


class ImportRules(unittest.TestCase):
    def test_a_feature_imports_foundation_its_partitions_and_libraries(self):
        self.assertEqual(import_rules({
            'src/gui/features/history/history.cppm': 'export module telar.gui.features.history;\nimport std;\n'
                                                     'export import :browser;\nimport telar.gui.foundation.core;\nimport telar.base.memory;\n',
            'src/gui/features/history/history.cpp': 'module telar.gui.features.history;\nimport telar.gui.foundation.text;\n',
        }), 2)

    def test_rejects_a_feature_importing_another_feature_or_application(self):
        with self.assertRaisesRegex(RuntimeError, r'features/peek/peek.cppm imports telar.gui.features.activity; '
                                                  r'below src/gui/features a file imports only telar.gui.foundation'):
            import_rules({'src/gui/features/peek/peek.cppm': 'export module telar.gui.features.peek;\nimport telar.gui.features.activity;\n'})
        with self.assertRaisesRegex(RuntimeError, 'imports telar.gui.application'):
            import_rules({'src/gui/features/peek/peek.cpp': 'module telar.gui.features.peek;\nimport telar.gui.application;\n'})

    def test_ui_reaches_application_and_foundation_but_no_feature(self):
        self.assertEqual(import_rules({'src/gui/ui/app/history.cpp': '#include "x.hpp"\nimport telar.gui.application;\nimport telar.gui.foundation.core;\n'}), 1)
        with self.assertRaisesRegex(RuntimeError, r'ui/app/history.hpp imports telar.gui.features.history'):
            import_rules({'src/gui/ui/app/history.hpp': '#pragma once\nimport telar.gui.features.history;\n'})

    def test_a_test_imports_the_domain_it_checks_and_the_shared_support(self):
        self.assertEqual(import_rules({
            'src/gui/features/history/tests/cards_test.cpp': 'import telar.gui.features.history.cards;\n'
                                                             'import telar.gui.tests.json_fixture;\nimport telar.gui.foundation.core;\n',
        }), 1)
        with self.assertRaisesRegex(RuntimeError, r'cards_test.cpp imports telar.gui.features.palette'):
            import_rules({'src/gui/features/history/tests/cards_test.cpp': 'import telar.gui.features.palette;\n'})

    def test_ignores_files_outside_the_ruled_folders(self):
        self.assertEqual(import_rules({'src/gui/tests/history_test.cpp': 'import telar.gui.features.history;\n'}), 0)


LIBRARY_LAYERS = {'sys': [], 'base': ['sys'], 'tls': ['base'], 'testing': ['sys']}


def placed(extra):
    """The proxy domain over terminal and platform, with the tests of `extra`."""
    files = {
        'src/runtime/platform/CMakeLists.txt': 'telar_add_domain(runtime platform)\n',
        'src/runtime/terminal/CMakeLists.txt': 'telar_add_domain(runtime terminal DEPS platform)\n',
        'src/runtime/http/CMakeLists.txt': 'telar_add_domain(runtime http)\n',
        'src/runtime/proxy/CMakeLists.txt': 'telar_add_domain(runtime proxy\n  DEPS terminal telar::config)\n',
    }
    files.update(extra)
    return checker.check_test_placement(LAYERS, LIBRARY_LAYERS, set(files), files.__getitem__)


def test_unit(*imports):
    return ''.join(f'import {name};\n' for name in ('telar.testing', *imports))


GUI_LAYERS = {'gui': ['foundation/core', 'features/history', 'application', 'tests']}
UI_RULES = ('telar.gui.foundation', 'telar.gui.application', 'telar.gui.ui')


def placed_gui(extra):
    """The GUI's foundation, a feature over it and the application over both, with the tests of
    `extra`, its tests placed with its domains."""
    files = {
        'src/gui/foundation/core/CMakeLists.txt': 'telar_add_domain(gui foundation/core)\n',
        'src/gui/features/history/CMakeLists.txt': 'telar_add_domain(gui features/history DEPS foundation/core)\n',
        'src/gui/application/CMakeLists.txt': 'telar_add_domain(gui application DEPS features/history foundation/core)\n',
    }
    files.update(extra)
    with mock.patch.object(checker, 'DOMAIN_TESTS', ('runtime', 'cli', 'gui')):
        return checker.check_test_placement(GUI_LAYERS, LIBRARY_LAYERS, set(files), files.__getitem__, UI_RULES)


def ui_unit(headers, *imports):
    """A test unit that imports the ui/ module of the folder of each of `headers`."""
    return test_unit(*('telar.gui.' + name.rsplit('/', 1)[0].replace('/', '.') for name in headers), *imports)


class UiPlacement(unittest.TestCase):
    def test_a_ui_test_lives_in_the_deepest_folder_of_the_tree_it_checks_first(self):
        self.assertEqual(placed_gui({
            'src/gui/ui/app/chrome/tests/tabs_test.cpp': ui_unit(
                ['ui/app/chrome/tabs/strip.hpp', 'ui/app/chrome/bar.hpp', 'ui/design/controls/button.hpp']),
            'src/gui/ui/design/controls/tests/button_test.cpp': ui_unit(
                ['ui/design/controls/button.hpp', 'ui/kit/fonts/font.hpp'], 'telar.gui.foundation.core'),
            'src/gui/ui/app/tests/window_test.cpp': ui_unit(['ui/app/window.hpp', 'ui/app/panes/pane.hpp'], 'telar.gui.application'),
        }), 3)

    def test_a_ui_test_in_another_folder_names_the_right_one(self):
        with self.assertRaisesRegex(RuntimeError, r'it belongs in src/gui/ui/app/chrome/tabs/tests/'):
            placed_gui({'src/gui/ui/app/chrome/tests/tabs_test.cpp': ui_unit(['ui/app/chrome/tabs/strip.hpp'])})
        with self.assertRaisesRegex(RuntimeError, r'imports no module of ui/'):
            placed_gui({'src/gui/ui/app/tests/empty_test.cpp': ui_unit([])})

    def test_a_gui_integration_test_imports_what_ui_does_not(self):
        integration = ui_unit(['ui/app/window.hpp'], 'telar.gui.features.history.cards')
        self.assertEqual(placed_gui({'src/gui/tests/window_test.cpp': integration}), 1)
        with self.assertRaisesRegex(RuntimeError, r'it belongs in src/gui/ui/app/tests/'):
            placed_gui({'src/gui/tests/window_test.cpp': ui_unit(['ui/app/window.hpp'], 'telar.gui.application')})

    def test_a_shared_fixture_counts_by_what_it_imports(self):
        fixture = {'src/gui/tests/cards/cards.cppm': 'export module telar.gui.tests.cards;\nimport telar.gui.features.history.cards;\n'}
        self.assertEqual(placed_gui({**fixture, 'src/gui/tests/window_test.cpp': ui_unit(['ui/app/window.hpp'], 'telar.gui.tests.cards')}), 2)
        with self.assertRaisesRegex(RuntimeError, r'it belongs in src/gui/ui/app/tests/'):
            placed_gui({'src/gui/tests/plain/plain.cppm': 'export module telar.gui.tests.plain;\nimport telar.gui.foundation.core;\n',
                        'src/gui/tests/window_test.cpp': ui_unit(['ui/app/window.hpp'], 'telar.gui.tests.plain')})

    def test_a_domain_test_includes_no_ui_header(self):
        self.assertEqual(placed_gui({'src/gui/features/history/tests/cards_test.cpp': test_unit('telar.gui.features.history.cards')}), 1)
        with self.assertRaisesRegex(RuntimeError, r'imports modules of ui/, which no domain builds on'):
            placed_gui({'src/gui/application/tests/window_test.cpp': ui_unit(['ui/app/window.hpp'], 'telar.gui.application')})


class TestPlacement(unittest.TestCase):
    def test_accepts_a_domain_test_of_the_domain_and_what_it_builds_on(self):
        self.assertEqual(placed({
            'src/runtime/proxy/tests/relay_test.cpp': test_unit('telar.runtime.proxy.relay', 'telar.runtime.platform.socket', 'telar.base.text'),
            'src/runtime/proxy/tests/peer/peer.cppm': 'export module telar.runtime.proxy.tests.peer;\n' + test_unit('telar.runtime.terminal.grid'),
        }), 2)

    def test_rejects_a_domain_test_that_reaches_a_domain_its_domain_does_not_build_on(self):
        with self.assertRaisesRegex(RuntimeError, 'relay_test.cpp imports the http domain, which proxy does not build on: '
                                    'as an integration test it belongs in src/runtime/tests/'):
            placed({'src/runtime/proxy/tests/relay_test.cpp': test_unit('telar.runtime.proxy.relay', 'telar.runtime.http.message')})

    def test_accepts_an_integration_test_no_single_domain_holds(self):
        self.assertEqual(placed({
            'src/runtime/tests/flow_test.cpp': test_unit('telar.runtime.proxy.relay', 'telar.runtime.http.message'),
        }), 1)

    def test_rejects_an_integration_test_one_domain_holds(self):
        with self.assertRaisesRegex(RuntimeError, 'flow_test.cpp reaches only proxy and what it builds on: '
                                    'it belongs in src/runtime/proxy/tests/'):
            placed({'src/runtime/tests/flow_test.cpp': test_unit('telar.runtime.proxy.relay', 'telar.runtime.platform.socket')})
        with self.assertRaisesRegex(RuntimeError, 'imports no domain of runtime: it belongs with the library it checks'):
            placed({'src/runtime/tests/text_test.cpp': test_unit('telar.base.text')})

    def test_a_library_test_imports_what_the_library_builds_on(self):
        self.assertEqual(placed({'lib/tls/tests/tls_test.cpp': test_unit('telar.tls', 'telar.base.text', 'telar.sys.posix')}), 1)
        # A sibling the library does not build on lends its utilities.
        self.assertEqual(placed({'lib/tls/tests/tls_test.cpp': test_unit('telar.tls', 'telar.testing.socket_pair', 'telar.platform.fs')}), 1)
        with self.assertRaisesRegex(RuntimeError, 'tls_test.cpp imports telar.runtime.proxy.relay, which is no library'):
            placed({'lib/tls/tests/tls_test.cpp': test_unit('telar.tls', 'telar.runtime.proxy.relay')})
        with self.assertRaisesRegex(RuntimeError, 'base_test.cpp imports telar.tls, but lib/tls builds on lib/base'):
            placed({'lib/base/tests/base_test.cpp': test_unit('telar.base.text', 'telar.tls')})

    def test_rejects_a_test_outside_a_tests_folder(self):
        with self.assertRaisesRegex(RuntimeError, 'src/runtime/proxy/relay_test.cpp is a test outside a tests/ folder'):
            placed({'src/runtime/proxy/relay_test.cpp': test_unit('telar.runtime.proxy.relay')})

    def test_leaves_tbc_to_its_own_layout(self):
        self.assertEqual(placed({'lib/tbc/tests/spec/places.cpp': 'import telar.runtime.proxy.relay;\n'}), 0)

    def test_support_of_the_process_tests_is_no_test(self):
        self.assertEqual(placed({'src/runtime/tests/peer/peer.cppm': 'export module telar.runtime.tests.peer;\n'}), 1)


PUBLIC_INTERFACES = {
    'src/runtime/proxy/relay/relay.cppm': 'telar.runtime.proxy.relay',
    'src/runtime/proxy/policy/policy.cppm': 'telar.runtime.proxy.policy',
    'src/runtime/proxy/policy/policy-hosts.cppm': 'telar.runtime.proxy.policy:hosts',
    'src/runtime/tls/session/session.cppm': 'telar.runtime.tls.session',
    'src/runtime/proxy/tests/fake_peer/fake_peer.cppm': 'telar.runtime.proxy.tests.fake_peer',
    'lib/base/text/text.cppm': 'telar.base.text',
}


def exposed(public, sources):
    return checker.check_public_modules(public, PUBLIC_INTERFACES, sources)


class PublicModules(unittest.TestCase):
    def test_an_outside_import_needs_a_public_module(self):
        sources = {'src/runtime/runtime/runtime/runtime.cpp': 'import telar.runtime.proxy.relay;\nimport telar.base.text;\n'}
        public = {'src/runtime/proxy': ['telar.runtime.proxy.relay'], 'src/runtime/tls': [], 'lib/base': ['telar.base.text']}

        self.assertEqual(exposed(public, sources), {'lib': 1, 'src/runtime': 1})
        with self.assertRaisesRegex(RuntimeError, 'runtime.cpp imports telar.runtime.proxy.relay, which src/runtime/proxy does not make public'):
            exposed(public | {'src/runtime/proxy': []}, sources)

    def test_a_domain_imports_its_own_modules_freely(self):
        sources = {'src/runtime/proxy/relay/relay.cpp': 'module telar.runtime.proxy.relay;\nimport telar.runtime.proxy.policy;\nimport :hosts;\n'}

        self.assertEqual(exposed({'src/runtime/proxy': [], 'src/runtime/tls': [], 'lib/base': []}, sources),
                         {'lib': 0, 'src/runtime': 0})

    def test_a_folder_of_several_domains_shares_one_list(self):
        sources = {'src/runtime/traffic/proxy/relay/relay.cpp': 'import telar.runtime.tls.session;\n',
                   'src/runtime/runtime/runtime/runtime.cpp': 'import telar.runtime.proxy.relay;\n'}
        interfaces = {'src/runtime/traffic/proxy/relay/relay.cppm': 'telar.runtime.proxy.relay',
                      'src/runtime/traffic/tls/session/session.cppm': 'telar.runtime.tls.session'}

        self.assertEqual(checker.check_public_modules({'src/runtime/traffic': ['telar.runtime.proxy.relay']}, interfaces, sources),
                         {'src/runtime': 1})

    def test_the_folders_own_module_is_public_unlisted(self):
        sources = {'src/runtime/server/server.cpp': 'import telar.runtime.proxy;\n'}
        interfaces = {'src/runtime/proxy/proxy.cppm': 'telar.runtime.proxy'}

        self.assertEqual(checker.check_public_modules({'src/runtime/proxy': []}, interfaces, sources), {'src/runtime': 1})
        with self.assertRaisesRegex(RuntimeError, 'telar.runtime.proxy is the own module of src/runtime/proxy, public without a listing'):
            checker.check_public_modules({'src/runtime/proxy': ['telar.runtime.proxy']}, interfaces, sources)

    def test_a_public_module_nothing_outside_imports_leaves_the_list(self):
        with self.assertRaisesRegex(RuntimeError, 'telar.runtime.tls.session is public in src/runtime/tls, but nothing outside imports it'):
            exposed({'src/runtime/proxy': [], 'src/runtime/tls': ['telar.runtime.tls.session'], 'lib/base': []}, {})

    def test_tests_and_tools_reach_what_a_domain_hides(self):
        sources = {'src/runtime/tests/flow_test.cpp': 'import telar.runtime.proxy.policy;\n',
                   'src/runtime/tools/probe.cpp': 'import telar.runtime.tls.session;\n',
                   'src/runtime/tls/tests/session_test.cpp': 'import telar.runtime.proxy.tests.fake_peer;\n'}

        self.assertEqual(exposed({'src/runtime/proxy': [], 'src/runtime/tls': [], 'lib/base': []}, sources),
                         {'lib': 0, 'src/runtime': 0})

    def test_reads_code_only(self):
        sources = {'src/runtime/runtime/runtime/runtime.cpp': '// import telar.runtime.proxy.relay;\n'}

        self.assertEqual(exposed({'src/runtime/proxy': [], 'src/runtime/tls': [], 'lib/base': []}, sources),
                         {'lib': 0, 'src/runtime': 0})

    def test_every_module_lies_in_a_sealed_folder(self):
        with self.assertRaisesRegex(RuntimeError, 'src/runtime/tls/session/session.cppm lies in no folder of public_modules'):
            exposed({'src/runtime/proxy': [], 'lib/base': []}, {})



class EntryTable(unittest.TestCase):
    LISTS = {'src/runtime/dispatch/entry_table/CMakeLists.txt': 'telar_add_entry_table(dispatch/entry_table)\n',
             'src/runtime/resources/history/CMakeLists.txt': 'telar_add_domain(runtime resources/history)\ntelar_add_entry(history query)\n'}

    def test_the_table_imports_dispatch_and_every_declaration(self):
        files = {*self.LISTS, 'src/runtime/resources/history/query/query.cppm'}

        self.assertEqual(checker.generated_modules(files, self.LISTS.get),
                         {'telar.runtime.dispatch.entry_table': {'telar.runtime.dispatch', 'telar.runtime.resources.history.query'}})

    def test_an_entry_needs_its_declaration(self):
        with self.assertRaisesRegex(RuntimeError, 'has no declaration src/runtime/resources/history/query/query.cppm'):
            checker.generated_modules(set(self.LISTS), self.LISTS.get)


class ResourceNames(unittest.TestCase):
    def check(self, files):
        return checker.check_resource_names(set(files), ['src/runtime/resources'], files.get)

    def test_a_module_is_its_folder_namespace_and_main_type(self):
        files = {'src/runtime/resources/panes/processes/processes.cppm':
                 'export module telar.runtime.resources.panes.processes;\nexport namespace telar::runtime::resources::panes {\n  class Processes {};\n}\n'}

        self.assertEqual(self.check(files), 1)

    def test_rejects_a_module_without_its_main_type_or_outside_its_namespace(self):
        files = {'src/runtime/resources/panes/processes/processes.cppm':
                 'export module telar.runtime.resources.panes.processes;\nexport namespace telar::runtime {\n  class Panes {};\n}\n'}

        with self.assertRaisesRegex(RuntimeError, 'exports into telar::runtime; telar.runtime.resources.panes.processes exports into telar::runtime::resources::panes'):
            self.check(files)
        with self.assertRaisesRegex(RuntimeError, 'declares no telar::runtime::resources::panes::Processes'):
            self.check(files)

    def test_rejects_a_role_in_a_folder_or_a_type(self):
        with self.assertRaisesRegex(RuntimeError, 'the folder media_service names a role'):
            self.check({'src/runtime/resources/panes/media_service/media_service.cpp': 'module telar.runtime.resources.panes.media_service;\n'})
        with self.assertRaisesRegex(RuntimeError, 'PaneService names a role'):
            self.check({'src/runtime/resources/panes/open/open.cpp': 'module telar.runtime.resources.panes.open;\nclass PaneService {};\n'})


class CommonAncestor(unittest.TestCase):
    INTERFACES = {'src/runtime/host/probe/probe.cppm': 'telar.runtime.host.probe',
                  'src/runtime/resources/panes/panes.cppm': 'telar.runtime.resources.panes',
                  'src/runtime/resources/panes/open/open.cppm': 'telar.runtime.resources.panes.open',
                  'src/runtime/resources/agents/list/list.cppm': 'telar.runtime.resources.agents.list'}
    RULE = {'folders': ['src/runtime']}

    def check(self, sources, generated={}):
        return checker.check_common_ancestor(self.INTERFACES, sources, self.RULE, generated)

    def test_a_module_lives_in_the_deepest_folder_of_its_importers(self):
        sources = {'src/runtime/resources/panes/open/open.cpp': 'module telar.runtime.resources.panes.open;\nimport telar.runtime.host.probe;\n',
                   'src/runtime/resources/agents/list/list.cpp': 'module telar.runtime.resources.agents.list;\nimport telar.runtime.resources.panes;\n',
                   'src/runtime/server/server/server.cpp': 'import telar.runtime.resources.panes.open;\n'}

        with self.assertRaisesRegex(RuntimeError, 'telar.runtime.host.probe lives in src/runtime/host/probe, above src/runtime/resources/panes/open, '
                                                  'which holds all its importers: tools/move-cpp-domain.py runtime host/probe=resources/panes/open/probe'):
            self.check(sources, {'telar.runtime.dispatch.entry_table': {'telar.runtime.resources.agents.list'}})

    def test_what_several_resources_import_lives_above_resources(self):
        sources = {'src/runtime/resources/panes/open/open.cpp': 'module telar.runtime.resources.panes.open;\nimport telar.runtime.host.probe;\nimport telar.runtime.resources.panes;\n',
                   'src/runtime/resources/agents/list/list.cpp': 'module telar.runtime.resources.agents.list;\nimport telar.runtime.host.probe;\nimport telar.runtime.resources.panes;\n',
                  }

        self.assertEqual(self.check(sources, {'telar.runtime.dispatch.entry_table': {'telar.runtime.resources.agents.list', 'telar.runtime.resources.panes.open'}}),
                         'every module in the folder of its importers')

    def test_the_composition_does_not_place_what_it_imports(self):
        sources = {'src/runtime/resources/panes/open/open.cpp': 'module telar.runtime.resources.panes.open;\nimport telar.runtime.resources.panes;\n',
                   'src/runtime/resources/agents/list/list.cpp': 'module telar.runtime.resources.agents.list;\n',
                   'src/runtime/server/server/server.cpp': 'import telar.runtime.host.probe;\nimport telar.runtime.resources.panes.open;\nimport telar.runtime.resources.agents.list;\n'}
        rule = dict(self.RULE, composition=['src/runtime/server'])

        self.assertEqual(checker.check_common_ancestor(self.INTERFACES, sources, rule, {}), 'every module in the folder of its importers')
        with self.assertRaisesRegex(RuntimeError, 'telar.runtime.host.probe lives in src/runtime/host/probe, above src/runtime/server/server'):
            self.check(sources)

    def test_a_generated_module_lives_where_its_generator_puts_it(self):
        interfaces = dict(self.INTERFACES, **{'src/runtime/dispatch/entry_table/entry_table.cppm': 'telar.runtime.dispatch.entry_table'})
        sources = {'src/runtime/resources/panes/open/open.cpp': 'module telar.runtime.resources.panes.open;\nimport telar.runtime.host.probe;\nimport telar.runtime.resources.panes;\n',
                   'src/runtime/resources/agents/list/list.cpp': 'module telar.runtime.resources.agents.list;\nimport telar.runtime.host.probe;\n',
                   'src/runtime/server/server/server.cpp': 'import telar.runtime.dispatch.entry_table;\n'}

        self.assertEqual(checker.check_common_ancestor(interfaces, sources, self.RULE, {'telar.runtime.dispatch.entry_table': {'telar.runtime.resources.panes.open', 'telar.runtime.resources.agents.list'}}),
                         'every module in the folder of its importers')

    def test_an_entry_stays_in_its_entry_whoever_imports_it(self):
        sources = {'src/runtime/resources/panes/open/open.cpp': 'module telar.runtime.resources.panes.open;\nimport telar.runtime.host.probe;\nimport telar.runtime.resources.panes;\n',
                   'src/runtime/resources/panes/other/other.cpp': 'module telar.runtime.resources.panes.other;\nimport telar.runtime.resources.panes.open;\n',
                   'src/runtime/resources/agents/list/list.cpp': 'module telar.runtime.resources.agents.list;\nimport telar.runtime.host.probe;\n'}
        interfaces = dict(self.INTERFACES, **{'src/runtime/resources/panes/other/other.cppm': 'telar.runtime.resources.panes.other'})

        self.assertEqual(checker.check_common_ancestor(interfaces, sources, self.RULE, {'telar.runtime.dispatch.entry_table': {'telar.runtime.resources.panes.open', 'telar.runtime.resources.panes.other', 'telar.runtime.resources.agents.list'}}),
                         'every module in the folder of its importers')

    def test_a_resource_imports_another_only_through_its_interface(self):
        sources = {'src/runtime/resources/agents/list/list.cpp': 'module telar.runtime.resources.agents.list;\nimport telar.runtime.resources.panes.open;\nimport telar.runtime.host.probe;\n',
                   'src/runtime/resources/panes/open/open.cpp': 'module telar.runtime.resources.panes.open;\nimport telar.runtime.host.probe;\nimport telar.runtime.resources.panes;\n'}

        with self.assertRaisesRegex(RuntimeError, 'resources/agents/list imports telar.runtime.resources.panes.open, which is not the public interface of resources/panes'):
            self.check(sources)

    def test_a_module_nobody_imports_is_dead_unless_the_table_lists_it(self):
        with self.assertRaisesRegex(RuntimeError, 'telar.runtime.host.probe has no importer'):
            self.check({})


if __name__ == '__main__':
    unittest.main()
