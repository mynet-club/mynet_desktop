#!/usr/bin/env python3
"""Run the v2 release publisher against a temporary CTL HTTP double."""
import base64
from email import message_from_bytes
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
from threading import Thread

SCRIPT = Path(__file__).with_name("package-release-v2.py")
loader = importlib.util.spec_from_file_location("package_release_v2", SCRIPT)
release = importlib.util.module_from_spec(loader)
loader.loader.exec_module(release)
TARGET = {"os": "linux", "arch": "amd64", "libc": "glibc"}


def package(directory, product, key):
    directory.mkdir()
    name = "mynet-updater" if product == "mynet-updater" else product
    payload = b"\x7fELF synthetic fixture"
    relpath = f"bin/{name}"
    manifest = {
        "schema": 2, "package": product, "git_commit": "d" * 40,
        "build_id": "test-" + product, "version": "1.0.0",
        "target": TARGET, "provides": {}, "requires": {}, "install": {
            "restart": [], "min_updater_version": "1.0.0", "reboot_required": False,
        }, "files": {relpath: release.digest(payload)},
    }
    with release.signing(key_path=key) as (_, sign):
        release.write_signed(directory / "MANIFEST.json", manifest, release.MANIFEST, sign)
        archive = directory / "pkg.tgz"
        with tarfile.open(archive, "w:gz") as tar:
            for path in sorted(directory.iterdir()):
                tar.add(path, arcname=path.name)
            release.tar_bytes(tar, relpath, payload, 0o755)
        (directory / "pkg.tgz.sig").write_text(sign(release.file_payload(archive)) + "\n")
    url = f'/d/{product}/builds/{manifest["build_id"]}/pkg.tgz'
    candidate = {field: manifest[field] for field in release.BINDING}
    candidate.update(channel="beta", size=archive.stat().st_size, unpacked_size=len(payload),
                     url=url, signature_ref=url + ".sig", sha256=release.digest_file(archive),
                     manifest_sha256=release.digest_file(directory / "MANIFEST.json"))
    (directory / "candidate.json").write_bytes(release.json_bytes(candidate))
    return manifest["build_id"]


