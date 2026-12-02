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
    "-fsanitize=integer-divide-by-zero,shift,return", "-fsanitize-trap=integer-divide-by-zero,shift,return",
    "-D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_FAST",
]
del sys.argv[1:]


def sysroot():
    return ["-isysroot", SYSROOT] if SYSROOT else []


def libcxx_flags():
    flags = ["-stdlib=libc++"]
    if sys.platform == "darwin":
        flags.append("-lc++")
    elif sys.platform.startswith("linux"):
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
            flags.extend(["-nostdlib++", *archives, "-lm"])
    return flags


class CoreLoweringTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.scratch = tempfile.TemporaryDirectory()
        scratch = Path(cls.scratch.name)
        text = FIXTURE.read_text()
        cls.expected = dict(re.findall(r"^\s*// EXPECT: (\S+) (\S+)$", text, re.MULTILINE))
        cls.runs = [line.split() for line in re.findall(r"^\s*// RUN: (.+)$", text, re.MULTILINE)]
        cls.undefined = [line.split() for line in re.findall(r"^\s*// UB: (.+)$", text, re.MULTILINE)]
        subprocess.run([str(LINTER), "--checks=lifetime", f"--emit-core={scratch}", str(FIXTURE), "--", "-std=c++23", *sysroot()], capture_output=True, text=True, timeout=60)
        cores = list(scratch.glob("*.core"))
        assert len(cores) == 1, cores
        cls.core = cores[0]
        checked = subprocess.run([str(CORE), "check", str(cls.core)], capture_output=True, text=True, timeout=60)
        # Each line is `VERDICT ID NAME[: reason]`; the fixture names functions as C++ does.
        cls.verdicts = {}
        cls.ids = {}
        for line in checked.stdout.splitlines():
            verdict, identifier, name = line.split()[:3]
            name = name.rstrip(":")
            cls.verdicts[name] = verdict
            cls.ids[name] = identifier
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
        cls.native = scratch / "driver"
        subprocess.run([str(COMPILER), "-std=c++23", "-O2", *DEFINED, *libcxx_flags(), *sysroot(), str(driver), "-o", str(cls.native)], check=True, capture_output=True, text=True, timeout=120)

    @classmethod
    def tearDownClass(cls):
        cls.scratch.cleanup()

    def test_the_checker_decides_as_expected(self):
        self.assertEqual(self.verdicts, self.expected)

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
        subprocess.run([str(COMPILER), "-std=c++23", "-O2", *DEFINED, *libcxx_flags(), *sysroot(), str(oob_src), "-o", str(oob_bin)], check=True, capture_output=True, text=True, timeout=120)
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
        subprocess.run([str(LINTER), "--checks=lifetime", f"--emit-core={bad_dir}", str(bad_src), "--", "-std=c++23", *sysroot()], check=True, capture_output=True, text=True, timeout=60)
        bad_cores = list(bad_dir.glob("*.core"))
        self.assertEqual(len(bad_cores), 1, bad_cores)
        denied = subprocess.run([str(CORE), "calls", "--deny-std-containers", str(bad_cores[0])], capture_output=True, text=True, timeout=60)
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
        subprocess.run([str(LINTER), "--checks=lifetime", f"--emit-core={throw_dir}", str(throw_src), "--", "-std=c++23", *sysroot()], check=True, capture_output=True, text=True, timeout=60)
        cores = list(throw_dir.glob("*.core"))
        self.assertEqual(len(cores), 1, cores)
        checked = subprocess.run([str(CORE), "check", str(cores[0])], check=True, capture_output=True, text=True, timeout=60)
        self.assertIn("approximate ", checked.stdout)
        self.assertNotIn("accepted ", checked.stdout)
        framed = subprocess.run([str(CORE), "frame", str(cores[0])], check=True, capture_output=True, text=True, timeout=60)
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
        subprocess.run([str(COMPILER), "-std=c++23", "-O2", *DEFINED, *libcxx_flags(), *sysroot(), str(multi_driver), "-o", str(multi_bin)], check=True, capture_output=True, text=True, timeout=120)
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
        subprocess.run([str(LINTER), "--checks=lifetime", f"--emit-core={out_dir}", str(src), "--", "-std=c++23", *sysroot()], capture_output=True, text=True, timeout=60)
        cores = list(out_dir.glob("*.core"))
        self.assertEqual(len(cores), 1, cores)
        checked = subprocess.run([str(CORE), "check", str(cores[0])], check=True, capture_output=True, text=True, timeout=60)
        self.assertIn("approximate ", checked.stdout)
        audit = subprocess.run([str(CORE), "calls", str(cores[0])], check=True, capture_output=True, text=True, timeout=60)
        self.assertIn("verified=0", audit.stdout, audit.stdout)

    def test_run_reports_non_comparable_for_mutable_ref_calls(self):
        scratch = Path(self.scratch.name)
        src = scratch / "mut_ref_call.cpp"
        out_dir = scratch / "mut_ref_call_core"
        out_dir.mkdir(exist_ok=True)
        src.write_text(
            "void set_five(int& out) { out = 5; }\n"
            "int call_set_five(int x) { set_five(x); return x; }\n"
        )
        subprocess.run([str(LINTER), "--checks=lifetime", f"--emit-core={out_dir}", str(src), "--", "-std=c++23", *sysroot()], check=True, capture_output=True, text=True, timeout=60)
        cores = list(out_dir.glob("*.core"))
        self.assertEqual(len(cores), 1, cores)
        checked = subprocess.run([str(CORE), "check", str(cores[0])], check=True, capture_output=True, text=True, timeout=60)
        ids = {line.split()[2].rstrip(":"): line.split()[1] for line in checked.stdout.splitlines()}
        interpreted = subprocess.run([str(CORE), "run", str(cores[0]), ids["call_set_five"], "0"], check=True, capture_output=True, text=True, timeout=60)
        self.assertEqual(interpreted.stdout.strip(), "non-comparable")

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
        src.write_text("#include <cstddef>\n#include <cstdint>\n#include <string_view>\n" + raw[body_start:body_end] + "\n")
        subprocess.run([str(LINTER), "--checks=lifetime", f"--emit-core={utf8_dir}", str(src), "--", "-std=c++23", *sysroot()], check=True, capture_output=True, text=True, timeout=60)
        cores = list(utf8_dir.glob("*.core"))
        self.assertEqual(len(cores), 1, cores)
        checked = subprocess.run([str(CORE), "check", str(cores[0])], check=True, capture_output=True, text=True, timeout=60)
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
        native_bin = scratch / "utf8_driver"
        subprocess.run([str(COMPILER), "-std=c++23", "-O2", *DEFINED, *sysroot(), str(driver), "-o", str(native_bin)], check=True, capture_output=True, text=True, timeout=120)
        for name, args in cases:
            self.assertEqual(verdicts.get(name), "accepted", f"{name}: {verdicts.get(name)}")
            native = subprocess.run([str(native_bin), name, *args], check=True, capture_output=True, text=True, timeout=30)
            interpreted = subprocess.run([str(CORE), "run", str(cores[0]), ids[name], *args], check=True, capture_output=True, text=True, timeout=60)
            self.assertEqual(interpreted.stdout.strip(), f"done {native.stdout.strip()}", f"{name} {args}")


if __name__ == "__main__":
    unittest.main()
