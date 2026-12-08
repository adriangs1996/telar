"""Validate compile-only specifications and compare exact primary diagnostics.

Pending expectations are not successes: --mode all fails until every case matches.
No fixture is linked or executed, including examples containing undefined behavior.
With --verify, compare function verdicts rather than diagnostic codes.
"""

import argparse
from collections import Counter, defaultdict
from dataclasses import dataclass
from fnmatch import fnmatchcase
from pathlib import Path
import re
import subprocess
import sys
import tempfile

PROJECT = Path(__file__).resolve().parent.parent
REPOSITORY = PROJECT.parent.parent
CORPUS = Path(__file__).resolve().parent / "spec"
UNITS = "units"
FIELD = re.compile(r"^// (CASE|PAIR|SOURCE|STATUS|CONTRACT|SCENARIO): (.+)$")
EXPECTED = re.compile(r"// expected-error \[(tbc-[a-z-]+)\]\s*$")
DIAGNOSTIC = re.compile(r"^(.+):(\d+):(\d+): (warning|error|fatal error): .*\[(tbc-[a-z-]+)\]$")


@dataclass
class Case:
    name: str
    source: Path
    start: int
    end: int
    fields: dict
    expected: Counter


def load_cases(directory=CORPUS, repository=REPOSITORY):
    cases = []
    for path in sorted(directory.glob("*.cpp")):
        fields = None
        expected = Counter()
        start = 0
        for number, line in enumerate(path.read_text().splitlines(), 1):
            field = FIELD.fullmatch(line)
            if field:
                key, value = field.groups()
                if key == "CASE":
                    if fields is not None:
                        raise ValueError(f"{path}:{number}: nested case")
                    fields, expected, start = {}, Counter(), number
                if fields is None or key in fields:
                    raise ValueError(f"{path}:{number}: misplaced or duplicate field {key}")
                fields[key] = value
            marker = EXPECTED.search(line)
            if marker:
                if fields is None:
                    raise ValueError(f"{path}:{number}: diagnostic outside a case")
                expected[number, marker[1]] += 1
            elif "expected-error" in line:
                raise ValueError(f"{path}:{number}: malformed diagnostic marker")
            if line == "// END CASE":
                required = {"CASE", "PAIR", "SOURCE", "STATUS", "CONTRACT", "SCENARIO"}
                if fields is None or fields.keys() != required:
                    raise ValueError(f"{path}:{number}: incomplete case metadata")
                if fields["STATUS"] not in {"implemented", "pending"}:
                    raise ValueError(f"{path}:{number}: invalid status")
                origin, separator, symbol = fields["SOURCE"].partition(" :: ")
                if not separator or not symbol or not (repository / origin).is_file():
                    raise ValueError(f"{path}:{number}: missing project provenance")
                if not symbol.startswith("historical: ") and not names_symbol((repository / origin).read_text(errors="replace"), symbol):
                    raise ValueError(f"{path}:{number}: {origin} no longer names {symbol}; point SOURCE at its file or mark it historical")
                cases.append(Case(fields["CASE"], path.resolve(), start, number, fields, expected))
                fields = None
        if fields is not None:
            raise ValueError(f"{path}: unterminated case")
    if not cases or len({case.name for case in cases}) != len(cases):
        raise ValueError("The corpus must contain cases with unique identifiers")
    pairs = defaultdict(set)
    for case in cases:
        pairs[case.fields["PAIR"]].add(bool(case.expected))
    if any(outcomes != {True, False} for outcomes in pairs.values()):
        raise ValueError("Every pair must contain both accepted and rejected examples")
    return cases


def names_symbol(text, symbol):
    """Whether `text` holds every name of `symbol`, a note in parentheses aside."""
    return all(re.search(rf"\b{re.escape(name)}\b", text) for name in re.findall(r"[A-Za-z_]\w*", re.sub(r"\(.*?\)", "", symbol)))


def companion_units(source):
    """The other translation units a fixture's cases call into, checked in the same run."""
    directory = source.parent / UNITS / source.stem
    return sorted(directory.glob("*.cpp")) if directory.is_dir() else []


