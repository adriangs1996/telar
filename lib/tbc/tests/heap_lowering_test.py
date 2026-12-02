"""tbc's lowering to tbc-heap against what each function of fixtures/heap/lowering.cpp expects.

Each function says whether the lowering translates it (EXPECT: heapfunc NAME) or rejects it with a
reason (EXPECT: unsupported NAME), and each constant global whose address one takes whether it is
given (EXPECT: heapglobal NAME); and instructions its lowering must hold (HOLDS: NAME TEXT). The test
lowers the fixture with `tbc-lint --emit-heap` under -fno-strict-aliasing, which typed cells need, and
-fno-finite-loops, which loops need, compares, and checks that tbc-verify reads the result
(`tbc-verify print-lean`); and lowers it again with -fwrapv, which defines signed arithmetic, without
-fno-finite-loops, and without -fno-strict-aliasing; and lowers a function for a big-endian and a
32-bit target, which tbc-heap does not model, and for one of the Microsoft C++ ABI, which the lowering
does not read.

Arguments: tbc-lint, the SDK root (may be empty), tbc-verify.
"""

from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

LINTER = Path(sys.argv[1]).resolve()
SYSROOT = sys.argv[2]
VERIFY = Path(sys.argv[3]).resolve()
FIXTURE = Path(__file__).parent / "fixtures" / "heap" / "lowering.cpp"
del sys.argv[1:]


def lower(scratch, *flags, source=FIXTURE):
    """The lowering of `source` under `flags`: its file, and each item by name, its kind and its text."""
    scratch.mkdir()
    sysroot = ["-isysroot", SYSROOT] if SYSROOT else []
    none = scratch / "none.txt"
    none.write_text("")
    lowered = subprocess.run([str(LINTER), "--checks=safety", f"--scope=safety={none}", f"--emit-heap={scratch}", str(source), "--", "-std=c++23", *flags, *sysroot], capture_output=True, text=True, timeout=60)
    assert lowered.returncode == 0, lowered.stderr
    cores = list(scratch.glob("*.core"))
    assert len(cores) == 1, cores
    # An item begins on a line that begins with `(`: `(heapfunc ID "NAME"`, `(heapglobal ID "NAME"` or
    # `(unsupported ID "NAME"`.
    items = {}
    for item in re.split(r"\n(?=\()", cores[0].read_text().strip()):
        kind, name = re.match(r'\((heapfunc|heapglobal|unsupported) \S+ "([^"]*)"', item).groups()
        items[name] = (kind, item)
    return cores[0], items


class HeapLoweringTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.scratch = tempfile.TemporaryDirectory()
        scratch = Path(cls.scratch.name)
        text = FIXTURE.read_text()
        cls.expected = {name: kind for kind, name in re.findall(r"^\s*// EXPECT: (heapfunc|heapglobal|unsupported) (.+)$", text, re.MULTILINE)}
        cls.holds = re.findall(r"^\s*// HOLDS: (\w+|.+?\)(?: const)?) (\(.+)$", text, re.MULTILINE)
        cls.core, cls.items = lower(scratch / "relaxed", "-fno-strict-aliasing", "-fno-finite-loops")
        _, cls.wrapping = lower(scratch / "wrapping", "-fno-strict-aliasing", "-fno-finite-loops", "-fwrapv")
        _, cls.finite = lower(scratch / "finite", "-fno-strict-aliasing")
        _, cls.strict = lower(scratch / "strict", "-fno-finite-loops")

    @classmethod
    def tearDownClass(cls):
        cls.scratch.cleanup()

    def test_each_function_lowers_as_expected(self):
        self.assertEqual({name: kind for name, (kind, _) in self.items.items()}, self.expected)

    def test_lowerings_hold_their_instructions(self):
        self.assertGreater(len(self.holds), 0)
        for name, instruction in self.holds:
            self.assertIn(instruction, self.items[name][1], name)

    def test_signed_arithmetic_wraps_under_fwrapv(self):
        kind, text = self.wrapping["Slot<int>::bump(int &)"]
        self.assertEqual(kind, "heapfunc")
        self.assertIn("(binop add (int 32 signed) (copy (at 0 0 (int 32 signed))) (const 1))", text)

    def test_loops_need_no_finite_loops(self):
        for name in ["countDown(unsigned long)", "firstZero(const int *, unsigned long)", "spin(const int *)"]:
            kind, text = self.finite[name]
            self.assertEqual(kind, "unsupported", name)
            self.assertIn("-fno-finite-loops", text, name)

    def test_strict_aliasing_lowers_nothing(self):
        self.assertIn("Slot<int>::allocate()", self.strict)
        for name, (kind, text) in self.strict.items():
            self.assertEqual(kind, "unsupported", name)
            if self.items[name][0] == "heapfunc":
                self.assertIn("-fno-strict-aliasing", text, name)

    def test_other_targets_lower_nothing(self):
        # tbc-heap's bytes are little-endian and its pointers 64-bit, and the lowering reads the Itanium C++
        # ABI: a big-endian, 32-bit or Microsoft ABI target is rejected.
        scratch = Path(self.scratch.name) / "targets"
        scratch.mkdir()
        source = scratch / "same.cpp"
        source.write_text("unsigned long same(unsigned long value) { return value; }\n")
        for target in ("powerpc64-unknown-linux-gnu", "i686-unknown-linux-gnu", "x86_64-pc-windows-msvc"):
            _, items = lower(scratch / target, "-fno-strict-aliasing", f"--target={target}", source=source)
            kind, text = items["same(unsigned long)"]
            self.assertEqual(kind, "unsupported", target)
            self.assertIn("little-endian with 64-bit pointers", text, target)

    def test_tbc_verify_reads_the_lowering(self):
        printed = subprocess.run([str(VERIFY), "print-lean", str(self.core)], capture_output=True, text=True, timeout=60)
        self.assertEqual(printed.returncode, 0, printed.stderr)
        self.assertIn("def getFn : Func", printed.stdout)

    def test_heap_execution_self_assign_and_shift_trap_vs_ub(self):
        # H1: Trivial record self-assignment executes to `done 3`, never `ub`.
        self_assign = subprocess.run(
            [str(VERIFY), "run-heap", str(self.core), "selfAssignRecord(unsigned int)", "3"],
            check=True, capture_output=True, text=True, timeout=60,
        )
        self.assertEqual(self_assign.stdout.strip(), "done 3")

        # H2: Without -fsanitize=shift, out-of-range shift (1u << 32) is `ub`.
        shift_ub = subprocess.run(
            [str(VERIFY), "run-heap", str(self.core), "shiftByCount(unsigned int)", "32"],
            check=True, capture_output=True, text=True, timeout=60,
        )
        self.assertEqual(shift_ub.stdout.strip(), "ub")

        # H2: With -fsanitize=shift -fsanitize-trap=shift, out-of-range shift (1u << 32) is `trap`,
        # while in-range shift (1u << 3) is `done 8`.
        san_core, _ = lower(
            Path(self.scratch.name) / "san_shift",
            "-fno-strict-aliasing", "-fno-finite-loops", "-fsanitize=shift", "-fsanitize-trap=shift",
        )
        shift_trap = subprocess.run(
            [str(VERIFY), "run-heap", str(san_core), "shiftByCount(unsigned int)", "32"],
            check=True, capture_output=True, text=True, timeout=60,
        )
        self.assertEqual(shift_trap.stdout.strip(), "trap")
        shift_ok = subprocess.run(
            [str(VERIFY), "run-heap", str(san_core), "shiftByCount(unsigned int)", "3"],
            check=True, capture_output=True, text=True, timeout=60,
        )
        self.assertEqual(shift_ok.stdout.strip(), "done 8")


if __name__ == "__main__":
    unittest.main()
