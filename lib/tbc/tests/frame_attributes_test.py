"""The frame attributes tbc-plugin.so attaches as a pass plugin (linter/frame_attributes.cpp).

A unit is lowered with `tbc-lint --emit-core`, its call-free certified functions listed with
`tbc-verify frame`, and compiled again with the plugin loaded as a Clang plugin and as a pass
plugin. A certified definition gets memory(argmem: readwrite, inaccessiblemem: write) and nofree and
defines its hidden marker; a unit that only declares it gets the attributes and references the
marker; a definition changed after the list was written gets nothing, and the unit that relied on it
no longer links, nor does one that relies on a marker of another image. A listed definition its unit
cannot vouch for, because its code calls, because the unit is instrumented after the pass or
because the definition is interposable, is an error of that unit. A weak definition, and a name two
programs define, are not listed.

Arguments: tbc-plugin.so, tbc-lint, the C compiler (clang++ beside it), the SDK root (may be
empty), tbc-verify. The ELF cases link with the ld.lld beside the compiler, where there is one.
"""

from pathlib import Path
import os
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest

PLUGIN = Path(sys.argv[1]).resolve()
LINTER = Path(sys.argv[2]).resolve()
COMPILER = Path(sys.argv[3]).resolve().with_name("clang++")
SYSROOT = sys.argv[4]
VERIFY = Path(sys.argv[5]).resolve()
LLD = COMPILER.with_name("ld.lld")
del sys.argv[1:]

DEFINITIONS = """
struct Counter {
  int count;
  int limit;
  int next();
  int ratio() const;
};

int Counter::next() {
  count = count + 1;
  return count;
}

int Counter::ratio() const {
  return count / 3;
}

int tick();

int calls() {
  return tick();
}

struct Device {
  volatile int status;
  int poll();
};

int Device::poll() {
  return status;
}

constexpr int triple(int value) {
  return value * 3;
}

int scaled(int& value) {
  return triple(4) + value;
}
"""

USES = """
struct Counter {
  int count;
  int limit;
  int next();
  int ratio() const;
};

int seen;

int twice(Counter& counter) {
  seen = 1;
  const int first = counter.next();
  return first + counter.next() + seen;
}

int calls();
int tick() { return 0; }

int main() {
  Counter counter{0, 0};
  return twice(counter) + counter.ratio() + calls();
}
"""

FRAME = "memory(argmem: readwrite, inaccessiblemem: write)"
NEXT = "_ZN7Counter4nextEv"

# A certified weak definition, a strong one of another unit that writes a global, and a caller: the
# linker keeps the strong one, which the caller must not take for the certified one.
WEAK = "__attribute__((weak)) int step(int& x) { x = x + 1; return x; }\n"
STRONG = "extern int seen;\nint step(int& x) { seen = 5; return x; }\n"
CALLER = "int step(int& x);\nint seen;\nint main() { int v = 0; seen = 1; step(v); return seen; }\n"
# A library that certifies `step`, and an executable that defines its own and calls it.
LIBRARY = "int step(int& x) { x = x + 1; return x; }\nint entry(int& x) { return step(x); }\n"


def sysroot():
    return ["-isysroot", SYSROOT] if SYSROOT else []


def attributes(ir, symbol):
    """The attribute group text of the function `symbol` defines or declares in `ir`."""
    line = re.search(rf"^(?:define|declare) .*@{symbol}\(.*#(\d+)", ir, re.MULTILINE)
    assert line, symbol
    group = re.search(rf"^attributes #{line.group(1)} = \{{(.*)\}}$", ir, re.MULTILINE)
    return group.group(1)


def run(command, **options):
    return subprocess.run(command, capture_output=True, text=True, timeout=120, **options)


class FrameAttributesTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.write("definitions.cpp", textwrap.dedent(DEFINITIONS))
        self.write("uses.cpp", textwrap.dedent(USES))
        self.list = self.certify("definitions.cpp")

    def tearDown(self):
        self.directory.cleanup()

    def write(self, name, text):
        (self.root / name).write_text(text)

    def certify(self, *sources):
        """Lowers `sources` and writes the list `tbc-verify frame` makes of them."""
        cores = self.root / "cores"
        shutil.rmtree(cores, ignore_errors=True)
        cores.mkdir()
        for source in sources:
            run([str(LINTER), "--checks=lifetime", f"--emit-core={cores}", str(self.root / source), "--", "-std=c++23", *sysroot()])
        listed = run([str(VERIFY), "frame", *map(str, sorted(cores.glob("*.core")))], check=True)
        listing = self.root / "frame.txt"
        listing.write_text(listed.stdout)
        return listing

    def compile(self, source, output, *flags, environment=None, host=True):
        command = [
            str(COMPILER), "-std=c++23", *(sysroot() if host else []), *flags,
            f"-fplugin={PLUGIN}", "-fplugin-arg-tbc-checks=none", f"-fplugin-arg-tbc-frame={self.list}", f"-fpass-plugin={PLUGIN}",
            str(self.root / source), "-o", str(self.root / output),
        ]
        return run(command, env=environment)

    def objects(self, *sources, flags=("-O2",), host=True):
        for source in sources:
            result = self.compile(source, source + ".o", *flags, "-c", host=host)
            self.assertEqual(result.returncode, 0, result.stderr)

    def link(self, output, *objects, flags=()):
        return run([str(COMPILER), *sysroot(), *flags, *(str(self.root / item) for item in objects), "-o", str(self.root / output)])

    def ir(self, source, environment=None):
        # At -O0 LLVM infers no memory attribute, so what the IR has is the pass's.
        result = self.compile(source, source + ".ll", "-O0", "-S", "-emit-llvm", environment=environment)
        self.assertEqual(result.returncode, 0, result.stderr)
        return (self.root / (source + ".ll")).read_text()

    def test_the_list_holds_the_call_free_certified_functions(self):
        # Device::poll's access is volatile, and scaled calls triple, constexpr as it is.
        names = re.findall(r"^\(func (\S+)", self.list.read_text(), re.MULTILINE)
        self.assertEqual(sorted(names), sorted([NEXT, "_ZNK7Counter5ratioEv", "_Z6triplei"]))

    def test_a_certified_definition_gets_the_attributes_and_defines_its_marker(self):
        ir = self.ir("definitions.cpp")
        for symbol in (NEXT, "_ZNK7Counter5ratioEv"):
            group = attributes(ir, symbol)
            self.assertIn(FRAME, group)
            self.assertIn("nofree", group)
            self.assertNotIn("nosync", group)
            self.assertRegex(ir, rf"@__tbc_frame\.[0-9a-f]+\.{symbol} = weak_odr hidden constant i8 0")
        self.assertNotIn("memory(", attributes(ir, "_Z5callsv"))

    def test_a_declaration_gets_the_attributes_and_references_the_marker(self):
        ir = self.ir("uses.cpp")
        self.assertIn(FRAME, attributes(ir, NEXT))
        self.assertRegex(ir, rf"@__tbc_frame\.[0-9a-f]+\.{NEXT} = external hidden global i8")
        self.assertNotIn("memory(", attributes(ir, "_Z5callsv"))

    def test_a_unit_the_frontend_skips_gets_nothing(self):
        # TBC_PLUGIN_DISABLE skips the plugin's consumers, the frame's among them, though the list
        # is loaded: the pass must not take every listed function for one certified elsewhere.
        ir = self.ir("uses.cpp", environment={**os.environ, "TBC_PLUGIN_DISABLE": "1"})
        self.assertNotIn("memory(", attributes(ir, NEXT))
        self.assertNotIn("__tbc_frame", ir)

    def test_a_load_moves_across_the_call(self):
        # The counter is larger than the global, so LLVM knows the argument does not designate it:
        # the global is not one of the call's own allocations, as Func.frame_load asks.
        result = self.compile("uses.cpp", "uses.opt.ll", "-O2", "-S", "-emit-llvm")
        self.assertEqual(result.returncode, 0, result.stderr)
        twice = re.search(r"^define .*@_Z5twiceR7Counter\(.*?^}", (self.root / "uses.opt.ll").read_text(), re.MULTILINE | re.DOTALL)
        self.assertNotIn("load i32, ptr @seen", twice.group(0))

    def test_a_changed_definition_gets_nothing_and_its_users_do_not_link(self):
        changed = textwrap.dedent(DEFINITIONS).replace("count = count + 1;", "count = count + 2;")
        self.write("definitions.cpp", changed)
        ir = self.ir("definitions.cpp")
        self.assertNotIn("memory(", attributes(ir, NEXT))
        self.assertNotIn(f".{NEXT} =", ir)
        self.assertIn(FRAME, attributes(ir, "_ZNK7Counter5ratioEv"))

        self.objects("definitions.cpp", "uses.cpp")
        linked = self.link("program", "definitions.cpp.o", "uses.cpp.o")
        self.assertNotEqual(linked.returncode, 0)
        self.assertIn("__tbc_frame.", linked.stderr)

    def test_units_certified_from_one_list_link_and_run(self):
        self.objects("definitions.cpp", "uses.cpp")
        linked = self.link("program", "definitions.cpp.o", "uses.cpp.o")
        self.assertEqual(linked.returncode, 0, linked.stderr)
        # next returns 1 then 2, seen is 1, ratio is 2 / 3 and calls returns tick's 0.
        self.assertEqual(subprocess.run([str(self.root / "program")], timeout=30).returncode, 4)

    def test_a_definition_whose_code_calls_is_an_error_of_its_unit(self):
        # The overflow check calls its handler, which the lowering does not see.
        result = self.compile("definitions.cpp", "checked.o", "-O2", "-c", "-fsanitize=signed-integer-overflow")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Counter::ratio (_ZNK7Counter5ratioEv) is in the frame list, but its code calls __ubsan_handle_divrem_overflow", result.stderr)

    def test_an_option_that_instruments_after_the_check_is_an_error(self):
        # At -O2 the calls of __cyg_profile_func_enter, which the program may define, come after the
        # pass; a unit that only declares the function is not instrumented in it.
        result = self.compile("definitions.cpp", "instrumented.o", "-O2", "-c", "-finstrument-functions")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"Counter::next ({NEXT}) is in the frame list, but the unit is compiled with -finstrument-functions", result.stderr)
        self.objects("uses.cpp", flags=("-O2", "-finstrument-functions"))

    def test_a_weak_definition_is_not_listed_and_the_one_the_linker_keeps_runs(self):
        self.write("weak.cpp", WEAK)
        self.write("strong.cpp", STRONG)
        self.write("caller.cpp", CALLER)
        self.list = self.certify("weak.cpp", "caller.cpp")
        self.assertEqual(self.list.read_text(), "")

        self.objects("weak.cpp", "strong.cpp", "caller.cpp")
        linked = self.link("program", "weak.cpp.o", "strong.cpp.o", "caller.cpp.o")
        self.assertEqual(linked.returncode, 0, linked.stderr)
        self.assertEqual(subprocess.run([str(self.root / "program")], timeout=30).returncode, 5)

    def test_a_name_two_programs_define_is_not_listed(self):
        self.write("first.cpp", "int step(int& x) { x = x + 1; return x; }\n")
        self.write("second.cpp", "int other(int* p);\nint step(int& x) { return other(&x); }\nint other(int* p) { return *p; }\n")
        self.list = self.certify("first.cpp", "second.cpp")
        self.assertNotIn("_Z4stepRi", self.list.read_text())

    def test_a_marker_in_a_shared_library_does_not_vouch_for_another_image(self):
        self.write("library.cpp", LIBRARY)
        self.write("strong.cpp", STRONG)
        self.write("caller.cpp", CALLER)
        self.list = self.certify("library.cpp", "caller.cpp")
        self.assertIn("_Z4stepRi", self.list.read_text())

        self.objects("library.cpp", "strong.cpp", "caller.cpp", flags=("-O2", "-fPIC"))
        library = self.link("libframe.so", "library.cpp.o", flags=("-shared",))
        self.assertEqual(library.returncode, 0, library.stderr)
        linked = self.link("program", "strong.cpp.o", "caller.cpp.o", "libframe.so")
        self.assertNotEqual(linked.returncode, 0)
        self.assertIn("__tbc_frame.", linked.stderr)

    @unittest.skipUnless(LLD.exists(), "no ld.lld beside the compiler")
    def test_the_markers_hold_on_elf_with_lld(self):
        # Objects for Linux, which need no system headers, linked with no C library.
        target = ("-O2", "-fPIC", "--target=x86_64-unknown-linux-gnu")
        self.write("library.cpp", LIBRARY)
        self.write("strong.cpp", STRONG)
        self.write("caller.cpp", CALLER)
        self.list = self.certify("library.cpp", "caller.cpp")
        self.objects("library.cpp", "strong.cpp", "caller.cpp", flags=target, host=False)

        same = run([str(LLD), "-e", "main", str(self.root / "library.cpp.o"), str(self.root / "caller.cpp.o"), "-o", str(self.root / "same")])
        self.assertEqual(same.returncode, 0, same.stderr)
        library = run([str(LLD), "-shared", str(self.root / "library.cpp.o"), "-o", str(self.root / "libframe.so")])
        self.assertEqual(library.returncode, 0, library.stderr)
        other = run([str(LLD), "-e", "main", str(self.root / "strong.cpp.o"), str(self.root / "caller.cpp.o"), str(self.root / "libframe.so"), "-o", str(self.root / "other")])
        self.assertNotEqual(other.returncode, 0)
        self.assertIn("undefined hidden symbol: __tbc_frame.", other.stderr)

        # Under -fsemantic-interposition an exported definition is interposable.
        interposed = self.compile("library.cpp", "interposed.o", *target, "-fsemantic-interposition", "-c", host=False)
        self.assertNotEqual(interposed.returncode, 0)
        self.assertIn("step (_Z4stepRi) is in the frame list, but its definition is interposable", interposed.stderr)


if __name__ == "__main__":
    unittest.main()
