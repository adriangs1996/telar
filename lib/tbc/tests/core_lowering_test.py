"""tbc's lowering to tbc-core against the native program and the verified checker.

Each function of fixtures/core/lowering.cpp says what the checker decides of it (EXPECT) and the
arguments it runs with (RUN). The test lowers the fixture with `tbc-lint --emit-core`, checks the
result with `tbc-verify check`, and runs every accepted function both natively, compiled with the
flags telar builds with, and in tbc-core's interpreter: the two must agree, value or trap.

Arguments: tbc-lint, the C++ compiler, the SDK root (may be empty), tbc-verify.
"""

from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import unittest

# Signals raised by UBSan/libc++ trap instructions (__builtin_trap / brk / ud2 / abort).
# Distinct from unrelated crashes such as SIGSEGV or SIGBUS.
EXPECTED_TRAP_SIGNALS = frozenset({-signal.SIGTRAP, -signal.SIGILL, -signal.SIGABRT})

LINTER = Path(sys.argv[1]).resolve()
COMPILER = Path(sys.argv[2])
SYSROOT = sys.argv[3]
CORE = Path(sys.argv[4]).resolve()
FIXTURE = Path(__file__).parent / "fixtures" / "core" / "lowering.cpp"
# What cmake/TelarBuild.cmake gives every telar target, so the native run has tbc-core's semantics.
DEFINED = [
    "-fwrapv", "-fno-strict-aliasing", "-fno-finite-loops", "-fno-strict-float-cast-overflow",
    "-ffp-contract=off",
    "-fsanitize=integer-divide-by-zero,shift,return", "-fsanitize-trap=integer-divide-by-zero,shift,return",
    "-D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_FAST",
]
del sys.argv[1:]


def sysroot():
    return ["-isysroot", SYSROOT] if SYSROOT else []


_LIBCXX_INCLUDE_FLAGS = None


def libcxx_include_flags():
    global _LIBCXX_INCLUDE_FLAGS
    if _LIBCXX_INCLUDE_FLAGS is None:
        probe = subprocess.run(
            [str(COMPILER), "-stdlib=libc++", *sysroot(), "-E", "-x", "c++", "-", "-v"],
            input="", capture_output=True, text=True, timeout=30,
        )
        flags = []
        in_search = False
        for line in probe.stderr.splitlines():
            if line.startswith("#include <...> search starts here:"):
                in_search = True
                continue
            if in_search:
                if line.startswith("End of search list."):
                    break
                path = line.strip()
                if path.endswith("/c++/v1") and Path(path).is_dir():
                    flags += ["-isystem", path]
        if flags:
            flags = ["-nostdinc++", *flags]
        _LIBCXX_INCLUDE_FLAGS = flags
    return list(_LIBCXX_INCLUDE_FLAGS)


def libcxx_compile_flags():
    return ["-stdlib=libc++", *libcxx_include_flags()]


def libcxx_link_flags():
    if sys.platform == "darwin":
        return ["-lc++"]
    if sys.platform.startswith("linux"):
        llvm_lib = COMPILER.resolve().parent.parent / "lib"
        triple = subprocess.check_output([str(COMPILER), "-print-target-triple"], text=True).strip()
        archives = []
        for name in ("libc++.a", "libc++abi.a"):
            candidates = list(llvm_lib.rglob(name))
            preferred = [path for path in candidates if triple in str(path)]
            candidates = preferred or candidates
            if len(candidates) == 1:
                archives.append(str(candidates[0]))
        if len(archives) == 2:
            return ["-nostdlib++", *archives, "-lm"]
    return []


def compile_native(source, output):
    cmd = [
        str(COMPILER), "-std=c++23", "-O2", *DEFINED, *libcxx_compile_flags(), *sysroot(),
        str(source), "-o", str(output), *libcxx_link_flags(),
    ]
    result = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
    if result.returncode != 0:
        raise AssertionError(f"native compile failed ({result.returncode}): {' '.join(cmd)}\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}")
    return output


def emit_core(source, out_dir, extra_flags=(), allow_failure=False):
    cmd = [
        str(LINTER), "--checks=lifetime", f"--emit-core={out_dir}", str(source), "--",
        "-std=c++23", *DEFINED, *libcxx_compile_flags(), *sysroot(), *extra_flags,
    ]
    result = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
    if not allow_failure and result.returncode != 0:
        raise AssertionError(
            f"tbc-lint failed ({result.returncode}): {' '.join(cmd)}\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}"
        )
    cores = list(Path(out_dir).glob("*.core"))
    assert len(cores) == 1, f"expected 1 .core file from {' '.join(cmd)}, got {cores}\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}"
    return cores[0]


class CoreLoweringTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.scratch = tempfile.TemporaryDirectory()
        scratch = Path(cls.scratch.name)
        text = FIXTURE.read_text()
        cls.expected = dict(re.findall(r"^\s*// EXPECT: (\S+) (\S+)$", text, re.MULTILINE))
        cls.runs = [line.split() for line in re.findall(r"^\s*// RUN: (.+)$", text, re.MULTILINE)]
        cls.undefined = [line.split() for line in re.findall(r"^\s*// UB: (.+)$", text, re.MULTILINE)]
        cls.frame_expectations = dict(re.findall(r"^\s*// FRAME: (\S+) (yes|no)$", text, re.MULTILINE))
        cls.core = emit_core(FIXTURE, scratch)
        checked = subprocess.run([str(CORE), "check", str(cls.core)], capture_output=True, text=True, timeout=60)
        # Each line is `VERDICT ID NAME[: reason]`; the fixture names functions as C++ does.
        cls.verdicts = {}
        cls.ids = {}
        for line in checked.stdout.splitlines():
            verdict, identifier, name = line.split()[:3]
            name = name.rstrip(":")
            cls.verdicts[name] = verdict
            cls.ids[name] = identifier
        framed = subprocess.run([str(CORE), "frame", str(cls.core)], check=True, capture_output=True, text=True, timeout=60)
        cls.framed_ids = set(re.findall(r"^\(func (\S+) ", framed.stdout, re.MULTILINE))
        arity = {run[0]: len(run) - 1 for run in cls.runs}
        calls = "\n".join(
            f'  if (name == "{name}") {{ std::printf("%lld\\n", static_cast<long long>({name}({", ".join(f"value({i})" for i in range(count))}))); return 0; }}'
            for name, count in arity.items())
        driver = scratch / "driver.cpp"
        driver.write_text(
            f'#include "{FIXTURE}"\n#include <cstdio>\n#include <cstdlib>\n#include <string_view>\n'
            "int main(int argc, char** argv) {\n  const std::string_view name = argv[1];\n"
            "  const auto value = [&](int index) { return std::strtoll(argv[index + 2], nullptr, 10); };\n"
            f"{calls}\n  return 2;\n}}\n")
        cls.native = compile_native(driver, scratch / "driver")

    @classmethod
    def tearDownClass(cls):
        cls.scratch.cleanup()

    def test_the_checker_decides_as_expected(self):
        self.assertEqual(self.verdicts, self.expected)

    def test_frame_eligibility_matches_expectations(self):
        for name, expected in self.frame_expectations.items():
            self.assertIn(name, self.ids, f"FRAME target {name} missing from fixture")
            in_frame = self.ids[name] in self.framed_ids
            self.assertEqual(in_frame, expected == "yes", f"{name}: frame={in_frame}, expected {expected}")

    def test_native_and_tbc_core_agree(self):
        compared = 0
        for name, *args in self.runs:
            self.assertEqual(self.verdicts.get(name), "accepted", f"{name} is listed in RUN but verdict is {self.verdicts.get(name)}")
            native = subprocess.run([str(self.native), name, *args], capture_output=True, text=True, timeout=30)
            # A trap kills the program with an expected trap signal; any other signal (e.g. SIGSEGV) is a bug.
            self.assertTrue(
                native.returncode == 0 or native.returncode in EXPECTED_TRAP_SIGNALS,
                f"{name} {args}: unexpected exit code {native.returncode} (stderr: {native.stderr})",
            )
            expected = f"done {native.stdout.strip()}" if native.returncode == 0 else "trap"
            interpreted = subprocess.run([str(CORE), "run", str(self.core), self.ids[name], *args], capture_output=True, text=True, timeout=60)
            self.assertEqual(interpreted.stdout.strip(), expected, f"{name} {args}")
            compared += 1
        self.assertEqual(compared, len(self.runs))

    def test_rejected_functions_reach_undefined_behavior(self):
        # The native program is not run: its behavior is undefined.
        for name, *args in self.undefined:
            self.assertEqual(self.verdicts.get(name), "rejected", name)
            interpreted = subprocess.run([str(CORE), "run", str(self.core), self.ids[name], *args], capture_output=True, text=True, timeout=60)
            self.assertEqual(interpreted.stdout.strip(), "ub", name)
        self.assertGreater(len(self.undefined), 0)

    def test_libcpp_hardening_traps_oob_view_indexing(self):
        # Telar builds with libc++ and _LIBCPP_HARDENING_MODE_FAST so std::span and std::string_view OOB trap.
        scratch = Path(self.scratch.name)
        oob_src = scratch / "oob_views.cpp"
        oob_bin = scratch / "oob_views"
        oob_src.write_text(
            "#include <span>\n"
            "#include <string_view>\n"
            "#if !defined(_LIBCPP_VERSION) || !defined(_LIBCPP_HARDENING_MODE) || _LIBCPP_HARDENING_MODE != _LIBCPP_HARDENING_MODE_FAST\n"
            '#error "expected libc++ with _LIBCPP_HARDENING_MODE_FAST"\n'
            "#endif\n"
            "int main(int argc, char** argv) {\n"
            "  if (argc > 1 && argv[1][0] == 's') {\n"
            "    int data[2] = {1, 2};\n"
            "    std::span<const int> sp{data, 2};\n"
            "    return sp[3];\n"
            "  }\n"
            "  std::string_view sv{\"ab\"};\n"
            "  return static_cast<unsigned char>(sv[3]);\n"
            "}\n"
        )
        compile_native(oob_src, oob_bin)
        for mode in ("s", "v"):
            result = subprocess.run([str(oob_bin), mode], capture_output=True, text=True, timeout=30)
            self.assertIn(result.returncode, EXPECTED_TRAP_SIGNALS, f"expected trap signal for OOB mode {mode}, got {result.returncode}")

    def test_calls_oracle_audit_and_std_container_gate(self):
        audit = subprocess.run([str(CORE), "calls", "--deny-std-containers", str(self.core)], capture_output=True, text=True, timeout=60)
        self.assertEqual(audit.returncode, 0, audit.stderr)
        self.assertIn("calls total=", audit.stdout)
        self.assertIn("in_heap_fixture=", audit.stdout)
        self.assertIn("std_container=0", audit.stdout)
        # Verify Clang-side classification tags owning std:: containers regardless of stdlib ABI.
        bad_src = Path(self.scratch.name) / "bad_vec.cpp"
        bad_dir = Path(self.scratch.name) / "bad_vec_core"
        bad_dir.mkdir(exist_ok=True)
        bad_src.write_text("#include <vector>\nint vec_len(const std::vector<int>& v) { return static_cast<int>(v.size()); }\n")
        bad_core = emit_core(bad_src, bad_dir)
        denied = subprocess.run([str(CORE), "calls", "--deny-std-containers", str(bad_core)], capture_output=True, text=True, timeout=60)
        self.assertEqual(denied.returncode, 1, denied.stdout + denied.stderr)
        self.assertIn("std_container=1", denied.stdout)

    def test_calls_audit_is_order_independent_on_conflicting_ids(self):
        scratch = Path(self.scratch.name)
        clean_core = scratch / "conflict_clean.core"
        dirty_core = scratch / "conflict_dirty.core"
        clean_core.write_text('(func _Z3foov "foo" (locals (int 32 signed)) (params 0)\n  (block ((assign (var 0) (use (const 0)))) (ret (copy (var 0)))))\n')
        dirty_core.write_text('(func _Z3foov "foo" (locals (int 32 signed)) (params 0)\n  (block ((assign (var 0) (call __tbc_std_container_vector (int 32 signed)))) (ret (copy (var 0)))))\n')
        for first, second in ((clean_core, dirty_core), (dirty_core, clean_core)):
            audit = subprocess.run([str(CORE), "calls", "--deny-std-containers", str(first), str(second)], capture_output=True, text=True, timeout=60)
            self.assertEqual(audit.returncode, 1, audit.stdout + audit.stderr)
            self.assertIn("std_container=1", audit.stdout)
            self.assertIn("conflicts=1", audit.stdout)
            self.assertIn(str(first), audit.stderr)
            self.assertIn(str(second), audit.stderr)

    def test_throw_is_approximate_and_excluded_from_frame(self):
        scratch = Path(self.scratch.name)
        throw_src = scratch / "throw_case.cpp"
        throw_dir = scratch / "throw_core"
        throw_dir.mkdir(exist_ok=True)
        throw_src.write_text("int throws_int() { throw 7; }\n")
        throw_core = emit_core(throw_src, throw_dir)
        checked = subprocess.run([str(CORE), "check", str(throw_core)], check=True, capture_output=True, text=True, timeout=60)
        self.assertIn("approximate ", checked.stdout)
        self.assertNotIn("accepted ", checked.stdout)
        framed = subprocess.run([str(CORE), "frame", str(throw_core)], check=True, capture_output=True, text=True, timeout=60)
        self.assertEqual(framed.stdout.strip(), "")

    def test_static_local_and_conditional_ref_are_approximate_and_excluded_from_frame(self):
        # Verify static-local and thread-local functions are excluded from frame attributes and that
        # repeated native calls in one process exhibit stateful initialization (2 then 1).
        framed = subprocess.run([str(CORE), "frame", str(self.core)], check=True, capture_output=True, text=True, timeout=60)
        self.assertNotIn("static_local_init_side_effect", framed.stdout)
        self.assertNotIn("thread_local_init_side_effect", framed.stdout)
        self.assertNotIn("conditional_ref_assign", framed.stdout)
        scratch = Path(self.scratch.name)
        multi_driver = scratch / "multi_call_driver.cpp"
        multi_bin = scratch / "multi_call_driver"
        multi_driver.write_text(
            f'#include "{FIXTURE}"\n#include <cstdio>\n'
            "int main() {\n"
            "  const int first = static_local_init_side_effect(1);\n"
            "  const int second = static_local_init_side_effect(1);\n"
            "  const int ref_true = conditional_ref_assign(1, 1, 2);\n"
            "  const int ref_false = conditional_ref_assign(0, 1, 2);\n"
            '  std::printf("%d %d %d %d\\n", first, second, ref_true, ref_false);\n'
            "  return 0;\n"
            "}\n"
        )
        compile_native(multi_driver, multi_bin)
        out = subprocess.run([str(multi_bin)], check=True, capture_output=True, text=True, timeout=30)
        self.assertEqual(out.stdout.strip(), "2 1 9 1")

    def test_calls_audit_excludes_approximate_callees_from_verified(self):
        scratch = Path(self.scratch.name)
        src = scratch / "approx_callee.cpp"
        out_dir = scratch / "approx_callee_core"
        out_dir.mkdir(exist_ok=True)
        src.write_text(
            "int approx_callee(int x) { static int s = ++x; (void)s; return x; }\n"
            "int calls_approx_callee(int x) { return approx_callee(x); }\n"
        )
        core = emit_core(src, out_dir)
        checked = subprocess.run([str(CORE), "check", str(core)], check=True, capture_output=True, text=True, timeout=60)
        self.assertIn("approximate ", checked.stdout)
        audit = subprocess.run([str(CORE), "calls", str(core)], check=True, capture_output=True, text=True, timeout=60)
        self.assertIn("verified=0", audit.stdout, audit.stdout)

    def test_run_distinguishes_non_comparable_fuel_and_missing_callee(self):
        scratch = Path(self.scratch.name)
        src = scratch / "runner_outcomes.cpp"
        out_dir = scratch / "runner_outcomes_core"
        out_dir.mkdir(exist_ok=True)
        src.write_text(
            "int external_fn(int x);\n"
            "void set_two(int& out) { out = 2; }\n"
            "int call_set_two_and_div(int x) { set_two(x); return 12 / x; }\n"
            "int maybe_mut(int flag, int x) { if (flag) { set_two(x); } return x + 1; }\n"
            "int deep_rec(int n) { return n <= 0 ? 9 : deep_rec(n - 1); }\n"
            "int calls_external(int x) { return external_fn(x); }\n"
        )
        core = emit_core(src, out_dir)
        checked = subprocess.run([str(CORE), "check", str(core)], check=True, capture_output=True, text=True, timeout=60)
        ids = {line.split()[2].rstrip(":"): line.split()[1] for line in checked.stdout.splitlines()}
        div_out = subprocess.run([str(CORE), "run", str(core), ids["call_set_two_and_div"], "0"], check=True, capture_output=True, text=True, timeout=60)
        self.assertEqual(div_out.stdout.strip(), "non-comparable")
        untaken = subprocess.run([str(CORE), "run", str(core), ids["maybe_mut"], "0", "4"], check=True, capture_output=True, text=True, timeout=60)
        self.assertEqual(untaken.stdout.strip(), "done 5")
        taken = subprocess.run([str(CORE), "run", str(core), ids["maybe_mut"], "1", "4"], check=True, capture_output=True, text=True, timeout=60)
        self.assertEqual(taken.stdout.strip(), "non-comparable")
        rec = subprocess.run([str(CORE), "run", str(core), ids["deep_rec"], "20"], check=True, capture_output=True, text=True, timeout=60)
        self.assertEqual(rec.stdout.strip(), "fuel")
        ext = subprocess.run([str(CORE), "run", str(core), ids["calls_external"], "3"], check=True, capture_output=True, text=True, timeout=60)
        self.assertEqual(ext.stdout.strip(), "missing-callee")

    def test_objc_exception_and_scope_constructs_are_approximate(self):
        scratch = Path(self.scratch.name)
        src = scratch / "objc_cases.mm"
        out_dir = scratch / "objc_cases_core"
        out_dir.mkdir(exist_ok=True)
        src.write_text(
            "int objc_try_catch(int x) {\n"
            "  @try { x += 1; } @catch (id) { x += 10; } @finally { x += 100; }\n"
            "  return x;\n"
            "}\n"
            "int objc_autorelease(int x) {\n"
            "  @autoreleasepool { x += 1; }\n"
            "  return x;\n"
            "}\n"
            "int objc_sync(id obj, int x) {\n"
            "  @synchronized(obj) { x += 1; }\n"
            "  return x;\n"
            "}\n"
        )
        core = emit_core(src, out_dir, extra_flags=("-fobjc-exceptions",))
        checked = subprocess.run([str(CORE), "check", str(core)], check=True, capture_output=True, text=True, timeout=60)
        verdicts = {line.split()[2].rstrip(":"): line.split()[0] for line in checked.stdout.splitlines()}
        for fn in ("objc_try_catch", "objc_autorelease", "objc_sync"):
            self.assertEqual(verdicts.get(fn), "approximate", f"{fn}: {verdicts}")
        framed = subprocess.run([str(CORE), "frame", str(core)], check=True, capture_output=True, text=True, timeout=60)
        self.assertEqual(framed.stdout.strip(), "")

    def test_range_for_break_and_continue_run_loop_var_destructor(self):
        scratch = Path(self.scratch.name)
        src = scratch / "range_for_raii.cpp"
        out_dir = scratch / "range_for_raii_core"
        out_dir.mkdir(exist_ok=True)
        src.write_text(
            "struct Item { int v; ~Item() {} };\n"
            "int range_for_exits(int mode) {\n"
            "  Item arr[2] = {{1}, {2}};\n"
            "  int total = 0;\n"
            "  for (Item it : arr) {\n"
            "    if (mode == 1) continue;\n"
            "    if (mode == 2) break;\n"
            "    total += it.v;\n"
            "  }\n"
            "  return total;\n"
            "}\n"
        )
        core = emit_core(src, out_dir)
        text = core.read_text()
        fn_block = text[text.index('"range_for_exits"'):]
        # Normal iteration, continue, and break must each emit a destructor call for `it`.
        self.assertGreaterEqual(fn_block.count("__dtor_Item"), 3, fn_block)

    def test_core_filename_escaping_and_skipped_template_audit(self):
        scratch = Path(self.scratch.name)
        dir_a = scratch / "a"
        dir_a.mkdir(exist_ok=True)
        src_slash = dir_a / "b.cpp"
        src_pct = scratch / "a%b.cpp"
        src_slash.write_text("int f1(int x) { return x + 1; }\n")
        src_pct.write_text("int f2(int x) { return x + 2; }\n")
        out_dir = scratch / "collision_out"
        out_dir.mkdir(exist_ok=True)
        for src in (src_slash, src_pct):
            subprocess.run(
                [str(LINTER), "--checks=lifetime", f"--emit-core={out_dir}", str(src), "--", "-std=c++23", *DEFINED, *libcxx_compile_flags(), *sysroot()],
                check=True, capture_output=True, text=True, timeout=60,
            )
        cores = sorted(p.name for p in out_dir.glob("*.core"))
        self.assertEqual(len(cores), 2, cores)
        # Same-file template instantiation must be reported as skipped, separate from external ffi.
        tmpl_src = scratch / "tmpl_audit.cpp"
        tmpl_dir = scratch / "tmpl_audit_core"
        tmpl_dir.mkdir(exist_ok=True)
        tmpl_src.write_text(
            "template <typename T> T id_t(T x) { return x; }\n"
            "int call_tmpl(int x) { return id_t(x); }\n"
        )
        tmpl_core = emit_core(tmpl_src, tmpl_dir)
        audit = subprocess.run([str(CORE), "calls", str(tmpl_core)], check=True, capture_output=True, text=True, timeout=60)
        self.assertIn("skipped=1", audit.stdout, audit.stdout)
        self.assertIn("ffi=0", audit.stdout, audit.stdout)

    def test_real_telar_utf8_functions_agree_with_native(self):
        repo_root = Path(__file__).resolve().parents[3]
        utf8_mod = repo_root / "lib" / "base" / "text" / "utf8" / "utf8.cppm"
        if not utf8_mod.exists():
            self.skipTest("standalone lib/tbc checkout without lib/base/text/utf8/utf8.cppm")
        scratch = Path(self.scratch.name)
        utf8_dir = scratch / "real_utf8_core"
        utf8_dir.mkdir(exist_ok=True)
        raw = utf8_mod.read_text()
        body_start = raw.index("namespace telar")
        body_end = raw.rindex("}")
        src = scratch / "real_utf8.cpp"
        src.write_text("#include <cstddef>\n#include <cstdint>\n#include <exception>\n#include <string_view>\n" + raw[body_start:body_end] + "\n")
        utf8_core = emit_core(src, utf8_dir)
        checked = subprocess.run([str(CORE), "check", str(utf8_core)], capture_output=True, text=True, timeout=60)
        self.assertEqual(checked.returncode, 0, checked.stdout + checked.stderr)
        verdicts = {}
        ids = {}
        for line in checked.stdout.splitlines():
            verdict, identifier, name = line.split()[:3]
            verdicts[name.rstrip(":")] = verdict
            ids[name.rstrip(":")] = identifier
        cases = [
            ("telar::utf8::isContinuation", ["0"]),
            ("telar::utf8::isContinuation", ["128"]),
            ("telar::utf8::isContinuation", ["191"]),
            ("telar::utf8::isContinuation", ["192"]),
            ("telar::utf8::sequenceLength", ["65"]),
            ("telar::utf8::sequenceLength", ["192"]),
            ("telar::utf8::sequenceLength", ["194"]),
            ("telar::utf8::sequenceLength", ["224"]),
            ("telar::utf8::sequenceLength", ["240"]),
            ("telar::utf8::sequenceLength", ["245"]),
            ("telar::utf8::scalarSecond", ["224", "159"]),
            ("telar::utf8::scalarSecond", ["224", "160"]),
            ("telar::utf8::scalarSecond", ["237", "159"]),
            ("telar::utf8::scalarSecond", ["237", "160"]),
            ("telar::utf8::scalarSecond", ["240", "143"]),
            ("telar::utf8::scalarSecond", ["244", "144"]),
        ]
        driver = scratch / "utf8_driver.cpp"
        driver.write_text(
            f'#include "{src}"\n#include <cstdio>\n#include <cstdlib>\n#include <string_view>\n'
            "int main(int argc, char** argv) {\n"
            "  const std::string_view name = argv[1];\n"
            "  const auto u8 = [&](int i) { return static_cast<std::uint8_t>(std::strtoul(argv[i + 2], nullptr, 10)); };\n"
            '  if (name == "telar::utf8::isContinuation") { std::printf("%lld\\n", static_cast<long long>(telar::utf8::isContinuation(u8(0)))); return 0; }\n'
            '  if (name == "telar::utf8::sequenceLength") { std::printf("%lld\\n", static_cast<long long>(telar::utf8::sequenceLength(u8(0)))); return 0; }\n'
            '  if (name == "telar::utf8::scalarSecond") { std::printf("%lld\\n", static_cast<long long>(telar::utf8::scalarSecond(u8(0), u8(1)))); return 0; }\n'
            "  return 2;\n}\n"
        )
        native_bin = compile_native(driver, scratch / "utf8_driver")
        for name, args in cases:
            self.assertEqual(verdicts.get(name), "accepted", f"{name}: {verdicts.get(name)}")
            native = subprocess.run([str(native_bin), name, *args], check=True, capture_output=True, text=True, timeout=30)
            interpreted = subprocess.run([str(CORE), "run", str(utf8_core), ids[name], *args], check=True, capture_output=True, text=True, timeout=60)
            self.assertEqual(interpreted.stdout.strip(), f"done {native.stdout.strip()}", f"{name} {args}")

    def test_emit_core_fails_on_linter_error(self):
        scratch = Path(self.scratch.name)
        bad_src = scratch / "invalid_syntax.cpp"
        bad_dir = scratch / "invalid_syntax_core"
        bad_dir.mkdir(exist_ok=True)
        bad_src.write_text("#include <this_header_does_not_exist_tbc>\nint f() { return 1; }\n")
        with self.assertRaises(AssertionError) as ctx:
            emit_core(bad_src, bad_dir)
        self.assertIn("tbc-lint failed", str(ctx.exception))
        self.assertIn("this_header_does_not_exist_tbc", str(ctx.exception))

    def test_nested_call_signature_mismatch_is_non_comparable(self):
        scratch = Path(self.scratch.name)
        core = scratch / "sig_mismatch.core"
        # Callee takes 1 int32 param; caller_arity passes 2, caller_repr passes (int 0 unsigned).
        core.write_text(
            '(func callee "callee" (locals (int 32 signed) (int 32 signed)) (params 1)\n'
            '  (block ((assign (var 1) (binop mul (int 32 signed) (copy (var 0)) (const 2)))) (ret (copy (var 1)))))\n'
            '(func caller_arity "caller_arity" (locals (int 32 signed) (int 0 unsigned) (int 32 signed)) (params 1)\n'
            '  (block ((assign (var 1) (use (const 0))) (assign (var 2) (call callee (int 32 signed) (copy (var 1)) (copy (var 0))))) (ret (copy (var 2)))))\n'
            '(func caller_repr "caller_repr" (locals (int 32 signed) (int 0 unsigned) (int 32 signed)) (params 1)\n'
            '  (block ((assign (var 1) (use (const 0))) (assign (var 2) (call callee (int 32 signed) (copy (var 1))))) (ret (copy (var 2)))))\n'
        )
        for fn in ("caller_arity", "caller_repr"):
            out = subprocess.run([str(CORE), "run", str(core), fn, "5"], check=True, capture_output=True, text=True, timeout=60)
            self.assertEqual(out.stdout.strip(), "non-comparable", fn)

    def test_cross_tu_method_call_is_missing_callee(self):
        scratch = Path(self.scratch.name)
        src = scratch / "cross_tu.cpp"
        out_dir = scratch / "cross_tu_core"
        out_dir.mkdir(exist_ok=True)
        src.write_text(
            "struct CrossTu { int x; int get(int k) const; };\n"
            "int call_cross_tu(int k) { CrossTu s{1}; return s.get(k); }\n"
        )
        core = emit_core(src, out_dir)
        checked = subprocess.run([str(CORE), "check", str(core)], check=True, capture_output=True, text=True, timeout=60)
        ids = {line.split()[2].rstrip(":"): line.split()[1] for line in checked.stdout.splitlines()}
        out = subprocess.run([str(CORE), "run", str(core), ids["call_cross_tu"], "5"], check=True, capture_output=True, text=True, timeout=60)
        self.assertEqual(out.stdout.strip(), "missing-callee")

    def test_check_reports_approximation_reasons(self):
        checked = subprocess.run([str(CORE), "check", str(self.core)], capture_output=True, text=True, timeout=60)
        lines = {line.split()[2].rstrip(":"): line for line in checked.stdout.splitlines()}
        self.assertIn(": ", lines["float32_round"], lines["float32_round"])
        self.assertIn(": ", lines["assume_attr_stmt"], lines["assume_attr_stmt"])
        self.assertIn("__tbc_const_init", lines["constexpr_struct_approx"], lines["constexpr_struct_approx"])
        self.assertIn("__tbc_this_arg_mismatch", lines["call_field_box_ref"], lines["call_field_box_ref"])
        self.assertIn("__tbc_static_local", lines["static_const_dtor_approx"], lines["static_const_dtor_approx"])

    def test_fp_contraction_and_fast_math_are_approximate_and_excluded_from_frame(self):
        scratch = Path(self.scratch.name)
        src = scratch / "fp_contract.cpp"
        src.write_text("double fma_expr(double a, double b, double c) { return a * b + c; }\n")
        strict_dir = scratch / "fp_strict_core"
        strict_dir.mkdir(exist_ok=True)
        strict_core = emit_core(src, strict_dir)
        strict_checked = subprocess.run([str(CORE), "check", str(strict_core)], check=True, capture_output=True, text=True, timeout=60)
        self.assertIn("accepted ", strict_checked.stdout)
        strict_framed = subprocess.run([str(CORE), "frame", str(strict_core)], check=True, capture_output=True, text=True, timeout=60)
        self.assertIn("fma_expr", strict_framed.stdout)

        for label, extra, reason in (
            ("contract_on", ("-ffp-contract=on",), "__tbc_fp_contract"),
            ("contract_fast", ("-ffp-contract=fast",), "__tbc_fp_contract"),
            ("fast_math", ("-ffast-math",), "__tbc_fp_options"),
        ):
            out_dir = scratch / f"fp_{label}_core"
            out_dir.mkdir(exist_ok=True)
            core = emit_core(src, out_dir, extra_flags=extra)
            checked = subprocess.run([str(CORE), "check", str(core)], check=True, capture_output=True, text=True, timeout=60)
            self.assertIn("approximate ", checked.stdout, f"{label}: {checked.stdout}")
            self.assertIn(reason, checked.stdout, f"{label}: {checked.stdout}")
            framed = subprocess.run([str(CORE), "frame", str(core)], check=True, capture_output=True, text=True, timeout=60)
            self.assertEqual(framed.stdout.strip(), "", label)

        pragma_src = scratch / "fp_pragma.cpp"
        pragma_dir = scratch / "fp_pragma_core"
        pragma_dir.mkdir(exist_ok=True)
        pragma_src.write_text(
            "#pragma STDC FP_CONTRACT ON\n"
            "double fma_pragma(double a, double b, double c) { return a * b + c; }\n"
        )
        pragma_core = emit_core(pragma_src, pragma_dir)
        pragma_checked = subprocess.run([str(CORE), "check", str(pragma_core)], check=True, capture_output=True, text=True, timeout=60)
        self.assertIn("approximate ", pragma_checked.stdout)
        self.assertIn("__tbc_fp_contract", pragma_checked.stdout)
        pragma_framed = subprocess.run([str(CORE), "frame", str(pragma_core)], check=True, capture_output=True, text=True, timeout=60)
        self.assertEqual(pragma_framed.stdout.strip(), "")

    def test_calls_audit_excludes_incompatible_cross_tu_calls_from_verified(self):
        scratch = Path(self.scratch.name)
        def_src = scratch / "cross_audit_def.cpp"
        call_src = scratch / "cross_audit_call.cpp"
        def_dir = scratch / "cross_audit_def_core"
        call_dir = scratch / "cross_audit_call_core"
        def_dir.mkdir(exist_ok=True)
        call_dir.mkdir(exist_ok=True)
        def_src.write_text(
            "struct CrossPair { int a; int b; int sum(int k) const { return a + b + k; } };\n"
            "struct CrossOne { int a; int get() const { return a; } };\n"
            "int add_one(int x) { return x + 1; }\n"
        )
        call_src.write_text(
            "struct CrossPair { int a; int b; int sum(int k) const; };\n"
            "struct CrossOne { int a; int get() const; };\n"
            "int add_one(int x);\n"
            "int call_pair(const CrossPair& p, int k) { return p.sum(k); }\n"
            "int call_one(const CrossOne& o) { return o.get(); }\n"
            "int call_add(int x) { return add_one(x); }\n"
        )
        def_core = emit_core(def_src, def_dir)
        call_core = emit_core(call_src, call_dir)
        audit = subprocess.run([str(CORE), "calls", str(def_core), str(call_core)], check=True, capture_output=True, text=True, timeout=60)
        self.assertIn("verified=1", audit.stdout, audit.stdout)
        self.assertIn("incompatible=2", audit.stdout, audit.stdout)


if __name__ == "__main__":
    unittest.main()
