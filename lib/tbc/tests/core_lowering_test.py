"""tbc's lowering to tbc-core against the native program and the verified checker.

Each function of fixtures/core/lowering.cpp says what the checker decides of it (EXPECT) and the
arguments it runs with (RUN). The test lowers the fixture with `tbc-lint --emit-core`, checks the
result with `tbc-verify check`, and runs every accepted function both natively, compiled with the
flags telar builds with, and in tbc-core's interpreter: the two must agree, value or trap.

Arguments: tbc-lint, the C++ compiler, the SDK root (may be empty), tbc-verify.
"""

from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

LINTER = Path(sys.argv[1]).resolve()
COMPILER = Path(sys.argv[2]).resolve()
SYSROOT = sys.argv[3]
CORE = Path(sys.argv[4]).resolve()
FIXTURE = Path(__file__).parent / "fixtures" / "core" / "lowering.cpp"
# What cmake/TelarBuild.cmake gives every telar target, so the native run has tbc-core's semantics.
DEFINED = [
    "-fwrapv", "-fno-strict-aliasing", "-fno-finite-loops", "-fno-strict-float-cast-overflow",
    "-fsanitize=integer-divide-by-zero,shift,return", "-fsanitize-trap=integer-divide-by-zero,shift,return",
]
del sys.argv[1:]


def sysroot():
    return ["-isysroot", SYSROOT] if SYSROOT else []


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
        subprocess.run([str(COMPILER), "-std=c++23", "-O2", *DEFINED, *sysroot(), str(driver), "-o", str(cls.native)], check=True, capture_output=True, text=True, timeout=120)

    @classmethod
    def tearDownClass(cls):
        cls.scratch.cleanup()

    def test_the_checker_decides_as_expected(self):
        self.assertEqual(self.verdicts, self.expected)

    def test_native_and_tbc_core_agree(self):
        compared = 0
        for name, *args in self.runs:
            if self.verdicts.get(name) != "accepted":
                continue
            native = subprocess.run([str(self.native), name, *args], capture_output=True, text=True, timeout=30)
            # A trap kills the program with a signal; any other failure is the driver's.
            self.assertTrue(native.returncode == 0 or native.returncode < 0, f"{name} {args}: {native.stderr}")
            expected = f"done {native.stdout.strip()}" if native.returncode == 0 else "trap"
            interpreted = subprocess.run([str(CORE), "run", str(self.core), self.ids[name], *args], capture_output=True, text=True, timeout=60)
            self.assertEqual(interpreted.stdout.strip(), expected, f"{name} {args}")
            compared += 1
        self.assertGreater(compared, 0)

    def test_rejected_functions_reach_undefined_behavior(self):
        # The native program is not run: its behavior is undefined.
        for name, *args in self.undefined:
            self.assertEqual(self.verdicts.get(name), "rejected", name)
            interpreted = subprocess.run([str(CORE), "run", str(self.core), self.ids[name], *args], capture_output=True, text=True, timeout=60)
            self.assertEqual(interpreted.stdout.strip(), "ub", name)
        self.assertGreater(len(self.undefined), 0)


if __name__ == "__main__":
    unittest.main()
