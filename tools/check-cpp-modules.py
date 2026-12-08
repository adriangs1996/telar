#!/usr/bin/env python3
"""Check module ownership and paths, import cycles, re-exports, unused imports and the documented
textual boundaries."""
import argparse
import collections
import functools
import graphlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import subprocess

ROOT = Path(__file__).resolve().parents[1]
SCOPES = ('lib/', 'src/runtime/', 'src/cli/',
          'src/gui/', 'src/gateway/')
# The first segment after `telar.` that names a process tree in src/; any other module is a library.
PROCESSES = {'runtime': 'src/runtime', 'gui': 'src/gui', 'cli': 'src/cli'}
PLATFORMS = ('linux', 'macos')
# Clang predefines these as object-like macros in the GNU modes, which CMake gives a
# consumer of the installed package by default (-std=gnu++23), and a macro cannot be
# a module name component there.
GNU_MACROS = {'linux', 'unix'}
# Rule 5 checks every source in SCOPES except those under a tests/ or tools/ folder and those
# under these directories. Only whole directories leave the rule.
#
# The standalone TBC tool builds its private modules with the selected Clang/LLVM SDK. Its
# standard headers must match that SDK's ABI. Telar's sources stay in the rule when they use TBC.
#
# lib/testing is test code like the tests/ folders: its fixtures reach the sockets and allocators
# under test through the system headers the tests include.
OUTSIDE_RULE_5 = ('lib/tbc/', 'lib/testing/')


def main():
    argparse.ArgumentParser(description=__doc__).parse_args()

    inventory = json.loads((ROOT / 'docs/build/modules.json').read_text())
    files = subprocess.check_output(['git', 'ls-files', '--cached', '--others', '--exclude-standard'],
                                    cwd=ROOT, text=True).splitlines()
    owned = {name for name in files if name.startswith(SCOPES) and (ROOT / name).is_file()}
    units = {name: (ROOT / name).read_bytes() for name in owned if name.endswith(IMPORTING_SUFFIXES)}
    sources = {name: (ROOT / name).read_text() for name in sorted(owned) if name.endswith('.cppm')}
    interfaces = interface_inventory(sources)
    provided = provided_names(sources, interfaces, inventory['implicit_uses'])

    headers = {name for name in owned if name.endswith(('.h', '.hpp'))}
    check_textual_boundaries(headers, owned, inventory['macro_headers'], inventory['textual_boundaries'])
    graph = {}
    for source, text in sources.items():
        name = interfaces[source]
        if name in graph:
            raise RuntimeError('Rule 1: a second unit declares the module of ' + source)
        if GNU_MACROS & set(name.replace(':', '.').split('.')):
            raise RuntimeError(f'{source} names {name}, but a GNU mode predefines one of its components as a macro')
        graph[name] = imports_of(name, text)
        if '#include' in text and not text.startswith('module;'):
            raise RuntimeError('Textual dependencies need a global fragment: ' + source)
    generated = generated_modules(owned, lambda path: (ROOT / path).read_text())
    graph.update(generated)
    # Where a generated module would live, for the rules that place a module by its folder.
    placed_interfaces = {**interfaces,
                         **{f'{module_folder(name)}/{name.rsplit(".", 1)[-1]}.cppm': name for name in generated}}
    check_module_paths(owned)
    check_import_rules(owned, inventory.get('import_rules', {}),
                       lambda path: (ROOT / path).read_text(errors='replace'))
    namespaced = check_module_namespaces(owned, inventory.get('namespaced_folders', []),
                                         lambda path: (ROOT / path).read_text(errors='replace'))
    imports = unit_imports(owned, graph)
    check_library_layers(inventory['library_layers'], interfaces, imports)
    layers = process_layers(owned, lambda path: (ROOT / path).read_text(), inventory['process_tops'], generated, imports)
    check_process_layers(layers, imports)
    domains = check_domain_targets(layers, owned, lambda path: (ROOT / path).read_text())
    tests = check_test_placement(layers, inventory['library_layers'], owned,
                                 lambda path: (ROOT / path).read_text(errors='replace'),
                                 inventory.get('import_rules', {}).get('src/gui/ui', ()))
    check_cycles(imports)
    exposed = check_public_modules(inventory['public_modules'], placed_interfaces,
                                   {name: text.decode(errors='replace') for name, text in units.items()})
    check_includes(owned, inventory['macro_headers'], inventory['header_owners'], inventory['shared_headers'])
    owned = check_header_owners(inventory['header_owners'], owned_units(owned))
    check_reexports(sources)
    check_unused_imports(units, provided)
    named = check_resource_names(units.keys() | interfaces.keys(), inventory.get('typed_folders', []),
                                 lambda path: (ROOT / path).read_text(errors='replace'))
    placed = check_common_ancestor(placed_interfaces, {name: text.decode(errors='replace') for name, text in units.items()},
                                   inventory.get('ancestor_rule', {}), generated)
    print(f'{len(graph)} module interfaces, acyclic imports, none upward, '
          f'{domains} domain targets depending on what they import, '
          f'{tests} tests placed with what they check, '
          f'{len(headers)} justified textual boundaries, no textual include, '
          f'{owned} headers reached only through their owner module, no re-export, no unused import, '
          f'{namespaced} modules exporting into the namespace of their name, '
          f'{named} modules of a resource named for what they hold, {placed}, '
          f'{sum(exposed.values())} modules public outside their domain ('
          + ', '.join(f'{folder} {count}' for folder, count in exposed.items()) + ')')


IMPORT_RE = re.compile(r'^(?:export )?import ([\w.:]+);', re.M)
INTERFACE_RE = re.compile(r'^(?:export module ([\w.:]+)|module ([\w.]+:[\w.]+));', re.M)


def interface_inventory(sources):
    """Rule 1: the module each .cppm of `sources` (path to text) declares, which its path names."""
    interfaces = {}
    for path, text in sources.items():
        interfaces[path] = interface_name(text)
        if not interfaces[path]:
            raise RuntimeError(f'Rule 1: {path} declares no module interface')

    return interfaces


def interface_name(text):
    """The module unit a .cppm declares: an interface unit, or a partition the module does not
    export (`module telar.gui.application:access;`), which only the module's own units import."""
    match = INTERFACE_RE.search(text)
    return match and (match[1] or match[2])


def imports_of(name, text):
    """The modules a unit of `name` imports, with its partitions spelled in full."""
    dependencies = IMPORT_RE.findall(text)

    # The toolchain's libc++ provides std.
    return {name.split(':')[0] + item if item.startswith(':') else item for item in dependencies} - {'std'}


def unit_imports(files, graph):
    """The imports of each module, its implementation units included: an import in a .cpp
    still ties the module to the component it imports."""
    imports = {name: set(dependencies) for name, dependencies in graph.items()}
    for path in sorted(name for name in files if name.endswith('.cpp')):
        text = COMMENTS_RE.sub('', (ROOT / path).read_text(errors='replace'))
        match = DECLARATION_RE.search(text)
        if not match:
            continue

        name = f'{match[2]}:{match[3]}' if match[3] else match[2]
        imports.setdefault(name, set()).update(imports_of(name, text))

    for name, dependencies in imports.items():
        for dependency in dependencies:
            if dependency not in graph:
                raise RuntimeError(f'Missing provider: {dependency}, imported by {name}')

    return imports


def check_cycles(imports):
    """No module reaches itself through imports, implementation units included: the build
    orders them, but the two modules still depend on each other."""
    visited, active = set(), []

    def visit(name):
        if name in active:
            raise RuntimeError('Module cycle: ' + ' -> '.join([*active[active.index(name):], name]))
        if name in visited:
            return

        active.append(name)
        for dependency in sorted(imports.get(name, ())):
            visit(dependency)

        active.pop()
        visited.add(name)

    for name in sorted(imports):
        visit(name)


INCLUDE_ROOTS = [str(path.relative_to(ROOT)) for path in sorted(ROOT.glob('lib/*/include*'))]
INCLUDE_RE = re.compile(r'^\s*#\s*include\s+"([^"]+)"', re.M)


def resolve(including, spelling):
    service = re.match(r'src/[^/]+', including)
    for base in [str(Path(including).parent)] + ([service[0]] if service else []) + INCLUDE_ROOTS:
        candidate = os.path.normpath(os.path.join(base, spelling))
        if (ROOT / candidate).is_file():
            return candidate
    return None


def global_fragment(text):
    match = re.search(r'^(?:export )?module [\w.:]+;', text, re.M) if text.startswith('module;') else None
    return text[:match.start()] if match else ''


