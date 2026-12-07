import os
from pathlib import Path
import subprocess
import tempfile
import unittest

LAUNCHER = Path(__file__).resolve().parents[2] / 'cmake/scripts/bmi-launcher.sh'

# Writes the BMI its module map names, with the content of $BMI_CONTENT, and the object file.
COMPILER = '''#!/bin/sh
for argument; do
  case $argument in
    @*) bmi=$(sed -n 's/^-fmodule-output="\\(.*\\)"$/\\1/p' "${argument#@}") ;;
  esac
done
printf %s "$BMI_CONTENT" > "$bmi"
: > out.o
exit "${COMPILER_STATUS:-0}"
'''


class BmiLauncher(unittest.TestCase):
    def setUp(self):
        self.directory = Path(tempfile.mkdtemp())
        self.compiler = self.directory / 'compiler'
        self.compiler.write_text(COMPILER)
        self.compiler.chmod(0o755)
        self.bmi = self.directory / 'module.pcm'
        self.map = self.directory / 'unit.modmap'
        self.map.write_text(f'-x c++-module\n-fmodule-output="{self.bmi}"\n-fmodule-file="other=other.pcm"\n')

    def tearDown(self):
        subprocess.run(['rm', '-rf', str(self.directory)], check=True)

    def compile(self, content, status=0):
        environment = dict(os.environ, BMI_CONTENT=content, COMPILER_STATUS=str(status))
        return subprocess.run([str(LAUNCHER), str(self.compiler), '-c', f'@{self.map}'],
                              cwd=self.directory, env=environment).returncode

    def test_identical_bmi_keeps_its_mtime(self):
        self.assertEqual(self.compile('interface'), 0)
        os.utime(self.bmi, (1, 1))

        self.assertEqual(self.compile('interface'), 0)

        self.assertEqual(self.bmi.stat().st_mtime, 1)
        self.assertFalse(Path(f'{self.bmi}.new').exists())
        self.assertFalse(Path(f'{self.map}.new').exists())

    def test_changed_bmi_replaces_the_old_one(self):
        self.assertEqual(self.compile('interface'), 0)
        os.utime(self.bmi, (1, 1))

        self.assertEqual(self.compile('changed interface'), 0)

        self.assertEqual(self.bmi.read_text(), 'changed interface')
        self.assertNotEqual(self.bmi.stat().st_mtime, 1)

    def test_failed_compilation_keeps_the_old_bmi_and_its_status(self):
        self.assertEqual(self.compile('interface'), 0)

        self.assertEqual(self.compile('broken', status=3), 3)

        self.assertEqual(self.bmi.read_text(), 'interface')
        self.assertFalse(Path(f'{self.bmi}.new').exists())
        self.assertFalse(Path(f'{self.map}.new').exists())

    def test_compilation_without_a_bmi_runs_unchanged(self):
        result = subprocess.run([str(LAUNCHER), 'sh', '-c', 'echo "$@"', 'sh', '-c', 'unit.cpp'],
                                capture_output=True, text=True, check=True)

        self.assertEqual(result.stdout, '-c unit.cpp\n')


if __name__ == '__main__':
    unittest.main()
