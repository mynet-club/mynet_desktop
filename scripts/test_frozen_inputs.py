"""Offline consistency checks for the frozen main matrix."""
import json
import runpy
from pathlib import Path
import subprocess
import tempfile
import unittest
import unittest.mock

from frozen_inputs import LOCK, check_source, utc_version

ROOT = Path(__file__).resolve().parents[1]


class FrozenInputsTest(unittest.TestCase):
    def test_release_build_rejects_mixed_inputs(self):
        verify = runpy.run_path(str(ROOT / "scripts/verify-platform-pins.py"))["verify_build"]
        with tempfile.TemporaryDirectory() as tmp:
            ws = Path(tmp)
            build = LOCK["build_anchor"][:8]
            fixtures = {
                "mynet_agent/shared/utils/release.go": f'const ReleaseBuild = "{build}"',
                "mynet_desktop/app/src-tauri/src/lib.rs": (ROOT / "app/src-tauri/src/lib.rs").read_text(),
                "mynet_desktop/macos/Album/Library.swift": (ROOT / "macos/Album/Library.swift").read_text(),
                "mynet_ios/gnb_ios/Shared/ReleaseBuild.swift": f'static let id = "{build}"',
                "mynet_ios/release-inputs.json": json.dumps(dict(release_build=build)),
                "mynet_android/release-inputs.json": json.dumps(dict(release_build=build)),
            }
            for name, content in fixtures.items():
                dest = ws / name
                dest.parent.mkdir(parents=True, exist_ok=True)
                dest.write_text(content)
            verify(ws, LOCK)
            with self.assertRaises(SystemExit):
                verify(ws, dict(LOCK, build_anchor="bad"))
            for name, content in fixtures.items():
                with self.subTest(name=name):
                    (ws / name).write_text("{}")
                    with self.assertRaises(SystemExit):
                        verify(ws, LOCK)
                    (ws / name).write_text(content)

    def test_online_shell_is_not_identity_only(self):
        lock = json.loads((ROOT / "releases/updater-1.1.8/release-lock.json").read_bytes())
        validate = runpy.run_path(str(ROOT / "scripts/package-release-v2.py"))["check_locked_package"]
        for key in ("desktop", "tray"):
            row = dict(package="mynet-" + key, target=dict(os="darwin"), version=lock[key]["version"],
                       git_commit=lock[key]["commit"], install={"min_updater_version": "1.1.8"},
                       files=dict.fromkeys(["meta/shell-identity.json", "shell/binary", "shell/icon", "shell/info", "shell/seal"], "a"*64))
            validate(row, lock)
            with self.assertRaises(ValueError):
                validate(dict(row, files={"meta/shell-identity.json": "a"*64}), lock)

    def test_apple_installer_receipt_is_bound_to_artifact(self):
        check = runpy.run_path(str(ROOT / "scripts/package-release-v2.py"))["check_installer_receipts"]
        with tempfile.TemporaryDirectory() as d:
            sha = "a" * 64
            entries = [("mynet", {"sha256": sha}, Path("test.pkg"))]
            with self.assertRaises(ValueError):
                check(entries, Path(d))
            proof = Path(d) / f"installer-tested-{sha}.sha256"
            proof.write_text("b" * 64)
            with self.assertRaises(ValueError):
                check(entries, Path(d))
            proof.write_text(sha)
            check(entries, Path(d))

    def test_online_matrix_includes_lite_trays(self):
        check = runpy.run_path(str(ROOT / "scripts/package-release-v2.py"))["check_shell_matrix"]
        online = json.loads((ROOT / "releases/online-beta1/release-lock.json").read_text())
        items = {}
        for key in ("desktop", "tray"):
            for os, arch in (("darwin", "amd64"), ("darwin", "arm64"), ("windows", "amd64")):
                target = dict(os=os, arch=arch, libc="msvc" if os == "windows" else os)
                items["mynet-" + key, os + arch] = (dict(target=target), None)
            if key == "desktop":
                with self.assertRaisesRegex(ValueError, "mynet-tray"):
                    check(online, items)
        check(online, items)

    def test_online_and_native_share_current_inputs(self):
        online = json.loads((ROOT / "releases/online-beta1/release-lock.json").read_text())
        installed = json.loads((ROOT / "releases/darwin-rc32.2/installed-components.json").read_text())["components"]
        newer = runpy.run_path(str(ROOT / "scripts/package-release-v2.py"))["semver_gte"]
        for key in ("desktop", "tray"):
            self.assertEqual(online[key]["delivery"], "online_shell")
            self.assertEqual(online[key]["version"], LOCK[key]["version"] + ".1")
            self.assertEqual(online[key]["commit"], LOCK[key]["commit"])
            online[key] = LOCK[key]
        self.assertEqual(online, LOCK)
        for key, package in (("agent", "mynet-agent"), ("desktop", "mynet-desktop"),
                             ("gui", "mynet-gui"), ("gnb", "gnb"),
                             ("updater", "mynet-updater"), ("utcd", "utc-client")):
            self.assertFalse(newer(installed[package]["version"], LOCK[key]["version"]), key)

    def test_public_beta_gate(self):
        import base64
        import copy
        check = runpy.run_path(str(ROOT / "scripts/package-release-v2.py"))["check_public_beta"]
        pub = base64.b64decode("dIvXqA8X8o5i27n5UVAQ9fox5ma0o0T3K4rzVwOnPis=")
        beta = [(None, {"channel": "beta"})]
        check(LOCK, pub, beta)
        for field in ("scope", "source", "checkout", "version"):
            lock = copy.deepcopy(LOCK)
            lock["gnb_channels"]["beta"][field] = "internal"
            with self.assertRaises(ValueError):
                check(lock, pub, beta)
        with self.assertRaises(ValueError):
            check(LOCK, bytes(32), beta)
        with self.assertRaises(ValueError):
            check(LOCK, pub, beta + [(None, {"channel": "stable"})])

    def test_locked_packages_match_component_versions_and_sources(self):
        validate = runpy.run_path(str(ROOT / "scripts/package-release-v2.py"))["check_locked_package"]
        def package(name, version, commit, os_name="linux"):
            return dict(package=name, version=version, git_commit=commit, target={"os": os_name})

        agent = LOCK["agent"]["commit"]
        self.assertEqual(LOCK["product_version"], "v" + LOCK["agent"]["version"])
        for key in ("desktop", "tray"):
            self.assertEqual(LOCK[key]["version"], LOCK["agent"]["version"])
        gui = package("mynet-gui", LOCK["gui"]["version"], LOCK["gui"]["commit"], "any")
        gui["requires"] = {"mynet-agent": {"localapi": {"features": ["friend_lan"]}}}
        gui["target"].update(arch="all", platform_independent=True)
        validate(gui, LOCK)
        with self.assertRaises(ValueError):
            validate(dict(gui, requires={}), LOCK)
        with self.assertRaises(ValueError):
            validate(dict(gui, version=LOCK["agent"]["version"]), LOCK)
        desktop = package("mynet-agent", LOCK["agent"]["version"], agent)
        desktop.update(sources={"mynet_xfer": LOCK["xfer"]["commit"], "mynet_gui": LOCK["gui"]["commit"]},
                       provides={"xfer": {"version": LOCK["xfer"]["version"]}, "localapi": {"features": ["friend_lan"]}},
                       requires={"gnb": {"gnb_proto": {"features": ["friend_lan", "p2_proxy"]}}})
        validate(desktop, LOCK)
        with self.assertRaises(ValueError):
            validate(dict(desktop, provides={}), LOCK)
        with self.assertRaises(ValueError):
            validate(dict(desktop, requires={}), LOCK)
        validate(dict(desktop, version=LOCK["openwrt"]["agent_version"], target={"os":"openwrt"}), LOCK)
        validate(package("mynet-updater", LOCK["updater"]["version"], agent), LOCK)
        with self.assertRaises(ValueError):
            validate(package("mynet-updater", LOCK["agent"]["version"], agent), LOCK)
        gnb = LOCK["gnb_channels"]["beta"]
        driver = package("gnb", gnb["version"], gnb["source"])
        with self.assertRaises(ValueError):
            validate(driver, LOCK)
        driver["provides"] = {"gnb_proto": {"features": ["p2_proxy", "friend_lan"]}}
        validate(driver, LOCK)
        with self.assertRaises(ValueError):
            validate(dict(driver, git_commit=gnb["checkout"]), LOCK)

    def test_manifest_uses_component_identity(self):
        with tempfile.TemporaryDirectory() as tmp:
            stage = Path(tmp)
            version = LOCK["product_version"]
            (stage / f"mynet_darwin_amd64_{version}.pkg").write_bytes(b"fixture")
            dest = stage / "release-manifest.json"
            subprocess.run(["python3", str(ROOT / "scripts/build-release-manifest.py"), "generate",
                            "--lock", str(ROOT / "release-lock.json"), "--version", version,
                            "--stage", str(stage), "--channel", "beta", "--gui-tree-sha256", "a"*64,
                            "--mcp-tools-digest", "b"*64, "--out", str(dest)], check=True)
            doc = json.loads(dest.read_bytes())
            self.assertEqual(doc["product_version"], version)
            for key, field in (("gui", "embedded_gui"), ("agent", "agent"), ("updater", "updater"),
                               ("xfer", "xfer"), ("utcd", "utc"), ("tray", "tray"), ("desktop", "desktop_shell")):
                self.assertEqual(doc["components"][field]["version"], LOCK[key]["version"])
            self.assertEqual(doc["components"]["utc"]["platforms"]["windows_amd64"]["version"], utc_version("windows"))
            self.assertEqual(doc["native_targets"]["luci-app-mynet"]["revision"], LOCK["openwrt"]["pkg_release"])

    def test_ctl_installer_editions(self):
        check = runpy.run_path(str(ROOT / "scripts/package-release-v2.py"))["check_bundle_edition"]
        for os_name in ("windows", "darwin"):
            target = dict(os=os_name, arch="amd64")
            for edition in ("mynet", "mynet-lite"):
                check(edition, target)
            with self.assertRaises(ValueError):
                check("mynet-cli", target)
        for os_name in ("linux", "openwrt"):
            check("mynet-cli", dict(os=os_name, arch="arm64"))

    def test_installed_version_floor(self):
        check = runpy.run_path(str(ROOT / "scripts/package-release-v2.py"))["check_upgrade_floor"]
        windows = dict(os="windows", arch="amd64", libc="msvc")
        old = dict(build_id="old", target=windows, version="1.3.0-rc.20")
        prior = dict(package="utc-client", candidates=[old])
        for version in ("1.3.0-rc.19", "1.3.0-rc.20", "1.3.0-rc.20+rebuilt"):
            with self.assertRaises(ValueError):
                check(prior, dict(prior, candidates=[dict(old, build_id="new", version=version)]))
        check(prior, dict(prior, candidates=[dict(old, build_id="new", version=utc_version("windows"))]))
        bundle = dict(edition="mynet-cli", target=dict(os="openwrt"), channel="beta",
                      release_version="0.5.1-rc.28", recommended={"gnb": dict(version="1.7.0-beta-rc.2")})
        with self.assertRaises(ValueError):
            check(bundle, dict(bundle, release_version="0.5.0-rc.36"))
        candidate = dict(bundle, release_version=LOCK["openwrt"]["agent_version"])
        check(bundle, candidate)
        with self.assertRaises(ValueError):
            check(bundle, dict(candidate, recommended={"gnb": dict(version="1.7.0-beta-rc.2", sha256="different")}))

    def test_independent_utc_versions(self):
        self.assertEqual(utc_version("darwin"), "1.3.0-rc.20")
        self.assertEqual(utc_version("windows"), "1.3.0-rc.21")
        with self.assertRaises(SystemExit):
            utc_version("windows", "1.3.0-rc.20")
        for os_name in ("linux", "openwrt"):
            self.assertEqual(utc_version(os_name), "1.3.0-rc.20")
        with self.assertRaises(SystemExit):
            utc_version("darwin", "1.3.0-rc.17")
        with self.assertRaises(SystemExit):
            utc_version("linux", "2.0.0")
        self.assertRegex(LOCK["utcd"]["commit"], r"^[0-9a-f]{40}$")
        self.assertEqual(set(LOCK["utcd"]["sha256"]), set(LOCK["utcd"]["edge_sha256"]))

    def test_mobile_components_fail_on_each_drift(self):
        verify = runpy.run_path(str(ROOT / "scripts/verify-platform-pins.py"))["verify_mobile_components"]
        for platform in ("ios", "android"):
            components = LOCK[platform]["components"]
            inputs = {"components": components}
            if platform == "android" and LOCK.get("release_targets") != ["darwin", "ios"]:
                inputs.update(xfer=LOCK["xfer"]["commit"], build=LOCK["android"]["build"])
                for bad in ({"xfer": "0" * 40}, {"build": 10808}):
                    with self.assertRaises(SystemExit):
                        verify(platform, {**inputs, **bad})
            verify(platform, inputs)
            for key in ("agent", "utc", "gnb", "gnb_protocol"):
                with self.subTest(platform=platform, key=key), self.assertRaises(SystemExit):
                    verify(platform, {**inputs, "components": {**components, key: "0.0.0"}})
            with self.assertRaises(SystemExit):
                verify(platform, {})

    def test_shared_platform_pins(self):
        pin = LOCK["gnb_channels"]["beta"]
        mobile_pin = pin
        if LOCK.get("release_targets") == ["darwin", "ios"]:
            base = json.loads((ROOT / "releases/darwin-rc25/baseline.json").read_text())
            for key in ("openwrt", "android"):
                self.assertEqual(LOCK[key], base[key])
            pin = base["gnb_channels"]["beta"]
        self.assertEqual(pin["checkout"], LOCK["openwrt"]["gnb_checkout"])
        self.assertEqual(pin["source"], LOCK["openwrt"]["gnb_source"])
        for os_name in ("android", "ios"):
            if os_name == "ios": pin = mobile_pin
            app = LOCK[os_name]
            self.assertEqual(app["components"]["gnb_revision"], pin["source"])
            self.assertEqual(app["components"]["gnb"], pin["version"])
            self.assertEqual(app["components"]["gnb_protocol"], "1.7.0")
            self.assertNotIn("sha256", app)  # source pins, not historical signed binaries
        for field in ("sha256", "edge_sha256"):
            digests = LOCK["utcd"][field]
            self.assertEqual(set(digests), {"darwin_arm64", "darwin_amd64", "windows_amd64"})
            for digest in digests.values():
                self.assertRegex(digest, r"^[a-f0-9]{64}$")

    def test_source_check_rejects_changes_and_wrong_commit(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            def git(*args):
                return subprocess.check_output(["git", *args], cwd=repo, text=True).strip()

            git("init", "-q")
            git("-c", "user.name=test", "-c", "user.email=test@example.invalid",
                "commit", "-qm", "fixture", "--allow-empty")
            with self.assertRaises(SystemExit):
                check_source(repo, "utcd")
            with unittest.mock.patch.dict(LOCK, {"fixture": {"commit": git("rev-parse", "HEAD")}}):
                check_source(repo, "fixture")
                (repo / "extra.go").write_text("package example")
                with self.assertRaises(SystemExit):
                    check_source(repo, "fixture")

    def test_beta_checkout_and_source_are_distinct(self):
        pin = LOCK["gnb_channels"]["beta"]
        self.assertEqual(LOCK["gnb"]["ref"], pin["checkout"])
        self.assertEqual(LOCK["gnb"]["version"], pin["version"])
        self.assertNotEqual(pin["checkout"], pin["source"])
        self.assertEqual(pin["version"], "1.7.0-beta-rc.4")

    def test_development_rejects_an_older_checkout(self):
        verify = runpy.run_path(str(ROOT / "scripts/verify-platform-pins.py"))["verify_development"]
        with tempfile.TemporaryDirectory() as tmp:
            ws = Path(tmp)
            repo = ws / "mynet_gnb_main"
            def git(*args):
                return subprocess.check_output(["git", "-C", repo, *args], text=True).strip()
            repo.mkdir()
            git("init", "-q")
            for message in ("old", "new"):
                git("-c", "user.name=test", "-c", "user.email=test@example.invalid",
                    "commit", "--allow-empty", "-qm", message)
            required = git("rev-parse", "HEAD")
            git("checkout", "-q", "--detach", "HEAD^")
            with unittest.mock.patch.dict(LOCK, {"development_sources": {"mynet_gnb_main": required}}):
                with self.assertRaises(subprocess.CalledProcessError) as error:
                    verify(ws)
                self.assertEqual(error.exception.returncode, 1)

    def test_native_version_matches_tauri_and_cargo(self):
        subprocess.run(["sh", str(ROOT / "scripts/verify-release-versions.sh"),
                        "--version", LOCK["product_version"], "--repo-root", str(ROOT),
                        "--lock", str(ROOT / "release-lock.json")], check=True)


if __name__ == "__main__":
    unittest.main()
