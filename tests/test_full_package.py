"""可拖放安装的自包含 App 与完整 DMG 契约。"""
import os
import plistlib
import re
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path


PROJECT = Path(__file__).resolve().parents[1]
INSTALLER = PROJECT / "installer/安装.command"
PACKAGER = PROJECT / "scripts/package-macos.sh"
WORKFLOW = PROJECT / ".github/workflows/release.yml"
README = PROJECT / "README.md"

APP_NAME = "Claude 环境检查器.app"
PAYLOAD_REL = f"{APP_NAME}/Contents/Resources/InstallerPayload"
APP_REL = f"{APP_NAME}/Contents/MacOS/ClaudeSwitcher"


def _app_section(text: str) -> str:
    start = text.index("# ---- 4.")
    end = text.index("# ---- 5.")
    return text[start:end].replace(
        "pkill -x ClaudeSwitcher 2>/dev/null", ": # pkill skipped in tests"
    )


def _fake_app(root: Path) -> Path:
    app = root / APP_NAME
    exe = app / "Contents/MacOS/ClaudeSwitcher"
    exe.parent.mkdir(parents=True)
    exe.write_text("#!/bin/sh\nexit 0\n")
    exe.chmod(0o755)
    (app / "Contents/Info.plist").write_bytes(
        plistlib.dumps({"CFBundleShortVersionString": "9.9-test"})
    )
    return app


def _fake_swiftc(bin_dir: Path, marker: Path, succeed: bool) -> None:
    bin_dir.mkdir(parents=True, exist_ok=True)
    script = bin_dir / "swiftc"
    script.write_text(
        "#!/bin/bash\n"
        f"touch '{marker}'\n"
        + ("exit 1\n" if not succeed else
           'out=""; while [ $# -gt 0 ]; do if [ "$1" = "-o" ]; then out="$2"; shift 2; else shift; fi; done\n'
           'printf "#!/bin/sh\\nexit 0\\n" > "$out"; chmod +x "$out"; exit 0\n')
    )
    script.chmod(0o755)


