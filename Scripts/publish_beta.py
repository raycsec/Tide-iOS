"""Publish a verified iOS build as a GitHub prerelease. No developer keys needed."""
import hashlib
import json
import os
from pathlib import Path
import re
import sys
import tempfile
import time
from urllib.error import HTTPError, URLError
from urllib.parse import urlsplit
from urllib.request import Request, urlopen


def require(test, message):
    if not test:
        raise ValueError(message)


class GitHub:
    def __init__(self):
        self.repo = os.environ["GITHUB_REPOSITORY"]
        self.base = "https://api.github.com/repos/" + self.repo
        self.upload = "https://uploads.github.com/repos/" + self.repo + "/releases/"

    def __call__(self, method, path, data=None, *, file=None):
        headers = {
            "Accept": "application/vnd.github+json",
            "Authorization": "Bearer " + os.environ["GH_TOKEN"],
            "Content-Type": "application/json",
        }
        payload = json.dumps(data).encode() if data is not None else None
        if file is not None:
            require(path.startswith(self.upload), "Unexpected asset endpoint")
            headers["Content-Type"] = "application/octet-stream"
            payload = file.read_bytes()
            url = path
        else:
            require(path.startswith("/"), "Expected repository API path")
            url = self.base + path
        request = Request(url, data=payload, method=method, headers=headers)
        with urlopen(request, timeout=90) as response:
            body = response.read()
            return json.loads(body) if body else None


def find_release(api, tag):
    page = 1
    while True:
        rows = api("GET", f"/releases?per_page=100&page={page}")
        for row in rows:
            if row["tag_name"] == tag:
                return row
        if len(rows) < 100:
            return None
        page += 1


def checked_assets(release, expected, complete):
    present = {asset["name"]: asset for asset in release["assets"]}
    require(len(present) == len(release["assets"]), "Duplicate release asset")
    require(present.keys() <= expected.keys(), "Unmanaged release assets")
    if complete:
        require(present.keys() == expected.keys(), "Incomplete release")
    for name, asset in present.items():
        size, digest = expected[name]
        require(asset["state"] == "uploaded" and asset["size"] == size
                and asset.get("digest") == digest, f"Unverified asset {name}")
    return present


