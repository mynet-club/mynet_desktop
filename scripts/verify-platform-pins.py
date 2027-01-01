"""Check all release inputs against clean, sibling Git checkouts before building."""
import argparse
import hashlib
import json
import plistlib
from pathlib import Path
import re
import subprocess

from frozen_inputs import LOCK, check_source
from gnb_channels import resolve


def require(actual, expected, name):
    if actual != expected:
        raise SystemExit(f"{name}: expected {expected}, got {actual}")


def apple_scope():
    return LOCK.get("release_targets") == ["darwin", "ios"]


def frozen(name):
    return json.loads((Path(__file__).resolve().parents[1] / "releases/darwin-rc25" / name).read_text())


def verify_mobile_components(system, inputs):
    if system == "android" and not apple_scope():
        require(inputs.get("xfer"), LOCK["xfer"]["commit"], "Android Xfer")
        build = inputs.get("build")
        if type(build) is not int or not 10807 < build <= 2100000000:
            raise SystemExit("Android build must supersede candidate build 10807")
    expected = {"agent": LOCK["agent"]["version"], "utc": LOCK["utcd"]["version"],
                "gnb": LOCK["gnb_channels"]["beta"]["version"], "gnb_protocol": "1.7.0"}
    if apple_scope():
        # The native shell update does not rebuild either mobile application.
        mobile = frozen("release-lock.json")[system]
        require(LOCK[system]["commit"], mobile["commit"], system + " frozen source")
        expected = {k: mobile["components"][k] for k in expected}
    for field, version in expected.items():
        require(LOCK[system]["components"].get(field), version, system + " lock " + field)
        require(inputs.get("components", {}).get(field), version, system + " component " + field)


def verify_development(ws):
    """Check local source history without treating development builds as approved releases."""
    revisions = dict(LOCK["development_sources"])
    for key in ("agent", "gui", "xfer"):
        revisions["mynet_" + key] = LOCK[key]["commit"]
    installed = Path(__file__).resolve().parents[1] / "releases/darwin-rc32.2/installed-components.json"
    packages = json.loads(installed.read_text())["components"]
    sources = packages["mynet-agent"]["sources"]
    for repo, commit in revisions.items():
        require(bool(re.fullmatch("[0-9a-f]{40}", commit)), True, repo + " commit")
        subprocess.run(["git", "-C", ws / repo, "merge-base", "--is-ancestor", commit, "HEAD"],
                       check=True)
    for repo, base in (
        ("mynet_agent", packages["mynet-agent"]["git_commit"]),
        ("mynet_agent", packages["mynet-updater"]["git_commit"]),
        ("mynet_gui", packages["mynet-gui"]["git_commit"]),
        ("mynet_gui", sources["mynet_gui"]),
        ("mynet_xfer", sources["mynet_xfer"]),
        ("mynet_gnb_main", packages["gnb"]["git_commit"]),
        ("mynet_utc", packages["utc-client"]["git_commit"]),
    ):
        subprocess.run(["git", "-C", ws / repo, "merge-base", "--is-ancestor", base,
                        revisions[repo]], check=True)
    subprocess.run(["git", "-C", Path(__file__).resolve().parents[1], "merge-base",
                    "--is-ancestor", packages["mynet-desktop"]["git_commit"], "HEAD"], check=True)
    print("Development source ancestry verified. No release approval implied.")


def verify_build(ws, lock):
    anchor = lock.get("build_anchor", "")
    if not re.fullmatch("[0-9a-f]{40}", anchor):
        raise SystemExit("Invalid release build anchor")
    build = anchor[:8]
    for source, marker in (
        ("mynet_agent/shared/utils/release.go", 'const ReleaseBuild = "'),
        ("mynet_desktop/app/src-tauri/src/lib.rs", 'pub const RELEASE_BUILD: &str = "'),
        ("mynet_desktop/macos/Album/Library.swift", r'print("MyNet Album\nbuild: '),
        ("mynet_ios/gnb_ios/Shared/ReleaseBuild.swift", 'static let id = "'),
    ):
        if marker + build + '"' not in (ws / source).read_text():
            raise SystemExit(f"{source}: expected MyNet build {build}")
    for name in ("ios", "android"):
        data = json.loads((ws / f"mynet_{name}/release-inputs.json").read_text())
        require(data.get("release_build"), build, name + " release build")


