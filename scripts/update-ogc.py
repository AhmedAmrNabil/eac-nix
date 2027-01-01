"""Refresh the OGC / Universal Blue vendor pins from ghcr.io."""

import hashlib
import json
import re
import subprocess
import tarfile
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OGC_SOURCES = ROOT / "packages/ogc-sources.json"
OGC_FEATURES = ROOT / "packages/ogc-kernel-features.txt"
CACHYOS_SOURCES = ROOT / "packages/sources.json"

GHCR = "https://ghcr.io/v2/ublue-os"
OCI_ACCEPT = ", ".join([
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
])
REQUIRED_CONFIG = {
    "BPF_LSM=y",
    "SECURITY_LOCKDOWN_LSM=y",
    "IOMMU_SUPPORT=y",
    "MODULE_SIG=y",
    "MODULE_SIG_ALL=y",
    "INTEGRITY_MACHINE_KEYRING=y",
}


def run(*args, capture=False, cwd=None, stdin_data=None):
    return subprocess.run(
        args,
        check=True,
        cwd=cwd,
        input=stdin_data,
        stdout=subprocess.PIPE if capture else None,
    ).stdout


def download(url, dest, headers=()):
    cmd = [
        "curl", "-q", "--fail", "--silent", "--show-error", "--location",
        "--retry", "3", "--max-time", "600", "--proto", "=https",
    ]
    for header in headers:
        cmd.extend(["-H", header])
    cmd.extend(["--output", str(dest), "--write-out", "%{http_code}", url])
    status = run(*cmd, capture=True)
    if status != b"200":
        raise ValueError(f"Unexpected HTTP response for {url}: {status.decode()}")
    return dest


def ghcr_json(path, accept=None):
    headers = ["Authorization: Bearer QQ=="]
    if accept:
        headers.append(f"Accept: {accept}")
    with tempfile.NamedTemporaryFile() as tmp:
        download(f"{GHCR}/{path}", Path(tmp.name), headers=headers)
        return json.loads(Path(tmp.name).read_bytes())


