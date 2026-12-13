#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
LOCK_FILE="${LOCK_FILE:-${SCRIPT_DIR}/vm-assets.lock}"
OUT_DIR="${OUT_DIR:-${REPO_ROOT}/build/vm-assets}"
CACHE_DIR="${CACHE_DIR:-${OUT_DIR}/cache}"
INITRAMFS_COMPRESS="${INITRAMFS_COMPRESS:-gzip}"
ACESTREAM_EXTRA_FLAGS="${ACESTREAM_EXTRA_FLAGS:-}"
USE_PIP="${USE_PIP:-0}"

mkdir -p "${OUT_DIR}" "${CACHE_DIR}/alpine" "${CACHE_DIR}/wheels"

echo "[build-vm-assets] Lockfile: ${LOCK_FILE}"
echo "[build-vm-assets] Output:   ${OUT_DIR}"
echo "[build-vm-assets] Cache:    ${CACHE_DIR}"

exec python3 - "${LOCK_FILE}" "${OUT_DIR}" "${CACHE_DIR}" "${INITRAMFS_COMPRESS}" "${ACESTREAM_EXTRA_FLAGS}" "${USE_PIP}" <<'PYEOF'
import base64
import datetime
import gzip
import hashlib
import io
import json
import os
import posixpath
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import zipfile
import zlib
from typing import Dict, List, Optional, Set, Tuple

LOCK_FILE = sys.argv[1]
OUT_DIR = sys.argv[2]
CACHE_DIR = sys.argv[3]
INITRAMFS_COMPRESS = sys.argv[4]
ACESTREAM_EXTRA_FLAGS = sys.argv[5].strip()
USE_PIP = sys.argv[6] == "1"


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def curl_download(url: str, dest: str) -> None:
    tmp = dest + ".tmp"
    cmd = ["curl", "-fsSL", "--retry", "3", "--retry-delay", "2", "-o", tmp, url]
    subprocess.run(cmd, check=True)
    os.replace(tmp, dest)


def ensure_static_artifact(name: str, url: str, dest: str, expected_sha256: str) -> Tuple[str, str]:
    if os.path.exists(dest):
        actual = sha256_file(dest)
        if actual == expected_sha256:
            return dest, actual
        print(f"[build-vm-assets] Cached {name} checksum mismatch ({actual[:12]} != {expected_sha256[:12]}), re-downloading...", flush=True)
        os.remove(dest)
    print(f"[build-vm-assets] Downloading {name}...", flush=True)
    curl_download(url, dest)
    actual = sha256_file(dest)
    if actual != expected_sha256:
        os.remove(dest)
        raise RuntimeError(
            f"SHA-256 verification FAILED for {name}: expected {expected_sha256}, got {actual}"
        )
    return dest, actual


def parse_apkindex(apkindex_path: str) -> Dict[str, Dict[str, str]]:
    with tarfile.open(apkindex_path, "r:gz") as tf:
        raw = tf.extractfile("APKINDEX").read().decode("utf-8")
    pkgs: Dict[str, Dict[str, str]] = {}
    for block in raw.strip().split("\n\n"):
        rec: Dict[str, str] = {}
        for line in block.splitlines():
            if ":" in line:
                k, v = line.split(":", 1)
                rec[k] = v
        if "P" in rec:
            pkgs[rec["P"]] = rec
    return pkgs


def verify_apk_against_index(apk_path: str, index_rec: Dict[str, str]) -> None:
    raw = open(apk_path, "rb").read()
    expected_size = int(index_rec["S"])
    if len(raw) != expected_size:
        raise RuntimeError(
            f"Alpine APK size mismatch for {apk_path}: expected {expected_size}, got {len(raw)}"
        )
    # Split concatenated gzip streams: [SIGN], control(.PKGINFO), data
    streams: List[bytes] = []
    pos = 0
    while pos < len(raw):
        dec = zlib.decompressobj(16 + zlib.MAX_WBITS)
        dec.decompress(raw[pos:])
        dec.flush()
        consumed = len(raw) - pos - len(dec.unused_data)
        if consumed <= 0:
            break
        streams.append(raw[pos : pos + consumed])
        pos += consumed
    if len(streams) < 2:
        raise RuntimeError(f"Unexpected APK gzip stream count ({len(streams)}) in {apk_path}")

    # Find control stream matching APKINDEX C: checksum
    expected_c = index_rec["C"]
    control_idx = None
    for idx, s in enumerate(streams):
        if expected_c.startswith("Q1"):
            digest = "Q1" + base64.b64encode(hashlib.sha1(s).digest()).decode("ascii")
        elif expected_c.startswith("Q2"):
            digest = "Q2" + base64.b64encode(hashlib.sha256(s).digest()).decode("ascii")
        else:
            raise RuntimeError(f"Unsupported APKINDEX checksum prefix: {expected_c}")
        if digest == expected_c:
            control_idx = idx
            break
    if control_idx is None:
        raise RuntimeError(f"Alpine APKINDEX control checksum mismatch for {apk_path} (expected {expected_c})")

    # Verify datahash inside .PKGINFO against data stream if present
    ctrl_tar = zlib.decompressobj(16 + zlib.MAX_WBITS).decompress(streams[control_idx])
    datahash = None
    with tarfile.open(fileobj=io.BytesIO(ctrl_tar), mode="r:") as tf:
        for m in tf.getmembers():
            if m.name == ".PKGINFO":
                txt = tf.extractfile(m).read().decode("utf-8", errors="replace")
                for line in txt.splitlines():
                    if line.startswith("datahash = "):
                        datahash = line.split("=", 1)[1].strip()
    if datahash and control_idx + 1 < len(streams):
        actual_datahash = sha256_bytes(streams[control_idx + 1])
        if actual_datahash != datahash:
            raise RuntimeError(
                f"Alpine APK datahash mismatch for {apk_path}: expected {datahash}, got {actual_datahash}"
            )


