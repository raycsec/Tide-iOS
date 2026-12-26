"""Stage Tide's two build products and deterministic App Group archive (Python 3.10+).

Only checks the structure of locally built artifacts. The builder performs
codesign --verify --deep --strict. This script does not sign, install or upload.
"""
import argparse
import hashlib
import plistlib
from pathlib import Path
import re
import shutil
import stat
import struct
import tempfile
import zipfile

APP = "app.raysec.tide"
GROUP = {"com.apple.security.application-groups": ["group." + APP]}
TARGETS = (
    ("Tide", "", None),
    ("TideShare", ".share", "com.apple.share-services"),
    ("TideActivity", ".activity", "com.apple.widgetkit-extension"),
)
FILES = (
    "Entitlements/Tide.entitlements", "Entitlements/TideShare.entitlements",
    "README.md", "Tide-AppGroup.plist", "SelfCheck/check_ipa.py", "SelfCheck/README.md",
)
FORBIDDEN = (".mobileprovision", ".provisionprofile", ".p12", ".pfx", ".pem",
             ".cer", ".crt", ".p7b", ".p7c", ".p7m", ".der", ".key", ".p8", ".jks")
DEBUG_MARKERS = (b"ActivityProbe", b"island.ready", b"-TideUITest", b"preview.invalid",
                 b"IslandSystemProbe", b"TIDE_ISLAND_UI", b"island-system.txt",
                 b"-QueuePauseProbe", b"EmptyLaunchProbe", b"empty-launch.txt",
                 b"FirstInputProbe", b"firstInput.waiting", b"URLPROBE pid=", b"res-progress.txt")
MIB = 1024 * 1024


def require(ok, message):
    if not ok:
        raise ValueError(message)


def check_file(path: Path, limit: int) -> None:
    require(path.is_file() and not path.is_symlink() and 0 < path.stat().st_size <= limit,
            f"Missing, linked or oversized input: {path.name}")


def signature(data: bytes, ptr: int, span: int):
    require(span >= 12 and ptr + span <= len(data), "Signature outside executable")
    magic, total, count = struct.unpack_from(">III", data, ptr)
    table = 12 + 8 * count
    require(magic == 0xfade0cc0 and 0 < count <= 128 and table <= total <= span,
            "Invalid signature index")
    blobs, ranges = {}, []
    for i in range(count):
        slot, off = struct.unpack_from(">II", data, ptr + 12 + 8 * i)
        require(slot not in blobs and table <= off <= total - 8, "Invalid signature slot")
        tag, length = struct.unpack_from(">II", data, ptr + off)
        require(8 <= length <= total - off, "Invalid signature entry length")
        ranges.append((off, off + length))
        blobs[slot] = tag, ptr + off, length
    ranges.sort()
    require(all(x[1] <= y[0] for x, y in zip(ranges, ranges[1:])), "Overlapping signature slots")
    require(0 in blobs, "Missing primary CodeDirectory")
    for slot, (tag, start, length) in blobs.items():
        if slot == 0 or 0x1000 <= slot < 0x1006:
            require(tag == 0xfade0c02 and length >= 44, "Invalid CodeDirectory")
            flags = struct.unpack_from(">I", data, start + 12)[0]
            require(flags & 0x2, "Expected CS_ADHOC in CodeDirectory")
        elif slot == 0x10000:
            # The local signing copy may contain only an empty CMS wrapper.
            require(tag == 0xfade0b01 and length == 8, "Unexpected CMS payload")
    if 5 not in blobs:
        require(7 not in blobs, "DER without expected XML entitlements")
        return None
    tag, start, length = blobs[5]
    require(tag == 0xfade7171 and 8 < length <= 256 * 1024, "Invalid XML entitlements")
    return plistlib.loads(data[start + 8:start + length])


