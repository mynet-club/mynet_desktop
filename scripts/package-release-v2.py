#!/usr/bin/env python3
"""Stage and publish the signed CTL v2 release graph (single or multi-platform)."""
import argparse
import base64
from collections import defaultdict
from contextlib import contextmanager
from datetime import datetime, timezone
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
from urllib.parse import urlencode, urlsplit
import zipfile

INDEX = "mynet-index-v2"
BUNDLE = "mynet-bundle-manifest-v2"
MANIFEST = "mynet-pkg-manifest-v2"
PACKAGE_IDS = {
    "mynet-updater", "mynet-desktop", "mynet-tray", "luci-app-mynet",
    "mynet-agent", "mynet-gui", "gnb", "utc-client",
}
BINDING = ("build_id", "version", "target", "provides", "requires", "install")
REF = ("version", "build_id", "sha256", "manifest_sha256")
CHANNELS = ("stable", "beta", "dev")


def require(valid, message):
    if not valid:
        raise ValueError(message)


def parse_semver(version, allow_four=False):
    pat = (
        r"(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:\.(0|[1-9]\d*))?(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?"
        if allow_four
        else r"(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?"
    )
    m = re.fullmatch(pat, version)
    require(m is not None, f"Invalid version: {version}")
    if allow_four:
        core = (int(m.group(1)), int(m.group(2)), int(m.group(3)), int(m.group(4) or 0))
        pre_raw = m.group(5)
    else:
        core = (int(m.group(1)), int(m.group(2)), int(m.group(3)), 0)
        pre_raw = m.group(4)
    pre = []
    if pre_raw:
        for part in pre_raw.split("."):
            pre.append((0, int(part)) if part.isdigit() else (1, part))
    return core, pre


def semver_gte(left, right, allow_four=False):
    lc, lp = parse_semver(left, allow_four=allow_four)
    rc, rp = parse_semver(right, allow_four=allow_four)
    if lc != rc:
        return lc > rc
    if not lp and not rp:
        return True
    if not lp:
        return True
    if not rp:
        return False
    return lp >= rp


def digest(data):
    return hashlib.sha256(data).hexdigest()


