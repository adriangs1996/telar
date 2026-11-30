"""tbc's lowering to tbc-heap against what each function of fixtures/heap/lowering.cpp expects.

Each function says whether the lowering translates it (EXPECT: heapfunc NAME) or rejects it with a
reason (EXPECT: unsupported NAME), and instructions its lowering must hold (HOLDS: NAME TEXT). The test
lowers the fixture with `tbc-lint --emit-heap`, compares, and checks that tbc-verify reads the result
(`tbc-verify print-lean`).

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


class HeapLoweringTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.scratch = tempfile.TemporaryDirectory()
        scratch = Path(cls.scratch.name)
        text = FIXTURE.read_text()
        cls.expected = {name: kind for kind, name in re.findall(r"^\s*// EXPECT: (heapfunc|unsupported) (.+)$", text, re.MULTILINE)}
        cls.holds = re.findall(r"^\s*// HOLDS: (.+?\)(?: const)?) (\(.+)$", text, re.MULTILINE)
        sysroot = ["-isysroot", SYSROOT] if SYSROOT else []
        none = scratch / "none.txt"
        none.write_text("")
        lowered = subprocess.run([str(LINTER), "--checks=safety", f"--scope=safety={none}", f"--emit-heap={scratch}", str(FIXTURE), "--", "-std=c++23", *sysroot], capture_output=True, text=True, timeout=60)
        assert lowered.returncode == 0, lowered.stderr
        cores = list(scratch.glob("*.core"))
        assert len(cores) == 1, cores
        cls.core = cores[0]
        cls.text = cls.core.read_text()
        # An item begins on a line that begins with `(`: `(heapfunc ID "NAME"` or `(unsupported ID "NAME"`.
        cls.items = {}
        for item in re.split(r"\n(?=\()", cls.text.strip()):
            kind, name = re.match(r'\((heapfunc|unsupported) \S+ "([^"]*)"', item).groups()
            cls.items[name] = (kind, item)

    @classmethod
    def tearDownClass(cls):
        cls.scratch.cleanup()

    def test_each_function_lowers_as_expected(self):
        self.assertEqual({name: kind for name, (kind, _) in self.items.items()}, self.expected)

    def test_lowerings_hold_their_instructions(self):
        self.assertGreater(len(self.holds), 0)
        for name, instruction in self.holds:
            self.assertIn(instruction, self.items[name][1], name)

    def test_tbc_verify_reads_the_lowering(self):
        printed = subprocess.run([str(VERIFY), "print-lean", str(self.core)], capture_output=True, text=True, timeout=60)
        self.assertEqual(printed.returncode, 0, printed.stderr)
        self.assertIn("def getFn : Func", printed.stdout)


if __name__ == "__main__":
    unittest.main()