def resolve_alpine_packages(alpine_cfg: Dict) -> Tuple[Dict[str, str], Dict[str, Dict[str, str]]]:
    mirror = alpine_cfg["mirror"].rstrip("/")
    alpine_cache = os.path.join(CACHE_DIR, "alpine")
    apkindex_path = os.path.join(CACHE_DIR, "APKINDEX.tar.gz")
    apkindex: Optional[Dict[str, Dict[str, str]]] = None

    resolved_paths: Dict[str, str] = {}
    resolved_meta: Dict[str, Dict[str, str]] = {}

    for pkg_name, pinned in alpine_cfg["packages"].items():
        pinned_ver = pinned["version"]
        pinned_file = pinned["filename"]
        pinned_sha = pinned["sha256"]
        cached_pinned = os.path.join(alpine_cache, pinned_file)

        # 1. Fast path: already cached with exact pinned sha256
        if os.path.exists(cached_pinned) and sha256_file(cached_pinned) == pinned_sha:
            resolved_paths[pkg_name] = cached_pinned
            resolved_meta[pkg_name] = {
                "version": pinned_ver,
                "filename": pinned_file,
                "sha256": pinned_sha,
                "source": "pinned-cache",
            }
            continue

        # 2. Fetch APKINDEX once if needed
        if apkindex is None:
            print(f"[build-vm-assets] Fetching Alpine APKINDEX ({mirror}/APKINDEX.tar.gz)...", flush=True)
            curl_download(f"{mirror}/APKINDEX.tar.gz", apkindex_path)
            apkindex = parse_apkindex(apkindex_path)

        if pkg_name not in apkindex:
            raise RuntimeError(f"Alpine package '{pkg_name}' not found in APKINDEX")
        rec = apkindex[pkg_name]
        idx_ver = rec["V"]
        idx_file = f"{pkg_name}-{idx_ver}.apk"
        dest_path = os.path.join(alpine_cache, idx_file)

        if idx_ver == pinned_ver:
            dest, actual_sha = ensure_static_artifact(
                f"alpine/{idx_file}", f"{mirror}/{idx_file}", dest_path, pinned_sha
            )
            verify_apk_against_index(dest, rec)
            resolved_paths[pkg_name] = dest
            resolved_meta[pkg_name] = {
                "version": idx_ver,
                "filename": idx_file,
                "sha256": actual_sha,
                "source": "pinned",
            }
        else:
            # Alpine CDN removes superseded patch versions in a branch; verify APKINDEX C: + size + datahash
            print(
                f"[build-vm-assets] NOTE: Alpine bumped {pkg_name} {pinned_ver} -> {idx_ver}; "
                "verifying APKINDEX control+datahash integrity...",
                flush=True,
            )
            if not os.path.exists(dest_path):
                curl_download(f"{mirror}/{idx_file}", dest_path)
            verify_apk_against_index(dest_path, rec)
            actual_sha = sha256_file(dest_path)
            resolved_paths[pkg_name] = dest_path
            resolved_meta[pkg_name] = {
                "version": idx_ver,
                "filename": idx_file,
                "sha256": actual_sha,
                "pinned_version": pinned_ver,
                "source": "apkindex-bumped-verified",
            }

    return resolved_paths, resolved_meta


def resolve_wheels(wheels_cfg: List[Dict]) -> Tuple[List[str], List[Dict[str, str]]]:
    wheels_dir = os.path.join(CACHE_DIR, "wheels")
    paths: List[str] = []
    meta: List[Dict[str, str]] = []

    if USE_PIP:
        missing = [
            w for w in wheels_cfg
            if not (os.path.exists(os.path.join(wheels_dir, w["filename"]))
                    and sha256_file(os.path.join(wheels_dir, w["filename"])) == w["sha256"])
        ]
        if missing:
            with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False) as rf:
                for w in missing:
                    rf.write(f"{w['name']}=={w['version']} --hash=sha256:{w['sha256']}\n")
                req_path = rf.name
            try:
                cmd = [
                    sys.executable, "-m", "pip", "download",
                    "--dest", wheels_dir,
                    "--only-binary=:all:",
                    "--no-deps",
                    "--require-hashes",
                    "--platform", "manylinux2014_x86_64",
                    "--platform", "manylinux_2_28_x86_64",
                    "--platform", "manylinux_2_17_x86_64",
                    "--python-version", "3.10",
                    "--implementation", "cp",
                    "--abi", "cp310",
                    "--abi", "abi3",
                    "--abi", "none",
                    "-r", req_path,
                ]
                subprocess.run(cmd, check=True)
            finally:
                os.unlink(req_path)

    for w in wheels_cfg:
        dest = os.path.join(wheels_dir, w["filename"])
        dest, actual_sha = ensure_static_artifact(
            f"wheel/{w['filename']}", w["url"], dest, w["sha256"]
        )
        paths.append(dest)
        meta.append({
            "name": w["name"],
            "version": w["version"],
            "filename": w["filename"],
            "sha256": actual_sha,
        })
    return paths, meta


def strip_dot_slash(path: str) -> str:
    """Strip exact leading './' (and repeated './') without eating leading '.' from dotfiles (P2-10)."""
    while path.startswith("./"):
        path = path[2:]
    return path