def digest_file(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def json_bytes(value):
    return (json.dumps(value, ensure_ascii=False, sort_keys=True, indent=2) + "\n").encode()


def file_payload(path):
    return f"mynet-release-file-v1\nsize={path.stat().st_size}\nsha256={digest_file(path)}\n".encode()


def decode_key(value):
    return base64.b64decode("".join(line.strip() for line in value.splitlines()
                                    if not line.lstrip().startswith("#")), validate=True)


@contextmanager
def signing(public_key=None, key_path=None):
    """Keep the disposable OpenSSL key in a private temporary directory."""
    with tempfile.TemporaryDirectory(prefix="mynet-pu09-") as directory:
        base = Path(directory)
        pub, priv = base / "pub.der", base / "priv.der"
        if key_path:
            seed = decode_key(key_path.read_text())
            require(len(seed) in (32, 64), "Ed25519 key must be a 32-byte seed or a 64-byte key")
            priv.write_bytes(bytes.fromhex("302e020100300506032b657004220420") + seed[:32])
            public_der = subprocess.check_output(
                ["openssl", "pkey", "-inform", "DER", "-in", str(priv), "-pubout", "-outform", "DER"])
            public_key = public_der[-32:]
        require(len(public_key) == 32, "Ed25519 public key must be 32 bytes")
        pub.write_bytes(bytes.fromhex("302a300506032b6570032100") + public_key)
        key_id = digest(public_key)[:8]

        def run(payload, signature=None):
            input_file = base / "payload"
            sig_file = base / "signature"
            input_file.write_bytes(payload)
            cmd = ["openssl", "pkeyutl", "-rawin", "-keyform", "DER", "-in", str(input_file)]
            if signature is None:
                encoded = base64.b64encode(subprocess.check_output(
                    cmd + ["-sign", "-inkey", str(priv)])).decode()
                return f"v1:{key_id}:{encoded}"
            prefix, signer, encoded = signature.strip().split(":")
            require(prefix == "v1" and signer == key_id, "Unexpected signature key")
            sig_file.write_bytes(base64.b64decode(encoded, validate=True))
            require(subprocess.run(cmd + ["-verify", "-pubin", "-inkey", str(pub),
                                          "-sigfile", str(sig_file)],
                                   stdout=subprocess.DEVNULL).returncode == 0, "Invalid Ed25519 signature")
        yield key_id, run


def domain_payload(domain, data):
    return domain.encode() + b"\n" + data


def write_signed(path, document, domain, sign):
    path.parent.mkdir(parents=True, exist_ok=True)
    raw = json_bytes(document)
    path.write_bytes(raw)
    Path(str(path) + ".sig").write_text(sign(domain_payload(domain, raw)) + "\n")
    return raw


def read_signed(path, domain, verify):
    raw = path.read_bytes()
    verify(domain_payload(domain, raw), Path(str(path) + ".sig").read_text())
    return json.loads(raw)


def check_locked_package(manifest, lock):
    """Check newly built packages. Prior signed index history has its own pins."""
    name, target = manifest["package"], manifest["target"]
    platform = target["os"]
    agent = lock["agent"]
    utc = lock["utcd"]
    gnb = lock["gnb_channels"]["beta"]
    ow = lock["openwrt"]
    versions = {
        "mynet-agent": (ow["agent_version"] if platform == "openwrt" else agent["version"], agent["commit"]),
        "mynet-updater": (lock["updater"]["version"], agent["commit"]),
        "mynet-gui": (lock["gui"]["version"], lock["gui"]["commit"]),
        "gnb": (gnb["version"], gnb["source"]),
        "utc-client": (utc.get("platform_versions", {}).get(platform, utc["version"]), utc["commit"]),
        "mynet-tray": (lock["tray"]["version"], lock["tray"].get("commit", agent["commit"])),
        "mynet-desktop": (lock["desktop"]["version"], lock["desktop"].get("commit")),
        "luci-app-mynet": (ow["luci_version"], ow["commit"]),
    }
    version, commit = versions[name]
    require(manifest["version"] == version and (commit is None or manifest["git_commit"] == commit),
            f"{name} version or source does not match release lock")
    if gnb["version"] in ("1.7.0-beta-rc.4", "1.7.0-beta-rc.5"):
        # A protocol number alone cannot distinguish the pre-isolation drivers.
        for product, interface in (("gnb", "gnb_proto"), ("mynet-agent", "localapi")):
            required = {"friend_lan", "p2_proxy"} if product == "gnb" else {"friend_lan"}
            if name == product:
                features = manifest.get("provides", {}).get(interface, {}).get("features", [])
                require(isinstance(features, list) and required.issubset(features),
                        f"{name} lacks required capabilities")
            if (name, product) in (("mynet-agent", "gnb"), ("mynet-gui", "mynet-agent")):
                dep = manifest.get("requires", {}).get(product, {})
                features = dep.get(interface, {}).get("features", [])
                require(not dep.get("optional") and isinstance(features, list) and required.issubset(features),
                        f"{name} lacks required dependency on {product}")
    if name in ("mynet-desktop", "mynet-tray") and lock[name[6:]].get("delivery") == "online_shell":
        expected = {"meta/shell-identity.json", "shell/binary"}
        optional = set()
        if platform == "darwin":
            expected.update({"shell/icon", "shell/seal", "shell/info"})
            optional.add("shell/assets_car")
            if name == "mynet-desktop":
                optional.add("shell/xfer_panel")
        actual = set(manifest["files"])
        require(platform in ("windows", "darwin") and commit and
                manifest["install"]["min_updater_version"] == "1.1.8" and
                expected.issubset(actual) and actual.issubset(expected | optional),
                "Missing or invalid online shell payload")
    if name == "mynet-gui":
        require(target.get("platform_independent") is True and platform == "any" and target["arch"] == "all",
                "GUI must be a shared any/all package")
    if name == "mynet-agent" and platform != "openwrt":
        sources = manifest.get("sources", {})
        require(sources.get("mynet_gui") == lock["gui"]["commit"]
                and sources.get("mynet_xfer") == lock["xfer"]["commit"]
                and manifest["provides"].get("xfer", {}).get("version") == lock["xfer"]["version"],
                "Embedded GUI or static Xfer does not match release lock")


def read_package(directory, verify, lock=None):
    candidate = json.loads((directory / "candidate.json").read_bytes())
    raw = (directory / "MANIFEST.json").read_bytes()
    manifest = json.loads(raw)
    product, build = manifest["package"], manifest["build_id"]
    require(product in PACKAGE_IDS and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{3,127}", build),
            "Invalid package or build ID")
    name = Path(candidate["url"]).name
    require(name in ("pkg.tgz", "pkg.zip")
            and candidate["url"] == f"/d/{product}/builds/{build}/{name}"
            and candidate["signature_ref"] == candidate["url"] + ".sig", "Invalid package paths")
    archive = directory / name
    require(manifest["schema"] == 2 and all(candidate[k] == manifest[k] for k in BINDING)
            and candidate["manifest_sha256"] == digest(raw)
            and candidate["size"] == archive.stat().st_size
            and candidate["sha256"] == digest_file(archive), f"Candidate differs from signed package {build}")
    signature = (directory / "MANIFEST.json.sig").read_text().strip()
    verify(domain_payload(MANIFEST, raw), signature)
    verify(file_payload(archive), Path(str(archive) + ".sig").read_text())
    if name.endswith(".zip"):
        with zipfile.ZipFile(archive) as zipped:
            require(zipped.read("MANIFEST.json") == raw
                    and zipped.read("MANIFEST.json.sig").decode().strip() == signature,
                    f"Archive manifest differs from staging files for {build}")
    else:
        with tarfile.open(archive) as tar:
            require(tar.extractfile("MANIFEST.json").read() == raw
                    and tar.extractfile("MANIFEST.json.sig").read().decode().strip() == signature,
                    f"Archive manifest differs from staging files for {build}")
    if lock is not None:
        require(candidate["channel"] == "beta", "Frozen inputs require Beta")
        check_locked_package(manifest, lock)
    return product, candidate, archive


def identity(document, product, key_id):
    require(document["channel"] in CHANNELS, "Invalid channel")
    require(type(document["sequence"]) is int and document["sequence"] > 0, "Sequence must be positive")
    issued = datetime.fromisoformat(document["issued_at"].replace("Z", "+00:00"))
    expires = datetime.fromisoformat(document["expires_at"].replace("Z", "+00:00"))
    require(issued.tzinfo and expires.tzinfo and issued < expires, "Invalid signing window")
    revocations = document.get("revocations", {"keys": [], "artifacts": []})
    return {**{k: document[k] for k in ("channel", "sequence", "issued_at", "expires_at")},
            "schema": 2, "key_id": key_id, "revocations": revocations, **product}


def copy_package(src, dst, archive):
    dst.mkdir(parents=True)
    for name in ("candidate.json", "MANIFEST.json", "MANIFEST.json.sig", archive.name, archive.name + ".sig"):
        shutil.copyfile(src / name, dst / name)


def tar_bytes(tar, name, data, mode=0o644):
    info = tarfile.TarInfo(name)
    info.mode, info.size = mode, len(data)
    tar.addfile(info, io.BytesIO(data))


def make_unix_installer(destination, packages, os_name, version=""):
    default_root = "/usr/lib/mynet" if os_name == "openwrt" else "/opt/mynet"
    updater_archive = packages["mynet-updater"]
    with tarfile.open(updater_archive) as updater:
        bootstrap = updater.extractfile("bin/mynet-updater").read()
    require(bootstrap.startswith(b"\x7fELF"), "Unix bootstrap must be a real ELF updater")
    bootstrap_digest = digest(bootstrap)
    if os_name == "openwrt":
        ver_label = version or "0.0.0"
        install = f"""#!/bin/sh
set -eu
bundle_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$bundle_dir"
printf '%s  %s\\n' '{bootstrap_digest}' bin/mynet-updater | sha256sum -c -
target_root="${{1:-{default_root}}}"
export MYNET_OPENWRT=1
export MYNET_OPENWRT_OWNER=standalone-tgz
./bin/mynet-updater --root "$target_root" native-apply \\
  --from-dir "$bundle_dir/packages" \\
  --edition mynet-cli \\
  --install-mode standalone-tgz \\
  --owner standalone-tgz \\
  --native-version '{ver_label}' \\
  --key "openwrt-standalone-tgz-{ver_label}"
prefix="${{MYNET_OPENWRT_PREFIX:-}}"
if [ -z "$prefix" ] && [ "$target_root" = "/usr/lib/mynet" ]; then
  prefix="/usr"
fi
if [ -n "$prefix" ]; then
  mkdir -p "$prefix/sbin" "$target_root/legacy-sbin-backup"
  for bin in mynet mynetd; do
    if [ -f "$prefix/sbin/$bin" ] && [ ! -L "$prefix/sbin/$bin" ]; then
      cp -a "$prefix/sbin/$bin" "$target_root/legacy-sbin-backup/$bin"
    fi
    ln -sf "$target_root/bin/$bin" "$prefix/sbin/$bin"
  done
  if [ "${{MYNET_SKIP_SERVICE_INSTALL:-0}}" != "1" ] && [ -x "$target_root/bin/mynet" ]; then
    GW="${{MYNET_GATEWAYS:-wss://gw.mynet.club/v1/node/connect}}"
    if [ -s /etc/mynet/conf/gateways.json ] && [ -z "${{MYNET_GATEWAYS:-}}" ] && command -v jsonfilter >/dev/null 2>&1; then
      SAVED_GW=$(jsonfilter -i /etc/mynet/conf/gateways.json -e '@[*]') && GW=$(printf '%s' "$SAVED_GW" | tr '\\n' ',')
    fi
    MYNET_INSTALL_ROOT="$target_root" "$target_root/bin/mynet" install --gateways "$GW" --prefix "$prefix" --home "${{MYNET_HOME:-/etc/mynet}}"
  fi
fi
""".encode()
    else:
        install = f"""#!/bin/sh
set -eu
bundle_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$bundle_dir"
printf '%s  %s\\n' '{bootstrap_digest}' bin/mynet-updater | sha256sum -c -
target_root="${{1:-{default_root}}}"
if [ ! -f "$target_root/active" ] && ( [ -f "$target_root/bin/mynet" ] || [ -f "$target_root/bin/mynetd" ] ); then
  exec ./bin/mynet-updater migrate --from-dir "$bundle_dir/packages" --root "$target_root"
fi
exec ./bin/mynet-updater install --from-dir "$bundle_dir/packages" --root "$target_root"
""".encode()
    with tarfile.open(destination, "w:gz") as tar:
        tar_bytes(tar, "install.sh", install, 0o755)
        tar_bytes(tar, "bin/mynet-updater", bootstrap, 0o755)
        for product, artifact in packages.items():
            path = f"packages/{product}{artifact.suffix}"
            tar.add(artifact, arcname=path)
            tar.add(Path(str(artifact) + ".sig"), arcname=path + ".sig")


def bundle_slug(bundle):
    if "slug" in bundle:
        slug = bundle["slug"]
        require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{1,127}", slug), f"Invalid bundle slug {slug}")
        return slug
    target = bundle["target"]
    parts = [bundle["edition"], target["os"], target["arch"]]
    if target.get("sdk_series"):
        parts.append(f"sdk-{target['sdk_series']}")
    elif target.get("libc") and target["os"] not in ("darwin", "windows"):
        parts.append(target["libc"])
    if target.get("abi"):
        parts.append(target["abi"])
    return "_".join(parts)


def target_matches_bundle(cand_target, bundle_target):
    if cand_target.get("platform_independent") is True:
        return True
    for key in ("os", "arch", "libc", "sdk_series"):
        if (cand_target.get(key) or "") != (bundle_target.get(key) or ""):
            return False
    cand_abi = cand_target.get("abi") or ""
    bundle_abi = bundle_target.get("abi") or ""
    return cand_abi == "" or cand_abi == bundle_abi


def check_bundle_edition(edition, target):
    matrix = json.loads(Path(__file__).with_name("platform-matrix.json").read_text())
    require(any(cell["os"] == target["os"] and cell["arch"] == target["arch"]
                and edition in cell["editions"] for cell in matrix["targets"]),
            f"Unsupported installer edition {edition} for {target}")


def stage_single_bundle(plan, bundle, output, spec_dir, packages, key_id, sign, multi=False):
    edition, version, target = (bundle[k] for k in ("edition", "release_version", "target"))
    require(edition in ("mynet", "mynet-lite", "mynet-cli")
            and re.fullmatch(r"[0-9][0-9A-Za-z.+-]*", version), "Invalid edition or release version")
    check_bundle_edition(edition, target)
    os_name, arch = target["os"], target["arch"]
    default = {"mynet-updater", "mynet-agent", "gnb", "utc-client"}
    if edition != "mynet-cli":
        default |= {"mynet-gui"}
    if edition == "mynet":
        default.add("mynet-desktop")
    if edition == "mynet-lite" and os_name in ("darwin", "windows"):
        default.add("mynet-tray")
    recommended = bundle["recommended"]
    optional = bundle.get("optional_packages", {})
    require(set(recommended) == default and not (set(recommended) & set(optional)),
            f"Bundle {edition}/{os_name}/{arch} must choose one build ID for each edition component")
    bundled, entries, resolved = {}, {}, {}
    for product, build_id in (recommended | optional).items():
        candidate, archive = packages[product, build_id]
        require(target_matches_bundle(candidate["target"], target),
                f"Wrong bundle target for {product} ({build_id})")
        require(not (candidate.get("paused") or candidate.get("revoked")), f"Unavailable package {product}")
        bundled[product] = archive
        resolved[product] = candidate
        entries[product] = {field: candidate[field] for field in REF}
    updater_ver = resolved["mynet-updater"]["version"]
    for product, candidate in resolved.items():
        min_upd = candidate.get("install", {}).get("min_updater_version", "1.0.0")
        require(semver_gte(updater_ver, min_upd),
                f"Bundle {edition}/{os_name}/{arch}: {product} requires min_updater_version>={min_upd}, got mynet-updater={updater_ver}")
    document = identity(plan | {"sequence": bundle["sequence"]}, {"edition": edition}, key_id)
    document.update(release_version=version, target=target, recommended={k: entries[k] for k in recommended})
    if optional:
        document["optional_packages"] = {k: entries[k] for k in optional}
    for key in ("interop_record", "migration"):
        if key in bundle:
            document[key] = bundle[key]

    installers_dir = output / "installers"
    installers_dir.mkdir(exist_ok=True)
    staged_artifacts = []
    installer_specs = []
    if "installers" in bundle:
        installer_specs = list(bundle["installers"])
    elif "installer" in bundle:
        installer_specs = [bundle["installer"]]

    for entry in installer_specs:
        if isinstance(entry, str):
            source = spec_dir / entry
            dest_name = source.name
            platform_sig = None
        else:
            source = spec_dir / entry["src"]
            dest_name = entry.get("file", source.name)
            platform_sig = entry.get("platform_signature")
        artifact = installers_dir / dest_name
        if not artifact.exists():
            shutil.copyfile(source, artifact)
        else:
            require(digest_file(artifact) == digest_file(source),
                    f"Installer filename collision with different bytes: {dest_name}")
        staged_artifacts.append((artifact, platform_sig))

    need_unix_tgz = (
        (not installer_specs and edition in ("mynet-cli", "mynet-lite") and os_name == "linux")
        or bundle.get("generate_tgz") is True
    )
    if need_unix_tgz:
        require(edition in ("mynet-cli", "mynet-lite") and os_name in ("linux", "openwrt"),
                "Generated tgz installer is only supported for Linux or OpenWrt")
        tgz_parts = [edition, os_name, arch]
        if target.get("sdk_series"):
            tgz_parts.append(f"sdk-{target['sdk_series']}")
        if target.get("abi"):
            tgz_parts.append(target["abi"])
        tgz_name = f"{'_'.join(tgz_parts)}_v{version}.tgz"
        artifact = installers_dir / tgz_name
        make_unix_installer(artifact, {k: bundled[k] for k in recommended}, os_name, version=version)
        staged_artifacts.append((artifact, None))

    require(staged_artifacts, f"Bundle {edition}/{os_name}/{arch} requires at least one installer")
    installer_items = []
    for artifact, platform_sig in staged_artifacts:
        require(re.fullmatch(r"[A-Za-z0-9.+_-]+", artifact.name), f"Invalid installer filename {artifact.name}")
        url = f"/d/v2/{edition}/installers/{artifact.name}"
        item = dict(kind=artifact.suffix[1:], file=artifact.name, url=url, signature_ref=url + ".sig",
                    size=artifact.stat().st_size, sha256=digest_file(artifact))
        if platform_sig:
            item["platform_signature"] = platform_sig
        installer_items.append(item)
        sig_path = Path(str(artifact) + ".sig")
        # Staging can replace bytes under the same name. Publish only reads this signature.
        sig_path.write_text(sign(file_payload(artifact)) + "\n")
    document["installers"] = installer_items

    slug = bundle_slug(bundle)
    if multi:
        manifest = output / "bundles" / slug / "bundle-manifest.json"
    else:
        manifest = output / "bundle-manifest.json"
    raw_manifest = write_signed(manifest, document, BUNDLE, sign)

    make_offline = bundle.get("offline_bundle", not multi or os_name in ("linux", "openwrt"))
    if make_offline:
        offline_name = f"{slug}_v{version}.bundle" if multi else f"{edition}_{os_name}_{arch}_v{version}.bundle"
        offline = output / offline_name
        with tarfile.open(offline, "w:gz") as tar:
            for path in (manifest, Path(str(manifest) + ".sig")):
                tar.add(path, arcname=path.relative_to(output))
            for artifact, _ in staged_artifacts:
                for path in (artifact, Path(str(artifact) + ".sig")):
                    tar.add(path, arcname=path.relative_to(output))
            for product, package in bundled.items():
                for path in (package, Path(str(package) + ".sig")):
                    tar.add(path, arcname=f"packages/{product}/{path.name}")
                for path in sorted((output / "indexes").glob(f"{product}.json*")):
                    tar.add(path, arcname=path.relative_to(output))
        Path(str(offline) + ".sig").write_text(sign(file_payload(offline)) + "\n")

    return {
        "slug": slug,
        "edition": edition,
        "release_version": version,
        "channel": document["channel"],
        "sequence": document["sequence"],
        "target": target,
        "manifest_path": str(manifest.relative_to(output)),
        "manifest_sha256": digest(raw_manifest),
        "installers": [{"file": item["file"], "kind": item["kind"], "sha256": item["sha256"], "size": item["size"]}
                       for item in installer_items],
    }


def build(args):
    plan = json.loads(args.spec.read_bytes())
    base = args.spec.parent
    output = args.out.resolve()
    require(not output.exists(), "Stage already exists; use it unchanged to resume")
    require(not ("bundle" in plan and "bundles" in plan), "Specify either bundle or bundles, not both")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent, prefix=".pu09-") as tmp, signing(key_path=args.key) as signer:
        stage = Path(tmp) / "stage"
        indexes = stage / "indexes"
        indexes.mkdir(parents=True)
        key_id, sign = signer
        packages, grouped = {}, defaultdict(list)
        for value in plan["packages"]:
            directory = base / value
            product, candidate, archive = read_package(directory, sign, args.lock)
            build_id = candidate["build_id"]
            require(candidate["channel"] == plan["channel"], f"Wrong channel for {build_id}")
            require((product, build_id) not in packages, f"Duplicate build {build_id}")
            destination = stage / "packages" / product / build_id
            copy_package(directory, destination, archive)
            packages[product, build_id] = (candidate, destination / archive.name)
            grouped[product].append(candidate)
        require(packages, "At least one signed package is required")

        product_sequences = plan.get("product_sequences", {})
        index_summary = {}
        for product, candidates in grouped.items():
            seq = product_sequences.get(product, plan["sequence"])
            document = identity(plan | {"sequence": seq}, {"package": product}, key_id)
            previous = plan.get("previous_indexes", {}).get(product)
            if previous:
                old = read_signed(base / previous, INDEX, sign)
                require(old["package"] == product and old["channel"] == plan["channel"]
                        and old["sequence"] < seq,
                        f"Previous index scope or sequence mismatch for {product}")
                # Use the publisher's SemVer floor before signing the next index.
                check_upgrade_floor(old, dict(document, package=product, candidates=candidates))
                fresh = {c["build_id"]: c for c in candidates}
                for item in old["candidates"]:
                    if item["build_id"] in fresh:
                        require(item == fresh[item["build_id"]], "Cannot replace an existing build ID")
                    else:
                        candidates.append(item)
                document["revocations"] = {
                    k: sorted(set(document["revocations"][k]) | set(old["revocations"][k]))
                    for k in ("keys", "artifacts")}
            seen_vt = set()
            for c in candidates:
                vt = (c["version"], json.dumps(c["target"], sort_keys=True))
                require(vt not in seen_vt, f"Duplicate (version, target) in {product} index: {vt}")
                seen_vt.add(vt)
            document["candidates"] = candidates
            raw_idx = write_signed(indexes / f"{product}.json", document, INDEX, sign)
            index_summary[product] = {
                "sequence": seq,
                "sha256": digest(raw_idx),
                "candidates": len(candidates),
            }

        bundle_summaries = []
        if "bundle" in plan:
            bundle_summaries.append(stage_single_bundle(plan, plan["bundle"], stage, base, packages, key_id, sign, multi=False))
        elif "bundles" in plan:
            seen_slugs = set()
            for bundle in plan["bundles"]:
                summary = stage_single_bundle(plan, bundle, stage, base, packages, key_id, sign, multi=True)
                require(summary["slug"] not in seen_slugs, f"Duplicate bundle slug {summary['slug']}")
                seen_slugs.add(summary["slug"])
                bundle_summaries.append(summary)
            release_versions = {b["release_version"] for b in bundle_summaries}
            stage_meta = {
                "schema": 2,
                "channel": plan["channel"],
                "release_version": next(iter(release_versions)) if len(release_versions) == 1 else sorted(release_versions),
                "issued_at": plan["issued_at"],
                "expires_at": plan["expires_at"],
                "key_id": key_id,
                "indexes": index_summary,
                "bundles": bundle_summaries,
            }
            (stage / "release-stage.json").write_bytes(json_bytes(stage_meta))
        stage_entries(stage, sign, args.lock)
        stage.rename(output)