def check_library_layers(layers, interfaces, imports):
    """`library_layers` in modules.json lists the libraries each library's modules may import,
    lowest layer first. A library reaching a higher one, or a sibling it does not list, rebuilds
    and drags in more than it uses."""
    library_of = {}
    for source, name in interfaces.items():
        match = re.match(r'lib/([^/]+)/', source)
        if match:
            library_of[name.split(':')[0]] = match[1]
    for name, library in library_of.items():
        if library not in layers:
            raise RuntimeError(f'Place {library} in library_layers before {name} imports anything')
    for name, dependencies in imports.items():
        library = library_of.get(name.split(':')[0])
        if library is None:
            continue
        # A library's test support may import the harness, which no library builds on.
        extra = {'testing'} if '.tests.' in name else set()
        for dependency in dependencies:
            target = library_of.get(dependency.split(':')[0])
            if target and target != library and target not in layers[library] and target not in extra:
                raise RuntimeError(f'{name} imports {dependency}: {library} may not depend on {target}')


def component(name, layers):
    """`lib/<library>` for a library module. For a process module, `<process>/<domain>`: the
    longest folder of `layers` (process_layers) that holds the module, so a domain may be nested
    (`gui/features/terminal/links`); a module below none of them names its top folder."""
    parts = name.split(':')[0].split('.')
    if parts[1] not in PROCESSES:
        return f'lib/{parts[1]}'

    path = parts[2:]
    domains = set(layers.get(parts[1], ()))
    for end in range(len(path), 0, -1):
        if '/'.join(path[:end]) in domains:
            return f'{parts[1]}/' + '/'.join(path[:end])
    return f'{parts[1]}/{parts[2]}'


def process_layers(files, read, tops, generated, imports):
    """Rule 2: the components of each process, lowest first: its domains, the telar_add_domain
    calls and the entry tables, in the topological order of what their modules import, then the
    folders `process_tops` in modules.json places above every domain. Rule 7 keeps each domain's
    DEPS equal to those imports."""
    domains = {process: set() for process in PROCESSES}
    for path in sorted(name for name in files if name.endswith('CMakeLists.txt')):
        for process, domain, _ in domain_declarations(path, read(path)):
            domains[process].add(domain)
    for table in generated:
        domains[table.split('.')[1]].add('/'.join(table.split('.')[2:]))

    graphs = {process: {domain: set() for domain in sorted(found)} for process, found in domains.items()}
    for name, dependencies in imports.items():
        source = component(name, domains)
        process, _, domain = source.partition('/')
        if domain not in graphs.get(process, {}):
            continue
        for dependency in dependencies:
            target = component(dependency, domains)
            if target != source and target.startswith(process + '/') and target[len(process) + 1:] in graphs[process]:
                graphs[process][domain].add(target[len(process) + 1:])

    layers = {}
    for process, graph in graphs.items():
        try:
            layers[process] = [*graphlib.TopologicalSorter({domain: sorted(graph[domain]) for domain in graph}).static_order(),
                               *tops.get(process, ())]
        except graphlib.CycleError as error:
            raise RuntimeError(f'Rule 2: domains of {process} import each other: ' + ' -> '.join(error.args[1])) from None

    return layers


def check_process_layers(layers, imports):
    """Rule 2: a module imports only downward. Libraries sit below every process, and
    `layers` (process_layers) orders the components of each process, lowest first. A process
    reaches only libraries and its own components."""
    position = {f'{process}/{folder}': index
                for process, folders in layers.items() for index, folder in enumerate(folders)}
    unplaced = {component(name, layers) for name in imports} - position.keys()
    unplaced = sorted(name for name in unplaced if not name.startswith('lib/'))
    if unplaced:
        raise RuntimeError('Rule 2: make each folder a domain (telar_add_domain) or list it in process_tops: ' + ', '.join(unplaced))

    def downward(source, target):
        upper, lower = component(source, layers), component(target, layers)
        if lower.startswith('lib/'):
            return True
        if upper.startswith('lib/') or upper.split('/')[0] != lower.split('/')[0]:
            return False

        return position[lower] <= position[upper]

    upward = sorted(f'{name} -> {dependency} imports upward'
                    for name, dependencies in imports.items() for dependency in dependencies
                    if not downward(name, dependency))
    if upward:
        raise RuntimeError('Rule 2: imports against the layer order:\n  ' + '\n  '.join(upward))


DOMAIN_CALL_RE = re.compile(r'\btelar_add_domain\(([^()]*)\)')
DOMAIN_KEYWORDS = {'SOURCES', 'MACOS_SOURCES', 'LINUX_SOURCES', 'INCLUDES', 'DEPS', 'CHECKS', 'EXCLUDE'}
DOMAIN_FILES = ('SOURCES', 'MACOS_SOURCES', 'LINUX_SOURCES')
# What telar_modules leaves out of a target's module interfaces.
UNBUILT_FOLDER_RE = re.compile(r'/(tests|tools|vendor|out(-[^/]*)?|CMakeFiles)/')


def domain_declarations(path, text):
    """The telar_add_domain calls of a CMakeLists.txt: (process, domain, {keyword: [argument]})."""
    text = re.sub(r'#[^\n]*', '', text)
    declarations = []
    for call in DOMAIN_CALL_RE.finditer(text):
        process, domain, *rest = call[1].split()
        arguments, keyword = {}, None
        for token in rest:
            if token in DOMAIN_KEYWORDS:
                keyword = token
                arguments.setdefault(keyword, [])
            elif keyword is None:
                raise RuntimeError(f'{path}: telar_add_domain({process} {domain}) has an argument before its first keyword')
            else:
                arguments[keyword].append(token)
        declarations.append((process, domain, arguments))

    return declarations


def check_domain_targets(layers, files, read):
    """Rule 7: a domain target (telar_add_domain) declares in DEPS exactly the domains of its
    process that its files import: the module interfaces below its folder and its sources.
    A domain imported but missing from DEPS builds only while another dependency happens to bring it,
    and one declared but not imported relinks the target for nothing. DEPS entries that name
    a target rather than a domain (telar::config) are not checked. A domain may be a nested
    folder (`features/terminal/links`); EXCLUDE leaves out the folders below it that are
    domains of their own."""
    errors, count = [], 0
    for path in sorted(name for name in files if name.endswith('CMakeLists.txt')):
        for process, domain, arguments in domain_declarations(path, read(path)):
            count += 1
            folder = f'src/{process}/{domain}'
            where = f'{path}: telar_add_domain({process} {domain})'
            if path != f'{folder}/CMakeLists.txt':
                errors.append(f'{where} belongs in {folder}/CMakeLists.txt')
                continue
            order = layers[process]
            declared = [name for name in arguments.get('DEPS', []) if re.fullmatch(r'[a-z0-9_]+(/[a-z0-9_]+)*', name)]
            for name in declared:
                if name not in order:
                    errors.append(f'{where} depends on {name}, which is no domain of {process}')

            excluded = tuple(f'{folder}/{name}/' for name in arguments.get('EXCLUDE', []))
            compiled = [name for name in files if name.startswith(folder + '/') and name.endswith('.cppm')
                        and not UNBUILT_FOLDER_RE.search(name[len(folder):]) and not name.startswith(excluded)]
            compiled += [f'{folder}/{name}' for keyword in DOMAIN_FILES for name in arguments.get(keyword, [])
                         if '$' not in name]
            compiled += [f'{folder}/{entry}/{entry}.cpp' for entry in entry_calls(read(path))
                         if f'{folder}/{entry}/{entry}.cpp' in files]
            imported = {}
            for source in sorted(set(compiled)):
                text = COMMENTS_RE.sub('', read(source))
                declaration = DECLARATION_RE.search(text)
                for name in imports_of(declaration[2] if declaration else '', text):
                    owner = component(name, layers)
                    if owner.startswith(f'{process}/') and owner != f'{process}/{domain}':
                        imported.setdefault(owner[len(process) + 1:], f'{source} imports {name}')
            for name in sorted(imported.keys() - set(declared), key=order.index):
                errors.append(f'{where} does not depend on {name}, but {imported[name]}')
            for name in sorted(set(declared) & set(order) - imported.keys()):
                errors.append(f'{where} depends on {name}, which none of its files imports')
    if errors:
        raise RuntimeError('Rule 7: domain targets against their imports:\n  ' + '\n  '.join(errors))

    return count


ENTRY_CALL_RE = re.compile(r'\btelar_add_entry\(\s*(\w+)\s+(\w+)\s*\)')
ENTRY_TABLE_RE = re.compile(r'\btelar_add_entry_table\(\s*([\w/]+)\s*\)')


def entry_calls(text):
    """The entries a CMakeLists.txt declares with telar_add_entry(<resource> <entry>)."""
    return [entry for _, entry in ENTRY_CALL_RE.findall(re.sub(r'#[^\n]*', '', text))]