def checks_of(source):
    """The linter's --checks for a fixture: a first line `// CHECKS: a,b` names them, and a fixture
    without one runs the linter's default checks."""
    first = source.read_text().split("\n", 1)[0]
    return [f"--checks={first.removeprefix('// CHECKS: ')}"] if first.startswith("// CHECKS: ") else []


def compare_diagnostics(cases, output, source):
    actual = defaultdict(Counter)
    problems = []
    for line in output.splitlines():
        match = DIAGNOSTIC.fullmatch(line)
        if not match:
            continue
        file, number, _, severity, code = match.groups()
        number = int(number)
        owner = next((case for case in cases if case.start <= number <= case.end), None)
        if Path(file).resolve() != source.resolve() or owner is None:
            problems.append(f"Unassigned diagnostic: {line}")
        elif severity != "error":
            problems.append(f"Expected --warnings-as-errors severity: {line}")
        else:
            actual[owner.name][number, code] += 1
    return actual, problems


def has_foreign_errors(output):
    return any(
        re.match(r"^(?:(?:.+:\d+:\d+|\S+): )?(?:fatal )?error:", line) and not DIAGNOSTIC.fullmatch(line)
        for line in output.splitlines()
    )


def run(command):
    return subprocess.run(command, cwd=PROJECT, capture_output=True, text=True, timeout=40)


def coverage_rows(locations, verdicts):
    rows = []
    for location, verdict in zip(locations.splitlines(), verdicts.splitlines(), strict=True):
        start, end = map(int, location.split("\t"))
        status, identifier, detail = verdict.split("\t", 2)
        if status not in {"accepted", "rejected", "approximate", "approximate-rejected", "unsupported", "skipped"}:
            raise ValueError(f"Unknown verifier coverage status: {status}")
        rows.append((start, end, status, identifier, detail))
    return rows


def verifier_outcome(case, rows):
    bodies = [row for row in rows if case.start <= row[0] <= case.end]
    if not bodies:
        return "no-body"
    expected_lines = {line for line, _ in case.expected}
    if any(not any(start <= line <= end for start, end, *_ in bodies) for line in expected_lines):
        return "diagnostic-outside-body"
    if any(status not in {"accepted", "rejected"} for _, _, status, _, _ in bodies):
        return "not-precise"
    if not expected_lines:
        return "unexpected-reject" if any(row[2] == "rejected" for row in bodies) else "match"
    for line in expected_lines:
        enclosing = [row for row in bodies if row[0] <= line <= row[1]]
        smallest = min(end - start for start, end, *_ in enclosing)
        if not all(status == "rejected" for start, end, status, *_ in enclosing if end - start == smallest):
            return "unexpected-accept"
    return "match"