class CTL:
    def __init__(self, base, token, work):
        self.base, self.token, self.work = base.rstrip("/"), token, work
        parsed = urlsplit(base)
        require(parsed.netloc and (parsed.scheme == "https"
                or (parsed.scheme == "http" and parsed.hostname in ("127.0.0.1", "::1", "localhost"))),
                "Use HTTPS for CTL, or loopback HTTP for local tests")

    def request(self, path, fields=None, files=None, allowed=(200,)):
        require(path.startswith("/") and not path.startswith("//"), "Invalid CTL path")
        response = self.work / "response"
        cmd = ["curl", "--silent", "--show-error", "--connect-timeout", "15", "--max-time", "300",
               "-H", "Accept: application/json", "-o", str(response), "-w", "%{http_code}"]
        if fields is None:
            cmd += ["--retry", "2", "--retry-all-errors", "--speed-limit", "1024", "--speed-time", "20"]
        else:
            require(self.token, "Read-only verification cannot upload")
            cmd += ["--header", "@-"]
            for key, value in fields.items():
                cmd += ["--form-string", f"{key}={value}"]
            for key, file in files.items():
                escaped = str(file).replace("\\", "\\\\").replace('"', '\\"')
                cmd += ["--form", f'{key}=@"{escaped}"']
        auth = f"Authorization: Bearer {self.token}\n".encode() if fields is not None else None
        status = int(subprocess.check_output(cmd + [self.base + path], input=auth))
        if status not in allowed:
            detail = ""
            if status in (409, 422) and response.stat().st_size < 65536:
                try:
                    detail = str(json.loads(response.read_bytes()).get("message", ""))[:300]
                except (ValueError, AttributeError):
                    pass
            raise ValueError(f"{path}: CTL returned {status}" + (f" ({detail})" if detail else ""))
        return status, response