def generated_modules(files, read):
    """The modules the configure writes, with what they import: the entry table of a process,
    telar_add_entry_table(<domain>), imports the dispatch module and every entry's declaration
    that a telar_add_entry(<resource> <entry>) of the process names. A declaration it names must
    exist where the entry's folder says."""
    generated, errors = {}, []
    lists = sorted(name for name in files if name.endswith('CMakeLists.txt'))
    for process, root in PROCESSES.items():
        tables = [(path, match) for path in lists if path.startswith(root + '/')
                  for match in ENTRY_TABLE_RE.findall(re.sub(r'#[^\n]*', '', read(path)))]
        if not tables:
            continue
        entries = set()
        for path in lists:
            if not path.startswith(root + '/'):
                continue
            for resource, entry in ENTRY_CALL_RE.findall(re.sub(r'#[^\n]*', '', read(path))):
                declaration = f'{root}/resources/{resource}/{entry}/{entry}.cppm'
                if path != f'{root}/resources/{resource}/CMakeLists.txt':
                    errors.append(f'{path}: telar_add_entry({resource} {entry}) belongs in {root}/resources/{resource}/CMakeLists.txt')
                elif declaration not in files:
                    errors.append(f'{path}: telar_add_entry({resource} {entry}) has no declaration {declaration}')
                entries.add(f'telar.{process}.resources.{resource}.{entry}')
        for _, domain in tables:
            generated[f'telar.{process}.' + domain.replace('/', '.')] = {f'telar.{process}.dispatch', *entries}
    if errors:
        raise RuntimeError('Entries without their declaration:\n  ' + '\n  '.join(errors))

    return generated


# Words that name a role, not what a folder holds or a type is.
BANNED_FOLDER_WORDS = {'core', 'common', 'shared', 'utils', 'kernel', 'engine', 'engines', 'service', 'manager', 'model', 'api'}
BANNED_TYPE_RE = re.compile(r'\b(?:class|struct|union|enum(?:[ \t]+class)?)[ \t]+(?:\[\[[^\]]*\]\][ \t]*)?(\w+(?:Service|Manager|Helper))\b'
                            r'|\busing[ \t]+(\w+(?:Service|Manager|Helper))[ \t]*=')


def pascal(name):
    return ''.join(word[:1].upper() + word[1:] for word in name.split('_'))


def check_resource_names(files, roots, read):
    """Rule 12: below a folder of `typed_folders` (src/runtime/resources, src/runtime/state) a
    folder is named for what it holds, never for its role (core, common, shared, utils, kernel,
    engine(s), service, manager, model, api), no type ends in Service, Manager or Helper, and the
    folder is the module, the namespace and the main type: resources/history/database is
    telar.runtime.resources.history.database, which exports into telar::runtime::resources::history
    and declares Database there; a module of functions alone declares no type."""
    errors, count = [], 0
    for path in sorted(name for name in files if name.startswith(tuple(root + '/' for root in roots))):
        root = next(root for root in roots if path.startswith(root + '/'))
        folders = PurePosixPath(path[len(root) + 1:]).parent.parts
        for folder in folders:
            banned = BANNED_FOLDER_WORDS & set(folder.split('_'))
            if banned:
                errors.append(f'{path}: the folder {folder} names a role ({", ".join(sorted(banned))}); name it for what it holds')
                break
        if not path.endswith(('.cppm', '.cpp')):
            continue
        text = COMMENTS_RE.sub('', read(path))
        for match in BANNED_TYPE_RE.finditer(text):
            errors.append(f'{path}: {match[1] or match[2]} names a role; name the type for what it is or holds')
        declared = DECLARATION_RE.search(text)
        if not path.endswith('.cppm') or not declared or not declared[1] or declared[3] or '/tests/' in path:
            continue
        count += 1
        parts = declared[2].split('.')
        expected, main = '::'.join(parts[:-1]), pascal(parts[-1])
        for used in sorted(exported_namespaces(tokens(read(path)))):
            if used != expected and not used.startswith(expected + '::'):
                errors.append(f'{path} exports into {used or "the global namespace"}; {declared[2]} exports into {expected}')
        # A module of functions alone has no main type to name.
        declares_types = re.search(r'^\s*(?:export\s+)?(?:template\s*<[^>]*>\s*)?(?:class|struct|concept)\b', text, re.M)
        if declares_types and not re.search(rf'\b(?:class|struct|concept|using)[ \t]+(?:\[\[[^\]]*\]\][ \t]*)*{main}\b', text):
            errors.append(f'{path}: {declared[2]} declares no {expected}::{main}, the type its folder names')
    if errors:
        raise RuntimeError('Rule 12: names against docs/code-style.md, Naming:\n  ' + '\n  '.join(errors))

    return count


def check_common_ancestor(interfaces, sources, rule, generated):
    """Rule 11: in a folder of `ancestor_rule.folders` a module lives in the deepest folder that
    holds every unit that imports it, tests and tools aside: one entry's module inside the entry,
    one resource's in the resource, several resources' above them: resources/ holds resources
    alone, so what several share lives in state/ or a folder of its own. A unit of a resource
    imports of another resource only its public interface, resources/<r>/<r>.cppm; a module nobody
    imports is dead. A generated module lives where its generator puts it and does not place what
    it imports: the entry table reaches every entry's declaration, which lives in its entry,
    resources/<r>/<e>, whoever else imports it, though only through its resource's rule. Nor
    does the composition, `ancestor_rule.composition`: it builds every domain from its top module,
    which stays with its domain: what the composition alone imports is placed by nothing."""
    folders = tuple(rule['folders'])
    composition = tuple(folder + '/' for folder in rule.get('composition', ()))
    by_module = {name.split(':')[0]: PurePosixPath(path).parent for path, name in interfaces.items() if ':' not in name}
    importers = collections.defaultdict(set)
    for path, text in sources.items():
        if UNBUILT_FOLDER_RE.search('/' + path) or not path.startswith('src/'):
            continue
        clean = COMMENTS_RE.sub('', text)
        declared = DECLARATION_RE.search(clean)
        own = declared[2] if declared else None
        for name in IMPORT_RE.findall(clean):
            name = (own or '') + name if name.startswith(':') else name.split(':')[0]
            if name != own and name in by_module:
                importers[name].add(PurePosixPath(path).parent)

    resources = [f'{folder}/resources/' for folder in folders]
    entries = set().union(*generated.values())
    problems = []
    for name, folder in sorted(by_module.items()):
        if not str(folder).startswith(folders) or UNBUILT_FOLDER_RE.search('/' + str(folder) + '/'):
            continue
        found = importers.get(name, set())
        if name in generated or (not found and name in entries):
            continue
        if not found:
            problems.append(f'{name} has no importer outside tests and tools; delete it or use it')
            continue
        if composition and all((str(place) + '/').startswith(composition) for place in found):
            continue
        common = PurePosixPath(os.path.commonpath([str(place) for place in found]))
        if str(common) + '/' in resources:
            common = common.parent
        if name not in entries and not (str(common) + '/').startswith(str(folder) + '/') and not str(folder).startswith(str(common) + '/'):
            target = common / folder.name
            relative = lambda place: str(place)[len('src/runtime/'):]
            problems.append(f'{name} lives in {folder}, above {common}, which holds all its importers: '
                            f'tools/move-cpp-domain.py runtime {relative(folder)}={relative(target)}')
        for place in found:
            for root in resources:
                if not str(place).startswith(root) or not str(folder).startswith(root):
                    continue
                mine, theirs = str(place)[len(root):].split('/')[0], str(folder)[len(root):].split('/')[0]
                if mine != theirs and str(folder) != f'{root}{theirs}':
                    problems.append(f'{place} imports {name}, which is not the public interface of resources/{theirs} '
                                    f'(resources/{theirs}/{theirs}.cppm)')
    if problems:
        raise RuntimeError('Rule 11: modules against the common ancestor:\n  ' + '\n  '.join(problems))

    return 'every module in the folder of its importers'


def check_public_modules(public, interfaces, sources):
    """Rule 10: a domain is a deep module, and `public_modules` in modules.json lists, per sealed
    folder, the modules a unit outside that folder may import besides the folder's own module
    (`src/runtime/traffic/traffic.cppm`), public without being listed. A folder may hold several
    domains (`src/runtime/traffic`): they import each other freely and share one public list. The
    list is exact. An import of a module that is not public reaches into the structure the folder hides;
    a public module nothing outside imports leaves the list, so the list only shrinks on purpose.
    Tests and tools are outside the rule: they check or measure what the folder hides. `sources`
    maps each importing unit to its text. Returns the public modules of each top folder
    (`src/runtime`, `lib`), the measure of how much the domains expose."""
    sealed = sorted(public, key=len, reverse=True)

    def folder_of(path):
        return next((folder for folder in sealed if path.startswith(folder + '/')), None)

    owner, errors = {}, []
    for path, name in interfaces.items():
        if ':' in name or UNBUILT_FOLDER_RE.search('/' + path):
            continue
        owner[name] = folder_of(path)
        if owner[name] is None:
            errors.append(f'{path} lies in no folder of public_modules; add the folder of its domain')

    used = {folder: {} for folder in public}
    for path in sorted(sources):
        if UNBUILT_FOLDER_RE.search('/' + path):
            continue
        for spelling in IMPORT_RE.findall(COMMENTS_RE.sub('', sources[path])):
            name = spelling.split(':')[0]
            folder = owner.get(name)
            if folder and not path.startswith(folder + '/'):
                used[folder].setdefault(name, path)

    for folder in sorted(public):
        declared = set(public[folder])
        own = interfaces.get(f'{folder}/{PurePosixPath(folder).name}.cppm')
        if own in declared:
            errors.append(f'{own} is the own module of {folder}, public without a listing; remove it from public_modules')
        for name in sorted(used[folder].keys() - declared - {own}):
            errors.append(f'{used[folder][name]} imports {name}, which {folder} does not make public')
        for name in sorted(declared - used[folder].keys() - {own}):
            errors.append(f'{name} is public in {folder}, but nothing outside imports it; remove it from public_modules')
    if errors:
        raise RuntimeError('Rule 10: imports against public_modules:\n  ' + '\n  '.join(errors))

    exposed = collections.Counter()
    for folder in public:
        parts = folder.split('/')
        exposed['/'.join(parts[:2]) if parts[0] == 'src' else parts[0]] += len(used[folder])
    return dict(sorted(exposed.items()))


