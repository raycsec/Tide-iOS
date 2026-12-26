#!/usr/bin/env python3
"""离线核对拾流安装包的结构和两处群组声明。仅读取，不能验证签名或授权。"""
from pathlib import Path
import plistlib
import re
import stat
import struct
import sys
from xml.parsers import expat
import zipfile
import zlib


GROUP = "group.app.raysec.tide"
GROUP_KEY = "com.apple.security.application-groups"
MIB = 1024 * 1024
MAX_IPA = 128 * MIB
MAX_BINARY = 96 * MIB
MAX_PLIST = 256 * 1024
MAX_ENTRIES = 4096
EXTENSIONS = (
    (".share", "分享扩展", "com.apple.share-services"),
    (".activity", "实时活动扩展", "com.apple.widgetkit-extension"),
)


class Problem(Exception):
    """仅使用固定文字，避免输出用户路径或包内的其他数据。"""


class Unknown(Problem):
    """无法通过支持的格式或在读取限额内核对。"""


def entry(archive, name, limit):
    matches = [f for f in archive.infolist() if f.filename == name]
    if len(matches) != 1 or matches[0].is_dir():
        raise Problem("缺少必要文件，或存在同名文件")
    item = matches[0]
    if stat.S_ISLNK(item.external_attr >> 16) or item.file_size <= 0:
        raise Problem("必要文件为空或是符号链接")
    if item.file_size > limit or item.compress_size > limit:
        raise Unknown("文件超过离线检查的大小限制")
    if item.flag_bits & 1 or item.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
        raise Unknown("文件已加密或使用不支持的压缩格式")
    return item


def metadata(archive, folder):
    info = entry(archive, folder + "Info.plist", MAX_PLIST)
    with archive.open(info) as source:
        data = source.read(MAX_PLIST + 1)
    if len(data) != info.file_size:
        raise Unknown("无法完整读取 Info.plist")
    try:
        values = plistlib.loads(data)
    except (ValueError, TypeError, OverflowError, RecursionError, plistlib.InvalidFileException, expat.ExpatError):
        raise Unknown("无法解析 Info.plist") from None
    if not isinstance(values, dict):
        raise Problem("Info.plist 结构异常")
    return values


def group_in_xml(data):
    # 仅接收顶层键和目标群组数组的文本，跳过其他权限值。
    parser = expat.ParserCreate()
    stack, text = [], []
    wanted = in_groups = seen = found = root_ok = False

    def reject(*_):
        raise Unknown("无法解析群组权限字段")

    def start(tag, _):
        nonlocal wanted, in_groups, seen, root_ok
        if stack == ["plist"] and tag == "dict":
            root_ok = True
        if wanted:
            if tag != "array" or seen:
                reject()
            wanted, in_groups, seen = False, True, True
        elif in_groups and (len(stack) != 3 or tag != "string"):
            reject()
        stack.append(tag)
        if stack == ["plist", "dict", "key"] or (in_groups and tag == "string"):
            text.clear()
            parser.CharacterDataHandler = text.append

    def end(tag):
        nonlocal wanted, in_groups, found
        parser.CharacterDataHandler = None
        if stack == ["plist", "dict", "key"]:
            wanted = "".join(text) == GROUP_KEY
        elif in_groups and tag == "string":
            found |= "".join(text) == GROUP
        elif in_groups and tag == "array":
            in_groups = False
        stack.pop()

    parser.StartElementHandler = start
    parser.EndElementHandler = end
    parser.EntityDeclHandler = parser.ExternalEntityRefHandler = reject
    try:
        parser.Parse(data, True)
    except expat.ExpatError:
        reject()
    if not root_ok or wanted:
        reject()
    return found


def executable_header(header, length):
    if len(header) != 32:
        raise Problem("可执行文件头不完整")
    if header[:4] != b"\xcf\xfa\xed\xfe":
        raise Unknown("仅支持单架构小端 64 位 Mach-O")
    cpu, _, kind, count, size = struct.unpack_from("<5I", header, 4)
    if cpu != 0x0100000C or kind != 2:
        raise Problem("未找到 arm64 可执行文件")
    if not count or size < 8 * count or 32 + size > length:
        raise Problem("可执行文件头中的载入命令范围异常")
    if count > 4096 or size > MIB:
        raise Unknown("载入命令数量或长度超过限制")
    return count, size