def check_upgrade_floor(existing, document):
    """Build metadata cannot make an installed SemVer upgradeable."""
    if "candidates" in existing:
        known = {item["build_id"] for item in existing["candidates"]}
        for item in document["candidates"]:
            if item["build_id"] in known:
                continue  # immutable fields checked separately
            for old in existing["candidates"]:
                if item["target"] == old["target"]:
                    require(not semver_gte(old["version"], item["version"], allow_four=True),
                            f'{document["package"]} {item["target"]}: {item["version"]} must exceed {old["version"]}')
        return
    require((existing["target"], existing["edition"], existing["channel"]) ==
            (document["target"], document["edition"], document["channel"]), "Bundle scope mismatch")
    if existing["release_version"] != document["release_version"]:
        require(not semver_gte(existing["release_version"], document["release_version"]),
                "Bundle release must advance the installed version")
    for name, old in existing["recommended"].items():
        new = document["recommended"].get(name)
        if new and new != old:
            require(not semver_gte(old["version"], new["version"], allow_four=True),
                    f"{name}: cannot replace an installed component at equal or lower precedence")


def check_remote_index(client, endpoint, query, document, local, domain, verify, prior=None):
    status, response = client.request(endpoint + query, allowed=(200, 404))
    if status == 404:
        return False
    raw = response.read_bytes()
    _, response = client.request(endpoint + ".sig" + query)
    verify(domain_payload(domain, raw), response.read_text())
    existing = json.loads(raw)
    require(existing["sequence"] < document["sequence"] or raw == local.read_bytes(),
            f"{endpoint}: stale or conflicting sequence")
    for key in ("keys", "artifacts"):
        require(set(existing["revocations"][key]) <= set(document["revocations"][key]),
                f"{endpoint}: preserve existing revocations")
    check_upgrade_floor(existing, document)
    if domain == INDEX:
        require(existing["package"] == document["package"] and existing["channel"] == document["channel"],
                f"{endpoint}: remote index scope mismatch")
        if prior is not None:
            prior.update({item["build_id"]: item for item in existing["candidates"]})
        candidates = {item["build_id"]: item for item in document["candidates"]}
        for existing_item in existing["candidates"]:
            require(existing_item["build_id"] in candidates, f"{endpoint}: previous candidate missing")
            new_item = candidates[existing_item["build_id"]]
            require(all(existing_item[k] == new_item[k] for k in (*REF, "target")),
                    f"{endpoint}: immutable build identity differs")
    elif document["release_version"] == existing["release_version"]:
        for field in ("recommended", "optional_packages", "installers"):
            require(existing.get(field) == document.get(field), "Bundle version already binds different contents")
    return raw == local.read_bytes()