TEST_FILE_RE = re.compile(r'_test\.(cpp|mm)$')
TEST_UNIT_SUFFIXES = ('.cpp', '.cppm', '.mm')
# The processes whose tests live with their domains.
DOMAIN_TESTS = ('runtime', 'cli', 'gui')
# Every test program links the harness, whatever its folder.
HARNESS = 'telar.testing'
# src/gui/ui is no domain: its folders are one QML module, and a UI test is placed by the
# headers of ui/ it includes. Its trees, the one a test checks first.
UI_TREES = ('app', 'design', 'kit')
UI_INCLUDE_RE = re.compile(r'^[ \t]*#[ \t]*include[ \t]*"(ui/[^"]+)/[^/"]+"', re.M)
UI_IMPORT_RE = re.compile(r'^[ \t]*(?:export[ \t]+)?import[ \t]+telar\.gui\.(ui\.[\w.]+)[ \t]*;', re.M)


def ui_folder(text):
    """The ui/ folder a GUI test checks: of the folders whose headers it includes or whose
    modules it imports, those of the tree it reaches first in UI_TREES (an app folder uses
    design and kit, a design one kit), and the deepest folder that holds them all. None without
    a ui/ include or import."""
    folders = [folder.split('/') for folder in UI_INCLUDE_RE.findall(text)]
    folders += [name.split('.') for name in UI_IMPORT_RE.findall(text)]
    for tree in UI_TREES:
        checked = [folder for folder in folders if len(folder) > 1 and folder[1] == tree]
        if checked:
            common = checked[0]
            for folder in checked[1:]:
                length = 0
                while length < min(len(common), len(folder)) and common[length] == folder[length]:
                    length += 1
                common = common[:length]

            return '/'.join(common)

    return None


def check_test_placement(layers, library_layers, files, read, ui_rules=()):
    """Rule 9: a test lives with what it checks, so where a test goes follows from what it
    imports. A test of a domain lives in src/<process>/<domain>/tests/ and imports that domain,
    the domains below it that its DEPS reach and libraries. A test that needs more is an
    integration test of the process, in src/<process>/tests/, and one there that fits a single
    domain belongs to that domain. A test of a library lives in lib/<library>/tests/ and imports
    no process and no library that builds on it (library_layers): it may borrow utilities from
    any other. Every *_test file lives in a tests/ folder, and any test may import the harness.
    A test of src/gui/ui lives in the folder whose headers it includes (ui_folder); one that
    imports what ui/ may not (`ui_rules`, the import rules of src/gui/ui) is an integration
    test of the GUI."""
    deps = {}
    for path in sorted(name for name in files if name.endswith('CMakeLists.txt')):
        for process, domain, arguments in domain_declarations(path, read(path)):
            deps[(process, domain)] = [name for name in arguments.get('DEPS', [])
                                       if re.fullmatch(r'[a-z0-9_]+(/[a-z0-9_]+)*', name)]

    def reach(graph, start):
        found, pending = set(), [start]
        while pending:
            for name in graph(pending.pop()):
                if name not in found:
                    found.add(name)
                    pending.append(name)

        return found

    def below(process, domain):
        return reach(lambda name: deps.get((process, name), []), domain)

    def libraries(library):
        return reach(lambda name: library_layers.get(name, []), library) | {library}

    fixtures = {}
    for path in sorted(name for name in files if name.startswith('src/') and '/tests/' in name and name.endswith('.cppm')):
        text = COMMENTS_RE.sub('', read(path))
        if declaration := DECLARATION_RE.search(text):
            fixtures[declaration[2]] = imports_of('', text)

    errors, count = [], 0
    for path in sorted(name for name in files if name.endswith(TEST_UNIT_SUFFIXES)):
        if '/tests/' not in path:
            if TEST_FILE_RE.search(path) and path.startswith(('lib/', *(f'src/{name}/' for name in DOMAIN_TESTS))):
                errors.append(f'{path} is a test outside a tests/ folder')
            continue

        library = re.match(r'lib/([^/]+)/(?:.*/)?tests/', path)
        process = re.match(r'src/([^/]+)/(?:(.+)/)?tests/', path)
        if library and library[1] != 'tbc':
            owner = None
        elif process and process[1] in DOMAIN_TESTS:
            owner = process[2]
            if process[1] == 'gui' and TEST_FILE_RE.search(path):
                text = COMMENTS_RE.sub('', read(path))
                checked = ui_folder(text)
                # A shared fixture of src/gui/tests counts by what it imports itself.
                gui = [name for imported in imports_of('', text)
                       for name in (fixtures.get(imported, ()) if imported.startswith('telar.gui.tests.') else (imported,))
                       if name.startswith('telar.gui.') and not name.startswith('telar.gui.tests.')]
                ui_imports = all(name.startswith(tuple(ui_rules)) for name in gui)
                if owner is not None and owner.split('/')[0] == 'ui':
                    count += 1
                    if checked is None:
                        errors.append(f'{path} includes no header of ui/: a UI test lives with the ui/ folder it includes')
                    elif owner != checked:
                        errors.append(f'{path} includes the headers of {checked}: it belongs in src/gui/{checked}/tests/')
                    continue
                if checked is not None:
                    if owner is None and ui_imports:
                        errors.append(f'{path} includes the headers of {checked} and imports only what ui/ builds on: '
                                      f'it belongs in src/gui/{checked}/tests/')
                        continue
                    if owner is not None:
                        errors.append(f'{path} includes headers of ui/, which no domain builds on: '
                                      f'it belongs in src/gui/{checked}/tests/ or, with what ui/ does not import, in src/gui/tests/')
                        continue
                    count += 1
                    continue
            if owner is not None:
                domains = sorted((name for name in layers.get(process[1], []) if owner == name or owner.startswith(name + '/')),
                                 key=len)
                if not domains:
                    errors.append(f'{path} is in no domain of {process[1]}')
                    continue
                owner = domains[-1]
        else:
            continue

        count += 1
        names = sorted(name for name in imports_of('', COMMENTS_RE.sub('', read(path)))
                       if name.startswith('telar.') and name != HARNESS and not name.startswith(HARNESS + '.'))
        if library:
            for name in names:
                target = component(name, layers)
                if not target.startswith('lib/'):
                    errors.append(f'{path} imports {name}, which is no library')
                elif target[4:] != library[1] and library[1] in libraries(target[4:]):
                    errors.append(f'{path} imports {name}, but {target} builds on lib/{library[1]}')
            continue

        # The support of the process's integration tests is no domain to place a test in.
        reached = sorted({target[len(process[1]) + 1:] for name in names
                          if (target := component(name, layers)).startswith(process[1] + '/')} - {'tests'})
        if owner is not None:
            allowed = below(process[1], owner) | {owner}
            for name in reached:
                if name not in allowed:
                    errors.append(f'{path} imports the {name} domain, which {owner} does not build on: '
                                  f'as an integration test it belongs in src/{process[1]}/tests/')
        elif not TEST_FILE_RE.search(path):
            # Support shared by the process's integration tests, placed by the tests that use it.
            continue
        elif not reached:
            errors.append(f'{path} imports no domain of {process[1]}: it belongs with the library it checks')
        else:
            for name in reached:
                if set(reached) - {name} <= below(process[1], name):
                    errors.append(f'{path} reaches only {name} and what it builds on: it belongs in src/{process[1]}/{name}/tests/')
                    break
    if errors:
        raise RuntimeError('Tests outside the folder of what they check:\n  ' + '\n  '.join(errors))

    return count


COMMENTS_RE = re.compile(r'//[^\n]*|/\*.*?\*/', re.S)
DECLARATION_RE = re.compile(r'^[ \t]*(export[ \t]+)?module[ \t]+([A-Za-z_][\w.]*)(?::([A-Za-z_][\w.]*))?[ \t]*;', re.M)