class NewcCpioWriter:
    """Streams entries directly into Linux initramfs newc cpio (uid=gid=0, zero APFS extraction)."""

    def __init__(self, fileobj) -> None:
        self._out = fileobj
        self._ino = 1
        self._seen: Set[str] = set()
        self._dirs: Set[str] = set()
        self.file_count = 0
        self.symlink_count = 0
        self.uncompressed_payload_bytes = 0

    @staticmethod
    def _norm(path: str) -> str:
        p = posixpath.normpath("/" + strip_dot_slash(path)).lstrip("/")
        if p in ("", ".") or p.startswith(".."):
            raise ValueError(f"Invalid cpio path: {path!r} -> {p!r}")
        return p

    def _write_entry(self, name: str, mode: int, data: bytes, nlink: int = 1) -> None:
        name_bytes = name.encode("utf-8") + b"\x00"
        namesize = len(name_bytes)
        filesize = len(data)
        header = (
            f"070701"
            f"{self._ino:08x}"
            f"{mode:08x}"
            f"{0:08x}"
            f"{0:08x}"
            f"{nlink:08x}"
            f"{0:08x}"
            f"{filesize:08x}"
            f"{0:08x}"
            f"{0:08x}"
            f"{0:08x}"
            f"{0:08x}"
            f"{namesize:08x}"
            f"{0:08x}"
        ).encode("ascii")
        assert len(header) == 110
        self._ino += 1
        self._out.write(header)
        self._out.write(name_bytes)
        pad1 = (4 - ((110 + namesize) % 4)) % 4
        if pad1:
            self._out.write(b"\x00" * pad1)
        if filesize:
            self._out.write(data)
            pad2 = (4 - (filesize % 4)) % 4
            if pad2:
                self._out.write(b"\x00" * pad2)

    def ensure_dir(self, path: str, mode: int = 0o755) -> None:
        p = self._norm(path)
        parts = p.split("/")
        cur = ""
        for part in parts:
            cur = f"{cur}/{part}" if cur else part
            if cur not in self._seen:
                self._seen.add(cur)
                self._dirs.add(cur)
                self._write_entry(cur, stat.S_IFDIR | (mode & 0o7777), b"", nlink=2)

    def add_file(self, path: str, data: bytes, mode: int = 0o644, replace_skip: bool = True) -> bool:
        p = self._norm(path)
        if p in self._seen:
            if replace_skip:
                return False
            raise ValueError(f"Duplicate cpio path: {p}")
        parent = posixpath.dirname(p)
        if parent:
            self.ensure_dir(parent)
        self._seen.add(p)
        self._write_entry(p, stat.S_IFREG | (mode & 0o7777), data, nlink=1)
        self.file_count += 1
        self.uncompressed_payload_bytes += len(data)
        return True

    def add_symlink(self, path: str, target: str, replace_skip: bool = True) -> bool:
        p = self._norm(path)
        if p in self._seen:
            if replace_skip:
                return False
            raise ValueError(f"Duplicate cpio path: {p}")
        parent = posixpath.dirname(p)
        if parent:
            self.ensure_dir(parent)
        self._seen.add(p)
        self._write_entry(p, stat.S_IFLNK | 0o777, target.encode("utf-8"), nlink=1)
        self.symlink_count += 1
        return True

    def finish(self) -> None:
        trailer = b"TRAILER!!!\x00"
        header = (
            f"070701"
            f"{0:08x}{0:08x}{0:08x}{0:08x}"
            f"{1:08x}{0:08x}{0:08x}"
            f"{0:08x}{0:08x}{0:08x}{0:08x}"
            f"{len(trailer):08x}{0:08x}"
        ).encode("ascii")
        self._out.write(header)
        self._out.write(trailer)
        pad = (4 - ((110 + len(trailer)) % 4)) % 4
        if pad:
            self._out.write(b"\x00" * pad)


def extract_kernel_and_modules(linux_virt_apk: str, image_out_path: str) -> Tuple[str, List[Tuple[str, bytes]], Dict]:
    vmlinuz: Optional[bytes] = None
    kconfig: Optional[str] = None
    kconfig_name = ""
    mod_dep_text: Optional[str] = None
    mod_prefix = ""
    raw_modules: Dict[str, bytes] = {}

    with tarfile.open(linux_virt_apk, "r:gz") as tf:
        for m in tf.getmembers():
            n = strip_dot_slash(m.name)
            if n == "boot/vmlinuz-virt":
                vmlinuz = tf.extractfile(m).read()
            elif n.startswith("boot/config-"):
                kconfig_name = n
                kconfig = tf.extractfile(m).read().decode("utf-8")
            elif n.endswith("/modules.dep") and n.startswith("lib/modules/"):
                mod_dep_text = tf.extractfile(m).read().decode("utf-8")
                mod_prefix = posixpath.dirname(n)  # lib/modules/<kver>
            elif n.startswith("lib/modules/") and (n.endswith(".ko.gz") or n.endswith(".ko")):
                raw_modules[n] = tf.extractfile(m).read()

    if vmlinuz is None:
        raise RuntimeError("boot/vmlinuz-virt not found in linux-virt apk")
    if kconfig is None:
        raise RuntimeError("boot/config-* not found in linux-virt apk")
    if mod_dep_text is None:
        raise RuntimeError("lib/modules/*/modules.dep not found in linux-virt apk")

    # Assert 4K pages (required by Rosetta Linux)
    if "CONFIG_ARM64_4K_PAGES=y" not in kconfig.splitlines():
        raise RuntimeError(f"Kernel config {kconfig_name} does NOT have CONFIG_ARM64_4K_PAGES=y!")

    # EFI zboot extraction (E2)
    if vmlinuz[4:8] != b"zimg":
        raise RuntimeError(f"Expected EFI zboot 'zimg' header in vmlinuz-virt, got {vmlinuz[4:8]!r}")
    payload_off, payload_size = struct.unpack_from("<II", vmlinuz, 8)
    comp_type = vmlinuz[0x18:0x1C]
    if comp_type != b"gzip":
        raise RuntimeError(f"Expected gzip zboot compression, got {comp_type!r}")
    image_bytes = zlib.decompressobj(16 + zlib.MAX_WBITS).decompress(
        vmlinuz[payload_off : payload_off + payload_size]
    )
    if image_bytes[0x38:0x3C] != b"ARMd":
        raise RuntimeError(f"Decompressed kernel missing ARM64 'ARMd' magic: {image_bytes[0x38:0x3C]!r}")

    with open(image_out_path, "wb") as f:
        f.write(image_bytes)

    # Parse modules.dep and transitively resolve required drivers in exact load order
    deps: Dict[str, List[str]] = {}
    by_name: Dict[str, str] = {}
    for line in mod_dep_text.splitlines():
        if ":" not in line:
            continue
        k, v = line.split(":", 1)
        k = k.strip()
        vs = v.strip().split() if v.strip() else []
        deps[k] = vs
        base = posixpath.basename(k)
        if base.endswith(".ko.gz"):
            base = base[:-6]
        elif base.endswith(".ko"):
            base = base[:-3]
        by_name[base] = k
        by_name[base.replace("-", "_")] = k
        by_name[base.replace("_", "-")] = k

    wanted = [
        "failover",
        "net_failover",
        "virtio_net",
        "vsock",
        "vmw_vsock_virtio_transport_common",
        "vmw_vsock_virtio_transport",
        "fuse",
        "virtiofs",
        "binfmt_misc",
        "virtio-rng",
        "virtio_balloon",
        "af_packet",
        "sch_htb",
        "sch_fq_codel",
        "sch_fq",
        "tcp_bbr",
        "cls_basic",
        "em_meta",
    ]
    ordered_rel: List[str] = []
    visited: Set[str] = set()

    def visit(rel: str) -> None:
        if rel in visited:
            return
        visited.add(rel)
        for d in deps.get(rel, []):
            visit(d)
        ordered_rel.append(rel)

    for w in wanted:
        if w not in by_name:
            raise RuntimeError(f"Required kernel module '{w}' not found in {mod_prefix}/modules.dep")
        visit(by_name[w])

    decompressed_mods: List[Tuple[str, bytes]] = []
    for rel in ordered_rel:
        full_src = f"{mod_prefix}/{rel}"
        if full_src not in raw_modules:
            raise RuntimeError(f"Kernel module {full_src} missing from linux-virt apk")
        blob = raw_modules[full_src]
        if full_src.endswith(".ko.gz"):
            ko_bytes = zlib.decompressobj(16 + zlib.MAX_WBITS).decompress(blob)
            dst_path = full_src[:-3]  # strip .gz -> .ko
        else:
            ko_bytes = blob
            dst_path = full_src
        decompressed_mods.append((dst_path, ko_bytes))

    kver = posixpath.basename(mod_prefix)
    info = {
        "kernel_release": kver,
        "config_name": kconfig_name,
        "arm64_4k_pages": True,
        "image_size": len(image_bytes),
        "image_sha256": sha256_bytes(image_bytes),
        "modules_load_order": ["/" + p for p, _ in decompressed_mods],
    }
    return kver, decompressed_mods, info