def check_download(client, endpoint, expected):
    code, response = client.request(endpoint, allowed=(200, 404))
    if code == 404:
        return False
    require(digest_file(response) == digest_file(expected), f"{endpoint}: existing bytes differ")
    return True


def verify_readback(client, endpoint, query, path):
    _, response = client.request(endpoint + query)
    require(response.read_bytes() == path.read_bytes(), f"{endpoint}: readback mismatch")
    _, response = client.request(endpoint + ".sig" + query)
    require(response.read_text().strip() == Path(str(path) + ".sig").read_text().strip(),
            f"{endpoint}: signature readback mismatch")


def check_shell_matrix(lock, packages):
    if not lock or lock.get("desktop", {}).get("delivery") != "online_shell":
        return
    matrix = json.loads(Path(__file__).with_name("platform-matrix.json").read_text())
    expected = {(product, t["os"], t["arch"], t["libc"])
                for t in matrix["targets"] if t["os"] in ("darwin", "windows")
                for product, edition in (("mynet-desktop", "mynet"), ("mynet-tray", "mynet-lite"))
                if edition in t["editions"] and lock[product[6:]].get("delivery") == "online_shell"}
    actual = [(name, c["target"]["os"], c["target"]["arch"], c["target"]["libc"])
              for (name, _), (c, _) in packages.items() if name in ("mynet-desktop", "mynet-tray")]
    require(set(actual) == expected and len(actual) == len(expected),
            f"Invalid online shell matrix: missing {sorted(expected - set(actual))}, got {actual}")


