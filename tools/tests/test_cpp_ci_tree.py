import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / 'ci-tree.py'
UNCHANGED = 946684800


class CiTree(unittest.TestCase):
    """The script dates back only what the tree it restores last saw, in a repository of its own."""

    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        (self.root / 'tools').mkdir()
        shutil.copy2(SCRIPT, self.root / 'tools/ci-tree.py')
        self.git('init', '-q')
        (self.root / 'kept.cpp').write_text('kept\n')
        (self.root / 'edited.cpp').write_text('before\n')
        self.git('add', '.')
        self.git('-c', 'user.name=test', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'base')

    def git(self, *arguments):
        subprocess.run(['git', *arguments], cwd=self.root, check=True)

    def tree(self, command):
        subprocess.run(['python3', str(self.root / 'tools/ci-tree.py'), command, 'out/ci'], cwd=self.root, check=True,
                       capture_output=True)

    def test_only_what_the_tree_saw_is_dated_back(self):
        self.tree('record')
        (self.root / 'out/ci/.telar-configure').write_text('configured\n')
        (self.root / 'edited.cpp').write_text('after\n')
        (self.root / 'added.cpp').write_text('added\n')
        self.git('add', '.')

        self.tree('restore')

        self.assertEqual((self.root / 'kept.cpp').stat().st_mtime, UNCHANGED)
        self.assertGreater((self.root / 'edited.cpp').stat().st_mtime, UNCHANGED)
        self.assertGreater((self.root / 'added.cpp').stat().st_mtime, UNCHANGED)
        # tools/cpp configure runs CMake again, which builds what the dependency caches lost.
        self.assertFalse((self.root / 'out/ci/.telar-configure').exists())

    def test_a_tree_with_no_record_changes_nothing(self):
        before = (self.root / 'kept.cpp').stat().st_mtime

        self.tree('restore')

        self.assertEqual((self.root / 'kept.cpp').stat().st_mtime, before)
        self.assertFalse(os.path.exists(self.root / 'out/ci/.sources'))


if __name__ == '__main__':
    unittest.main()