def stream_alpine_userland(cpio: NewcCpioWriter, alpine_paths: Dict[str, str]) -> None:
    # 1. busybox-static -> /bin/busybox + essential applet links
    with tarfile.open(alpine_paths["busybox-static"], "r:gz") as tf:
        bb_member = tf.getmember("bin/busybox.static")
        bb_bytes = tf.extractfile(bb_member).read()
    cpio.add_file("bin/busybox", bb_bytes, mode=0o755)
    for link in [
        "bin/sh", "bin/ash", "bin/mount", "bin/umount", "bin/mkdir", "bin/sleep",
        "bin/echo", "bin/cat", "bin/date", "bin/awk", "bin/grep", "bin/sed",
        "bin/chmod", "bin/ln", "bin/rm", "bin/ls", "bin/ps", "bin/kill",
        "bin/env", "bin/uname", "bin/head", "bin/tail", "bin/tr", "bin/cut",
        "bin/touch", "bin/true", "bin/false", "bin/test", "bin/[",
    ]:
        cpio.add_symlink(link, "busybox")
    for sbin_link in ["sbin/insmod", "sbin/ip", "sbin/udhcpc", "sbin/ifconfig", "sbin/route", "sbin/sysctl"]:
        cpio.add_symlink(sbin_link, "../bin/busybox")
    for usr_bin_link in ["usr/bin/env", "usr/bin/nslookup", "usr/bin/awk", "usr/bin/printf", "usr/bin/wget"]:
        cpio.add_symlink(usr_bin_link, "../../bin/busybox")
    for usr_sbin_link in ["usr/sbin/ntpd"]:
        cpio.add_symlink(usr_sbin_link, "../../bin/busybox")

    # 2. musl + socat + tc + dynamic libs (libcrypto3, libssl3, readline, libncursesw, ncurses-libs, iproute2-tc deps)
    skip_exact = {"usr/bin/filan", "usr/bin/procan"}
    for pkg in [
        "musl",
        "libcrypto3",
        "libssl3",
        "readline",
        "libncursesw",
        "ncurses-libs",
        "socat",
        "iproute2-tc",
        "libcap2",
        "libelf",
        "zlib",
        "zstd-libs",
        "libmnl",
        "libxtables",
    ]:
        with tarfile.open(alpine_paths[pkg], "r:gz") as tf:
            for m in tf.getmembers():
                n = strip_dot_slash(m.name)
                if not n or n.startswith(".") or n in skip_exact:
                    continue
                if (
                    n.startswith("etc/ssl/ct_log_list")
                    or n.startswith("usr/share/doc")
                    or n.startswith("usr/share/man")
                    or (n.startswith("usr/lib/tc/") and n.endswith(".dist"))
                ):
                    continue
                if m.isdir():
                    cpio.ensure_dir(n, m.mode or 0o755)
                elif m.issym():
                    cpio.add_symlink(n, m.linkname)
                elif m.isfile():
                    cpio.add_file(n, tf.extractfile(m).read(), mode=m.mode or 0o644)


def stream_ubuntu_glibc(cpio: NewcCpioWriter, ubuntu_tar_path: str) -> None:
    wanted_prefixes = (
        "libc.so", "libc-",
        "libm.so", "libm-",
        "libmvec.so",
        "libdl.so",
        "libpthread.so",
        "librt.so",
        "libutil.so",
        "libresolv.so",
        "libnss_",
        "ld-linux-x86-64.so.2",
        "libz.so.1",
        "libcrypt.so.1",
        "libgcc_s.so.1",
    )
    wanted_etc = {"etc/protocols", "etc/services"}

    with tarfile.open(ubuntu_tar_path, "r:gz") as tf:
        for m in tf.getmembers():
            n = strip_dot_slash(m.name)
            if n in wanted_etc and m.isfile():
                cpio.add_file(n, tf.extractfile(m).read(), mode=0o644)
                continue
            if not n.startswith("usr/lib/x86_64-linux-gnu/"):
                continue
            base = posixpath.basename(n)
            if not any(base.startswith(p) for p in wanted_prefixes):
                continue
            if m.issym():
                cpio.add_symlink(n, m.linkname)
            elif m.isfile():
                mode = 0o755 if (base.startswith("ld-linux") or (m.mode & 0o111)) else 0o644
                cpio.add_file(n, tf.extractfile(m).read(), mode=mode)

    # Keep /lib as a real directory (for Alpine musl + kernel modules) while exposing Ubuntu x86_64 paths:
    cpio.ensure_dir("lib", 0o755)
    cpio.add_symlink("lib/x86_64-linux-gnu", "../usr/lib/x86_64-linux-gnu")
    cpio.ensure_dir("lib64", 0o755)
    cpio.add_symlink("lib64/ld-linux-x86-64.so.2", "/usr/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2")
    cpio.ensure_dir("usr/lib64", 0o755)
    cpio.add_symlink("usr/lib64/ld-linux-x86-64.so.2", "/usr/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2")