def module_folder(name):
    """The folder of a module is its name: telar.base.memory lives in lib/base/memory."""
    parts = name.split('.')
    if parts[0] != 'telar' or len(parts) < 2 or parts[1] in PROCESSES and len(parts) < 3:
        return None
    if parts[1] in PROCESSES:
        return PurePosixPath(PROCESSES[parts[1]], *parts[2:])
    return PurePosixPath('lib', *parts[1:])


def expected_paths(path, exported, name, partition):
    """Where a unit of `name` may live. The interface and each partition have one path; an
    implementation unit keeps its file name in the module folder or in its linux/ or macos/ folder."""
    folder = module_folder(name)
    if folder is None:
        return None
    last = name.rsplit('.', 1)[-1]
    source = PurePosixPath(path)
    if partition:
        return [folder / f'{last}-{partition}{source.suffix}']
    if exported:
        return [folder / f'{last}.cppm']
    return [folder / source.name, *(folder / platform / source.name for platform in PLATFORMS)]


def check_module_paths(files):
    """Rule 1: the path is the module name. Every unit lives in the folder of the module it
    declares, so no folder holds a unit of another module."""
    errors = []
    for path in sorted(name for name in files if name.endswith(('.cppm', '.cpp'))):
        match = DECLARATION_RE.search(COMMENTS_RE.sub('', (ROOT / path).read_text(errors='replace')))
        if not match:
            if path.endswith('.cppm'):
                errors.append(f'{path} declares no module')
            continue
        exported, name, partition = bool(match[1]), match[2], match[3]
        expected = expected_paths(path, exported, name, partition)
        if expected is None:
            errors.append(f'{path} declares {name}, which names no folder')
        elif PurePosixPath(path) not in expected:
            unit = f'{name}:{partition}' if partition else name
            errors.append(f'{path} declares {unit}; it belongs in {expected[0]}')
    if errors:
        raise RuntimeError('Module units outside the folder of their module:\n  ' + '\n  '.join(errors))


def owned_units(files):
    return sorted(name for name in files if name.endswith(('.cppm', '.cpp'))
                  and not name.startswith('lib/tbc/linter/')
                  and not re.search(r'/(tests|tools)/', name) and global_fragment((ROOT / name).read_text()))


def check_header_owners(owners, units):
    """A header an owner module re-exports stays out of every other global fragment.

    Each module that includes it textually would carry its own copy of the header's
    declarations, and importers would merge those copies again. No global fragment, an
    owner's included, names a C++ library header: the owned headers reach it on their own.
    """
    owner_of = {}
    for owner, owned in owners.items():
        reached, pending = set(), [resolve(owner, s) for s in INCLUDE_RE.findall(global_fragment((ROOT / owner).read_text()))]
        while pending:
            header = pending.pop()
            if header and header not in reached:
                reached.add(header)
                pending += [resolve(header, s) for s in INCLUDE_RE.findall((ROOT / header).read_text())]
        for header in owned:
            if header not in reached:
                raise RuntimeError(f'{owner} owns {header} but does not include it')
            owner_of[header] = owner
    for unit in units:
        fragment = global_fragment((ROOT / unit).read_text())
        for spelling in INCLUDE_RE.findall(fragment):
            header = resolve(unit, spelling)
            if header in owner_of and owner_of[header] != unit:
                raise RuntimeError(f'{unit} includes {header}; import the module of {owner_of[header]} instead')
        for header in STANDARD_RE.findall(fragment):
            if header in CPP_STANDARD_HEADERS:
                raise RuntimeError(f'{unit} includes <{header}>; import std instead')
    return len(owner_of)


STANDARD_RE = re.compile(r'^\s*#\s*include\s+<([\w]+)>', re.M)
# C++ library headers reach module units through `import std`. C headers, their
# <c...> wrappers, <new> and <version> stay textual for macros and placement new.
CPP_STANDARD_HEADERS = set('''algorithm any array atomic barrier bit bitset charconv chrono compare complex
concepts condition_variable coroutine deque exception execution expected filesystem flat_map flat_set
format forward_list fstream functional future generator initializer_list iomanip ios iosfwd iostream
istream iterator latch limits list locale map mdspan memory memory_resource mutex numbers numeric
optional ostream print queue random ranges ratio regex scoped_allocator semaphore set shared_mutex
source_location span spanstream sstream stack stacktrace stdexcept stdfloat stop_token streambuf
string string_view syncstream system_error thread tuple type_traits typeindex typeinfo unordered_map
unordered_set utility valarray variant vector'''.split())


SOURCE_SUFFIXES = ('.cppm', '.cpp', '.hpp', '.h', '.inc', '.c', '.m', '.mm')
# C and Objective-C(++) cannot import C++ modules.
FOREIGN_SUFFIXES = ('.c', '.m', '.mm')
QT_INCLUDE_RE = re.compile(r'^\s*#\s*include\s*<Qt?[A-Z]', re.M)
ANY_INCLUDE_RE = re.compile(r'^\s*#\s*include\b\s*(<[^>\n]*>|"[^"\n]*"|\w+)', re.M)


def includes_of(text):
    """The spellings a file includes: `<string>` keeps its brackets, a quoted path drops its quotes."""
    return {spelling.strip('"') for spelling in ANY_INCLUDE_RE.findall(text)}


UNIT_MODULE_RE = re.compile(r'^(?:export )?module ([\w.]+)(?::[\w.]+)?;', re.M)


def module_of(text):
    """The module a unit belongs to, its partitions included; None outside a named module."""
    match = UNIT_MODULE_RE.search(text)
    return match[1] if match else None


def unit_modules(files, owners):
    """The module each source belongs to: the one a unit declares, and for a header listed in
    `owners` the module of its owner interface, since only that module includes it."""
    modules = {name: module_of((ROOT / name).read_text(errors='replace'))
               for name in files if name.endswith(SOURCE_SUFFIXES)}
    for owner, headers in owners.items():
        modules.update({header: modules.get(owner) for header in headers})

    return modules


def qt_adapters(sources):
    """The sources that include a `<Q…>` header, directly or through the project headers they
    include. A unit that defines members of a class declared in a Qt header compiles Qt textually
    whether or not it names a Qt type itself."""
    includes, qt, pending = {}, set(), list(sources)
    while pending:
        name = pending.pop()
        if name in includes:
            continue

        text = sources.get(name) or (ROOT / name).read_text(errors='replace')
        includes[name] = {header for header in (resolve(name, s) for s in includes_of(text)) if header}
        pending += includes[name]
        if QT_INCLUDE_RE.search(text):
            qt.add(name)

    while found := {name for name, headers in includes.items() if name not in qt and headers & qt}:
        qt |= found

    return qt


def textual_include_sites(files, macro_headers, owners, shared, modules):
    """The includes rule 5 does not excuse, by file.

    lib/sys, Qt/moc adapters (qt_adapters) and C or Objective-C(++) sources may include, and so
    may the headers they reach: those headers stay textual because they cannot import. An owner
    module may include the headers it owns that cross that boundary. A third-party header, one no
    project file answers, is included by the units of one module alone, the headers that module
    owns included, so its declarations are not merged again in every importer; `shared` lists
    those several modules include. Any file may include a macro header or a generated `.inc` data
    fragment, which the build writes outside the tree. Tests, tools and OUTSIDE_RULE_5 are out of
    the rule. Returns the sites and the modules that include each third-party header.
    """
    sources = {name: (ROOT / name).read_text(errors='replace') for name in files
               if name.endswith(SOURCE_SUFFIXES) and not name.startswith(OUTSIDE_RULE_5)
               and not re.search(r'/(tests|tools)/', name)}
    qt = qt_adapters(sources)
    reached = set()
    pending = [name for name in sources
               if name.startswith('lib/sys/') or name.endswith(FOREIGN_SUFFIXES) or name in qt]
    while pending:
        name = pending.pop()
        if name in reached:
            continue

        reached.add(name)
        text = sources.get(name) or (ROOT / name).read_text(errors='replace')
        pending += [header for header in (resolve(name, s) for s in includes_of(text)) if header]

    def foreign(unit, spelling):
        return resolve(unit, spelling) is None and not (spelling.endswith('.inc') and not spelling.startswith('<'))

    includers = collections.defaultdict(set)
    for name, text in sources.items():
        if name not in reached and modules.get(name):
            for spelling in includes_of(text):
                if foreign(name, spelling):
                    includers[spelling].add(modules[name])

    def excused(unit, spelling):
        if foreign(unit, spelling):
            return bool(modules.get(unit)) and (len(includers[spelling]) == 1 or spelling in shared)

        header = resolve(unit, spelling)
        if header is None:
            return True

        return header in macro_headers or header in reached and header in owners.get(unit, ())

    sites = {}
    for name, text in sources.items():
        if name in reached:
            continue

        spellings = {spelling for spelling in includes_of(text) if not excused(name, spelling)}
        if spellings:
            sites[name] = spellings

    return sites, includers