def compare_verifier(options, by_source, selected, flags):
    counts = Counter()
    with tempfile.TemporaryDirectory(prefix="tbc-spec-verifier-") as temporary:
        scratch = Path(temporary)
        scope = scratch / "none.txt"
        scope.touch()
        for source, cases in sorted(by_source.items()):
            units = [source, *companion_units(source)]
            result = run([options.linter, "--checks=safety", f"--scope=safety={scope}", f"--emit-core={scratch}",
                          *map(str, units), "--", *flags])
            if result.returncode or has_foreign_errors(result.stderr):
                raise ValueError(f"Cannot lower {source.name}:\n{result.stderr}")
            for unit in units:
                core = scratch / (str(unit).replace("%", "%%").replace("/", "%") + ".core")
                checked = run([options.verify, "coverage", str(core)])
                if checked.returncode or checked.stderr:
                    raise ValueError(f"Cannot verify {unit.name}:\n{checked.stderr}")
                rows = coverage_rows(core.with_suffix(".core.locations").read_text(), checked.stdout)
                if unit == source:
                    source_rows = rows
            for case in cases:
                if case.name not in selected:
                    continue
                outcome = verifier_outcome(case, source_rows)
                counts[outcome] += 1
                if outcome != "match":
                    bodies = [row for row in source_rows if case.start <= row[0] <= case.end]
                    statuses = Counter(row[2] for row in bodies)
                    reasons = sorted({row[4] for row in bodies if row[2] not in {"accepted", "rejected"}})
                    print(f"{case.name}: {outcome} {dict(statuses)} {', '.join(reasons)}".rstrip())
    summary = ", ".join(f"{status}={count}" for status, count in sorted(counts.items()))
    print(f"Verifier corpus: {sum(counts.values())} cases; {summary}")
    return int(counts["match"] != len(selected))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--compiler", help="Required for the diagnostic modes")
    parser.add_argument("--linter", required=True)
    parser.add_argument("--plugin", default="")
    parser.add_argument("--sysroot", default="")
    parser.add_argument("--mode", choices=("validate", "implemented", "all"), default="validate")
    parser.add_argument("--case", default="*", help="Select case IDs with a shell-style pattern")
    parser.add_argument("--verify", metavar="TBC_VERIFY", help="Compare the verified checker against the selected corpus cases instead")
    options = parser.parse_args(argv)
    if not options.verify and not options.compiler:
        parser.error("--compiler is required unless --verify is given")
    cases = load_cases()
    selected = {case.name for case in cases if fnmatchcase(case.name, options.case)}
    if not selected:
        raise ValueError(f"No specification cases match {options.case!r}")
    sources = {case.source for case in cases if case.name in selected}
    by_source = defaultdict(list)
    for case in cases:
        if case.source in sources:
            by_source[case.source].append(case)
    flags = ["-std=c++23", f"-I{PROJECT / 'include'}", "-Wno-return-stack-address"]
    if options.sysroot:
        flags += ["-isysroot", options.sysroot]
    if options.verify:
        return compare_verifier(options, by_source, selected, flags)
    validate_flags = list(flags)
    if options.plugin:
        validate_flags += [f"-fplugin={options.plugin}", "-fplugin-arg-tbc-checks=none", "-Werror=unknown-attributes"]
    failures = []
    matched = 0
    checked = 0
    for source, file_cases in by_source.items():
        units = [source, *companion_units(source)]
        invalid = [(unit, compiled) for unit in units if (compiled := run([options.compiler, *validate_flags, "-fsyntax-only", str(unit)])).returncode]
        for unit, compiled in invalid:
            failures.append(f"Invalid C++ fixture {unit.name}:\n{compiled.stderr}")
        if invalid or options.mode == "validate":
            continue
        # Diagnostics in a companion unit belong to no case, so they fail as unassigned.
        result = run([options.linter, "--warnings-as-errors", *checks_of(source), *map(str, units), "--", *flags, "-ferror-limit=0"])
        actual, problems = compare_diagnostics(file_cases, result.stderr, source)
        failures.extend(problems)
        # Non-tbc compiler errors, crashes and timeouts must not look like missing rules.
        foreign_error = has_foreign_errors(result.stderr)
        has_diagnostics = any(actual.values())
        expected_exit = 1 if has_diagnostics else 0
        if result.returncode != expected_exit or foreign_error:
            failures.append(f"Invalid linter invocation for {source.name}:\n{result.stderr}")
            continue
        for case in file_cases:
            if case.name not in selected:
                continue
            if options.mode == "implemented" and case.fields["STATUS"] == "pending":
                continue
            checked += 1
            observed = actual[case.name]
            if observed == case.expected:
                matched += 1
            else:
                missing = list((case.expected - observed).elements())
                unexpected = list((observed - case.expected).elements())
                failures.append(f"{case.name} [{case.fields['STATUS']}]: missing={missing}, unexpected={unexpected}")
    pending = sum(case.fields["STATUS"] == "pending" for case in cases)
    print(f"Corpus: {len(cases)} cases, {len(selected)} selected, {len(by_source)} compile-only files, {pending} explicitly pending")
    if options.mode != "validate":
        print(f"Diagnostics matched: {matched}/{checked} checked cases; mode={options.mode}")
    for failure in failures:
        print(failure, file=sys.stderr)
    return 1 if failures else 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (ValueError, OSError, subprocess.TimeoutExpired) as error:
        print(error, file=sys.stderr)
        raise SystemExit(1) from error