def stream_pbs_python(cpio: NewcCpioWriter, pbs_tar_path: str) -> None:
    prune_prefixes = (
        "share/terminfo",
        "share/man",
        "include",
        "lib/pkgconfig",
        "lib/tcl8",
        "lib/tcl8.6",
        "lib/tk8.6",
        "lib/itcl",
        "lib/thread",
        "lib/libtcl",
        "lib/libtk",
        "lib/python3.10/test",
        "lib/python3.10/idlelib",
        "lib/python3.10/tkinter",
        "lib/python3.10/ensurepip",
        "lib/python3.10/lib2to3",
        "lib/python3.10/turtledemo",
        "lib/python3.10/unittest/test",
        "lib/python3.10/lib-dynload/_tkinter",
        "bin/idle3",
        "bin/2to3",
        "bin/pip",
        "bin/pydoc",
    )

    def should_prune(rel: str) -> bool:
        for p in prune_prefixes:
            if rel == p or rel.startswith(p + "/") or rel.startswith(p):
                # Avoid false prefix match except for bin/lib prefixes with version suffixes
                if p in ("lib/itcl", "lib/thread", "lib/libtcl", "lib/libtk", "lib/python3.10/lib-dynload/_tkinter", "bin/idle3", "bin/2to3", "bin/pip", "bin/pydoc"):
                    return True
                if rel == p or rel.startswith(p + "/"):
                    return True
        if "/__pycache__/" in ("/" + rel) and rel.endswith(".opt-2.pyc"):
            return True
        return False

    seen_files: Dict[str, Tuple[bytes, int]] = {}
    with tarfile.open(pbs_tar_path, "r:gz") as tf:
        for m in tf.getmembers():
            n = strip_dot_slash(m.name)
            if n == "python" or n == "":
                continue
            if n.startswith("python/"):
                rel = n[len("python/"):]
            else:
                rel = n
            if not rel or should_prune(rel):
                continue
            dst = "opt/python/" + rel
            if m.isdir():
                cpio.ensure_dir(dst, m.mode or 0o755)
            elif m.issym():
                cpio.add_symlink(dst, m.linkname)
            elif m.islnk():
                # Convert intra-archive hardlinks cleanly to symlinks or file copies
                link_rel = strip_dot_slash(m.linkname)
                if link_rel.startswith("python/"):
                    link_rel = link_rel[len("python/"):]
                if link_rel in seen_files:
                    blob, mode = seen_files[link_rel]
                    cpio.add_file(dst, blob, mode=mode)
                else:
                    cpio.add_symlink(dst, "/opt/python/" + link_rel)
            elif m.isfile():
                blob = tf.extractfile(m).read()
                mode = m.mode or 0o644
                cpio.add_file(dst, blob, mode=mode)
                if rel.startswith("bin/"):
                    seen_files[rel] = (blob, mode)


def stream_wheels(cpio: NewcCpioWriter, wheel_paths: List[str]) -> None:
    site_packages = "opt/python/lib/python3.10/site-packages"
    cpio.ensure_dir(site_packages, 0o755)
    for whl in wheel_paths:
        with zipfile.ZipFile(whl, "r") as zf:
            for info in zf.infolist():
                name = info.filename.lstrip("/")
                if not name or info.is_dir():
                    continue
                # Handle .data/purelib or .data/platlib if any wheel uses it
                parts = name.split("/")
                if len(parts) >= 3 and parts[0].endswith(".data") and parts[1] in ("purelib", "platlib"):
                    rel = "/".join(parts[2:])
                elif parts[0].endswith(".data"):
                    continue
                else:
                    rel = name
                dst = f"{site_packages}/{rel}"
                mode = (info.external_attr >> 16) & 0o7777
                if mode == 0:
                    mode = 0o755 if ".so" in posixpath.basename(rel) else 0o644
                elif ".so" in posixpath.basename(rel):
                    mode |= 0o755
                cpio.add_file(dst, zf.read(info), mode=mode)


def patch_acestream_conf(data: bytes) -> bytes:
    text = data.decode("utf-8")
    old = "--slots-manager-use-cpu-limit\n1"
    new = "--slots-manager-use-cpu-limit\n0"
    if old not in text:
        raise RuntimeError("Expected '--slots-manager-use-cpu-limit\\n1' in acestream.conf")
    return text.replace(old, new, 1).encode("utf-8")


def stream_acestream(cpio: NewcCpioWriter, acestream_tar_path: str) -> Dict[str, int]:
    # Pass 1: collect lib/*.so* regular files to deduplicate identical FFmpeg/codec sonames into symlinks (-63 MB)
    so_entries: List[Tuple[str, bytes, int]] = []
    other_entries: List[Tuple[str, str, Optional[bytes], int, str]] = []
    dropped_s390x_bytes = 0

    with tarfile.open(acestream_tar_path, "r:gz") as tf:
        for m in tf.getmembers():
            n = strip_dot_slash(m.name)
            if not n:
                continue
            if "s390x" in n and n.endswith(".whl"):
                dropped_s390x_bytes += m.size
                continue
            dst = "opt/acestream/" + n
            if m.isdir():
                other_entries.append(("dir", dst, None, m.mode or 0o755, ""))
            elif m.issym():
                other_entries.append(("sym", dst, None, 0o777, m.linkname))
            elif m.isfile():
                data = tf.extractfile(m).read()
                mode = m.mode or 0o644
                if n == "acestream.conf":
                    data = patch_acestream_conf(data)
                if n.startswith("lib/") and n.count("/") == 1 and ".so" in posixpath.basename(n):
                    so_entries.append((dst, data, mode))
                else:
                    other_entries.append(("file", dst, data, mode, ""))

    # Group lib/*.so* by SHA-256 hash; keep canonical longest filename as real file, symlink others to it
    by_hash: Dict[str, List[Tuple[str, bytes, int]]] = {}
    for dst, data, mode in so_entries:
        by_hash.setdefault(sha256_bytes(data), []).append((dst, data, mode))

    dedup_saved_bytes = 0
    dedup_symlink_count = 0
    for kind, dst, data, mode, linkname in other_entries:
        if kind == "dir":
            cpio.ensure_dir(dst, mode)
        elif kind == "sym":
            cpio.add_symlink(dst, linkname)
        elif kind == "file" and data is not None:
            cpio.add_file(dst, data, mode=mode)

    for digest, group in by_hash.items():
        # Pick longest basename (e.g. libavcodec.so.58.100.100) as canonical file
        group.sort(key=lambda item: (len(posixpath.basename(item[0])), item[0]), reverse=True)
        canon_dst, canon_data, canon_mode = group[0]
        canon_base = posixpath.basename(canon_dst)
        cpio.add_file(canon_dst, canon_data, mode=canon_mode | 0o755)
        for dup_dst, dup_data, _ in group[1:]:
            cpio.add_symlink(dup_dst, canon_base)
            dedup_saved_bytes += len(dup_data)
            dedup_symlink_count += 1

    return {
        "dedup_saved_bytes": dedup_saved_bytes,
        "dedup_symlink_count": dedup_symlink_count,
        "dropped_s390x_bytes": dropped_s390x_bytes,
    }


