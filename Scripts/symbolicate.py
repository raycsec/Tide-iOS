"""Symbolicate app frames in local Tide MetricKit ZIP/JSON. No uploads."""
import argparse
from collections import defaultdict
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
import uuid
import zipfile


def tool(name, optional=False):
    # Only use installed tools. Never run files supplied by an archive.
    locations = []
    if os.name == "nt":
        root = os.environ.get("LOCALAPPDATA")
        if root:
            locations.extend(sorted((Path(root) / "Programs/Swift/Toolchains").glob("*/usr/bin"), reverse=True))
        name += ".exe"
    locations.extend(Path(x) for x in os.get_exec_path() if x and Path(x).is_absolute())
    for location in locations:
        executable = location / name
        if location.resolve() != Path.cwd().resolve() and executable.is_file() and os.access(executable, os.X_OK):
            return executable
    if optional:
        return None
    raise ValueError(f"{name} is missing. Install LLVM or a Swift toolchain.")


def image(data):
    # Return the arm64 Mach-O slice's UUID, __TEXT base and size.
    if data[:4] == bytes.fromhex("cafebabe"):
        for k in range(struct.unpack_from(">I", data, 4)[0]):
            cpu, _, start, size, _ = struct.unpack_from(">5I", data, 8 + 20 * k)
            if cpu == 0x0100000C:
                data = data[start:start + size]
                break
    magic, cpu, _, _, count, _, _, _ = struct.unpack_from("<8I", data)
    if magic != 0xFEEDFACF or cpu != 0x0100000C:
        raise ValueError("Expected arm64 dSYM")
    cursor, identifier, vm, span = 32, None, None, 0
    for _ in range(count):
        code, size = struct.unpack_from("<II", data, cursor)
        if size < 8 or cursor + size > len(data):
            raise ValueError("Invalid dSYM load command")
        if code == 0x1B:
            identifier = str(uuid.UUID(bytes=data[cursor+8:cursor+24])).upper()
        if code == 0x19 and data[cursor+8:cursor+24].rstrip(b"\0") == b"__TEXT":
            vm, span = struct.unpack_from("<QQ", data, cursor + 24)
        cursor += size
    if identifier is None or vm is None or span == 0:
        raise ValueError("Missing UUID or __TEXT in dSYM")
    return identifier, vm, span, data


def symbols(path, target):
    index = {}
    with zipfile.ZipFile(path) as z:
        for binary in ("Tide", "TideShare", "TideActivity"):
            suffix = ".app" if binary == "Tide" else ".appex"
            info = z.getinfo(f"Symbols/{binary}{suffix}.dSYM/Contents/Resources/DWARF/{binary}")
            if info.file_size > 192 * 1024 * 1024:
                raise ValueError("Unexpected dSYM size")
            key, base, span, data = image(z.read(info))
            file = target / (binary + ".dwarf")
            file.write_bytes(data)
            index[key] = (binary, base, span, file)
    return index


def reports(path):
    if zipfile.is_zipfile(path):
        with zipfile.ZipFile(path) as z:
            for info in z.infolist():
                if not re.fullmatch(r"MetricKit-[a-fA-F0-9-]+\.json", info.filename):
                    continue
                if info.file_size > 8 * 1024 * 1024:
                    raise ValueError("Unexpected MetricKit report size")
                yield info.filename, json.loads(z.read(info))
    else:
        if path.stat().st_size > 8 * 1024 * 1024:
            raise ValueError("Unexpected MetricKit report size")
        yield path.name, json.loads(path.read_bytes())


def frames(obj):
    if isinstance(obj, list):
        for node in obj:
            yield from frames(node)
    elif isinstance(obj, dict):
        names = {k.lower(): v for k, v in obj.items()}
        if "binaryuuid" in names and "offsetintobinarytextsegment" in names:
            try:
                key = str(uuid.UUID(str(names["binaryuuid"]))).upper()
                raw = str(names["offsetintobinarytextsegment"])
                offset = int(raw, 16 if raw.lower().startswith("0x") else 10)
            except (ValueError, TypeError):
                pass
            else:
                yield key, offset
        for node in obj.values():
            yield from frames(node)