def check_textual_boundaries(headers, files, macro_headers, boundaries):
    """Rule 5: a project header is a macro header, lies in OUTSIDE_RULE_5, or is reached from a C
    or Objective-C(++) source, which cannot import; `boundaries` gives the reason of any other."""
    reached, pending = set(), [name for name in files if name.endswith(FOREIGN_SUFFIXES)]
    while pending:
        name = pending.pop()
        if name not in reached:
            reached.add(name)
            pending += [header for header in (resolve(name, s) for s in includes_of((ROOT / name).read_text(errors='replace'))) if header]
    needed = {name for name in headers if name not in macro_headers and not name.startswith(OUTSIDE_RULE_5) and name not in reached}
    errors = [f'{name} is a textual header with no reason; give one in textual_boundaries' for name in sorted(needed - boundaries.keys())]
    errors += [f'{name} needs no entry in textual_boundaries; remove it' for name in sorted(boundaries.keys() - needed)]
    if errors:
        raise RuntimeError('Rule 5: textual headers:\n  ' + '\n  '.join(errors))


def check_includes(files, macro_headers, owners, shared):
    """Rule 5: no #include outside the exceptions. `macro_headers` lists the project's macro
    headers, which include nothing themselves. `shared` lists the third-party headers several
    modules include, each with its reason."""
    errors = []

    modules = unit_modules(files, owners)

    for header in macro_headers:
        if header not in files:
            errors.append(f'macro header {header} does not exist')
        elif includes_of((ROOT / header).read_text()):
            errors.append(f'macro header {header} includes other headers')

    sites, includers = textual_include_sites(files, set(macro_headers), owners, shared, modules)

    def site(name, spelling):
        others = sorted(includers.get(spelling, set()) - {modules.get(name)})
        if others and modules.get(name):
            return f'{name} includes {spelling}, which {", ".join(others)} includes too; import it or list the header in shared_headers'
        return f'{name} includes {spelling}'

    errors += [site(name, spelling) for name, found in sorted(sites.items()) for spelling in sorted(found)]
    errors += [f'{spelling} is in shared_headers, but only {", ".join(sorted(includers[spelling])) or "no module"} includes it'
               for spelling in sorted(shared) if len(includers.get(spelling, ())) < 2]
    if errors:
        raise RuntimeError('Rule 5: includes outside the exceptions:\n  ' + '\n  '.join(errors))


TOKEN_RE = re.compile(r'''
    //[^\n]*|/\*.*?\*/
  | ^[ \t]*\#(?:\\\n|[^\n])*
  | (?P<literal>(?:u8|[uUL])?R"(?P<delimiter>[^(\s]*)\(.*?\)(?P=delimiter)"
      | (?:u8|[uUL])?"(?:\\.|[^"\\\n])*"|(?:u8|[uUL])?'(?:\\.|[^'\\\n])*')
  | (?P<number>\d[\w.']*)
  | (?P<token>[A-Za-z_]\w*|::|->|\S)
''', re.S | re.M | re.X)


@functools.cache
def tokens(text):
    """The code tokens of a unit: comments and directives dropped, literals reduced to placeholders.
    Rule 4 and the declarations of rule 6 read the same interfaces, so each is tokenized once; the
    list is shared and nobody modifies it."""
    found = []
    for match in TOKEN_RE.finditer(text):
        if match['literal']:
            found.append('""')
        elif match['number']:
            found.append('0')
        elif match['token']:
            found.append(match['token'])

    return found


def reexports_of(text):
    """The modules a unit re-exports. `export import :p` is left out: the standard needs it for
    a primary interface to export its own partition."""
    found = [';'] + tokens(text) + [';']

    return {''.join(found[index + 1:found.index(';', index)])
            for index, token in enumerate(found)
            if token == 'import' and found[index - 1] == 'export' and found[index + 1] != ':'}


def check_reexports(sources):
    """Rule 4: no `export import` but that of an own partition, std included. Each file imports
    the modules it names, so its imports show every dependency it really has. Tests and tools
    are in the rule too. `sources` maps each interface to its text."""
    errors = [f'{name} re-exports {target}; import it where it is named instead'
              for name, text in sorted(sources.items()) for target in sorted(reexports_of(text))]
    if errors:
        raise RuntimeError('Re-exports against rule 4:\n  ' + '\n  '.join(errors))



IMPORTING_SUFFIXES = ('.cppm', '.cpp', '.hpp', '.h')
CLASS_KEYS = {'class', 'struct', 'union', 'enum'}
# A declaration ends its head at the first of these outside angle brackets.
TERMINATORS = {'(', '=', '{', ';', '[', ','}
# Their parentheses hold an expression or a type, not the parameters of the name before them.
SPECIFIER_CALLS = {'alignas', 'decltype', 'noexcept', 'requires', 'explicit', '__attribute__', '__declspec'}
KEYWORDS = set('''alignas alignof and asm auto bool break case catch char char8_t char16_t char32_t class
co_await co_return co_yield concept const consteval constexpr constinit const_cast continue decltype
default delete do double dynamic_cast else enum explicit export extern false final float for friend goto
if import inline int long module mutable namespace new noexcept not nullptr operator or override private
protected public register reinterpret_cast requires return short signed sizeof static static_assert
static_cast struct switch template this thread_local throw true try typedef typeid typename union
unsigned using virtual void volatile wchar_t while'''.split())


def identifier(token):
    return (token[0].isalpha() or token[0] == '_') and token not in KEYWORDS


def closing_braces(found):
    """The index of the `}` that closes each `{`."""
    closing, pending = {}, []
    for index in [index for index, token in enumerate(found) if token == '{' or token == '}']:
        if found[index] == '{':
            pending.append(index)
        elif pending:
            closing[pending.pop()] = index

    return closing


def skip_group(found, index, closing):
    """The index after the group that opens at `index`: parentheses, brackets or braces."""
    if found[index] == '{':
        return closing.get(index, len(found) - 1) + 1

    depth = 0
    while index < len(found):
        token = found[index]
        if token == '{':
            index = closing.get(index, len(found) - 1)
        elif token == '(' or token == '[':
            depth += 1
        elif token == ')' or token == ']':
            depth -= 1
            if depth == 0:
                return index + 1

        index += 1

    return index


def skip_angles(found, index, closing):
    """The index after the template argument or parameter list that opens at `index`."""
    depth = 0
    while index < len(found):
        token = found[index]
        if token in ('(', '[', '{'):
            index = skip_group(found, index, closing)
            continue

        if token == '<':
            depth += 1
        elif token == '>':
            depth -= 1
            if depth == 0:
                return index + 1
        elif token == ';':
            return index

        index += 1

    return index


def statement_end(found, index, closing):
    """The index after the `;` that ends the declaration running at `index`."""
    while index < len(found) and found[index] != ';':
        if found[index] in ('(', '[', '{'):
            index = skip_group(found, index, closing)
        else:
            index += 1

    return index + 1


def name_before(found, index):
    """The unqualified name that ends right before `index`, its template arguments skipped; None
    for a qualified name, which defines something declared before."""
    index -= 1
    if found[index] == '>':
        depth = 0
        while index > 0:
            depth += {'>': 1, '<': -1}.get(found[index], 0)
            if depth == 0:
                break

            index -= 1

        index -= 1

    if index < 0 or not identifier(found[index]) or found[index - 1] in ('::', '~', '.', '->'):
        return None

    return found[index]


def function_end(found, index, closing):
    """The index after a function declaration whose parameters open at `index`: its `;`, or
    the body that follows a constructor's member initializers."""
    index = skip_group(found, index, closing)
    initializers = False
    while index < len(found):
        token = found[index]
        if token == ';':
            return index + 1
        if token == '{':
            if not initializers or found[index - 1] in (')', '}'):
                return skip_group(found, index, closing)
        elif token == ':':
            initializers = True
        elif token == '(' or token == '[':
            index = skip_group(found, index, closing)
            continue

        index += 1

    return index


def class_declaration(found, index, closing, names):
    """Read the class, union or enum whose key is at `index`: its name and, for an enum, its
    enumerators. A class key that only elaborates the type of a function hands over to it."""
    enum = found[index] == 'enum'
    index += 1
    if enum and found[index] in ('class', 'struct'):
        index += 1
    while found[index] == '[' or found[index] in SPECIFIER_CALLS:
        index = skip_group(found, index + (found[index] != '['), closing)
    # Annotation macros such as TBC_SHARED stand between the key and the name.
    while identifier(found[index]) and identifier(found[index + 1]):
        index += 1
    if identifier(found[index]) and found[index + 1] != '::':
        names.append(found[index])

    while index < len(found):
        token = found[index]
        if token == ';':
            return index + 1
        if token == '<':
            index = skip_angles(found, index, closing)
            continue

        if token == '(':
            name = name_before(found, index)
            if name:
                names.append(name)

            return function_end(found, index, closing)
        if token == '{':
            body = skip_group(found, index, closing)
            if enum:
                names += enumerators(found, index, body - 1, closing)

            return statement_end(found, body, closing)
        index += 1

    return index