def write_guest_config_and_init(cpio: NewcCpioWriter, modules_load: List[str], extra_engine_flags: str) -> str:
    for d in ["proc", "sys", "dev", "tmp", "run", "root", "root/.ACEStream", "mnt/rosetta", "var/run", "var/tmp", "etc", "usr/share/udhcpc"]:
        cpio.ensure_dir(d, 0o755)

    cpio.add_file("etc/modules.load", ("\n".join(modules_load) + "\n").encode("utf-8"), mode=0o644)
    cpio.add_file("etc/hosts", b"127.0.0.1 localhost\n::1 localhost\n", mode=0o644)
    cpio.add_file(
        "etc/nsswitch.conf",
        b"passwd: files\ngroup: files\nhosts: files dns\nnetworks: files\nprotocols: files\nservices: files\n",
        mode=0o644,
    )
    cpio.add_file("etc/passwd", b"root:x:0:0:root:/root:/bin/sh\n", mode=0o644)
    cpio.add_file("etc/group", b"root:x:0:\n", mode=0o644)
    cpio.add_file("usr/share/iproute2/ematch_map", b"4\tmeta\n", mode=0o644)

    udhcpc_script = r"""#!/bin/sh
set -e
[ -n "$1" ] || exit 1

case "$1" in
    deconfig)
        ip addr flush dev "$interface" 2>/dev/null || true
        ip link set "$interface" up
        ;;
    bound)
        ip addr flush dev "$interface" 2>/dev/null || true
        ip addr add "${ip}/${mask}" dev "$interface"
        if [ -n "$router" ]; then
            for gw in $router; do
                ip route replace default via "$gw" dev "$interface" && break
            done
        fi
        {
            [ -n "$domain" ] && echo "search $domain"
            if [ -n "$dns" ]; then
                for ns in $dns; do
                    echo "nameserver $ns"
                done
            else
                echo "nameserver 1.1.1.1"
                echo "nameserver 8.8.8.8"
            fi
        } > /etc/resolv.conf.tmp
        mv /etc/resolv.conf.tmp /etc/resolv.conf
        echo "[udhcpc] bound iface=$interface ip=$ip/$mask gw=$router dns=$dns"
        ;;
    renew)
        # P2-12: Only flush interface addresses when the assigned IP/mask actually changed
        if ! ip -4 addr show dev "$interface" 2>/dev/null | grep -q "inet ${ip}/${mask}"; then
            ip addr flush dev "$interface" 2>/dev/null || true
            ip addr add "${ip}/${mask}" dev "$interface"
        fi
        if [ -n "$router" ]; then
            for gw in $router; do
                ip route replace default via "$gw" dev "$interface" && break
            done
        fi
        {
            [ -n "$domain" ] && echo "search $domain"
            if [ -n "$dns" ]; then
                for ns in $dns; do
                    echo "nameserver $ns"
                done
            else
                echo "nameserver 1.1.1.1"
                echo "nameserver 8.8.8.8"
            fi
        } > /etc/resolv.conf.tmp
        mv /etc/resolv.conf.tmp /etc/resolv.conf
        echo "[udhcpc] renew iface=$interface ip=$ip/$mask gw=$router dns=$dns"
        ;;
esac
"""
    cpio.add_file("usr/share/udhcpc/default.script", udhcpc_script.encode("utf-8"), mode=0o755)

    default_engine_flags = (
        "--live-cache-type memory "
        "--live-mem-cache-size 209715200 "
        "--live-disk-cache-size 134217728 "
        "--vod-cache-type memory "
        "--memory-cache-limit 209715200 "
        "--disk-cache-limit 134217728 "
        "--live-buffer-time 25 "
        "--slots-manager-use-cpu-limit 0 "
        "--startup-max-peers 80 "
        "--max-peers 80 "
        "--max-peers-limit 150 "
        "--upnp-enabled 0 "
        "--hls-segmenter-use-memory-cache 1 "
        "--disable-sentry"
    )
    engine_flags = f"{default_engine_flags} {extra_engine_flags}".strip()

    init_script = f"""#!/bin/sh
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
mkdir -p /dev/pts /dev/shm /dev/disk/by-id /tmp /run /mnt/rosetta /root/.ACEStream
mount -t tmpfs tmpfs /dev/shm
mount -t tmpfs tmpfs /tmp

/bin/busybox --install -s /bin 2>/dev/null || true

PAGESIZE=$(getconf PAGESIZE 2>/dev/null || awk '/KernelPageSize:/{{print $2*1024; exit}}' /proc/self/smaps 2>/dev/null || echo unknown)
echo "[init] boot start PAGESIZE=$PAGESIZE"

# E10: Set wall clock immediately from host-passed aceplay.epoch=<secs>
EPOCH=""
for arg in $(cat /proc/cmdline); do
    case "$arg" in
        aceplay.epoch=*) EPOCH="${{arg#aceplay.epoch=}}" ;;
    esac
done
if [ -n "$EPOCH" ]; then
    BEFORE=$(date -u +%s 2>/dev/null || echo 0)
    date -u -s "@$EPOCH" >/dev/null 2>&1 || date -s "@$EPOCH" >/dev/null 2>&1 || true
    AFTER=$(date -u +%s 2>/dev/null || echo 0)
    echo "[init] clock set epoch=$EPOCH before=$BEFORE after=$AFTER utc=$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
fi

# E2: Load decompressed kernel modules in modules.dep order
while IFS= read -r mod; do
    [ -n "$mod" ] || continue
    if ! insmod "$mod"; then
        echo "[init] WARN: insmod failed for $mod"
    fi
done < /etc/modules.load

/sbin/sysctl -w \\
  net.core.rmem_max=4194304 \\
  net.core.wmem_max=4194304 \\
  net.core.rmem_default=524288 \\
  net.ipv4.udp_rmem_min=65536 \\
  net.core.netdev_max_backlog=4096 \\
  net.core.default_qdisc=fq \\
  net.ipv4.tcp_congestion_control=bbr || true

# Networking: loopback + DHCP daemon (E7, E11)
ip link set lo up
ip link set eth0 up 2>/dev/null || true
udhcpc -i eth0 -s /usr/share/udhcpc/default.script -b -t 6 -T 1 2>&1 || true

# E8: Mount Rosetta virtiofs share and register binfmt_misc with CF flags
if mount -t virtiofs rosetta /mnt/rosetta; then
    mount -t binfmt_misc binfmt_misc /proc/sys/fs/binfmt_misc 2>/dev/null || true
    cat <<'ROSETTA_EOF' > /proc/sys/fs/binfmt_misc/register
:rosetta:M::\\x7fELF\\x02\\x01\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x02\\x00\\x3e\\x00:\\xff\\xff\\xff\\xff\\xff\\xfe\\xfe\\x00\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xfe\\xff\\xff\\xff:/mnt/rosetta/rosetta:CF
ROSETTA_EOF
    echo "[init] rosetta binfmt_misc registered"
else
    echo "[init] ERROR: failed to mount rosetta virtiofs"
fi

# E10 / P2-11: Periodic one-shot NTP sync every 120s so guest clock recovers promptly after long host sleep
( while :; do ntpd -n -q -p time.apple.com >/dev/null 2>&1 || true; sleep 120; done ) &

# E3: Native arm64 vsock -> localhost TCP bridge (6878)
/usr/bin/socat -b65536 VSOCK-LISTEN:6878,reuseaddr,fork TCP:127.0.0.1:6878,nodelay 2>&1 &

CAP=0
for arg in $(cat /proc/cmdline); do
    case "$arg" in
        aceplay.upload_cap_kbps=*) CAP="${{arg#aceplay.upload_cap_kbps=}}" ;;
    esac
done
case "$CAP" in ''|*[!0-9]*) CAP=0 ;; esac
ENGINE_UPLOAD_ARGS=""
if [ "$CAP" -gt 0 ]; then
    TC=/sbin/tc
    LEAF_FQ="fq_codel"
    if [ "$CAP" -lt 32 ]; then LEAF_FQ="fq_codel target 100ms"; fi
    CTRL_RATE=4
    if [ "$CAP" -le "$CTRL_RATE" ]; then CTRL_RATE=$((CAP / 2)); fi
    if [ "$CTRL_RATE" -lt 1 ]; then CTRL_RATE=1; fi
    BULK_RATE=$((CAP - CTRL_RATE))
    if [ "$BULK_RATE" -lt 1 ]; then BULK_RATE=1; fi
    if $TC qdisc replace dev eth0 root handle 1: htb default 20 \\
       && $TC class add dev eth0 parent 1: classid 1:1 htb rate ${{CAP}}kbps ceil ${{CAP}}kbps quantum 1514 \\
       && $TC class add dev eth0 parent 1:1 classid 1:10 htb rate ${{CTRL_RATE}}kbps ceil ${{CAP}}kbps quantum 1514 prio 1 \\
       && $TC class add dev eth0 parent 1:1 classid 1:20 htb rate ${{BULK_RATE}}kbps ceil ${{CAP}}kbps quantum 1514 prio 2 \\
       && $TC qdisc add dev eth0 parent 1:10 fq_codel \\
       && $TC qdisc add dev eth0 parent 1:20 $LEAF_FQ \\
       && $TC filter add dev eth0 parent 1: protocol all prio 1 basic match 'meta(pkt_len lt 320)' flowid 1:10
    then
        echo "SHAPING ok cap=${{CAP}}kbps"
        echo "SHAPING stats tx=$(cat /sys/class/net/eth0/statistics/tx_bytes) $($TC -s class show dev eth0 classid 1:20 | tr '\\n' ' ') $($TC -s qdisc show dev eth0 parent 1:20 | tr '\\n' ' ')"
        ( while :; do sleep 60; echo "SHAPING stats tx=$(cat /sys/class/net/eth0/statistics/tx_bytes) $($TC -s class show dev eth0 classid 1:20 | tr '\\n' ' ') $($TC -s qdisc show dev eth0 parent 1:20 | tr '\\n' ' ')"; done ) &
    else
        $TC qdisc del dev eth0 root 2>/dev/null || true
        echo "SHAPING fail cap=${{CAP}}kbps"
    fi
    EL=$((CAP * 3 / 4)); [ "$EL" -ge 1 ] || EL=1
    ENGINE_UPLOAD_ARGS="--upload-limit $EL"
fi

# E23: Probe guest DNS before emitting READY
DNS_STATUS="warn"
for i in 1 2 3 4 5; do
    if [ -s /etc/resolv.conf ] && nslookup api.acestream.me >/dev/null 2>&1; then
        DNS_STATUS="ok"
        break
    fi
    sleep 1
done
echo "READY dns=$DNS_STATUS"

# E7, S7: Launch Ace Stream 3.2.11 directly (no --bind-all, respawn loop)
export LD_LIBRARY_PATH=/opt/acestream/lib:/opt/python/lib:/usr/lib/x86_64-linux-gnu
export PYTHONHOME=/opt/python
export HOME=/root
export SSL_CERT_FILE=/opt/acestream/data/cacert.pem
export PYTHONDONTWRITEBYTECODE=1
cd /opt/acestream
ulimit -n 8192 || true

while :; do
    echo "[init] launching acestreamengine"
    START_TS=$(date +%s)
    /opt/acestream/acestreamengine \
        --client-console \
        {engine_flags} \
        $ENGINE_UPLOAD_ARGS \
        --log-file /dev/stderr 2>&1
    rc=$?
    END_TS=$(date +%s)
    ELAPSED=$((END_TS - START_TS))
    if [ -n "$ENGINE_UPLOAD_ARGS" ] && [ "$ELAPSED" -ge 0 ] && [ "$ELAPSED" -lt 10 ]; then
        echo "WARN engine exited in ${{ELAPSED}}s rc=$rc; dropping --upload-limit (tc-only)"
        ENGINE_UPLOAD_ARGS=""
    fi
    echo "[init] acestreamengine exited code=$rc, respawning in 1s"
    sleep 1
done
"""
    cpio.add_file("init", init_script.encode("utf-8"), mode=0o755)
    return engine_flags