def group_declaration(archive, binary):
    # 仅定位单架构 64 位 Mach-O 的 XML 权限槽。跳过证书及其他签名槽。
    with archive.open(binary) as file:
        def read(offset, count):
            if offset < 0 or count < 0 or count > MIB or offset + count > binary.file_size:
                raise Unknown("可执行文件中的元数据范围异常")
            file.seek(offset)
            block = file.read(count)
            if len(block) != count:
                raise Unknown("无法完整读取可执行文件元数据")
            return block

        count, size = executable_header(file.read(32), binary.file_size)
        commands = read(32, size)
        pos, region = 0, None
        for _ in range(count):
            if pos + 8 > size:
                raise Unknown("载入命令不完整")
            command, length = struct.unpack_from("<II", commands, pos)
            if length < 8 or pos + length > size:
                raise Unknown("载入命令长度异常")
            if command == 0x1D:  # LC_CODE_SIGNATURE
                if length != 16 or region is not None:
                    raise Unknown("权限元数据位置不明确")
                region = struct.unpack_from("<II", commands, pos + 8)
            pos += length
        if region is None:
            raise Unknown("未找到可读的权限元数据")
        base, span = region
        if pos != size or base < 32 + size or span < 12 or base + span > binary.file_size:
            raise Unknown("权限元数据范围异常")
        magic, total, slots = struct.unpack(">III", read(base, 12))
        if magic != 0xFADE0CC0 or total > span or slots > 128 or total < 12 + slots * 8:
            raise Unknown("无法识别权限索引")
        entries = struct.iter_unpack(">II", read(base + 12, slots * 8))
        offsets = [offset for kind, offset in entries if kind == 5]
        if len(offsets) != 1:
            raise Unknown("未找到唯一的 XML 权限段")
        offset = offsets[0]
        if offset < 12 + slots * 8 or offset + 8 > total:
            raise Unknown("权限段偏移异常")
        tag, length = struct.unpack(">II", read(base + offset, 8))
        if tag != 0xFADE7171 or not 8 < length <= MAX_PLIST or offset + length > total:
            raise Unknown("XML 权限段格式或长度异常")
        return group_in_xml(read(base + offset + 8, length - 8))


def version(info):
    parts = (info.get("CFBundleShortVersionString"), info.get("CFBundleVersion"))
    if not all(isinstance(p, str) and re.fullmatch(r"[0-9]{1,9}(?:\.[0-9]{1,9}){0,3}", p) for p in parts):
        raise Problem("版本或构建号缺失，或格式异常")
    return parts


