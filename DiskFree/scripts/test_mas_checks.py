import unittest

import mas_checks as m

SRC = {"com.apple.security.app-sandbox": True,
       "com.apple.security.files.user-selected.read-only": True}
GOOD_ENT = dict(SRC, **{"com.apple.application-identifier": "T.b",
                        "com.apple.developer.team-identifier": "T",
                        "beta-reports-active": True})
INFO = {"CFBundleIdentifier": "b", "CFBundleShortVersionString": "1.2",
        "CFBundleVersion": "7", "LSApplicationCategoryType": "cat",
        "ITSAppUsesNonExemptEncryption": False}


class AltoolTests(unittest.TestCase):
    def test_exit_zero_with_error_line_fails(self):
        out = "Validating...\n*** Error: Error uploading 'x.pkg'.\n"
        self.assertTrue(m.altool_problems(0, out))
        self.assertTrue(m.altool_problems(0, "2026 ERROR: server returned 500"))

    def test_nonzero_exit_fails(self):
        self.assertTrue(m.altool_problems(1, "ok"))

    def test_clean_passes(self):
        self.assertEqual(m.altool_problems(0, "No errors validating archive.\nUploaded."), [])


class InstallerTests(unittest.TestCase):
    def test_third_party_only(self):
        t = '"alis"<blob>="3rd Party Mac Developer Installer: Brian Martin (G3L75S65V9)"'
        self.assertEqual(m.pick_installer(t, "G3L75S65V9"), "3rd Party Mac Developer Installer")

    def test_mac_installer_distribution_only(self):
        t = '"alis"<blob>="Mac Installer Distribution: Brian Martin (G3L75S65V9)"'
        self.assertEqual(m.pick_installer(t, "G3L75S65V9"), "Mac Installer Distribution")

    def test_neither(self):
        self.assertIsNone(m.pick_installer('"alis"="Apple Distribution: Brian Martin (G3L75S65V9)"', "G3L75S65V9"))
        self.assertIsNone(m.pick_installer("", None))

    def test_wrong_team_ignored(self):
        t = '"alis"="Mac Installer Distribution: Other (ZZZZZZZZZZ)"'
        self.assertIsNone(m.pick_installer(t, "G3L75S65V9"))


class ProfileTests(unittest.TestCase):
    def prof(self, appid="T.b", dev=False):
        p = {"Entitlements": {"com.apple.application-identifier": appid}}
        if dev:
            p["ProvisionedDevices"] = ["x"]
        return p

    def test_correct(self):
        self.assertEqual(m.profile_problems(self.prof(), "T", "b"), [])

    def test_wrong_app_id(self):
        self.assertTrue(m.profile_problems(self.prof("T.other"), "T", "b"))

    def test_development(self):
        self.assertTrue(m.profile_problems(self.prof(dev=True), "T", "b"))


class PkgTests(unittest.TestCase):
    def test_good_entitlements(self):
        self.assertEqual(m.entitlement_problems(GOOD_ENT, SRC), [])

    def test_unexpected_entitlement(self):
        self.assertTrue(m.entitlement_problems(dict(GOOD_ENT, **{"com.apple.security.get-task-allow": True}), SRC))

    def test_false_entitlement(self):
        self.assertTrue(m.entitlement_problems(dict(GOOD_ENT, **{"beta-reports-active": False}), SRC))

    def test_missing_entitlement(self):
        e = dict(GOOD_ENT); del e["com.apple.security.app-sandbox"]
        self.assertTrue(m.entitlement_problems(e, SRC))

    def test_info_plist(self):
        self.assertEqual(m.info_plist_problems(INFO, "b", "1.2", "7", "cat"), [])
        for key, bad in [("CFBundleIdentifier", "x"), ("CFBundleShortVersionString", "9"),
                         ("CFBundleVersion", "8"), ("LSApplicationCategoryType", "y"),
                         ("ITSAppUsesNonExemptEncryption", True)]:
            self.assertTrue(m.info_plist_problems(dict(INFO, **{key: bad}), "b", "1.2", "7", "cat"), key)
        i = dict(INFO); del i["ITSAppUsesNonExemptEncryption"]
        self.assertTrue(m.info_plist_problems(i, "b", "1.2", "7", "cat"))

    def test_archs(self):
        self.assertEqual(m.arch_problems("x86_64 arm64\n"), [])
        self.assertTrue(m.arch_problems("arm64"))


if __name__ == "__main__":
    unittest.main()