def executable(data: bytes, adhoc: bool, grouped: bool) -> bytes:
    require(len(data) >= 32 and struct.unpack_from("<II", data) == (0xfeedfacf, 0x0100000c),
            "Expected a single arm64 executable")
    kind, count, size = struct.unpack_from("<III", data, 12)
    pos, end = 32, 32 + size
    require(kind == 2 and 0 < count <= min(4096, size // 8) and end <= len(data),
            "Invalid load commands")
    identity = region = None
    for _ in range(count):
        require(pos + 8 <= end, "Truncated load command")
        cmd, length = struct.unpack_from("<II", data, pos)
        require(length >= 8 and length % 8 == 0 and pos + length <= end, "Bad load command size")
        if cmd == 0x1b:
            require(identity is None and length == 24, "Invalid or duplicate LC_UUID")
            identity = data[pos + 8:pos + 24]
        if cmd == 0x1d:
            require(region is None and length == 16, "Invalid or duplicate LC_CODE_SIGNATURE")
            region = struct.unpack_from("<II", data, pos + 8)
        pos += length
    require(pos == end and identity is not None, "Missing executable UUID")
    require(not any(marker in data for marker in DEBUG_MARKERS), "Simulator code in release")
    if adhoc:
        require(region is not None and region[0] >= end, "Missing local signature")
        entitlements = signature(data, *region)
        require(entitlements == GROUP if grouped else entitlements in (None, {}),
                "Unexpected App Group or entitlements")
    else:
        require(region is None, "Unexpected signature in unsigned IPA")
    return identity


def inspect_ipa(path: Path, adhoc: bool):
    root = "Payload/Tide.app/"
    pair = None
    identities = []
    with zipfile.ZipFile(path) as package:
        entries = package.infolist()
        names = [f.filename for f in entries]
        require(0 < len(entries) <= 4096 and len(set(names)) == len(names), "Unexpected ZIP directory")
        require(sum(f.file_size for f in entries) <= 384 * MIB, "Oversized IPA contents")
        for f in entries:
            name = f.filename
            require(not name.lower().endswith(FORBIDDEN), "Certificate, key or profile file present")
            require(not stat.S_ISLNK(f.external_attr >> 16) and "\\" not in name
                    and not name.startswith("/") and ".." not in name.split("/"), "Unsafe IPA entry")
            require(name in ("Payload/", root) or name.startswith(root), "Unexpected application")
        plugins = {name[len(root + "PlugIns/"):].split("/")[0] for name in names
                   if name.startswith(root + "PlugIns/") and name != root + "PlugIns/"}
        require(plugins == {"TideShare.appex", "TideActivity.appex"}, "Unexpected plug-ins")
        for target, suffix, point in TARGETS:
            folder = root + (f"PlugIns/{target}.appex/" if suffix else "")
            info = package.getinfo(folder + "Info.plist")
            require(0 < info.file_size <= MIB, "Invalid Info.plist size")
            d = plistlib.loads(package.read(info))
            require(d.get("CFBundleIdentifier") == APP + suffix and d.get("CFBundleExecutable") == target
                    and d.get("CFBundlePackageType") == ("XPC!" if point else "APPL"), f"Invalid ID or type: {target}")
            current = (d.get("CFBundleShortVersionString"), d.get("CFBundleVersion"))
            require(all(isinstance(v, str) and re.fullmatch(r"[0-9]{1,9}(?:\.[0-9]{1,9}){0,2}", v)
                        for v in current), "Invalid version or build")
            if pair is None:
                pair = current
            require(current == pair, f"Version mismatch: {target}")
            if point:
                require(d["NSExtension"]["NSExtensionPointIdentifier"] == point, "Wrong extension type")
            else:
                require(d.get("NSSupportsLiveActivities") is True and "processing" in d["UIBackgroundModes"]
                        and any("tide" in u["CFBundleURLSchemes"] for u in d["CFBundleURLTypes"]),
                        "Missing Live Activities, processing or URL scheme")
                require(set(d["BGTaskSchedulerPermittedIdentifiers"]) ==
                        {APP + ".finalize", APP + ".downloadBatch.*"}, "Incorrect background identifiers")
            binary = package.getinfo(folder + target)
            require(0 < binary.file_size <= 96 * MIB, "Invalid executable size")
            identities.append(executable(package.read(binary), adhoc, suffix != ".activity"))
        require(package.testzip() is None, "Corrupt IPA")
    return pair, identities


def write_group(out: Path, path: Path) -> None:
    with zipfile.ZipFile(path, "w") as archive:
        for name in FILES:
            base = Path(__file__).resolve().parent if name.startswith("SelfCheck/") else out / "Tide-Resign"
            file = base / name
            check_file(file, MIB)
            data = file.read_bytes()
            if name.endswith((".plist", ".entitlements")):
                require(plistlib.loads(data) == GROUP, f"Wrong group: {name}")
            entry = zipfile.ZipInfo(name, (1980, 1, 1, 0, 0, 0))
            entry.create_system = 3
            entry.external_attr = 0o100644 << 16
            archive.writestr(entry, data, compress_type=zipfile.ZIP_DEFLATED, compresslevel=9)


def digest(path: Path) -> str:
    value = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(MIB), b""):
            value.update(block)
    return value.hexdigest()


def prepare(out: Path, dest: Path) -> tuple[str, str]:
    """Validate copies in staging. Publish checksums last, after all checks succeed."""
    out, dest = Path(out), Path(dest)
    dest.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".tide-", dir=dest) as tmp:
        stage = Path(tmp)
        unsigned, resigned = stage / "Tide.ipa", stage / "Tide-Resign.ipa"
        for source, target in ((out / unsigned.name, unsigned), (out / "Tide-Resign" / resigned.name, resigned)):
            check_file(source, 128 * MIB)
            shutil.copyfile(source, target)
        pair, identities = inspect_ipa(unsigned, False)
        require(inspect_ipa(resigned, True) == (pair, identities), "IPA versions or executable UUIDs differ")
        version, build = pair
        prefix = f"Tide-{version}-{build}-"
        files = [resigned.rename(stage / (prefix + "Resign.ipa")),
                 unsigned.rename(stage / (prefix + "Unsigned.ipa")), stage / (prefix + "AppGroup.zip")]
        write_group(out, files[2])
        sums = stage / "SHA256SUMS.txt"
        sums.write_bytes("".join(f"{digest(file)}  {file.name}\n" for file in files).encode("ascii"))
        for file in [*files, sums]:
            file.replace(dest / file.name)
    return version, build


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    parser.add_argument("dest", type=Path)
    args = parser.parse_args()
    print(*prepare(args.out, args.dest))