def executable(archive, folder, info):
    name = info.get("CFBundleExecutable")
    if not isinstance(name, str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", name):
        raise Unknown("无法安全定位可执行文件")
    return entry(archive, folder + name, MAX_BINARY)


def background_issues(app, identifier):
    # 与 ProcessingPolicy.identifier 和 ContinuedDownloads.permittedID 一致。
    modes = app.get("UIBackgroundModes")
    if not isinstance(modes, list) or "processing" not in modes:
        yield "缺少后台处理模式 processing"
    allowed = app.get("BGTaskSchedulerPermittedIdentifiers")
    if not isinstance(allowed, list) or not all(isinstance(v, str) for v in allowed):
        yield "后台任务标识列表缺失或格式异常"
        return
    if not any(v.endswith(".finalize") and len(v) > len(".finalize")
               and "*" not in v and "$" not in v for v in allowed):
        yield "缺少可用于后台收尾的明确 .finalize 标识"
    base = identifier + ".downloadBatch."
    if base + "*" not in allowed and base + "current" not in allowed:
        yield "持续处理标识与主应用不匹配，请核对当前 Bundle ID 后的 .downloadBatch.* 或 .downloadBatch.current"


def inspect(archive):
    if len(archive.infolist()) > MAX_ENTRIES:
        raise Unknown("包内条目数量超过限制")
    roots = [n.removesuffix("Info.plist") for n in archive.namelist() if re.fullmatch(r"Payload/[^/\\]+\.app/Info\.plist", n)]
    if len(roots) != 1:
        raise Problem("未找到唯一的主应用")
    root = roots[0]
    app = metadata(archive, root)
    if app.get("CFBundlePackageType") != "APPL":
        raise Problem("主应用包类型应为 APPL")
    identifier = app.get("CFBundleIdentifier")
    if not isinstance(identifier, str) or not re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", identifier):
        raise Problem("主应用标识缺失或格式异常")
    expected = version(app)
    binary = executable(archive, root, app)
    print(f"通过  主应用版本 {expected[0]}，构建号 {expected[1]}")
    if identifier != "app.raysec.tide":
        print("说明  主应用 Bundle ID 已更改，按当前值核对扩展和持续处理标识。群组仍须使用原名称。")
    errors, doubts = [], []
    doubts.extend(background_issues(app, identifier))
    if not doubts:
        print("通过  已声明后台收尾和持续处理标识")
    urls = app.get("CFBundleURLTypes")
    if isinstance(urls, list) and any(isinstance(v, dict) and isinstance(v.get("CFBundleURLSchemes"), list)
                                      and "tide" in v["CFBundleURLSchemes"] for v in urls):
        print("通过  主应用声明了 tide://")
    else:
        errors.append("主应用未声明 tide://")
    if app.get("NSSupportsLiveActivities") is True:
        print("通过  主应用已声明支持实时活动")
    else:
        errors.append("主应用未声明支持实时活动")

    pattern = re.compile(re.escape(root) + r"PlugIns/[^/\\]+\.appex/")
    names = set(archive.namelist())
    folders = {m.group() for name in names if (m := pattern.match(name))}
    if len(folders) > 12:
        raise Unknown("扩展数量超过检查限制")
    if len(folders) > len(EXTENSIONS):
        doubts.append("包中还有预期之外的扩展目录，请核对重签工具保留的插件")
    plugins = [(path, metadata(archive, path)) for path in sorted(folders)
               if path + "Info.plist" in names]
    groups = [("主应用", binary)]
    for suffix, label, point in EXTENSIONS:
        matches = [(path, info) for path, info in plugins if info.get("CFBundleIdentifier") == identifier + suffix]
        if len(matches) != 1:
            errors.append(f"未找到唯一且与主应用标识匹配的{label} {suffix}")
            continue
        path, info = matches[0]
        try:
            if info.get("CFBundlePackageType") != "XPC!":
                raise Problem("扩展包类型应为 XPC!")
            plugin = executable(archive, path, info)
            if suffix == ".activity":
                with archive.open(plugin) as file:
                    executable_header(file.read(32), plugin.file_size)
            ext = info.get("NSExtension")
            if not isinstance(ext, dict) or ext.get("NSExtensionPointIdentifier") != point:
                raise Problem("扩展类型不匹配")
            if version(info) != expected:
                raise Problem("版本或构建号与主应用不同")
            print(f"通过  {label} {suffix} 已包含，类型和版本匹配")
            if suffix == ".share":
                groups.append((label, plugin))
        except Unknown as issue:
            doubts.append(f"{label}，{issue}")
        except Problem as issue:
            errors.append(f"{label}，{issue}")
    for label, file in groups:
        try:
            if group_declaration(archive, file):
                print(f"通过  {label}声明了 {GROUP}")
            else:
                doubts.append(f"{label}的可读权限中未声明 {GROUP}")
        except Unknown as issue:
            doubts.append(f"{label}群组无法判断，{issue}")
        except Problem as issue:
            errors.append(f"{label}，{issue}")
    for message in errors:
        print("异常  " + message)
    for message in doubts:
        print("提示  " + message)
    return 1 if errors else 2 if doubts else 0


def main():
    if len(sys.argv) != 2 or sys.argv[1] in ("--help", "-h"):
        print("用法  python -B check_ipa.py 文件.ipa")
        return 2
    print("仅核对包内结构和声明，无法验证签名、安装或实际授权。")
    print("不读取证书或描述文件，无法判断有效期、通配符授权范围或群组是否获准。")
    try:
        if sys.argv[1].startswith(("\\\\", "//")):
            raise Unknown("请先把安装包保存到本地")
        path = Path(sys.argv[1])
        if not path.is_file() or path.stat().st_size > MAX_IPA:
            raise Unknown("请输入本地安装包，文件不能超过 128 MiB")
        with zipfile.ZipFile(path) as archive:
            result = inspect(archive)
    except Unknown as issue:
        print("无法判断  " + str(issue))
        return 2
    except Problem as issue:
        print("异常  " + str(issue))
        return 1
    except (OSError, RuntimeError, ValueError, TypeError, OverflowError, EOFError,
            IndexError, KeyError, AttributeError, struct.error, zlib.error, zipfile.BadZipFile):
        print("无法判断  文件不可读、损坏或格式不受支持。")
        return 2
    if result == 0:
        print("包内结构和两处群组声明均匹配。")
    elif result == 2:
        print("未能确认全部项目，请查看上面的提示。")
    return result


if __name__ == "__main__":
    sys.exit(main())
