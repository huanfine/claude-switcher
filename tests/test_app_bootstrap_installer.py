"""App 首次启动调用内嵌安装器的隔离回归。"""
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
INSTALLER = ROOT / "installer/安装.command"


class AppBootstrapInstallerTests(unittest.TestCase):
    def _repo(self, tmp: Path, *, clash_groups: int | None = None) -> tuple[Path, Path]:
        repo = tmp / "repo"
        home = tmp / "home"
        (repo / "core").mkdir(parents=True)
        (repo / "daemons").mkdir()
        (repo / "installer").mkdir()
        (home / "Applications/Claude.app").mkdir(parents=True)
        (home / "Library/Application Support/com.follow.clash").mkdir(parents=True)
        (home / "Desktop").mkdir()
        shutil.copy2(INSTALLER, repo / "installer/install.command")
        shutil.copy2(ROOT / "installer/bootstrap-root.sh", repo / "installer/bootstrap-root.sh")
        for name in (
            "claude-bodyguard.sh", "tz-watchdog.sh", "local.claude-update.plist",
            "local.claude-bodyguard.plist", "local.tz-watchdog.plist",
        ):
            shutil.copy2(ROOT / "daemons" / name, repo / "daemons" / name)
        (repo / "VERSION").write_text("9.9-test\n", encoding="utf-8")
        (repo / "core/claude-switch.sh").write_text(
            "#!/bin/bash\n"
            "case \"$1\" in\n"
            "  _support) exit 0 ;;\n"
            "  fake-prefix) echo 198.18. ;;\n"
            "  checkdetail) echo '代理内核=ok' ;;\n"
            "  *) exit 0 ;;\n"
            "esac\n",
            encoding="utf-8",
        )
        (repo / "core/stun-probe.py").write_text("print('stub')\n", encoding="utf-8")
        if clash_groups is not None:
            clash = home / "Library/Application Support/io.github.clash-verge-rev.clash-verge-rev"
            (clash / "profiles").mkdir(parents=True)
            groups = "\n".join(
                f"  - name: Group{i}\n    type: select\n    proxies: [A]" for i in range(clash_groups)
            )
            (clash / "clash-verge.yaml").write_text(f"proxy-groups:\n{groups}\n", encoding="utf-8")
            shutil.rmtree(home / "Library/Application Support/com.follow.clash")
        return repo, home

    def _bin(self, tmp: Path, *, root_ok: bool = True, geo: str = "US") -> Path:
        bindir = tmp / "bin"
        bindir.mkdir()
        scripts = {
            "curl": f"#!/bin/bash\ntouch \"$FAKE_CURL_MARKER\"\nprintf '%s\\n200\\n' '{{\"country\":\"{geo}\",\"timezone\":\"America/New_York\"}}'\n",
            "swiftc": "#!/bin/bash\ntouch \"$FAKE_SWIFTC_MARKER\"\nexit 99\n",
            "pkill": "#!/bin/bash\ntouch \"$FAKE_PKILL_MARKER\"\nexit 0\n",
            "sudo": "#!/bin/bash\nprintf '%s\\n' \"$*\" > \"$FAKE_ROOT_CALL\"\nexit 0\n",
            "osascript": "#!/bin/bash\nprintf '%s\\n' \"$*\" > \"$FAKE_ROOT_CALL\"\n"
                        + ("exit 0\n" if root_ok else "exit 1\n"),
            "launchctl": "#!/bin/bash\nexit 0\n",
            "codesign": "#!/bin/bash\nexit 0\n",
        }
        for name, body in scripts.items():
            path = bindir / name
            path.write_text(body, encoding="utf-8")
            path.chmod(0o755)
        return bindir

    def _run(self, tmp: Path, repo: Path, home: Path, bindir: Path, *, dryrun: bool,
             extra_args: tuple[str, ...] = ()) -> subprocess.CompletedProcess:
        env = dict(os.environ)
        env.update({
            "HOME": str(home),
            "PATH": f"{bindir}:/usr/bin:/bin:/usr/sbin:/sbin",
            "FAKE_SWIFTC_MARKER": str(tmp / "swiftc-called"),
            "FAKE_PKILL_MARKER": str(tmp / "pkill-called"),
            "FAKE_ROOT_CALL": str(tmp / "root-call"),
            "FAKE_CURL_MARKER": str(tmp / "curl-called"),
        })
        env.pop("FORCE", None)
        if dryrun:
            env["DRYRUN"] = "1"
        else:
            env.pop("DRYRUN", None)
        runner = repo / "installer/install-from-app-test.command"
        runner.write_text(
            (repo / "installer/install.command").read_text(encoding="utf-8").replace(
                "/usr/bin/osascript", str(bindir / "osascript")
            ),
            encoding="utf-8",
        )
        return subprocess.run(
            ["bash", str(runner), "--from-app", *extra_args],
            capture_output=True, text=True, stdin=subprocess.DEVNULL,
            env=env, timeout=60,
        )

    def test_from_app_installs_core_without_copying_or_killing_app(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo, home = self._repo(tmp)
            bindir = self._bin(tmp)
            proc = self._run(tmp, repo, home, bindir, dryrun=True)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertTrue((home / ".local/bin/claude-switch.sh").is_file())
            self.assertTrue((home / ".claude-switcher/version.txt").is_file())
            self.assertFalse((home / "Desktop/Claude 环境检查器.app").exists())
            self.assertFalse((tmp / "swiftc-called").exists(), "GUI 模式不能要求 Xcode")
            self.assertFalse((tmp / "pkill-called").exists(), "GUI 模式不能结束当前 App")

    def test_from_app_uses_one_administrator_authorization(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo, home = self._repo(tmp)
            bindir = self._bin(tmp)
            proc = self._run(tmp, repo, home, bindir, dryrun=False)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            call = (tmp / "root-call").read_text(encoding="utf-8")
            self.assertIn("do shell script", call)
            self.assertIn("with administrator privileges", call)
            self.assertNotIn("sudo /bin/bash", call)

    def test_from_app_declined_admin_authorization_leaves_no_partial_core(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo, home = self._repo(tmp)
            bindir = self._bin(tmp, root_ok=False)
            proc = self._run(tmp, repo, home, bindir, dryrun=False)
            self.assertNotEqual(proc.returncode, 0)
            self.assertFalse((home / ".local/bin/claude-switch.sh").exists())
            self.assertFalse((home / ".claude-switcher/version.txt").exists())

    def test_from_app_core_only_updates_existing_core_without_admin_or_network(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo, home = self._repo(tmp)
            bindir = self._bin(tmp)
            target = home / ".local/bin/claude-switch.sh"
            target.parent.mkdir(parents=True)
            target.write_text("#!/bin/bash\necho OLD_CORE\n", encoding="utf-8")
            env_file = home / ".claude-switcher/env.json"
            env_file.parent.mkdir(parents=True)
            env_file.write_text('{"country":"JP"}\n', encoding="utf-8")
            proc = self._run(tmp, repo, home, bindir, dryrun=False, extra_args=("--core-only",))
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertEqual(target.read_text(encoding="utf-8"),
                             (repo / "core/claude-switch.sh").read_text(encoding="utf-8"))
            self.assertEqual(env_file.read_text(encoding="utf-8"), '{"country":"JP"}\n')
            self.assertEqual((home / ".claude-switcher/version.txt").read_text(encoding="utf-8"),
                             "9.9-test\n")
            self.assertFalse((tmp / "root-call").exists(), "仅同步核心不能要求管理员权限")
            self.assertFalse((tmp / "curl-called").exists(), "仅同步核心不能重新探测地区")
            self.assertFalse((tmp / "swiftc-called").exists(), "仅同步核心不能编译 App")
            self.assertNotIn("自检结果", proc.stdout)

    def test_from_app_core_only_keeps_old_core_when_candidate_is_invalid(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo, home = self._repo(tmp)
            bindir = self._bin(tmp)
            target = home / ".local/bin/claude-switch.sh"
            target.parent.mkdir(parents=True)
            old = "#!/bin/bash\necho OLD_CORE\n"
            target.write_text(old, encoding="utf-8")
            (repo / "core/claude-switch.sh").write_text("#!/bin/bash\nif then\n", encoding="utf-8")
            proc = self._run(tmp, repo, home, bindir, dryrun=False, extra_args=("--core-only",))
            output = proc.stdout + proc.stderr
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("语法检查未通过", output)
            self.assertNotIn("用法:", output)
            self.assertEqual(target.read_text(encoding="utf-8"), old)
            self.assertFalse((tmp / "root-call").exists())
            self.assertFalse((tmp / "curl-called").exists())

    def test_from_app_missing_proxy_group_points_to_interactive_kit(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo, home = self._repo(tmp, clash_groups=0)
            bindir = self._bin(tmp)
            proc = self._run(tmp, repo, home, bindir, dryrun=True)
            output = proc.stdout + proc.stderr
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("未能识别代理组", output)
            self.assertIn("installer-kit", output)
            self.assertNotIn("App 设置", output)
            self.assertFalse((home / ".local/bin/claude-switch.sh").exists())

    def test_from_app_multiple_proxy_groups_fails_without_hanging(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo, home = self._repo(tmp, clash_groups=2)
            bindir = self._bin(tmp)
            proc = self._run(tmp, repo, home, bindir, dryrun=True)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("多个代理组", proc.stdout + proc.stderr)
            self.assertFalse((home / ".local/bin/claude-switch.sh").exists())

    def test_from_app_refuses_cn_without_prompt(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo, home = self._repo(tmp)
            bindir = self._bin(tmp, geo="CN")
            proc = self._run(tmp, repo, home, bindir, dryrun=True)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("CN", proc.stdout + proc.stderr)
            self.assertFalse((home / ".local/bin/claude-switch.sh").exists())

    def test_from_app_does_not_guess_region_when_detection_fails(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo, home = self._repo(tmp)
            bindir = self._bin(tmp)
            curl = bindir / "curl"
            curl.write_text("#!/bin/bash\nexit 7\n", encoding="utf-8")
            proc = self._run(tmp, repo, home, bindir, dryrun=True)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("未能识别出口国家", proc.stdout + proc.stderr)
            self.assertFalse((home / ".local/bin/claude-switch.sh").exists())


if __name__ == "__main__":
    unittest.main()