def stage_entries(stage, verify, lock=None):
    all_items = {}
    indexes = []
    for path in sorted((stage / "indexes").glob("*.json")):
        index = read_signed(path, INDEX, verify)
        indexes.append((path, index))
    for directory in sorted((stage / "packages").glob("*/*")):
        product, candidate, archive = read_package(directory, verify, lock)
        require(directory == stage / "packages" / product / candidate["build_id"], "Wrong staging package path")
        require(any(index["package"] == product and candidate in index["candidates"] for _, index in indexes),
                "Staged package is absent from signed indexes")
        all_items[product, candidate["build_id"]] = (candidate, archive)
    require(indexes and all_items, "No staged package indexes")
    check_shell_matrix(lock, all_items)
    # A previously assembled stage can also contain an unpublishable overlay.
    for _, index in indexes:
        product = index["package"]
        prior = [c for c in index["candidates"] if (product, c["build_id"]) not in all_items]
        check_upgrade_floor({"candidates": prior}, index)

    bundle_paths = []
    single_bundle = stage / "bundle-manifest.json"
    if single_bundle.exists():
        bundle_paths.append(single_bundle)
    if (stage / "bundles").is_dir():
        bundle_paths.extend(sorted((stage / "bundles").glob("*/bundle-manifest.json")))

    bundles = []
    installer_entries = []
    seen_installers = set()
    for bpath in bundle_paths:
        bundle = read_signed(bpath, BUNDLE, verify)
        check_bundle_edition(bundle["edition"], bundle["target"])
        if lock is not None:
            expected = (lock["openwrt"]["agent_version"] if bundle["target"]["os"] == "openwrt"
                        else lock["product_version"].removeprefix("v"))
            require(bundle["channel"] == "beta" and bundle["release_version"] == expected,
                    "Bundle release version must match product version")
        updater_ver = bundle["recommended"]["mynet-updater"]["version"]
        for group in ("recommended", "optional_packages"):
            for product, ref in bundle.get(group, {}).items():
                candidate, _ = all_items[product, ref["build_id"]]
                require(ref == {key: candidate[key] for key in REF},
                        f"Bundle {bpath} uses a different build for {product}")
                min_upd = candidate.get("install", {}).get("min_updater_version", "1.0.0")
                require(semver_gte(updater_ver, min_upd),
                        f"Bundle {bpath}: {product} requires min_updater_version>={min_upd}, got mynet-updater={updater_ver}")
        for item in bundle["installers"]:
            require(Path(item["file"]).name == item["file"]
                    and item["url"] == f'/d/v2/{bundle["edition"]}/installers/{item["file"]}'
                    and item["signature_ref"] == item["url"] + ".sig", "Invalid installer path")
            artifact = stage / "installers" / item["file"]
            require(item["sha256"] == digest_file(artifact) and item["size"] == artifact.stat().st_size,
                    "Installer checksum changed after staging")
            verify(file_payload(artifact), Path(str(artifact) + ".sig").read_text())
            key = (bundle["edition"], item["file"])
            if key not in seen_installers:
                seen_installers.add(key)
                installer_entries.append((bundle["edition"], item, artifact))
        bundles.append((bpath, bundle))
    for offline in sorted(stage.glob("*.bundle")):
        sig_file = Path(str(offline) + ".sig")
        require(sig_file.is_file(), f"Missing offline bundle signature: {sig_file.name}")
        verify(file_payload(offline), sig_file.read_text())
    return indexes, all_items, bundles, installer_entries