def publish(api, directory: Path, version: str, build: str, sha: str, run_url: str) -> str:
    require(re.fullmatch(r"\d+(?:\.\d+){1,2}", version) and re.fullmatch(r"\d+", build),
            "Invalid bundle version")
    require(re.fullmatch("[0-9a-f]{40}", sha), "Expected a commit SHA")
    tag = f"v{version}-beta.{build}"
    stem = f"Tide-{version}-{build}"
    names = [f"{stem}-{suffix}" for suffix in ("Resign.ipa", "Unsigned.ipa", "AppGroup.zip")]
    expected = {}
    for name in names + ["SHA256SUMS.txt"]:
        file = directory / name
        require(file.is_file() and file.stat().st_size, f"Missing {name}")
        expected[name] = (file.stat().st_size, "sha256:" + hashlib.sha256(file.read_bytes()).hexdigest())
    manifest = (directory / "SHA256SUMS.txt").read_text(encoding="utf-8").splitlines()
    require(sorted(manifest) == sorted(expected[n][1][7:] + "  " + n for n in names),
            "SHA256SUMS.txt disagrees with the build")
    def check_tag(required=False):
        refs = api("GET", "/git/matching-refs/tags/" + tag)
        pinned = [ref["object"]["sha"] for ref in refs if ref["ref"] == "refs/tags/" + tag]
        require(pinned == [sha] or (not required and not pinned),
                "Tag missing or bound to a different commit")

    check_tag()
    release = find_release(api, tag)
    marker = f"<!-- tide-beta {sha} -->"
    if release is None:
        body = f"""**测试版 · 需要自行重签**。适用于 iOS / iPadOS 27.3 及以上。

- `{names[0]}` 供重签工具读取 App 群组权限，未使用个人证书。
- `{names[1]}` 为未签名原包。
- `{names[2]}` 含群组配置、重签说明和本地自检脚本。
- `SHA256SUMS.txt` 列出以上三份文件的 SHA-256。

请保留分享和实时活动扩展，主应用与分享扩展使用同一 `group.app.raysec.tide` 群组。
[查看构建、包体验证和后续模拟器测试]({run_url})。发布时模拟器测试可能仍在运行。

{marker}"""
        release = api("POST", "/releases", {
            "tag_name": tag, "target_commitish": sha, "draft": True, "prerelease": True,
            "make_latest": "false", "name": f"拾流 Tide {version} Beta {build}", "body": body,
        })
    require(release["prerelease"] and release["target_commitish"] == sha
            and marker in (release.get("body") or ""), "Refusing to touch a different release")
    path = "/releases/" + str(release["id"])
    if not release["draft"]:
        # A second build of the same commit can have different ZIP timestamps.
        # Never edit a public release. Require the original four uploaded assets.
        check_tag(required=True)
        original = {a["name"]: (a["size"], a.get("digest")) for a in release["assets"]}
        require(original.keys() == expected.keys() and all(
            size > 0 and re.fullmatch("sha256:[a-f0-9]{64}", digest or "")
            for size, digest in original.values()), "Published files incomplete")
        checked_assets(release, original, True)
        print("Existing verified beta retained. Public files are immutable.")
        return release["html_url"]
    def draft():
        current = api("GET", path)
        require(current["id"] == release["id"] and current["draft"]
                and current["prerelease"] and current["tag_name"] == tag
                and current["target_commitish"] == sha and marker in (current.get("body") or ""),
                "Draft identity changed")
        return current

    release = draft()
    base = release["upload_url"].split("{")[0]
    endpoint = urlsplit(base)
    require(endpoint.scheme == "https" and endpoint.netloc == "uploads.github.com"
            and not endpoint.query and not endpoint.fragment
            and re.fullmatch(r"/repos/[^/]+/[^/]+" + path + "/assets", endpoint.path),
            "Upload URL does not belong to the verified draft")
    # Only a zero-length, incomplete upload in this exact draft is replaceable.
    for asset in release["assets"]:
        if asset["name"] in expected and asset["state"] == "starter" and asset["size"] == 0:
            if any(a["id"] == asset["id"] and a["name"] == asset["name"]
                   and a["state"] == "starter" and a["size"] == 0 for a in draft()["assets"]):
                api("DELETE", "/releases/assets/" + str(asset["id"]))
    present = checked_assets(draft(), expected, False)
    for name in expected:
        if name not in present:
            draft()
            api("POST", base + "?name=" + name, file=directory / name)
    ready = draft()
    checked_assets(ready, expected, True)
    check_tag()
    api("PATCH", path, {"draft": False, "prerelease": True, "make_latest": "false"})
    public = api("GET", path)
    require(public["prerelease"] and not public["draft"] and public["tag_name"] == tag
            and public["target_commitish"] == sha, "Prerelease did not become public")
    checked_assets(public, expected, True)
    check_tag(required=True)
    return public["html_url"]


def main():
    from beta_assets import prepare
    require(os.environ["GITHUB_REF"] == "refs/heads/main", "Publish only from main")
    sha = os.environ["GITHUB_SHA"]
    api = GitHub()
    run = os.environ["GITHUB_RUN_ID"]
    run_url = f"https://github.com/{api.repo}/actions/runs/{run}"
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        version, build = prepare(Path("out"), folder)
        for attempt in range(4):
            try:
                url = publish(api, folder, version, build, sha, run_url)
                break
            except (URLError, TimeoutError, ConnectionError) as error:
                if attempt == 3 or isinstance(error, HTTPError) and error.code not in (408, 429, 500, 502, 503, 504):
                    raise
                print(f"Temporary GitHub error. Rechecking draft and assets (retry {attempt+1}).",
                      file=sys.stderr)
                time.sleep(5 * 2**attempt)
    print(url)
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as report:
        report.write(f"### [拾流 Tide {version} Beta {build}]({url})\n\n")
        report.write("已发布为预发布。两份 IPA 均需重签。模拟器测试结果见本次运行。\n")


if __name__ == "__main__":
    main()