class FullPackageTests(unittest.TestCase):
    def _run_app_section(self, *, prebuilt: bool, swiftc_succeeds: bool):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo, home, bin_dir = tmp / "repo", tmp / "home", tmp / "bin"
            home.mkdir()
            (home / "Desktop").mkdir()
            repo.mkdir()
            marker = tmp / "swiftc-called"
            _fake_swiftc(bin_dir, marker, swiftc_succeeds)
            if prebuilt:
                _fake_app(repo)
            prelude = "\n".join([
                "#!/bin/bash", 'FROM_APP=0', f'H="{home}"', f'REPO="{repo}"',
                f'PREBUILT_APP="{repo}/{APP_NAME}"',
                f'USE_PREBUILT={1 if prebuilt else 0}', "",
            ])
            script = tmp / "section.sh"
            script.write_text(prelude + _app_section(INSTALLER.read_text()))
            proc = subprocess.run(
                ["bash", str(script)], capture_output=True, text=True,
                stdin=subprocess.DEVNULL,
                env=dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}"),
                timeout=60,
            )
            installed = home / "Desktop" / APP_NAME / "Contents/MacOS/ClaudeSwitcher"
            return proc, marker.exists(), installed.exists(), os.access(installed, os.X_OK)

    def test_prebuilt_app_skips_swiftc_even_if_compiler_is_broken(self):
        proc, swiftc_called, installed, executable = self._run_app_section(
            prebuilt=True, swiftc_succeeds=False
        )
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertFalse(swiftc_called)
        self.assertTrue(installed and executable)
        self.assertIn("跳过编译", proc.stdout)

    def test_source_kit_still_compiles_when_no_prebuilt_app(self):
        proc, swiftc_called, installed, _ = self._run_app_section(
            prebuilt=False, swiftc_succeeds=True
        )
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertTrue(swiftc_called)
        self.assertTrue(installed)
        self.assertIn("App 编译完成", proc.stdout)

    def test_prebuilt_lookup_survives_garbled_app_name(self):
        text = INSTALLER.read_text()
        start = text.index("# 一体化安装包")
        end = text.index('echo "=================================="', start)
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo = tmp / "repo"
            repo.mkdir()
            garbled = "Claude τÄ»σóâµúÇµƒÑσÖ¿.app"
            exe = repo / garbled / "Contents/MacOS/ClaudeSwitcher"
            exe.parent.mkdir(parents=True)
            exe.write_text("#!/bin/sh\nexit 0\n")
            exe.chmod(0o755)
            script = tmp / "probe.sh"
            script.write_text(
                f'#!/bin/bash\nH="{tmp / "home"}"\nREPO="{repo}"\nFROM_APP=0\n'
                + text[start:end]
                + '\nprintf "FOUND:%s|%s\\n" "$PREBUILT_APP" "$USE_PREBUILT"\n'
            )
            proc = subprocess.run(["bash", str(script)], capture_output=True,
                                  text=True, stdin=subprocess.DEVNULL, timeout=30)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertIn(f"FOUND:{repo / garbled}|1", proc.stdout)

    def test_installer_kit_launcher_delegates_to_ascii_installer(self):
        packager = PACKAGER.read_text()
        match = re.search(
            r"cat > \"\$KIT_ROOT/INSTALL\.command\" <<'ASCII_EOF'\n(.*?)\nASCII_EOF",
            packager, re.S,
        )
        self.assertIsNotNone(match)
        body = match.group(1)
        self.assertIn("installer/install.command", body)
        self.assertIn("xattr -dr com.apple.quarantine", body)
        with tempfile.TemporaryDirectory() as td:
            pkg = Path(td) / "pkg"
            (pkg / "installer").mkdir(parents=True)
            (pkg / "installer/install.command").write_text(
                '#!/bin/bash\necho "LAUNCH_OK:$PWD"\n'
            )
            launcher = pkg / "INSTALL.command"
            launcher.write_text(body)
            launcher.chmod(0o755)
            proc = subprocess.run(["bash", str(launcher)], capture_output=True,
                                  text=True, stdin=subprocess.DEVNULL, timeout=30)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertIn(f"LAUNCH_OK:{pkg}", proc.stdout)

    def test_packager_embeds_verified_payload_before_signing(self):
        script = PACKAGER.read_text()
        for needle in (
            'PAYLOAD="$APP/Contents/Resources/InstallerPayload"',
            'mkdir -p "$PAYLOAD/core" "$PAYLOAD/daemons" "$PAYLOAD/installer"',
            'ditto "$ROOT/core" "$PAYLOAD/core"',
            'ditto "$ROOT/daemons" "$PAYLOAD/daemons"',
            'ditto "$ROOT/installer" "$PAYLOAD/installer"',
            'printf \'%s\\n\' "$VERSION" > "$PAYLOAD/VERSION"',
            'shasum -a 256 -c SHA256SUMS',
            'codesign --force --deep -s - "$APP"',
            'FULL_NAME="ClaudeSwitcher-$VERSION-macos-$ARCH_LABEL-full"',
            '"$BUILD/ARCH_LABEL"', "lipo -create",
        ):
            self.assertIn(needle, script, f"打包脚本缺少: {needle}")
        self.assertLess(script.index('shasum -a 256 -c SHA256SUMS'),
                        script.index('codesign --force --deep -s - "$APP"'))

    def test_full_dmg_is_drag_to_applications_only(self):
        script = PACKAGER.read_text()
        for needle in (
            'FULL_DMG="$BUILD/$FULL_NAME.dmg"',
            'FULL_DMG_STAGE="$WORK/full-dmg"',
            f'ditto "$APP" "$FULL_DMG_STAGE/{APP_NAME}"',
            'ln -s /Applications "$FULL_DMG_STAGE/Applications"',
            'cp "$NOTE" "$FULL_DMG_STAGE/安装说明.txt"',
            '-srcfolder "$FULL_DMG_STAGE" -ov -format UDZO "$FULL_DMG"',
        ):
            self.assertIn(needle, script, f"DMG 缺少拖放安装契约: {needle}")
        self.assertNotIn(".claude-switcher-install", script)
        self.assertNotIn('cat > "$FULL_DMG_STAGE/INSTALL.command"', script)

    def test_full_zip_contains_only_self_contained_app_and_note(self):
        script = PACKAGER.read_text()
        self.assertIn('ditto "$APP" "$FULL_ROOT/Claude 环境检查器.app"', script)
        self.assertIn('cp "$NOTE" "$FULL_ROOT/安装说明.txt"', script)
        self.assertNotIn('ditto "$KIT_ROOT" "$FULL_ROOT"', script)
        self.assertNotIn('ditto "$APP" "$FULL_ROOT/ClaudeSwitcher.app"', script)

    def test_release_workflow_publishes_full_zip_and_dmg(self):
        workflow = WORKFLOW.read_text()
        for suffix in ("zip", "dmg"):
            self.assertIn(
                f'"ClaudeSwitcher-${{VERSION}}-macos-${{ARCH_LABEL}}-full.{suffix}" \\',
                workflow,
            )
            self.assertIn(
                f'"build/ClaudeSwitcher-${{VERSION}}-macos-${{ARCH_LABEL}}-full.{suffix}"',
                workflow,
            )
        self.assertIn('ARCH_LABEL="$(cat build/ARCH_LABEL)"', workflow)

    def test_readme_leads_with_drag_install(self):
        readme = README.read_text()
        for needle in ("-full.dmg", "-full.zip", "拖入「应用程序」",
                       "首次打开", "管理员密码", "releases/latest"):
            self.assertIn(needle, readme)
        self.assertNotIn("双击 INSTALL.command", readme)

    def test_make_zip_sets_utf8_flag_and_executable_bits(self):
        maker = PROJECT / "scripts/make-zip.py"
        self.assertIn("0x800", maker.read_text())
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            src = tmp / "src"
            (src / "installer").mkdir(parents=True)
            command = src / "install.command"
            command.write_text("#!/bin/sh\nexit 0\n")
            command.chmod(0o755)
            (src / APP_NAME).mkdir()
            out = tmp / "out.zip"
            proc = subprocess.run(
                [sys.executable, str(maker), str(src), str(out), "TOP"],
                capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            with zipfile.ZipFile(out) as zf:
                info = zf.getinfo(f"TOP/{APP_NAME}/")
                self.assertTrue(info.flag_bits & 0x800)
                command_info = zf.getinfo("TOP/install.command")
                self.assertTrue(command_info.external_attr >> 16 & 0o111)

    def test_built_full_zip_if_present(self):
        zips = list((PROJECT / "build").glob("ClaudeSwitcher-*-macos-*-full.zip"))
        if not zips:
            self.skipTest("本地尚未运行 package-macos.sh")
        with zipfile.ZipFile(max(zips, key=lambda p: p.stat().st_mtime)) as zf:
            infos = {i.filename: i for i in zf.infolist()}
            root = next(iter(infos)).split("/")[0]
            for rel in (APP_REL, "安装说明.txt",
                        f"{PAYLOAD_REL}/core/claude-switch.sh",
                        f"{PAYLOAD_REL}/core/stun-probe.py",
                        f"{PAYLOAD_REL}/installer/install.command",
                        f"{PAYLOAD_REL}/installer/bootstrap-root.sh",
                        f"{PAYLOAD_REL}/daemons/claude-bodyguard.sh",
                        f"{PAYLOAD_REL}/VERSION", f"{PAYLOAD_REL}/SHA256SUMS"):
                self.assertIn(f"{root}/{rel}", infos, f"full 包缺少 {rel}")
            top_commands = [n[len(root) + 1:] for n in infos
                            if n.count("/") == 1 and n.endswith(".command")]
            self.assertEqual(top_commands, [])
            with tempfile.TemporaryDirectory() as td:
                payload = Path(td) / "payload"
                prefix = f"{root}/{PAYLOAD_REL}/"
                for name, info in infos.items():
                    if not name.startswith(prefix) or info.is_dir():
                        continue
                    target = payload / name[len(prefix):]
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_bytes(zf.read(name))
                proc = subprocess.run(
                    ["shasum", "-a", "256", "-c", "SHA256SUMS"],
                    cwd=payload, capture_output=True, text=True, timeout=30,
                )
                self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)


if __name__ == "__main__":
    unittest.main()