def run(executable, args, text):
    env = os.environ.copy()
    env.pop("LLVM_SYMBOLIZER_OPTS", None)
    folders = [str(executable.parent)]
    if os.name == "nt" and os.environ.get("LOCALAPPDATA"):
        runtimes = Path(os.environ["LOCALAPPDATA"]) / "Programs/Swift/Runtimes"
        folders.extend(str(p) for p in sorted(runtimes.glob("*/usr/bin"), reverse=True))
    env["PATH"] = os.pathsep.join([*folders, env.get("PATH", "")])
    result = subprocess.run([str(executable), *args], input=text, capture_output=True, text=True,
                            encoding="utf-8", errors="replace", timeout=60, env=env)
    if result.returncode:
        raise RuntimeError(f"{executable.name} failed. {result.stderr[:160]}")
    return result.stdout.splitlines()


def lookup(index, requests):
    found = {}
    for key, offsets in requests.items():
        binary, base, _, dwarf = index[key]
        numbers = sorted(offsets)
        output = run(tool("llvm-symbolizer"), ["--output-style=JSON", "--obj=" + str(dwarf)],
                     "".join(f"0x{base+value:x}\n" for value in numbers))
        if len(output) != len(numbers):
            raise ValueError("Unexpected llvm-symbolizer response")
        for offset, row in zip(numbers, output):
            locations = []
            item = json.loads(row)
            if int(item["Address"], 16) != base + offset:
                raise ValueError("Address mismatch")
            for symbol in item.get("Symbol", []):
                function = symbol.get("FunctionName", "") or "?"
                file = Path(symbol.get("FileName", "")).name
                line = symbol.get("Line", 0)
                site = f"{file}:{line}" if file and line else ""
                if not site and symbol.get("StartLine") and symbol.get("StartFileName"):
                    site = f"{Path(symbol['StartFileName']).name}:{symbol['StartLine']} (function start)"
                locations.append(dict(function=function, source=site))
            found[(key, offset)] = locations
    names = sorted({s["function"] for loc in found.values() for s in loc if s["function"].startswith(("$s", "_$s"))})
    demangle = tool("swift-demangle", optional=True)
    if names and demangle:
        try:
            decoded = run(demangle, ["--compact"], "\n".join(names) + "\n")
        except (OSError, RuntimeError, subprocess.TimeoutExpired):
            print("Swift demangler unavailable, retaining compiled names.", file=sys.stderr)
            decoded = []
        if len(decoded) == len(names):
            rename = dict(zip(names, decoded))
            for rows in found.values():
                for symbol in rows:
                    symbol["function"] = rename.get(symbol["function"], symbol["function"])
    return found


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("logs", type=Path, nargs="+", help="ZIP from Tide or standalone MetricKit JSON")
    parser.add_argument("--symbols", type=Path, default=Path(__file__).with_name("Tide-dSYM.zip"))
    parser.add_argument("--json", action="store_true", help="print JSON Lines, including unmatched frames")
    args = parser.parse_args()
    try:
        stack, requests, seen = [], defaultdict(set), set()
        with tempfile.TemporaryDirectory(prefix="tide-symbols-") as temp:
            index = symbols(args.symbols, Path(temp))
            for path in args.logs:
                for report, obj in reports(path):
                    if report in seen:
                        continue
                    seen.add(report)
                    for position, (key, offset) in enumerate(frames(obj)):
                        matched = key in index and 0 <= offset < index[key][2]
                        stack.append((report, position, key, offset, matched))
                        if matched:
                            requests[key].add(offset)
            found = lookup(index, requests)
            resolved = 0
            for report, position, key, offset, matched in stack:
                binary = index[key][0] if matched else None
                locations = found.get((key, offset), [])
                if any(x["function"] != "?" or x["source"] for x in locations):
                    resolved += 1
                if args.json:
                    print(json.dumps(dict(report=report, frame=position, binary=binary, uuid=key,
                                          offset=offset, symbols=locations), ensure_ascii=False))
                elif matched:
                    for loc in locations:
                        print(f"{report} [{position}] {binary} + 0x{offset:x} {loc['source']}  {loc['function']}")
            print(f"{len(seen)} reports, {len(stack)} frames with UUID and offset, {resolved} resolved.", file=sys.stderr)
            if not seen:
                print("No MetricKit JSON in this ZIP.", file=sys.stderr)
            elif not resolved:
                print("No matching arm64 frames. Check the build UUID and offsets.", file=sys.stderr)
    except (OSError, KeyError, ValueError, TypeError, RuntimeError, subprocess.TimeoutExpired, struct.error,
            zipfile.BadZipFile, RecursionError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")
    main()
