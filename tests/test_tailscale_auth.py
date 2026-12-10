"""Compile and run the Swift workflow's non-secret mocked tests on macOS."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]


@unittest.skipUnless(sys.platform == 'darwin' and shutil.which('swiftc'), 'macOS and Swift are required')
class TailscaleAuthTests(unittest.TestCase):
    def test_swift_workflow(self):
        with tempfile.TemporaryDirectory(prefix='tailscale-swift-tests-') as temp:
            root = Path(temp)
            shutil.copyfile(REPO / 'scripts/tailscale-auth.swift', root / 'main.swift')
            env = dict(os.environ, CLANG_MODULE_CACHE_PATH=str(root / 'module-cache'))
            build = subprocess.run(['swiftc', '-D', 'TESTING', str(root / 'main.swift'),
                                    str(REPO / 'tests/tailscale_auth_tests.swift'), '-o', str(root / 'tests')],
                                   capture_output=True, text=True, env=env)
            self.assertEqual(build.returncode, 0, build.stderr)
            result = subprocess.run([str(root / 'tests')], capture_output=True, text=True, env=env)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn('Tailscale Swift tests passed.', result.stdout)
            env.pop('TAILSCALE_ACCESS_TOKEN', None)
            child = subprocess.run([str(root / 'tests'), 'test-run'], capture_output=True, text=True, env=env)
            self.assertEqual(child.returncode, 0, child.stderr)
            self.assertEqual(child.stdout.strip(), 'fixture-token')


if __name__ == '__main__':
    unittest.main()
