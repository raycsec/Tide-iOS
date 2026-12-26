"""Small in-memory HTTP contract for the GitHub Releases calls used by Tide."""
from copy import deepcopy
from hashlib import sha256
from pathlib import Path
import re
from urllib.parse import parse_qs, quote, unquote, urlsplit

REPO = "offline-fixture/tide"
WEB = "https://github.com/" + REPO
UPLOAD = "https://uploads.github.com/repos/" + REPO


class BadRequest(BaseException):
    """A test-double protocol bug must never count as a successful refusal."""


class InterruptedUpload(RuntimeError):
    pass


class Releases:
    def __init__(self, directory):
        self.directory = Path(directory).resolve()
        self.releases = {}
        self.refs = {}
        self.contents = {}
        self.calls = []
        self.events = []
        self.publications = []
        self.uploaded = []
        self.before = None
        self.respond = None
        self.next_asset = 1001

    def seed(self, tag, sha, *, draft=False, prerelease=True, name=None, body=""):
        rid = max(self.releases, default=0) + 1
        row = {
            "id": rid, "name": name or tag, "tag_name": tag, "target_commitish": sha,
            "body": body, "draft": draft, "prerelease": prerelease, "assets": [],
            "html_url": WEB + "/releases/tag/" + quote(tag, safe=""),
            "upload_url": UPLOAD + f"/releases/{rid}/assets" + "{?name,label}",
            "url": f"https://api.github.com/repos/{REPO}/releases/{rid}",
        }
        self.releases[rid] = row
        if not draft:
            self.refs[tag] = sha
        return row

    def add_asset(self, release, name, payload, state="uploaded"):
        aid = self.next_asset
        self.next_asset += 1
        asset = {
            "id": aid, "name": name, "state": state, "size": len(payload),
            "digest": "sha256:" + sha256(payload).hexdigest(),
            "browser_download_url": WEB + "/releases/download/" + release["tag_name"] + "/" + quote(name),
        }
        self.contents[aid] = bytes(payload)
        release["assets"].append(asset)
        return asset

    def by_tag(self, tag):
        return [x for x in self.releases.values() if x["tag_name"] == tag]

    def ref(self, name):
        return {"ref": "refs/tags/" + name,
                "object": {"type": "commit", "sha": self.refs[name]}}

    @property
    def writes(self):
        return [item for item in self.calls if item[0] != "GET"]

    def __call__(self, method, path, data=None, *, file=None):
        parsed = urlsplit(path)
        location = parsed.path
        query = parse_qs(parsed.query)
        if parsed.scheme or parsed.netloc:
            if not path.startswith(UPLOAD + "/") or method != "POST" or parsed.fragment:
                raise BadRequest("unexpected absolute URL, host or upload method")
            location = location.removeprefix("/repos/" + REPO)
        elif not location.startswith("/") or file is not None:
            raise BadRequest("expected a repository-relative path or an absolute upload URL")
        if data is not None and not isinstance(data, dict):
            raise BadRequest("release JSON must be an object")
        request = (method, location, deepcopy(data), deepcopy(query))
        self.calls.append(request)
        if self.before:
            self.before(self, method, location, query)
        response = self._handle(method, location, query, data, file)
        result = deepcopy(response)
        if self.respond:
            self.respond(self, method, location, result)
        return result

    def _handle(self, method, path, query, data, file):
        if method == "GET" and path == "/releases":
            page = int(query.get("page", ["1"])[0])
            count = int(query.get("per_page", ["30"])[0])
            if page < 1 or not 1 <= count <= 100:
                raise BadRequest("invalid pagination")
            start = (page - 1) * count
            return list(reversed(list(self.releases.values())))[start:start + count]
        if method == "GET" and path.startswith("/git/matching-refs/tags/"):
            prefix = unquote(path.removeprefix("/git/matching-refs/tags/"))
            return [self.ref(t) for t in sorted(self.refs) if t.startswith(prefix)]
        if method == "POST" and path == "/releases":
            if not data or not data.get("tag_name") or not data.get("target_commitish"):
                raise BadRequest("missing release tag or target")
            tag = data["tag_name"]
            self.events.append(("create", tag, data.get("draft", False)))
            if self.by_tag(tag):
                raise BadRequest("attempted to create a duplicate release")
            row = self.seed(tag, data["target_commitish"], draft=data.get("draft", False),
                            prerelease=data.get("prerelease", False), name=data.get("name"), body=data.get("body", ""))
            if not row["draft"]:
                self.publications.append(deepcopy(row))
            return row
        match = re.fullmatch(r"/releases/([0-9]+)(/assets)?", path)
        if match:
            rid = int(match.group(1))
            row = self.releases.get(rid)
            if not row:
                raise BadRequest("release not found")
            if method == "GET":
                self.events.append(("inspect", row["tag_name"], row["draft"]))
                return row["assets"] if match.group(2) else row
            if method == "POST" and match.group(2):
                names = query.get("name", [])
                if len(names) != 1 or not isinstance(file, Path) or file.resolve().parent != self.directory:
                    raise BadRequest("missing file, wrong directory or upload name")
                name = names[0]
                if name != file.name or any(a["name"] == name for a in row["assets"]):
                    raise BadRequest("renamed upload or duplicate asset")
                self.uploaded.append(name)
                self.events.append(("upload", row["tag_name"], row["draft"]))
                return self.add_asset(row, name, file.read_bytes())
            if method == "PATCH" and not match.group(2):
                if not data:
                    raise BadRequest("empty release patch")
                was_draft = row["draft"]
                for key in ("draft", "prerelease", "target_commitish", "tag_name", "body", "name"):
                    if key in data:
                        row[key] = data[key]
                self.events.append(("patch", row["tag_name"], row["draft"]))
                if was_draft and not row["draft"]:
                    self.refs.setdefault(row["tag_name"], row["target_commitish"])
                    self.publications.append(deepcopy(row))
                return row
        match = re.fullmatch(r"/releases/assets/([0-9]+)", path)
        if method == "DELETE" and match:
            aid = int(match.group(1))
            for row in self.releases.values():
                asset = next((a for a in row["assets"] if a["id"] == aid), None)
                if asset:
                    self.events.append(("delete-asset", row["tag_name"], row["draft"]))
                    row["assets"].remove(asset)
                    self.contents.pop(aid)
                    return {}
        raise BadRequest(f"unexpected API method or route: {method} {path}")