def check_public_beta(lock, pub, indexes):
    approved_beta_gnb = (
        {'repo': 'mynet_gnb_main', 'version': '1.7.0-beta-rc.2', 'checkout': '79865671550522ca7d29cdda3c60c3098207924a', 'source': 'ad853e98f7b28eeff2dc7707d35869ce17aef383', 'scope': 'public-beta'},
        {'repo': 'mynet_gnb_main', 'version': '1.7.0-beta-rc.3', 'checkout': '657942cda18466daf0eb1a93af47d28cd2bc374a', 'source': '4626e8ae702ceaecd11e17d23dda8180eccdb877', 'scope': 'public-beta'},
        {'repo': 'mynet_gnb_main', 'version': '1.7.0-beta-rc.4', 'checkout': '45b3607510540cc704ef288d38c0e8452133ccc0', 'source': 'c92422874fac6d0087640e836042dbce90ed516d', 'scope': 'public-beta'},
        {'repo': 'mynet_gnb_main', 'version': '1.7.0-beta-rc.5', 'checkout': 'f52186e2110581038d11ade38cc573f45bce9bf0', 'source': '1dd0a257834eb6c027b931f35a4feaf855147553', 'scope': 'public-beta'},
    )
    require(lock and lock.get("gnb_channels", {}).get("beta") in approved_beta_gnb,
            "Public beta requires the approved GNB checkout and source")
    require(pub == base64.b64decode("dIvXqA8X8o5i27n5UVAQ9fox5ma0o0T3K4rzVwOnPis="),
            "Untrusted release public key")
    require(indexes and all(doc.get("channel") == "beta" for _, doc in indexes),
            "Only beta indexes are authorized")


def check_gui_release(packages, pub_path, work):
    scripts = Path(__file__).resolve().parent
    for (product, _), (candidate, archive) in packages.items():
        if product != "mynet-gui":
            continue
        checks = json.loads((scripts / "gui-regressions.json").read_text())
        ids = [entry["id"] for entry in checks]
        require(ids and len(set(ids)) == len(ids), "Invalid GUI regression list")
        digest = candidate["sha256"]
        runner = scripts / "gui-regression.py"
        if runner.exists():
            receipt = work / (digest + ".json")
            env = os.environ.copy()
            env.pop("CTL_TOKEN", None)
            subprocess.run([sys.executable, str(runner), str(archive.parent), "--pub", str(pub_path),
                            "--receipt", str(receipt)], env=env, check=True)
        else:
            # The SSH wrapper creates a fresh publisher directory for each run.
            receipt = scripts / ("gui-tested-" + digest + ".json")
        require(receipt.is_file() and json.loads(receipt.read_text()) == {
            "sha256": digest, "checks": ids, "inventories": ["full", "partial"]
        }, "Missing or mismatched GUI regression results")
        print(f"GUI regressions verified: {digest}", flush=True)


def check_installer_receipts(installers, directory):
    for _, item, path in installers:
        if path.suffix.lower() == ".pkg":
            sha = item["sha256"]
            proof = directory / f"installer-tested-{sha}.sha256"
            require(proof.is_file() and proof.read_text().strip() == sha,
                    f"Missing Developer ID Installer check for {path.name}")


def publish(args):
    token = "" if args.verify_only else os.environ.get("CTL_TOKEN", "")
    require(args.verify_only or token and "\n" not in token and "\r" not in token, "Set CTL_TOKEN in the environment")
    pub = decode_key(args.pub.read_text())
    stage = args.stage.resolve()
    with tempfile.TemporaryDirectory(prefix="mynet-pu09-publish-") as directory, signing(public_key=pub) as (_, verify):
        indexes, packages, bundles, installers = stage_entries(stage, verify, args.lock)
        if urlsplit(args.ctl).hostname not in ("127.0.0.1", "::1", "localhost"):
            check_public_beta(args.lock, pub, indexes)
            if not args.verify_only:
                check_installer_receipts(installers, Path(__file__).resolve().parent)
                check_gui_release(packages, args.pub, Path(directory))
        client = CTL(args.ctl, token, Path(directory))
        index_jobs = []
        for path, doc in indexes:
            product = doc["package"]
            endpoint = f"/d/v2/{product}/manifest.json"
            query = "?" + urlencode({"channel": doc["channel"]})
            prior = {}
            current = check_remote_index(client, endpoint, query, doc, path, INDEX, verify, prior)
            readback = f'/d/v2/{product}/sequences/{doc["sequence"]}/manifest.json'
            if current:
                verify_readback(client, readback, query, path)
                print(f"Current: {product} sequence {doc['sequence']}", flush=True)
            else:
                index_jobs.append((path, doc, query, readback, prior))
        bundle_jobs = []
        for bpath, bundle in bundles:
            edition = bundle["edition"]
            target = {k: v for k, v in bundle["target"].items()
                      if k in ("os", "arch", "libc", "sdk_series", "abi")}
            query = "?" + urlencode({"channel": bundle["channel"], **target})
            endpoint = f"/d/v2/{edition}/bundle-manifest.json"
            if check_remote_index(client, endpoint, query, bundle, bpath, BUNDLE, verify):
                verify_readback(client, f'/d/v2/{edition}/sequences/{bundle["sequence"]}/bundle-manifest.json',
                                query, bpath)
            else:
                bundle_jobs.append((bpath, bundle, edition, query))

        if args.verify_only:
            require(not index_jobs and not bundle_jobs, "Latest online metadata differs from stage")

        missing_packages = []
        for (product, build_id), (candidate, archive) in packages.items():
            signature = Path(str(archive) + ".sig")
            if not check_download(client, candidate["url"], archive):
                missing_packages.append((product, build_id, candidate, archive, signature))
            else:
                require(check_download(client, candidate["signature_ref"], signature), "Missing package signature")

        def check_installer_signature(item, artifact):
            _, response = client.request(item["signature_ref"])
            expected = Path(str(artifact) + ".sig").read_text().strip()
            require(response.read_text().strip() == expected, "Installer signature readback mismatch")

        missing_installers = []
        for edition, item, artifact in installers:
            if not check_download(client, item["url"], artifact):
                missing_installers.append((edition, item, artifact))
            else:
                check_installer_signature(item, artifact)

        if args.verify_only:
            require(not missing_packages and not missing_installers, "Missing online artifacts")
            print(f"OK: verified online {len(indexes)} indexes, {len(packages)} staged packages, "
                  f"{len(bundles)} bundles, {len(installers)} installers")
            return

        for product, build_id, candidate, archive, signature in missing_packages:
            print(f"Uploading {product} {build_id}", flush=True)
            client.request("/api/v2/package-artifacts",
                           dict(package=product, build_id=build_id, sha256=candidate["sha256"],
                                signature=signature.read_text().strip()), {"file": archive}, allowed=(200, 201))
            require(check_download(client, candidate["url"], archive)
                    and check_download(client, candidate["signature_ref"], signature), "Package readback failed")

        for edition, item, artifact in missing_installers:
            client.request("/api/v2/bundle-installers",
                           dict(edition=edition, sha256=item["sha256"],
                                signature=Path(str(artifact) + ".sig").read_text().strip()),
                           {"file": artifact}, allowed=(200, 201))
            require(check_download(client, item["url"], artifact), "Installer readback failed")
            check_installer_signature(item, artifact)

        # Offer the updater before components that may depend on its new capabilities.
        index_jobs.sort(key=lambda job: job[1]["package"] != "mynet-updater")
        for path, doc, index_query, readback, prior in index_jobs:
            for candidate in doc["candidates"]:
                if (doc["package"], candidate["build_id"]) not in packages:
                    require(candidate["url"] == f'/d/{doc["package"]}/builds/{candidate["build_id"]}/{Path(candidate["url"]).name}',
                            "Unexpected archived candidate path")
                    # Only reuse identical entries from the verified live index for this scope.
                    if prior.get(candidate["build_id"]) == candidate:
                        continue
                    _, response = client.request(candidate["url"])
                    require(digest_file(response) == candidate["sha256"], "Previous package checksum mismatch")
            client.request("/api/v2/package-indexes",
                           dict(package=doc["package"], channel=doc["channel"],
                                signature=Path(str(path) + ".sig").read_text().strip()),
                           {"index": path}, allowed=(200, 201))
            verify_readback(client, readback, index_query, path)
            verify_readback(client, f'/d/v2/{doc["package"]}/manifest.json', index_query, path)

        for bpath, bundle, edition, query in bundle_jobs:
            client.request("/api/v2/bundle-manifests",
                           dict(edition=edition, channel=bundle["channel"], release_version=bundle["release_version"],
                                signature=Path(str(bpath) + ".sig").read_text().strip()),
                           {"manifest": bpath}, allowed=(200, 201))
            verify_readback(client, f'/d/v2/{edition}/sequences/{bundle["sequence"]}/bundle-manifest.json',
                            query, bpath)
            verify_readback(client, f'/d/v2/{edition}/bundle-manifest.json', query, bpath)