def verify(ws, utc_root):
    if not apple_scope():
        verify_build(ws, LOCK)
    beta = LOCK["gnb_channels"]["beta"]
    for key in ("agent", "gui", "api", "ctl", "xfer", "utcd", "android", "ios", "openwrt"):
        check_source(ws / ("mynet_" + ("utc" if key == "utcd" else key)), key)
    gnb, _, _ = resolve(ws, "beta", LOCK["gnb"]["version"], False)
    require(LOCK["gnb"]["ref"], beta["checkout"], "GNB checkout")
    require(gnb, (ws / beta["repo"]).resolve(), "GNB directory")
    # Only the historical Apple release used separate Android and OpenWrt pins.
    shared = frozen("baseline.json") if apple_scope() else LOCK
    shared_gnb = shared["gnb_channels"]["beta"]
    for system in ("android", "ios"):
        pin = shared_gnb if system == "android" else beta
        agent = shared["agent"] if system == "android" else LOCK["agent"]
        repo = ws / ("mynet_" + system)
        inputs = json.loads((repo / "release-inputs.json").read_text())
        app = LOCK[system]
        if "display_name" in LOCK:
            require(inputs.get("display_name"), LOCK["display_name"], system + " title")
            require("v" + inputs["version"], LOCK["product_version"], system + " product")
        verify_mobile_components(system, inputs)
        require(inputs.get("gnb_checkout"), pin["checkout"], system + " GNB approval")
        require(inputs.get("gnb_scope"), "public-beta", system + " GNB scope")
        require(app["app_tag"], "v" + inputs["version"], system + " tag")
        require(app["app_version"], inputs["version"].split("-")[0] if system == "ios"
                else inputs["version"], system + " version")
        require(inputs["build"], app["build"], system + " build")
        if system == "ios" and not apple_scope():
            if type(app["build"]) is not int or app["build"] <= 32:
                raise SystemExit("iOS must supersede the previous candidate build 32")
            for target in ("App", "PacketTunnel"):
                info = plistlib.loads((repo / "gnb_ios" / target / "Info.plist").read_bytes())
                require(info["CFBundleShortVersionString"], app["app_version"], target + " version")
                require(info["CFBundleVersion"], str(app["build"]), target + " build")
        require(inputs["agent"], app.get("agent_commit", agent["commit"]), system + " Agent")
        require(inputs["utc"], LOCK["utcd"]["commit"], system + " UTC")
        require((repo / "gnb.revision").read_text().strip(), pin["source"], system + " revision")
        require(app["components"]["gnb_revision"], pin["source"], system + " GNB")
        require(app["components"]["gnb"], pin["version"], system + " GNB version")
    generation = (ws / "mynet_agent/mynet/upgrade/generation_v2.go").read_text()
    updater = re.search(r'^const\s+UpdaterVersionV2\s*=\s*"([^"]+)"', generation, re.M)
    require(updater.group(1) if updater else None, LOCK["updater"]["version"], "Updater")
    for component in ("desktop", "tray", "agent"):
        require(LOCK[component]["version"], LOCK["product_version"].removeprefix("v"), component)
    ow = dict(re.findall(r"^MYNET_(\w+):=(\S+)$",
                         (ws / "mynet_openwrt/versions.mk").read_text(), re.M))
    for key, value in {"GNB_SCOPE": "public-beta", "GNB_REF": shared_gnb["source"], "GNB_CHECKOUT": shared_gnb["checkout"],
                       "GNB_VERSION": shared_gnb["version"], "AGENT_REF": shared["agent"]["commit"],
                       "UTC_REF": LOCK["utcd"]["commit"],
                       "AGENT_V2_VERSION": LOCK["openwrt"]["agent_version"],
                       "UPDATER_VERSION": shared["updater"]["version"],
                       "UTC_VERSION": LOCK["utcd"]["platform_versions"].get("openwrt", LOCK["utcd"]["version"]),
                       "LUCI_VERSION": LOCK["openwrt"]["luci_version"]}.items():
        require(ow.get(key), value, "OpenWrt " + key)
    # Compatibility fixtures intentionally reference older peers. Verify their
    # identities and require each current checkout to include that history.
    fixtures = frozen("baseline.json")
    for file, pins in [
        ("mynet_api/tests/fixtures/sibling_baselines.txt", {"mynet_ctl": fixtures["ctl"]["commit"]}),
        ("mynet_utc/tests/fixtures/hub_v2/sibling_baselines.txt",
         {"mynet_agent": fixtures["agent"]["commit"], "mynet_gnb": fixtures["gnb"]["ref"]}),
    ]:
        require(dict(line.split() for line in (ws / file).read_text().splitlines() if line.strip()),
                pins, file)
        for name, revision in pins.items():
            repo = ws / (beta["repo"] if name == "mynet_gnb" else name)
            subprocess.run(["git", "-C", repo, "merge-base", "--is-ancestor", revision, "HEAD"],
                           check=True)
    tips = ws / "mynet_ctl/scripts/tips-kb/tips-kb.json"
    require(hashlib.sha256(tips.read_bytes()).hexdigest(), LOCK["tips_kb"]["sha256"], "tips")
    for target in ("darwin_arm64", "darwin_amd64", "windows_amd64"):
        for name, field in (("utcd", "sha256"), ("utc-edge", "edge_sha256")):
            path = utc_root / target / (name + (".exe" if target.startswith("windows") else ""))
            require(hashlib.sha256(path.read_bytes()).hexdigest(), LOCK["utcd"][field][target], path)
    print("All platform source pins and six UTC input hashes verified.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--workspace", type=Path, required=True)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--utc-root", type=Path)
    mode.add_argument("--development", action="store_true")
    args = parser.parse_args()
    if args.development:
        verify_development(args.workspace.resolve())
    else:
        verify(args.workspace.resolve(), args.utc_root.resolve())