def enumerators(found, start, end, closing):
    """The enumerators of the enum body between the braces at `start` and `end`."""
    names, index, expecting = [], start + 1, True
    while index < end:
        token = found[index]
        if token in ('(', '[', '{'):
            index = skip_group(found, index, closing)
            continue

        if expecting and identifier(token):
            names.append(token)
        expecting = token == ','
        index += 1

    return names


def declaration(found, index, closing):
    """The index after the namespace-scope declaration at `index` and the names it declares:
    types, functions, variables, concepts and aliases. Class members, parameters, locals,
    operators and qualified definitions are left out."""
    while found[index] == 'template':
        index += 1
        if found[index] == '<':
            index = skip_angles(found, index, closing)

    first = found[index]
    if first == 'using':
        end = statement_end(found, index, closing)
        if found[index + 1] in ('namespace', 'enum'):
            return end, []
        if found[index + 2] == '=':
            return end, [found[index + 1]]

        # A using-declaration declares the last component of the name it qualifies.
        return end, [found[end - 2]] if identifier(found[end - 2]) else []
    if first == 'typedef':
        end = statement_end(found, index, closing)
        head = found[index:end]
        pointer = [head[at + 2] for at in range(len(head) - 3) if head[at] == '(' and head[at + 1] == '*']
        name = pointer[0] if pointer else name_before(found, end - 1)
        return end, [name] if name and identifier(name) else []
    if first == 'concept':
        return statement_end(found, index, closing), [found[index + 1]]

    names, angles = [], 0
    while index < len(found):
        token = found[index]
        if token == '[' and found[index + 1] == '[':
            index = skip_group(found, index, closing)
            continue

        if token in SPECIFIER_CALLS and found[index + 1] == '(':
            index = skip_group(found, index + 1, closing)
            continue

        if token == 'operator':
            index += 3 if found[index + 1] == '(' else 1
            while index < len(found) and found[index] not in ('(', ';'):
                index += 1

            if found[index] == ';':
                return index + 1, []
            return function_end(found, index, closing), []
        if token == '<':
            angles += 1
        elif token == '>':
            angles = max(angles - 1, 0)
        elif angles == 0 and token in CLASS_KEYS:
            return class_declaration(found, index, closing, names), names
        elif angles == 0 and token in TERMINATORS:
            break
        index += 1

    if index >= len(found):
        return index, []

    name = name_before(found, index)
    if name:
        names.append(name)
    if found[index] == '(':
        return function_end(found, index, closing), names

    return statement_end(found, index, closing), names


# An X-macro list, `#define LIST(X) X(a) X(b) LIST2(X)`: an interface that expands it at namespace
# scope declares a, b and what LIST2 lists. The tokens drop directives, so its items come from here.
MACRO_LIST_RE = re.compile(r'^[ \t]*\#[ \t]*define[ \t]+(\w+)\([ \t]*(\w+)[ \t]*\)((?:\\\n|[^\n])*)', re.M)
MACRO_ITEM_RE = re.compile(r'(\w+)\s*\(\s*(\w+)\s*\)')


def macro_lists(text):
    """The X-macro lists a unit defines, each with the names it expands to."""
    lists = {}
    for name, parameter, body in MACRO_LIST_RE.findall(text):
        items = MACRO_ITEM_RE.findall(body)
        if items and all(parameter in item for item in items) and not MACRO_ITEM_RE.sub('', body).replace('\\', '').strip():
            lists[name] = [(macro == parameter, argument if macro == parameter else macro) for macro, argument in items]

    def expand(name, seen):
        names = []
        for direct, value in lists[name]:
            if direct:
                names.append(value)
            elif value in lists and value not in seen:
                names += expand(value, seen | {name})

        return names

    return {name: expand(name, {name}) for name in lists}


def declarations(found, lists={}):
    """What a module unit declares at namespace scope, from its tokens: the names it exports,
    every name it declares, and its namespaces. `lists` holds the unit's X-macro lists
    (macro_lists), whose expansion declares their items."""
    exported, every, namespaces = set(), set(), set()
    closing = closing_braces(found)
    scopes, index = [], 0
    while index < len(found):
        token = found[index]
        if token == '}':
            if scopes:
                scopes.pop()
            index += 1
            continue

        if token == ';':
            index += 1
            continue

        exporting = bool(scopes) and scopes[-1]
        if token == 'export':
            exporting = True
            index += 1
            token = found[index] if index < len(found) else ';'
        if token == '{':
            scopes.append(exporting)
            index += 1
            continue

        if token in ('module', 'import'):
            index = statement_end(found, index, closing)
            continue

        if token == 'extern' and found[index + 1] == '""':
            if found[index + 2] == '{':
                scopes.append(exporting)
                index += 3
                continue
            index += 2
            token = found[index] if index < len(found) else ';'

        if token == 'inline' and found[index + 1] == 'namespace':
            index += 1
            token = 'namespace'
        if token == 'namespace':
            end = index + 1
            while end < len(found) and found[end] not in ('{', '=', ';'):
                end += 1

            if found[end] == '{':
                namespaces.update(name for name in found[index + 1:end] if name != '::')
                scopes.append(exporting)
                index = end + 1
            else:
                namespaces.add(found[index + 1])
                index = statement_end(found, end, closing)
            continue

        if token in lists and found[index + 1] == '(':
            index, names = skip_group(found, index + 1, closing), lists[token]
        else:
            index, names = declaration(found, index, closing)
        every.update(names)
        if exporting:
            exported.update(names)

    return exported, every, namespaces


def exported_namespaces(found):
    """The namespaces in which a module unit exports a declaration, as `a::b`, from its tokens."""
    closing = closing_braces(found)
    scopes, used, index = [], set(), 0
    while index < len(found):
        token = found[index]
        if token == '}':
            if scopes:
                scopes.pop()
            index += 1
            continue

        if token == ';':
            index += 1
            continue

        exporting = bool(scopes) and scopes[-1][0]
        path = [name for _, name in scopes if name]
        if token == 'export':
            exporting = True
            index += 1
            token = found[index] if index < len(found) else ';'
        if token == '{':
            scopes.append((exporting, None))
            index += 1
            continue

        if token in ('module', 'import'):
            index = statement_end(found, index, closing)
            continue

        if token == 'extern' and found[index + 1] == '""':
            if found[index + 2] == '{':
                scopes.append((exporting, None))
                index += 3
                continue
            index += 2
            token = found[index] if index < len(found) else ';'

        if token == 'inline' and found[index + 1] == 'namespace':
            index += 1
            token = 'namespace'
        if token == 'namespace':
            end = index + 1
            while end < len(found) and found[end] not in ('{', '=', ';'):
                end += 1

            if found[end] == '{':
                scopes.append((exporting, '::'.join(name for name in found[index + 1:end] if name not in ('::', 'inline'))))
                index = end + 1
            else:
                index = statement_end(found, end, closing)
            continue

        index, names = declaration(found, index, closing)
        if exporting and names:
            used.add('::'.join(path))

    return used


def module_namespace(name, roots):
    """The namespace a module exports into when its folder is below one of `roots`: its folder
    below the process, `telar.gui.features.history` exporting into telar::gui::features::history."""
    folder = module_folder(name.split(':')[0])
    if folder is None or not any(str(folder) == root or str(folder).startswith(root + '/') for root in roots):
        return None
    parts = name.split(':')[0].split('.')
    return '::'.join(parts)


def check_module_namespaces(files, roots, read):
    """Rule 8: a module below a folder of `namespaced_folders` exports into the namespace its name
    spells, `telar.gui.features.history` into telar::gui::features::history (or a namespace
    below it), so the import, the folder and the qualified names say the same thing."""
    errors, count = [], 0
    for path in sorted(name for name in files if name.endswith('.cppm')):
        text = read(path)
        match = DECLARATION_RE.search(COMMENTS_RE.sub('', text))
        if not match or not match[1]:
            continue
        expected = module_namespace(match[2], roots)
        if expected is None:
            continue
        count += 1
        for used in sorted(exported_namespaces(tokens(text))):
            if used != expected and not used.startswith(expected + '::'):
                errors.append(f'{path} exports into {used or "the global namespace"}; {match[2]} exports into {expected}')
    if errors:
        raise RuntimeError('Modules exporting outside the namespace of their name:\n  ' + '\n  '.join(errors))

    return count