def check_payload(args):
    """Check exactly the flat archive set consumed by native-apply."""
    seen = set()
    with signing(public_key=decode_key(args.pub.read_text())) as (_, verify):
        for archive in args.directory.iterdir():
            if archive.suffix not in (".zip", ".tgz"):
                continue
            require(archive.is_file() and not archive.is_symlink(), "Expected a regular package")
            verify(file_payload(archive), Path(str(archive) + ".sig").read_text())
            if archive.suffix == ".zip":
                with zipfile.ZipFile(archive) as z:
                    raw, sig = z.read("MANIFEST.json"), z.read("MANIFEST.json.sig")
            else:
                with tarfile.open(archive) as t:
                    raw = t.extractfile("MANIFEST.json").read()
                    sig = t.extractfile("MANIFEST.json.sig").read()
            verify(domain_payload(MANIFEST, raw), sig.decode())
            doc = json.loads(raw)
            name, target = doc["package"], doc["target"]
            require(name in PACKAGE_IDS and name not in seen, f"Unexpected or duplicate package {name}")
            require(target.get("platform_independent") is True or
                    (target.get("os"), target.get("arch")) == (args.os, args.arch),
                    f"Wrong target for {name}")
            if args.lock is not None:
                check_locked_package(doc, args.lock)
            seen.add(name)
    required = {"mynet-agent", "gnb", "mynet-updater"}
    if args.lock is not None and args.os in ("darwin", "windows"):
        required.update({"utc-client", "mynet-gui"})
    missing = required - seen
    require(not missing, f"Missing signed packages: {sorted(missing)}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    builder = commands.add_parser("build")
    builder.add_argument("--spec", type=Path, required=True)
    builder.add_argument("--out", type=Path, required=True)
    builder.add_argument("--key", type=Path, required=True)
    publisher = commands.add_parser("publish")
    publisher.add_argument("--verify-only", action="store_true", help="Check published stage without credentials or writes")
    publisher.add_argument("--stage", type=Path, required=True)
    publisher.add_argument("--ctl", required=True)
    publisher.add_argument("--pub", type=Path, required=True)
    check = commands.add_parser("check-payload")
    check.add_argument("--directory", type=Path, required=True)
    check.add_argument("--pub", type=Path, required=True)
    check.add_argument("--os", required=True)
    check.add_argument("--arch", required=True)
    vstage = commands.add_parser("verify-stage")
    vstage.add_argument("--stage", type=Path, required=True)
    vstage.add_argument("--pub", type=Path, required=True)
    for command in (builder, publisher, check, vstage):
        command.add_argument("--lock", type=Path, help="Check new Beta package versions and source revisions")
    args = parser.parse_args()
    def verify_stage_cmd(a):
        pub = decode_key(a.pub.read_text())
        with signing(public_key=pub) as (_, verify):
            indexes, pkgs, bundles, installers = stage_entries(a.stage.resolve(), verify, a.lock)
            print(f"OK: verified {len(indexes)} indexes, {len(pkgs)} packages, {len(bundles)} bundles, {len(installers)} installers")
    try:
        if args.lock is not None:
            args.lock = json.loads(args.lock.read_bytes())
            require(isinstance(args.lock, dict) and args.lock.get("schema") == 2, "Invalid release lock")
        {"build": build, "publish": publish, "check-payload": check_payload, "verify-stage": verify_stage_cmd}[args.command](args)
    except (OSError, ValueError, KeyError, tarfile.TarError, zipfile.BadZipFile, subprocess.SubprocessError) as exc:
        parser.exit(1, f"Release failed: {exc}\n")


if __name__ == "__main__":
    main()
