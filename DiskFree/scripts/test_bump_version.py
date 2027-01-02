"""Tests for bump-version.sh, run by `python3 -m unittest discover DiskFree/scripts`.

The script is exercised through `bash` against a small self-contained pbxproj
fixture written into a temp directory (never the repository's own project
file), so the tests check the stamping, the argument validation and the
loud-failure contract without touching real state.
"""

import os
import subprocess
import tempfile
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "bump-version.sh")

# Three build-configuration blocks, the shape the real project.pbxproj uses.
FIXTURE = """// !$*UTF8*$!
{
	objects = {
/* 1000 */ = {
			isa = XCBuildConfiguration;
			buildSettings = {
				CURRENT_PROJECT_VERSION = 1;
				MARKETING_VERSION = 0.1.1;
				PRODUCT_NAME = DiskFree;
			};
		};
/* 1001 */ = {
			isa = XCBuildConfiguration;
			buildSettings = {
				CURRENT_PROJECT_VERSION = 1;
				MARKETING_VERSION = 0.1.1;
				PRODUCT_NAME = DiskFree;
			};
		};
/* 1002 */ = {
			isa = XCBuildConfiguration;
			buildSettings = {
				CURRENT_PROJECT_VERSION = 1;
				MARKETING_VERSION = 0.1.1;
				PRODUCT_NAME = DiskFree;
			};
		};
	};
}
"""


def run_script(args):
    return subprocess.run(["bash", SCRIPT] + args, capture_output=True, text=True)


class BumpVersionTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.pbxproj = os.path.join(tmp.name, "project.pbxproj")
        with open(self.pbxproj, "w") as f:
            f.write(FIXTURE)

    def write(self, text):
        with open(self.pbxproj, "w") as f:
            f.write(text)

    def read(self):
        with open(self.pbxproj) as f:
            return f.read()

    def test_stamps_every_configuration_and_prints_values(self):
        result = run_script(["0.1.3", "2", self.pbxproj])
        self.assertEqual(result.returncode, 0, result.stderr)
        text = self.read()
        self.assertEqual(text.count("MARKETING_VERSION = 0.1.3;"), 3)
        self.assertEqual(text.count("CURRENT_PROJECT_VERSION = 2;"), 3)
        self.assertNotIn("0.1.1", text)
        self.assertIn("MARKETING_VERSION = 0.1.3", result.stdout)
        self.assertIn("CURRENT_PROJECT_VERSION = 2", result.stdout)

    def test_repeated_bump_stamps_new_values(self):
        first = run_script(["0.1.3", "2", self.pbxproj])
        self.assertEqual(first.returncode, 0, first.stderr)
        second = run_script(["0.2.0", "7", self.pbxproj])
        self.assertEqual(second.returncode, 0, second.stderr)
        text = self.read()
        self.assertEqual(text.count("MARKETING_VERSION = 0.2.0;"), 3)
        self.assertEqual(text.count("CURRENT_PROJECT_VERSION = 7;"), 3)
        self.assertNotIn("0.1.3", text)
        self.assertNotIn("= 2;", text)

    def test_bad_version_is_rejected_with_usage_error(self):
        for version in ["0.1", "abc", "01.2.3.4", "1.2", "", "1.2.x"]:
            with self.subTest(version=version):
                result = run_script([version, "2", self.pbxproj])
                self.assertEqual(result.returncode, 2)
                self.assertIn("Usage:", result.stderr)
                self.assertIn("0.1.1", self.read())  # file untouched

    def test_bad_build_is_rejected_with_usage_error(self):
        for build in ["abc", "0", "-1", "1.0", "", "02"]:
            with self.subTest(build=build):
                result = run_script(["0.1.3", build, self.pbxproj])
                self.assertEqual(result.returncode, 2)
                self.assertIn("Usage:", result.stderr)
                self.assertIn("0.1.1", self.read())  # file untouched

    def test_missing_arguments_are_rejected(self):
        for args in ([], ["0.1.3"], ["0.1.3", "2", self.pbxproj, "extra"]):
            with self.subTest(args=args):
                result = run_script(args)
                self.assertEqual(result.returncode, 2)
                self.assertIn("Usage:", result.stderr)

    def test_missing_project_file_exits_nonzero(self):
        result = run_script(["0.1.3", "2", "/nonexistent/project.pbxproj"])
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("project.pbxproj", result.stderr)

    def test_fixture_without_a_key_exits_nonzero(self):
        # Drop every MARKETING_VERSION line: the key now matches zero times.
        without_key = "\n".join(line for line in FIXTURE.splitlines()
                                if "MARKETING_VERSION" not in line)
        self.write(without_key)
        result = run_script(["0.1.3", "2", self.pbxproj])
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("MARKETING_VERSION", result.stderr)
        # The failing key aborts before the other one is stamped.
        self.assertIn("CURRENT_PROJECT_VERSION = 1;", self.read())

    def test_fixture_without_either_key_exits_nonzero(self):
        self.write("// nothing here\n")
        result = run_script(["0.1.3", "2", self.pbxproj])
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("MARKETING_VERSION", result.stderr)

    def test_directory_instead_of_file_exits_nonzero(self):
        result = run_script(["0.1.3", "2", tempfile.gettempdir()])
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no such project file", result.stderr)


if __name__ == "__main__":
    unittest.main()