def check_import_rules(files, rules, read):
    """Rule 9: below a folder of `import_rules`, a file imports, of its process's modules, only its
    own module and the ones whose names start with a listed prefix. In src/gui a feature imports
    only foundation, application imports features and foundation, and ui imports application and
    foundation, so a feature never reaches another one and ui never reaches a feature. A test
    also imports the domain it checks, the support beside it and that of src/<process>/tests."""
    errors, count = [], 0
    for path in sorted(files):
        if not path.endswith(('.cppm', '.cpp', '.hpp', '.h', '.mm')):
            continue
        folders = [folder for folder in rules if path.startswith(folder + '/')]
        if not folders:
            continue
        allowed = rules[max(folders, key=len)]
        tested = re.match(r'src/([^/]+)/(.+?)/tests/', path)
        if tested:
            allowed = [*allowed, f'telar.{tested[1]}.{tested[2].replace("/", ".")}', f'telar.{tested[1]}.tests']
        text = COMMENTS_RE.sub('', read(path))
        declaration = DECLARATION_RE.search(text)
        own = declaration[2] if declaration else None
        process = next((name for name, root in PROCESSES.items() if path.startswith(root + '/')), None)
        count += 1
        for name in imports_of(own or '', text):
            parts = name.split('.')
            if process is None or len(parts) < 2 or parts[0] != 'telar' or parts[1] != process:
                continue
            module = name.split(':')[0]
            if own and module == own.split(':')[0] or any(module == prefix or module.startswith(prefix + '.') for prefix in allowed):
                continue
            errors.append(f'{path} imports {name}; below {max(folders, key=len)} a file imports only ' + ', '.join(allowed))
    if errors:
        raise RuntimeError('Imports against the import rules:\n  ' + '\n  '.join(errors))

    return count


def provided_names(sources, interfaces, implicit):
    """For each module and each partition, the names whose use makes an import of it needed,
    as bytes, and its namespaces. A module provides what its interface units export and a
    partition what it declares. `implicit` (`implicit_uses` in modules.json) adds the names a module
    serves without declaring them: the types its specializations and ADL functions apply to,
    and the macros whose expansion names it."""
    own = {}
    for source, text in sources.items():
        exported, every, namespaces = declarations(tokens(text), macro_lists(text))
        module = interfaces[source]
        primary = module.split(':')[0]
        own.setdefault(primary, (set(), set()))
        own[primary][0].update(exported)
        own[primary][1].update(namespaces)
        if ':' in module:
            own[module] = (set(every), set(namespaces))

    errors = []
    for entry in implicit:
        if entry.get('module') not in own or not entry.get('names') or not entry.get('reason'):
            errors.append(f'implicit use {entry} needs a known module, the names it applies to and a reason')
        else:
            own[entry['module']][0].update(entry['names'])
    if errors:
        raise RuntimeError('Invalid implicit uses in modules.json:\n  ' + '\n  '.join(errors))

    # A namespace that only one module declares names that module when it qualifies a name, as
    # `cell_layout::wide`, whose declaration the checker may not see; unit_names spells such a
    # use `cell_layout::`.
    owners = collections.Counter(space for module, (_, spaces) in own.items() if ':' not in module for space in spaces)
    for names, spaces in own.values():
        names.update(space + '::' for space in spaces if owners[space] == 1)

    return {module: (frozenset(name.encode() for name in names), frozenset(name.encode() for name in spaces))
            for module, (names, spaces) in own.items()}


# Comments, literals and the header names of includes, which name nothing. A character literal
# holds an escape or up to four characters, so that the separators of 10'000 cannot open one
# that swallows the code up to the next quote. Each branch starts with a fixed character: an
# encoding prefix (u8, u, U, L) stays behind as a name of its own, because matching it here
# would make `re` try the pattern at every u, U and L of the text, seven times slower.
UNIT_JUNK_RE = re.compile(rb'''//[^\n]*|/\*.*?\*/|R"([^(\s]*)\(.*?\)\1"|"(?:\\.|[^"\\\n])*"
  |'(?:\\.[^'\\\n]*|[^'\\\n]{1,4})'|\#[ \t]*include[ \t]*<[^>\n]*>''', re.S | re.X)
UNIT_DECLARATION_RE = re.compile(rb'^[ \t]*(?:export[ \t]+)?(?:import|module)\b[^;]*;', re.M)
UNIT_IMPORT_RE = re.compile(rb'^[ \t]*(export[ \t]+)?import[ \t]+([\w.:]+)[ \t]*;', re.M)
UNIT_MODULE_BYTES_RE = re.compile(rb'^[ \t]*(?:export[ \t]+)?module[ \t]+([\w.]+)(?::[\w.]+)?[ \t]*;', re.M)
# A namespace is named by itself in a using-directive and in an alias; elsewhere it only
# qualifies another name, and every module declares `telar`.
NAMESPACE_USE_RE = re.compile(rb'namespace\s+(?:\w+\s*=\s*)?([\w:\s]+);')
IDENTIFIER_BYTES = bytes(byte if chr(byte).isascii() and (chr(byte).isalnum() or byte == ord('_')) else 32
                         for byte in range(256))
# The identifiers with their colons, so that a qualified name reads as one token.
QUALIFIED_BYTES = bytes(byte if byte == ord(':') else IDENTIFIER_BYTES[byte] for byte in range(256))


def unit_names(text):
    """What a unit names outside comments and literals, each qualifier also as `name::`, the
    namespaces it names by themselves, the modules it imports without re-exporting them, as
    spelled, and its module."""
    if b'import' not in text:
        return set(), set(), set(), None

    text = UNIT_JUNK_RE.sub(b' ', text)
    # Imports and the module declaration precede the code; their names are not uses.
    end = text.find(b';', text.rfind(b'import')) + 1
    preamble, code = text[:end], text[end:]
    imports = {match[2] for match in UNIT_IMPORT_RE.finditer(preamble) if not match[1]}
    module = UNIT_MODULE_BYTES_RE.search(preamble)
    names = set(UNIT_DECLARATION_RE.sub(b' ', preamble).translate(IDENTIFIER_BYTES).split())
    names.update(code.translate(IDENTIFIER_BYTES).split())
    names.update(qualifier + b'::' for token in code.translate(QUALIFIED_BYTES).split() if b'::' in token
                 for qualifier in token.split(b'::')[:-1] if qualifier)
    namespaces = {match.split(b'::')[-1].strip() for match in NAMESPACE_USE_RE.findall(code)}

    return names, namespaces, imports, module[1] if module else None


# A qualifier, as `runtime::` in `runtime::Terminal`.
QUALIFIER_RE = re.compile(rb'\b(\w+)\s*::')


def test_names(text):
    """What a test names outside comments, literals, its preamble, using-directives and
    namespace aliases, and the names it uses only to qualify another, as `runtime` in
    `runtime::Terminal`."""
    text = UNIT_JUNK_RE.sub(b' ', text)
    # The preamble ends at the last import or module declaration, not at the last `import` in
    # a name such as import_history.
    preamble = [match.end() for match in UNIT_DECLARATION_RE.finditer(text)]
    code = NAMESPACE_USE_RE.sub(b' ', text[preamble[-1] if preamble else 0:])
    qualifiers = set(QUALIFIER_RE.findall(code))
    names = set(code.translate(IDENTIFIER_BYTES).split()) | {qualifier + b'::' for qualifier in qualifiers}
    alone = set(QUALIFIER_RE.sub(b' ', code).translate(IDENTIFIER_BYTES).split())

    return names, qualifiers - alone


def unused_import_sites(units, provided):
    """The imports of each unit that name nothing their module provides, as spelled. `units`
    maps each file to its bytes. std is left out, and so is a module the inventory does not
    know: the checker cannot tell what it declares. A test must name something the module
    declares: a using-directive of a namespace many modules share, such as telar::runtime, does
    not count, because where a test lives follows from what it imports (rule 9)."""
    sites = {}
    for name, text in units.items():
        names, namespaces, imports, module = unit_names(text)
        test = '/tests/' in name
        for spelling in imports:
            target = (module or b'') + spelling if spelling.startswith(b':') else spelling
            found = provided.get(target.decode())
            if spelling == b'std' or found is None:
                continue

            if test:
                # A namespace the module shares with others names it neither in a
                # using-directive nor as the qualifier of a name another module declares.
                # A namespace only this module declares does name it (provided_names).
                named, qualifying = test_names(text)
                shared = {space for space in found[1] & qualifying if space + b'::' not in found[0]}
                unused = not (found[0] & named) - shared
            else:
                unused = found[0].isdisjoint(names) and found[1].isdisjoint(namespaces)
            if unused:
                sites.setdefault(name, set()).add(spelling.decode())

    return sites


def check_unused_imports(units, provided):
    """Rule 6: a unit imports only the modules it uses. An import is used when the unit names,
    outside comments and literals, something the module provides (provided_names). Tests and
    tools are in the rule too."""
    errors = [f'{name} imports {target} but names nothing it provides; remove the import'
              for name, found in sorted(unused_import_sites(units, provided).items()) for target in sorted(found)]
    if errors:
        raise RuntimeError('Imports against rule 6:\n  ' + '\n  '.join(errors))


if __name__ == '__main__':
    main()