def digest(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def resolve_amd64_manifest(repo, ref):
    manifest = ghcr_json(f"{repo}/manifests/{ref}", accept=OCI_ACCEPT)
    if "manifests" in manifest:
        candidates = [
            entry for entry in manifest["manifests"]
            if entry.get("platform", {}).get("architecture") == "amd64"
            and entry.get("platform", {}).get("os", "linux") == "linux"
        ]
        if not candidates:
            raise ValueError(f"No linux/amd64 manifest in {repo}:{ref}")
        manifest = ghcr_json(f"{repo}/manifests/{candidates[0]['digest']}", accept=OCI_ACCEPT)
    return manifest


def single_layer_digest(repo, tag):
    manifest = resolve_amd64_manifest(repo, tag)
    layers = manifest.get("layers", [])
    if len(layers) != 1:
        raise ValueError(f"Expected 1 layer in {repo}:{tag}, found {len(layers)}")
    raw = layers[0]["digest"]
    if not re.fullmatch(r"sha256:[a-f0-9]{64}", raw):
        raise ValueError(f"Unexpected layer digest in {repo}:{tag}: {raw}")
    return raw.removeprefix("sha256:")


def release_key(release):
    match = re.fullmatch(r"([0-9]+(?:\.[0-9]+)+)-ogc([0-9]+(?:\.[0-9]+)*)\.fc([0-9]+)\.x86_64", release)
    if not match:
        raise ValueError(f"Unsupported OGC kernel release: {release}")
    kver, ogc_rel, fc = match.groups()
    return (
        int(fc),
        tuple(int(x) for x in kver.split(".")),
        tuple(int(x) for x in ogc_rel.split(".")),
    )


def pick_one(names, pattern, label):
    matches = sorted(name for name in names if re.fullmatch(pattern, name))
    if len(matches) != 1:
        raise ValueError(f"Expected one {label}, found {matches}")
    return matches[0]


def fetch_layer(repo, layer_digest, work):
    dest = work / f"{repo}-{layer_digest}.tar.gz"
    download(
        f"{GHCR}/{repo}/blobs/sha256:{layer_digest}",
        dest,
        headers=("Authorization: Bearer QQ==",),
    )
    actual = digest(dest)
    if actual != layer_digest:
        raise ValueError(f"Layer SHA-256 mismatch for {repo}: expected {layer_digest}, got {actual}")
    run("nix-store", "--add-fixed", "sha256", str(dest))
    return dest


def extract_rpm(rpm_path, dest_dir, *patterns):
    dest_dir.mkdir(parents=True, exist_ok=True)
    cpio_data = run("rpm2cpio", str(rpm_path), capture=True)
    cmd = ["cpio", "-idm", "--quiet", *patterns]
    run(*cmd, cwd=dest_dir, stdin_data=cpio_data)


def nvidia_installer_hash(version, work):
    if CACHYOS_SOURCES.exists():
        cachyos = json.loads(CACHYOS_SOURCES.read_bytes())
        if cachyos.get("driverVersion") == version and cachyos.get("driverHash"):
            return cachyos["driverHash"]
    url = f"https://us.download.nvidia.com/XFree86/Linux-x86_64/{version}/NVIDIA-Linux-x86_64-{version}.run"
    installer = download(url, work / f"NVIDIA-Linux-x86_64-{version}.run")
    return digest(installer)


def nvidia_open_modules_hash(version, work):
    if CACHYOS_SOURCES.exists():
        cachyos = json.loads(CACHYOS_SOURCES.read_bytes())
        if cachyos.get("driverVersion") == version and cachyos.get("driverOpenHash"):
            return cachyos["driverOpenHash"]
    url = f"https://codeload.github.com/NVIDIA/open-gpu-kernel-modules/tar.gz/refs/tags/{version}"
    tarball = download(url, work / f"open-gpu-kernel-modules-{version}.tar.gz")
    unpacked = work / f"open-gpu-kernel-modules-{version}"
    unpacked.mkdir()
    run("bsdtar", "-xf", str(tarball), "-C", str(unpacked), "--strip-components=1")
    sri = run("nix-hash", "--type", "sha256", "--sri", str(unpacked), capture=True).decode().strip()
    if not re.fullmatch(r"sha256-[A-Za-z0-9+/]{43}=", sri):
        raise ValueError(f"Unexpected SRI hash for NVIDIA open kernel modules {version}: {sri}")
    return sri


def update(work):
    current = json.loads(OGC_SOURCES.read_bytes())

    bazzite_manifest = resolve_amd64_manifest("bazzite", "stable")
    bazzite_config = ghcr_json(f"bazzite/blobs/{bazzite_manifest['config']['digest']}")
    labels = bazzite_config.get("config", {}).get("Labels", {})
    release = labels.get("ostree.linux", "")
    bazzite_version = labels.get("org.opencontainers.image.version", "")
    if not release:
        raise ValueError("Missing ostree.linux label on bazzite:stable")

    new_key = release_key(release)
    old_key = release_key(current["release"])
    if release != current["release"] and new_key <= old_key:
        raise ValueError(f"Refusing downgrade of OGC kernel from {current['release']} to {release}")

    fedora_release = str(new_key[0])
    tag = f"ogc-{fedora_release}-{release}"
    akmods_digest = single_layer_digest("akmods", tag)
    nvidia_digest = single_layer_digest("akmods-nvidia-open", tag)

    if (
        release == current["release"]
        and akmods_digest == current["akmods"]["digest"]
        and nvidia_digest == current["nvidiaAkmods"]["digest"]
        and current.get("driverOpenHash")
    ):
        print("OGC EAC pins are current.")
        return

    akmods_tar = fetch_layer("akmods", akmods_digest, work)
    nvidia_tar = fetch_layer("akmods-nvidia-open", nvidia_digest, work)

    with tarfile.open(akmods_tar, "r:gz") as tf:
        akmods_members = [m.name.lstrip("./") for m in tf.getmembers()]
        esc = re.escape(release)
        addons_rel = pick_one(akmods_members, r"rpms/ublue-os/ublue-os-akmods-addons-[^/]+\.rpm", "ublue-os-akmods-addons RPM")
        kernel_core_rel = pick_one(akmods_members, rf"kernel-rpms/kernel-core-{esc}\.rpm", "kernel-core RPM")
        pick_one(akmods_members, rf"kernel-rpms/kernel-modules-{esc}\.rpm", "kernel-modules RPM")
        xone_kmod_rel = pick_one(akmods_members, rf"rpms/kmods/kmod-xone-{esc}-[^/]+\.rpm", "kmod-xone RPM")
        xone_common_rel = pick_one(akmods_members, r"rpms/common/xone-kmod-common-[^/]+\.rpm", "xone-kmod-common RPM")
        xpadneo_kmod_rel = pick_one(akmods_members, rf"rpms/kmods/kmod-xpadneo-{esc}-[^/]+\.rpm", "kmod-xpadneo RPM")
        xpadneo_common_rel = pick_one(akmods_members, r"rpms/common/xpadneo-kmod-common-[^/]+\.rpm", "xpadneo-kmod-common RPM")
        v4l2_kmod_rel = pick_one(akmods_members, rf"rpms/kmods/kmod-v4l2loopback-{esc}-[^/]+\.rpm", "kmod-v4l2loopback RPM")

        extract_dir = work / "akmods"
        extract_dir.mkdir()
        for rel in (addons_rel, kernel_core_rel):
            member = next(m for m in tf.getmembers() if m.name.lstrip("./") == rel)
            tf.extract(member, extract_dir)

    addons_dir = work / "addons"
    extract_rpm(extract_dir / addons_rel, addons_dir, "./etc/pki/akmods/certs/akmods-ublue.der")
    der_cert = addons_dir / "etc/pki/akmods/certs/akmods-ublue.der"
    pem_cert = work / "akmods-ublue.crt"
    run("openssl", "x509", "-inform", "DER", "-in", str(der_cert), "-out", str(pem_cert))
    fp_line = run(
        "openssl", "x509", "-in", str(pem_cert), "-noout", "-fingerprint", "-sha256",
        capture=True,
    ).decode().strip()
    fingerprint = fp_line.split("=", 1)[1]
    if fingerprint != current["ublueCaFingerprint"]:
        raise ValueError(
            f"Universal Blue signing certificate fingerprint changed: {fingerprint} "
            f"(expected {current['ublueCaFingerprint']})"
        )

    kcore_dir = work / "kcore"
    extract_rpm(
        extract_dir / kernel_core_rel,
        kcore_dir,
        f"./lib/modules/{release}/vmlinuz",
        f"./lib/modules/{release}/config",
    )
    run("sbverify", "--cert", str(pem_cert), str(kcore_dir / f"lib/modules/{release}/vmlinuz"))
    config_text = (kcore_dir / f"lib/modules/{release}/config").read_text(encoding="utf-8")
    feature_lines = [line[7:] for line in config_text.splitlines() if line.startswith("CONFIG_")]
    if not REQUIRED_CONFIG.issubset(feature_lines):
        missing = sorted(REQUIRED_CONFIG - set(feature_lines))
        raise ValueError(f"OGC kernel is missing required EAC security features: {missing}")

    with tarfile.open(nvidia_tar, "r:gz") as tf:
        nvidia_members = [m.name.lstrip("./") for m in tf.getmembers()]
        nvidia_kmod_rel = pick_one(
            nvidia_members,
            rf"rpms/kmods/kmod-nvidia-{re.escape(release)}-[^/]+\.rpm",
            "kmod-nvidia RPM",
        )
        nv_extract = work / "nvidia-rpm"
        nv_extract.mkdir()
        member = next(m for m in tf.getmembers() if m.name.lstrip("./") == nvidia_kmod_rel)
        tf.extract(member, nv_extract)

    nv_dir = work / "nvidia"
    extract_rpm(nv_extract / nvidia_kmod_rel, nv_dir)
    nv_ko = nv_dir / f"lib/modules/{release}/extra/nvidia/nvidia.ko.xz"
    driver_version = run("modinfo", "-F", "version", str(nv_ko), capture=True).decode().strip()
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+)+", driver_version):
        raise ValueError(f"Unexpected NVIDIA driver version: {driver_version}")

    result = {
        **current,
        "fedoraRelease": fedora_release,
        "bazziteVersion": bazzite_version or current["bazziteVersion"],
        "release": release,
        "akmods": {
            "digest": akmods_digest,
            "xoneKmod": Path(xone_kmod_rel).name,
            "xoneCommon": Path(xone_common_rel).name,
            "xpadneoKmod": Path(xpadneo_kmod_rel).name,
            "xpadneoCommon": Path(xpadneo_common_rel).name,
            "v4l2loopbackKmod": Path(v4l2_kmod_rel).name,
            "addons": Path(addons_rel).name,
        },
        "nvidiaAkmods": {
            "digest": nvidia_digest,
            "kmod": Path(nvidia_kmod_rel).name,
        },
    }

    if driver_version != current["driverVersion"] or not current.get("driverOpenHash"):
        result["driverVersion"] = driver_version
        result["driverHash"] = nvidia_installer_hash(driver_version, work)
        result["driverOpenHash"] = nvidia_open_modules_hash(driver_version, work)

    OGC_FEATURES.write_text("".join(f"{line}\n" for line in feature_lines), encoding="utf-8")
    OGC_SOURCES.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    print(f"Updated OGC pins to {release} (NVIDIA {result['driverVersion']}).")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="ogc-eac-") as work:
        update(Path(work))