def main() -> None:
    with open(LOCK_FILE, "r", encoding="utf-8") as f:
        lock = json.load(f)

    # 1. Resolve & verify all artifacts
    alpine_paths, alpine_meta = resolve_alpine_packages(lock["alpine"])
    ubuntu_cfg = lock["ubuntu_base"]
    ubuntu_path, ubuntu_sha = ensure_static_artifact(
        ubuntu_cfg["filename"],
        ubuntu_cfg["url"],
        os.path.join(CACHE_DIR, ubuntu_cfg["filename"]),
        ubuntu_cfg["sha256"],
    )
    pbs_cfg = lock["python_build_standalone"]
    pbs_path, pbs_sha = ensure_static_artifact(
        pbs_cfg["filename"],
        pbs_cfg["url"],
        os.path.join(CACHE_DIR, pbs_cfg["filename"]),
        pbs_cfg["sha256"],
    )
    ace_cfg = lock["acestream"]
    ace_path, ace_sha = ensure_static_artifact(
        ace_cfg["filename"],
        ace_cfg["url"],
        os.path.join(CACHE_DIR, ace_cfg["filename"]),
        ace_cfg["sha256"],
    )
    wheel_paths, wheel_meta = resolve_wheels(lock["wheels"])

    # 2. Extract kernel Image + decompressed .ko modules
    image_out = os.path.join(OUT_DIR, "Image")
    print("[build-vm-assets] Extracting EFI zboot ARM64 Image and kernel modules...", flush=True)
    kver, mods, kernel_info = extract_kernel_and_modules(alpine_paths["linux-virt"], image_out)

    # 3. Stream everything directly into newc cpio (ZERO APFS extraction!)
    initramfs_name = "initramfs.cpio.gz" if INITRAMFS_COMPRESS == "gzip" else "initramfs.cpio"
    initramfs_out = os.path.join(OUT_DIR, initramfs_name)
    tmp_initramfs = initramfs_out + ".tmp"
    print(f"[build-vm-assets] Streaming initramfs ({INITRAMFS_COMPRESS}) directly to {initramfs_out}...", flush=True)

    with open(tmp_initramfs, "wb") as raw_f:
        if INITRAMFS_COMPRESS == "gzip":
            stream_f = gzip.GzipFile(filename="", mode="wb", fileobj=raw_f, compresslevel=1, mtime=0)
        elif INITRAMFS_COMPRESS == "none":
            stream_f = raw_f
        else:
            raise RuntimeError(f"Unsupported INITRAMFS_COMPRESS={INITRAMFS_COMPRESS}")

        try:
            cpio = NewcCpioWriter(stream_f)
            # Kernel modules first
            for dst_path, ko_bytes in mods:
                cpio.add_file(dst_path, ko_bytes, mode=0o644)
            # arm64 userland
            stream_alpine_userland(cpio, alpine_paths)
            # x86_64 glibc subset
            stream_ubuntu_glibc(cpio, ubuntu_path)
            # x86_64 Python 3.10.19 + wheels
            stream_pbs_python(cpio, pbs_path)
            stream_wheels(cpio, wheel_paths)
            # x86_64 Ace Stream 3.2.11 (deduped)
            ace_stats = stream_acestream(cpio, ace_path)
            # /init & configs
            resolved_engine_flags = write_guest_config_and_init(cpio, kernel_info["modules_load_order"], ACESTREAM_EXTRA_FLAGS)
            cpio.finish()
        finally:
            if stream_f is not raw_f:
                stream_f.close()

    os.replace(tmp_initramfs, initramfs_out)
    initramfs_size = os.path.getsize(initramfs_out)
    initramfs_sha = sha256_file(initramfs_out)

    manifest = {
        "schema_version": 1,
        "built_at_utc": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "kernel": kernel_info,
        "initramfs": {
            "filename": initramfs_name,
            "compression": INITRAMFS_COMPRESS,
            "size_bytes": initramfs_size,
            "sha256": initramfs_sha,
            "file_count": cpio.file_count,
            "symlink_count": cpio.symlink_count,
            "uncompressed_payload_bytes": cpio.uncompressed_payload_bytes,
        },
        "acestream": {
            "version": ace_cfg["version"],
            "filename": ace_cfg["filename"],
            "sha256": ace_sha,
            "engine_flags": resolved_engine_flags,
            "dedup_saved_bytes": ace_stats["dedup_saved_bytes"],
            "dedup_symlink_count": ace_stats["dedup_symlink_count"],
            "dropped_s390x_bytes": ace_stats["dropped_s390x_bytes"],
        },
        "python": {
            "version": pbs_cfg["version"],
            "filename": pbs_cfg["filename"],
            "sha256": pbs_sha,
            "wheels": wheel_meta,
        },
        "ubuntu_base": {
            "version": ubuntu_cfg["version"],
            "filename": ubuntu_cfg["filename"],
            "sha256": ubuntu_sha,
        },
        "alpine": {
            "branch": lock["alpine"]["branch"],
            "arch": lock["alpine"]["arch"],
            "packages": alpine_meta,
        },
    }

    manifest_out = os.path.join(OUT_DIR, "manifest.json")
    with open(manifest_out, "w", encoding="utf-8") as mf:
        json.dump(manifest, mf, indent=2, sort_keys=True)
        mf.write("\n")

    print(
        f"[build-vm-assets] DONE!\n"
        f"  Image:     {image_out} ({kernel_info['image_size'] / (1024*1024):.2f} MB, sha256={kernel_info['image_sha256'][:16]}...)\n"
        f"  Initramfs: {initramfs_out} ({initramfs_size / (1024*1024):.2f} MB compressed, "
        f"{cpio.uncompressed_payload_bytes / (1024*1024):.2f} MB payload, {cpio.file_count} files, {cpio.symlink_count} symlinks)\n"
        f"  Dedup:     saved {ace_stats['dedup_saved_bytes'] / (1024*1024):.2f} MB ({ace_stats['dedup_symlink_count']} symlinks)\n"
        f"  Manifest:  {manifest_out}",
        flush=True,
    )


if __name__ == "__main__":
    main()
PYEOF