class CTLDouble(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send_body(self, code, body=b""):
        self.send_response(code)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if hasattr(self.server, "gets"):
            self.server.gets.append(self.path)
        item = self.server.files.get(self.path)
        self.send_body(404 if item is None else 200, item or b"")

    def do_POST(self):
        assert self.headers.get("Authorization") == "Bearer test-token"
        data = self.rfile.read(int(self.headers["Content-Length"]))
        mime = message_from_bytes(f'Content-Type: {self.headers["Content-Type"]}\r\n\r\n'.encode() + data)
        fields = {p.get_param("name", header="Content-Disposition"): p for p in mime.get_payload()}
        value = lambda field: fields[field].get_payload(decode=True)
        files = self.server.files
        self.server.posts.append(self.path)
        sig = value("signature") + b"\n"
        if self.path.endswith("/package-artifacts"):
            product, build = (value(f).decode() for f in ("package", "build_id"))
            loc = f"/d/{product}/builds/{build}/pkg.tgz"
            files[loc], files[loc + ".sig"] = value("file"), sig
        elif self.path.endswith("/bundle-installers"):
            filename = fields["file"].get_filename()
            loc = f'/d/v2/{value("edition").decode()}/installers/{filename}'
            files[loc], files[loc + ".sig"] = value("file"), sig
        else:
            package_index = self.path.endswith("/package-indexes")
            doc = value("index" if package_index else "manifest")
            parsed = json.loads(doc)
            product = parsed["package" if package_index else "edition"]
            filename = "manifest.json" if package_index else "bundle-manifest.json"
            query = "?" + release.urlencode({"channel": parsed["channel"], **parsed.get("target", {})})
            latest = f"/d/v2/{product}/{filename}"
            if not package_index and self.server.fail_bundle_once:
                self.server.fail_bundle_once = False
                self.send_body(503)
                return
            if not package_index:
                assert all(candidate in files
                           for candidate in (f"/d/v2/{p}/manifest.json?channel=beta" for p in parsed["recommended"]))
            for path in (latest, f'/d/v2/{product}/sequences/{parsed["sequence"]}/{filename}'):
                files[path + query], files[path + ".sig" + query] = doc, sig
        self.send_body(201)


def test_gui_receipts():
    original = release.__file__
    try:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            release.__file__ = str(root / SCRIPT.name)
            (root / "gui-regressions.json").write_text('[{"id":"ownership"}]')
            digest = "a" * 64
            packages = {("mynet-gui", "fixture"): ({"sha256": digest}, root / "pkg.tgz")}
            receipt = root / f"gui-tested-{digest}.json"
            valid = dict(sha256=digest, checks=["ownership"], inventories=["full", "partial"])
            for change in (None, dict(sha256="b" * 64), dict(checks=[]), dict(inventories=["full"])):
                if change:
                    receipt.write_text(json.dumps(valid | change))
                try:
                    release.check_gui_release(packages, None, root)
                except ValueError as error:
                    assert "GUI regression results" in str(error)
                else:
                    raise AssertionError("Accepted invalid GUI test results")
            receipt.write_text(json.dumps(valid))
            release.check_gui_release(packages, None, root)
    finally:
        release.__file__ = original


def main():
    test_gui_receipts()
    with tempfile.TemporaryDirectory(prefix="test-pu09-") as tmp:
        base = Path(tmp)
        key, public = base / "key", base / "public"
        key.write_bytes(base64.b64encode(os.urandom(32)))
        # Extract the public key independently using the same DER format as the publisher.
        der = bytes.fromhex("302e020100300506032b657004220420") + base64.b64decode(key.read_bytes())
        public.write_bytes(base64.b64encode(subprocess.check_output(
            ["openssl", "pkey", "-inform", "DER", "-pubout", "-outform", "DER"], input=der)[-32:]))
        products = ("mynet-agent", "gnb", "mynet-updater", "utc-client")
        builds = {name: package(base / name, name, key) for name in products}
        plan = {"packages": products, "sequence": 1, "channel": "beta",
                "issued_at": "2026-12-18T00:00:00Z", "expires_at": "2026-12-25T00:00:00Z",
                "bundle": {"edition": "mynet-cli", "target": TARGET, "release_version": "1.0.0",
                           "sequence": 1, "recommended": builds}}
        spec, stage = base / "plan.json", base / "stage"
        spec.write_bytes(release.json_bytes(plan))
        subprocess.run([sys.executable, SCRIPT, "build", "--spec", spec, "--out", stage, "--key", key], check=True)
        lite = dict(builds)
        lite["mynet-gui"] = package(base / "mynet-gui", "mynet-gui", key)
        lite_spec = base / "lite.json"
        lite_spec.write_bytes(release.json_bytes(dict(plan, packages=list(lite),
            bundle=dict(plan["bundle"], edition="mynet-lite", recommended=lite))))
        subprocess.run([sys.executable, SCRIPT, "build", "--spec", lite_spec, "--out",
                        base / "lite", "--key", key], check=True)
        with tarfile.open(base / "lite/installers/mynet-lite_linux_amd64_v1.0.0.tgz") as archive:
            assert {f"packages/{name}.tgz.sig" for name in lite} <= set(archive.getnames())
        flat = base / "flat"
        flat.mkdir()
        check = [sys.executable, SCRIPT, "check-payload", "--directory", flat,
                 "--pub", public, "--os", "linux", "--arch", "amd64"]
        (flat / "fake.manifest.json.sig").write_text("placeholder")
        assert subprocess.run(check, capture_output=True).returncode != 0
        for product in products:
            for suffix in (".tgz", ".tgz.sig"):
                (flat / (product + suffix)).write_bytes((base / product / ("pkg" + suffix)).read_bytes())
        subprocess.run(check, check=True)
        assert subprocess.run(check[:-1] + ["arm64"], capture_output=True).returncode != 0
        (flat / "gnb.tgz.sig").unlink()
        assert subprocess.run(check, capture_output=True).returncode != 0
        with tarfile.open(next(stage.glob("*.bundle"))) as offline:
            for product in products:
                assert f"packages/{product}/pkg.tgz.sig" in offline.getnames()
                assert f"indexes/{product}.json.sig" in offline.getnames()
        with tarfile.open(next((stage / "installers").glob("*.tgz"))) as installer:
            assert b'${1:-/opt/mynet}' in installer.extractfile("install.sh").read()
            assert b"install --from-dir" in installer.extractfile("install.sh").read()
            assert {f"packages/{p}.tgz.sig" for p in products} <= set(installer.getnames())
            assert installer.extractfile("bin/mynet-updater").read().startswith(b"\x7fELF")
        # Re-stage with a valid signature from different bytes left beside the installer.
        artifact = next((stage / "installers").glob("*.tgz"))
        sidecar = Path(str(artifact) + ".sig")
        with release.signing(key_path=key) as (kid, sign):
            _, staged, _, _ = release.stage_entries(stage, sign)
            sidecar.write_text(sign(b"previous installer") + "\n")
            release.stage_single_bundle(plan, plan["bundle"], stage, base, staged, kid, sign)
            sign(release.file_payload(artifact), sidecar.read_text())
            with tarfile.open(next(stage.glob("*.bundle"))) as offline:
                assert offline.extractfile("installers/" + sidecar.name).read() == sidecar.read_bytes()
        with ThreadingHTTPServer(("127.0.0.1", 0), CTLDouble) as ctl:
            ctl.files, ctl.posts, ctl.fail_bundle_once = {}, [], True
            thread = Thread(target=ctl.serve_forever, daemon=True)
            thread.start()
            cmd = [sys.executable, SCRIPT, "publish", "--stage", stage,
                   "--ctl", f"http://127.0.0.1:{ctl.server_port}", "--pub", public]
            env = os.environ | {"CTL_TOKEN": "test-token"}
            first = subprocess.run(cmd, env=env, capture_output=True)
            assert first.returncode and b"503" in first.stderr, first.stderr
            assert ctl.posts.count("/api/v2/package-artifacts") == len(products)
            assert ctl.posts.count("/api/v2/bundle-installers") == 1
            assert not any("bundle-manifest.json" in path for path in ctl.files)
            subprocess.run(cmd, env=env, check=True)
            assert ctl.posts.count("/api/v2/package-artifacts") == len(products)
            assert ctl.posts.count("/api/v2/bundle-installers") == 1
            assert any("bundle-manifest.json" in path for path in ctl.files)
            before = len(ctl.posts)
            readonly = cmd + ["--verify-only"]
            subprocess.run(readonly, env=os.environ | {"CTL_TOKEN": ""}, check=True)
            subprocess.run(cmd, env=env, check=True)
            assert len(ctl.posts) == before, "unchanged stage should not POST"
            artifact = next(k for k in ctl.files if "/builds/" in k and k.endswith(".tgz"))
            saved = ctl.files.pop(artifact)
            failed = subprocess.run(readonly, env=env, capture_output=True)
            assert failed.returncode and b"Missing online artifacts" in failed.stderr
            assert len(ctl.posts) == before
            ctl.files[artifact] = saved
            # A new stage for the same edition/version must preserve the installer bytes.
            bad = next((stage / "installers").glob("*.tgz"))
            orig_installer = bad.read_bytes()
            bad.write_bytes(b"tampered")
            before = len(ctl.posts)
            failed = subprocess.run(cmd, env=env, capture_output=True)
            assert failed.returncode and b"checksum changed" in failed.stderr
            assert len(ctl.posts) == before
            bad.write_bytes(orig_installer)
            ctl.shutdown()
            thread.join()

        # Multi-platform bundles + product_sequences + shared mynet-gui + no duplicate desktop .bundle
        mac_target = {"os": "darwin", "arch": "arm64", "libc": "darwin"}
        owrt_target = {"os": "openwrt", "arch": "amd64", "libc": "musl", "sdk_series": "23.05"}
        gui_target = {"os": "any", "arch": "all", "platform_independent": True}

        def pkg_for(subdir, product, target, ext=".tgz", ver="1.1.0"):
            d = base / subdir
            d.mkdir(parents=True)
            relpath = "meta/shell-identity.json" if product in ("mynet-desktop", "mynet-tray", "luci-app-mynet") else (
                "gui/index.html" if product == "mynet-gui" else f"bin/{product}")
            payload = b"\x7fELF synthetic fixture" if product == "mynet-updater" else b"synthetic"
            build_id = f"multi-{subdir}"
            manifest = {
                "schema": 2, "package": product, "git_commit": "e" * 40,
                "build_id": build_id, "version": ver, "target": target,
                "provides": {}, "requires": {},
                "install": {"restart": [], "min_updater_version": "1.0.0", "reboot_required": False},
                "files": {relpath: release.digest(payload)},
            }
            with release.signing(key_path=key) as (_, sign):
                release.write_signed(d / "MANIFEST.json", manifest, release.MANIFEST, sign)
                archive = d / ("pkg" + ext)
                with tarfile.open(archive, "w:gz") as tar:
                    for p in sorted(d.iterdir()):
                        tar.add(p, arcname=p.name)
                    release.tar_bytes(tar, relpath, payload, 0o755)
                (d / ("pkg" + ext + ".sig")).write_text(sign(release.file_payload(archive)) + "\n")
            url = f"/d/{product}/builds/{build_id}/pkg{ext}"
            cand = {field: manifest[field] for field in release.BINDING}
            cand.update(channel="beta", size=archive.stat().st_size, unpacked_size=len(payload),
                        url=url, signature_ref=url + ".sig", sha256=release.digest_file(archive),
                        manifest_sha256=release.digest_file(d / "MANIFEST.json"))
            (d / "candidate.json").write_bytes(release.json_bytes(cand))
            return subdir, build_id

        # Reproduce beta.1 native -> +online.1 with a signed previous index.
        previous = {}
        for seq, ver in [(18, "1.0.0-beta.1"), (19, "1.0.0-beta.1+online.1"),
                         (19, "1.0.0-beta.1.1")]:
            sub, _ = pkg_for("shell-" + ver.replace("+", "-"), "mynet-desktop", mac_target, ver=ver)
            spec, out = base / (sub + ".json"), base / (sub + "-stage")
            spec.write_bytes(release.json_bytes(dict(packages=[sub], sequence=seq,
                previous_indexes=previous, channel="beta", issued_at="2027-01-01T00:00:00Z",
                expires_at="2027-01-08T00:00:00Z")))
            result = subprocess.run([sys.executable, SCRIPT, "build", "--spec", spec,
                                     "--out", out, "--key", key], capture_output=True)
            if "+" in ver:
                assert result.returncode and b"must exceed" in result.stderr + result.stdout and not out.exists(), result
                continue
            assert result.returncode == 0, result
            previous = {"mynet-desktop": str(out / "indexes/mynet-desktop.json")}
            subprocess.run([sys.executable, SCRIPT, "verify-stage", "--stage", out, "--pub", public], check=True)

        m_pkgs = []
        m_ids = {}
        for sub, prod, tgt in [
            ("mac-agent", "mynet-agent", mac_target),
            ("mac-gnb", "gnb", mac_target),
            ("mac-upd", "mynet-updater", mac_target),
            ("mac-utc", "utc-client", mac_target),
            ("mac-desk", "mynet-desktop", mac_target),
            ("shared-gui", "mynet-gui", gui_target),
            ("owrt-agent", "mynet-agent", owrt_target),
            ("owrt-gnb", "gnb", owrt_target),
            ("owrt-utc", "utc-client", owrt_target),
            ("owrt-upd", "mynet-updater", owrt_target),
            ("owrt-luci", "luci-app-mynet", owrt_target),
        ]:
            s, bid = pkg_for(sub, prod, tgt)
            m_pkgs.append(s)
            m_ids[sub] = bid
        mac_pkg = base / "mynet_darwin_arm64_v1.1.0.pkg"
        mac_pkg.write_bytes(b"fake-pkg")
        owrt_ipk = base / "mynet-agent_1.1.0_x86_64.ipk"
        owrt_ipk.write_bytes(b"fake-ipk")
        multi_plan = {
            "packages": m_pkgs,
            "sequence": 1,
            "product_sequences": {"mynet-agent": 2, "gnb": 2, "mynet-updater": 2, "utc-client": 2},
            "previous_indexes": {
                "mynet-agent": "stage/indexes/mynet-agent.json",
                "gnb": "stage/indexes/gnb.json",
                "utc-client": "stage/indexes/utc-client.json",
                "mynet-updater": "stage/indexes/mynet-updater.json",
            },
            "channel": "beta",
            "issued_at": "2026-12-18T00:00:00Z",
            "expires_at": "2026-12-25T00:00:00Z",
            "bundles": [
                {
                    "edition": "mynet",
                    "target": mac_target,
                    "release_version": "1.1.0",
                    "sequence": 1,
                    "offline_bundle": False,
                    "installer": mac_pkg.name,
                    "recommended": {
                        "mynet-agent": m_ids["mac-agent"], "gnb": m_ids["mac-gnb"],
                        "mynet-updater": m_ids["mac-upd"], "utc-client": m_ids["mac-utc"],
                        "mynet-desktop": m_ids["mac-desk"], "mynet-gui": m_ids["shared-gui"],
                    },
                },
                {
                    "edition": "mynet-cli",
                    "target": owrt_target,
                    "release_version": "1.1.0",
                    "sequence": 1,
                    "generate_tgz": True,
                    "installers": [{"src": owrt_ipk.name, "file": "mynet-cli_openwrt_amd64_sdk-23.05_v1.1.0.ipk"}],
                    "recommended": {
                        "mynet-agent": m_ids["owrt-agent"], "gnb": m_ids["owrt-gnb"],
                        "mynet-updater": m_ids["owrt-upd"], "utc-client": m_ids["owrt-utc"],
                    },
                    "optional_packages": {"luci-app-mynet": m_ids["owrt-luci"]},
                },
            ],
        }
        multi_spec, multi_stage = base / "multi.json", base / "multi-stage"
        multi_spec.write_bytes(release.json_bytes(multi_plan))
        subprocess.run([sys.executable, SCRIPT, "build", "--spec", multi_spec, "--out", multi_stage, "--key", key], check=True)
        assert (multi_stage / "release-stage.json").exists()
        assert not list(multi_stage.glob("mynet_darwin_*.bundle")), "desktop pkg must not be duplicated into .bundle"
        with tarfile.open(next((multi_stage / "installers").glob("*openwrt*.tgz"))) as archive:
            install_sh = archive.extractfile("install.sh").read()
            assert b'${1:-/usr/lib/mynet}' in install_sh
            assert b"MYNET_OPENWRT_OWNER=standalone-tgz" in install_sh
            assert b"native-apply" in install_sh
            assert b"--install-mode standalone-tgz" in install_sh
            assert b"--owner standalone-tgz" in install_sh
            assert b"legacy-sbin-backup" in install_sh
        # Stale-signature regression: verify-stage passes cleanly, rejects stale .sig on modified archive, and passes after re-sign.
        verify_cmd = [sys.executable, SCRIPT, "verify-stage", "--stage", multi_stage, "--pub", public]
        subprocess.run(verify_cmd, check=True)
        stale_target = next((multi_stage / "installers").glob("*openwrt*.ipk"))
        orig_ipk = stale_target.read_bytes()
        stale_target.write_bytes(orig_ipk + b"-rebuilt-without-resign")
        stale_fail = subprocess.run(verify_cmd, capture_output=True)
        assert stale_fail.returncode != 0, "verify-stage must reject stale .sig after archive mutation"
        stale_target.write_bytes(orig_ipk)
        subprocess.run(verify_cmd, check=True)
        bundle_file = next(multi_stage.glob("*.bundle"))
        orig_bundle = bundle_file.read_bytes()
        bundle_file.write_bytes(orig_bundle + b"0")
        bundle_fail = subprocess.run(verify_cmd, capture_output=True)
        assert bundle_fail.returncode != 0, "verify-stage must reject stale .bundle.sig after bundle mutation"
        bundle_file.write_bytes(orig_bundle)
        subprocess.run(verify_cmd, check=True)
        agent_idx = json.loads((multi_stage / "indexes/mynet-agent.json").read_bytes())
        assert agent_idx["sequence"] == 2
        assert len(agent_idx["candidates"]) == 3  # 1 previous linux + 1 darwin + 1 openwrt
        with ThreadingHTTPServer(("127.0.0.1", 0), CTLDouble) as ctl2:
            ctl2.files, ctl2.posts, ctl2.fail_bundle_once = {}, [], False
            thread2 = Thread(target=ctl2.serve_forever, daemon=True)
            thread2.start()
            base_url = f"http://127.0.0.1:{ctl2.server_port}"
            env = os.environ | {"CTL_TOKEN": "test-token"}
            # Unchanged signed history must not be downloaded during incremental publication.
            subprocess.run([sys.executable, SCRIPT, "publish", "--stage", stage, "--ctl", base_url, "--pub", public], env=env, check=True)
            ctl2.gets = []
            previous = json.loads((stage / "indexes/mynet-agent.json").read_bytes())["candidates"]
            subprocess.run([sys.executable, SCRIPT, "publish", "--stage", multi_stage, "--ctl", base_url, "--pub", public], env=env, check=True)
            subprocess.run([sys.executable, SCRIPT, "publish", "--stage", multi_stage, "--ctl", base_url, "--pub", public], env=env, check=True)
            assert previous and all(c["url"] not in ctl2.gets for c in previous)
            assert all(c["url"] in ctl2.gets for c in agent_idx["candidates"] if c not in previous)
            assert any("mynet/bundle-manifest.json?" in p and "os=darwin" in p and "arch=arm64" in p for p in ctl2.files)
            assert any("mynet-cli/bundle-manifest.json?" in p and "os=openwrt" in p and "sdk_series=23.05" in p for p in ctl2.files)
            ctl2.shutdown()
            thread2.join()

        # Multi-ABI OpenWrt ARM64 coexistence (aarch64_cortex-a53 + aarch64_generic sharing ABI-agnostic arm64 binaries)
        owrt_arm64_shared = {"os": "openwrt", "arch": "arm64", "libc": "musl", "sdk_series": "24.10"}
        owrt_a53 = {**owrt_arm64_shared, "abi": "aarch64_cortex-a53"}
        owrt_gen = {**owrt_arm64_shared, "abi": "aarch64_generic"}
        arm_pkgs, arm_ids = [], {}
        for sub, prod in [("owrt24-arm64-agent", "mynet-agent"), ("owrt24-arm64-gnb", "gnb"), ("owrt24-arm64-upd", "mynet-updater"), ("owrt24-arm64-utc", "utc-client")]:
            s, bid = pkg_for(sub, prod, owrt_arm64_shared, ver="1.2.0")
            arm_pkgs.append(s)
            arm_ids[prod] = bid
        a53_ipk = base / "mynet-agent_1.2.0_aarch64_cortex-a53.ipk"
        a53_ipk.write_bytes(b"fake-ipk-cortex-a53")
        gen_ipk = base / "mynet-agent_1.2.0_aarch64_generic.ipk"
        gen_ipk.write_bytes(b"fake-ipk-generic")
        abi_plan = {
            "packages": arm_pkgs,
            "sequence": 1,
            "channel": "beta",
            "issued_at": "2026-12-18T00:00:00Z",
            "expires_at": "2026-12-25T00:00:00Z",
            "bundles": [
                {
                    "edition": "mynet-cli",
                    "target": owrt_a53,
                    "release_version": "1.2.0",
                    "sequence": 1,
                    "generate_tgz": True,
                    "installers": [{"src": a53_ipk.name, "file": "mynet-cli_openwrt_arm64_sdk-24.10_aarch64_cortex-a53_v1.2.0.ipk"}],
                    "recommended": arm_ids,
                },
                {
                    "edition": "mynet-cli",
                    "target": owrt_gen,
                    "release_version": "1.2.0",
                    "sequence": 1,
                    "generate_tgz": True,
                    "installers": [{"src": gen_ipk.name, "file": "mynet-cli_openwrt_arm64_sdk-24.10_aarch64_generic_v1.2.0.ipk"}],
                    "recommended": arm_ids,
                },
            ],
        }
        abi_spec, abi_stage = base / "abi.json", base / "abi-stage"
        abi_spec.write_bytes(release.json_bytes(abi_plan))
        subprocess.run([sys.executable, SCRIPT, "build", "--spec", abi_spec, "--out", abi_stage, "--key", key], check=True)
        inst_names = {p.name for p in (abi_stage / "installers").iterdir()}
        assert "mynet-cli_openwrt_arm64_sdk-24.10_aarch64_cortex-a53_v1.2.0.ipk" in inst_names
        assert "mynet-cli_openwrt_arm64_sdk-24.10_aarch64_cortex-a53_v1.2.0.tgz" in inst_names
        assert "mynet-cli_openwrt_arm64_sdk-24.10_aarch64_generic_v1.2.0.ipk" in inst_names
        assert "mynet-cli_openwrt_arm64_sdk-24.10_aarch64_generic_v1.2.0.tgz" in inst_names

        # Independent component version & min_updater_version regression:
        # 1) Bundle 0.5.0-rc.16 must reject mynet-updater=0.5.0-rc.16 when min_updater_version=1.0.0.
        bad_upd_sub, bad_upd_bid = pkg_for("bad-upd-rc16", "mynet-updater", TARGET, ver="0.5.0-rc.16")
        bad_agent_sub, bad_agent_bid = pkg_for("ok-agent-rc16", "mynet-agent", TARGET, ver="0.5.0-rc.16")
        bad_gnb_sub, bad_gnb_bid = pkg_for("ok-gnb-169", "gnb", TARGET, ver="1.6.9")
        bad_plan = {
            "packages": [bad_upd_sub, bad_agent_sub, bad_gnb_sub, "utc-client"],
            "sequence": 1, "channel": "beta",
            "issued_at": "2026-12-18T00:00:00Z", "expires_at": "2026-12-25T00:00:00Z",
            "bundle": {
                "edition": "mynet-cli", "target": TARGET, "release_version": "0.5.0-rc.16", "sequence": 1,
                "recommended": {"mynet-agent": bad_agent_bid, "gnb": bad_gnb_bid, "utc-client": builds["utc-client"], "mynet-updater": bad_upd_bid},
            },
        }
        bad_spec = base / "bad-updater.json"
        bad_spec.write_bytes(release.json_bytes(bad_plan))
        bad_res = subprocess.run([sys.executable, SCRIPT, "build", "--spec", bad_spec, "--out", base / "bad-stage", "--key", key], capture_output=True)
        assert bad_res.returncode != 0 and b"min_updater_version" in bad_res.stderr, bad_res.stderr

        # 2) Bundle 0.5.0-rc.16 with independent updater (1.1.1) and gnb (1.6.9) passes build + verify-stage.
        good_upd_sub, good_upd_bid = pkg_for("ok-upd-111", "mynet-updater", TARGET, ver="1.1.1")
        good_plan = dict(bad_plan, packages=[good_upd_sub, bad_agent_sub, bad_gnb_sub, "utc-client"],
                         bundle=dict(bad_plan["bundle"], recommended={
                             "mynet-agent": bad_agent_bid, "gnb": bad_gnb_bid, "utc-client": builds["utc-client"], "mynet-updater": good_upd_bid,
                         }))
        good_spec, good_stage = base / "good-rc16.json", base / "good-rc16-stage"
        good_spec.write_bytes(release.json_bytes(good_plan))
        subprocess.run([sys.executable, SCRIPT, "build", "--spec", good_spec, "--out", good_stage, "--key", key], check=True)
        subprocess.run([sys.executable, SCRIPT, "verify-stage", "--stage", good_stage, "--pub", public], check=True)

        # 3) Matrix plan scripts must resolve independent component versions (never stamping bundle 0.5.0-rc.16 onto updater/gnb/utc).
        # An old main checkout must not override the independent Beta pin.
        workspace = base / "matrix-workspace"
        for name, content in {
            "mynet_agent/mynet/upgrade/generation_v2.go": 'const UpdaterVersionV2 = "1.1.1"',
            "mynet_gnb/version": "1.6.9",
            "mynet_openwrt/versions.mk": (
                "MYNET_AGENT_VERSION:=0.5.1\nMYNET_GNB_SCOPE:=public-beta\nMYNET_GNB_VERSION:=1.7.0-beta-rc.5\n"
                "MYNET_GNB_REF:=1dd0a257834eb6c027b931f35a4feaf855147553\nMYNET_GNB_CHECKOUT:=f52186e2110581038d11ade38cc573f45bce9bf0"
            ),
            "mynet_utc/VERSION": "1.3.0",
        }.items():
            source = workspace / name
            source.parent.mkdir(parents=True, exist_ok=True)
            source.write_text(content + "\n")
        plat_plan = subprocess.check_output(
            ["sh", str(SCRIPT.with_name("build-v2-platform-matrix.sh")), "--plan", "--workspace", str(workspace), "--version", "0.5.0-rc.16"],
            text=True,
        )
        assert "mynet-agent=0.5.0-rc.16" in plat_plan, plat_plan
        gui_version = json.loads((SCRIPT.parents[1] / "release-lock.json").read_text())["gui"]["version"]
        assert f"mynet-gui={gui_version}" in plat_plan, plat_plan
        assert "mynet-updater=1.1.1" in plat_plan, plat_plan
        assert "gnb=1.7.0-beta-rc.5" in plat_plan, plat_plan
        assert "utc-client=1.3.0-rc.20" in plat_plan, plat_plan
        assert "'darwin': '1.3.0-rc.20'" in plat_plan, plat_plan
        owrt_plan = subprocess.check_output(
            ["sh", str(SCRIPT.with_name("build-v2-openwrt-matrix.sh")), "--plan", "--workspace", str(workspace), "--version", "0.5.0-rc.16"],
            text=True,
        )
        assert "mynet-updater=1.1.1" in owrt_plan and "gnb=1.7.0-beta-rc.5" in owrt_plan, owrt_plan

        for matrix in ("build-v2-platform-matrix.sh", "build-v2-openwrt-matrix.sh"):
            command = ["sh", str(SCRIPT.with_name(matrix)), "--plan", "--workspace", str(workspace)]
            stable = subprocess.run(command + ["--channel", "stable"], text=True, capture_output=True)
            assert stable.returncode and "GNB stable requires" in stable.stderr, stable
            for channel, wrong in (("stable", "1.7.0.1"), ("stable", "1.7.0-beta-rc.5"),
                                   ("beta", "1.7.1-beta"), ("beta", "1.7.0.1"), ("beta", "1.7.0.1-beta"), ("beta", "1.6.9")):
                result = subprocess.run(command + ["--channel", channel, "--gnb-version", wrong],
                                        capture_output=True, text=True)
                assert result.returncode and f"GNB {channel} requires" in result.stderr, result
            wrong_root = os.environ | {"MYNET_GNB_ROOT": str(workspace / "mynet_gnb")}
            result = subprocess.run(command, env=wrong_root, capture_output=True, text=True)
            assert result.returncode and "requires checkout" in result.stderr, result

        # 4) OpenWrt native revision 2.2.0-r26121811 sorts < 2.2.0 in SemVer 2.0.0.
        assert not release.semver_gte("2.2.0-r26121811", "2.2.0")
        assert release.semver_gte("1.1.1", "1.0.0")
        assert release.semver_gte("1.6.9", "1.6.9-rc.15")
        assert release.semver_gte("1.3.0-rc.16", "1.3.0-rc.15")
    print("PU09 staged bundle, multi-platform coexistence, multi-ABI OpenWrt, version separation, interrupted publish, and tamper tests passed")


if __name__ == "__main__":
    main()
