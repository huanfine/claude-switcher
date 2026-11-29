"""发布门禁与运行时工件完整性契约。"""
from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[1]


class ReleaseWorkflowTests(unittest.TestCase):
    def test_release_reuses_full_checks_workflow(self):
        release = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        self.assertIn("uses: ./.github/workflows/checks.yml", release)
        self.assertIn("needs: test", release)

    def test_checks_workflow_is_reusable(self):
        checks = (ROOT / ".github/workflows/checks.yml").read_text(encoding="utf-8")
        self.assertIn("workflow_call:", checks)

    def test_sums_cover_runtime_payload(self):
        paths = {
            line.split("  ", 1)[1]
            for line in (ROOT / "SHA256SUMS").read_text(encoding="utf-8").splitlines()
            if "  " in line
        }
        for required in (
            "core/stun-probe.py",
            "scripts/upgrade-core.sh",
            "scripts/diagnose-fix.sh",
            "scripts/diagnose-install.sh",
        ):
            with self.subTest(path=required):
                self.assertIn(required, paths)

    def test_release_gate_verifies_full_dmg_payload(self):
        gate = (ROOT / "scripts/release-check.sh").read_text(encoding="utf-8")
        self.assertIn('FULL_DMG="build/ClaudeSwitcher-$VERSION-macos-$ARCH_LABEL-full.dmg"', gate)
        self.assertIn('for f in "$FULL" "$FULL_DMG"', gate)
        self.assertIn("hdiutil attach", gate)
        self.assertIn("hdiutil detach", gate)
        self.assertIn('DMG_APP="$DMG_MOUNT/Claude 环境检查器.app"', gate)
        self.assertIn('DMG_PAYLOAD="$DMG_APP/Contents/Resources/InstallerPayload"', gate)
        self.assertIn('"$DMG_PAYLOAD/core/claude-switch.sh"', gate)
        self.assertIn('"$DMG_PAYLOAD/installer/install.command"', gate)
        self.assertIn('DMG_APPS_TARGET=$(readlink "$DMG_MOUNT/Applications"', gate)


if __name__ == "__main__":
    unittest.main()
