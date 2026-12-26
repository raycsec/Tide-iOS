"""Offline GitHub Releases tests against a supplied Scripts/publish_beta.py."""
from contextlib import ExitStack, redirect_stdout
from copy import deepcopy
from hashlib import sha256
from io import StringIO
from pathlib import Path
from unittest.mock import patch
import argparse
import importlib.util
import os
import tempfile
import unittest

from release_fake import BadRequest, InterruptedUpload, Releases, REPO, WEB

VERSION, BUILD = "1.8.1", "64"
TAG, SHA, OTHER = "v1.8.1-beta.64", "a" * 40, "b" * 40
RUN = WEB + "/actions/runs/4242"
MARKER = "<!-- tide-beta " + SHA + " -->"
FILES = ("Tide-1.8.1-64-Resign.ipa", "Tide-1.8.1-64-Unsigned.ipa", "Tide-1.8.1-64-AppGroup.zip")
SUMS = "SHA256SUMS.txt"
REFS = "/git/matching-refs/tags/" + TAG


def fixture(folder, salt=b"alpha"):
    # Opaque offline bytes test the release layer, not code-signing or IPA validity.
    blobs = {n: b"synthetic-only:" + n.encode() + b":" + salt for n in FILES}
    blobs[SUMS] = "".join(sha256(b).hexdigest() + "  " + n + "\n" for n, b in blobs.items()).encode()
    for name, blob in blobs.items():
        (folder / name).write_bytes(blob)
    return blobs


def offline(*_args, **_kwargs):
    raise BadRequest("network use is forbidden in these tests")


class Beta(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="mock-release-")
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)
        self.files = fixture(self.folder)
        self.api = Releases(self.folder)
        self.stable = self.api.seed("v1.8.1", OTHER, prerelease=False, body="published stable")
        self.stable_asset = self.api.add_asset(self.stable, "stable.bin", b"stable")
        self.protected = deepcopy(self.stable)

    def tearDown(self):
        self.assertEqual(self.api.releases[self.stable["id"]], self.protected)
        self.assertEqual(self.api.refs["v1.8.1"], OTHER)
        self.assertEqual(self.api.contents[self.stable_asset["id"]], b"stable")
        for event, tag, private in self.api.events:
            if event == "inspect":
                continue
            self.assertEqual(tag, TAG, "another release was modified")
            if event in ("upload", "delete-asset", "create"):
                self.assertTrue(private, "a public release was modified")
        for method, path, data, _ in self.api.writes:
            if method == "PATCH" or path == "/releases":
                self.assertIs(data.get("prerelease"), True)
                self.assertEqual(data.get("make_latest"), "false")

    def run_publish(self, **changes):
        inputs = dict(directory=self.folder, version=VERSION, build=BUILD, sha=SHA, run_url=RUN)
        inputs.update(changes)
        with redirect_stdout(StringIO()):
            return publisher.publish(self.api, **inputs)

    def draft(self):
        return self.api.seed(TAG, SHA, draft=True, body=MARKER)

    def refused(self, **changes):
        before = deepcopy(self.api.publications)
        with self.assertRaises(ValueError):
            self.run_publish(**changes)
        self.assertEqual(before, self.api.publications, "even a briefly public bad build is a failure")

    def verify(self, url):
        self.assertEqual(url, WEB + "/releases/tag/" + TAG)
        rows = self.api.by_tag(TAG)
        self.assertEqual(len(rows), 1)
        self.assertEqual(self.api.refs[TAG], SHA)
        self.assertEqual(len(self.api.publications), 1)
        release = self.api.publications[0]
        self.assertFalse(release["draft"])
        self.assertTrue(release["prerelease"])
        self.assertEqual(release["target_commitish"], SHA)
        self.assertEqual(rows[0], release)
        self.assertIn(MARKER, release["body"])
        self.assertCountEqual([a["name"] for a in release["assets"]], self.files)
        for a in release["assets"]:
            content = self.files[a["name"]]
            self.assertEqual(self.api.contents[a["id"]], content)
            self.assertEqual(a["digest"], "sha256:" + sha256(content).hexdigest())
            self.assertEqual(a["size"], len(content))
            self.assertEqual(a["state"], "uploaded")

    def test_draft_verified_before_publication_and_tag_reread(self):
        self.verify(self.run_publish())
        row = self.api.by_tag(TAG)[0]
        self.assertIn(RUN, row["body"])
        self.assertEqual(self.api.uploaded, list(self.files))
        paths = [(method, path) for method, path, *_ in self.api.calls]
        resource = "/releases/" + str(row["id"])
        change = paths.index(("PATCH", resource))
        last_file = max(i for i, p in enumerate(paths) if p == ("POST", resource + "/assets"))
        self.assertIn(("GET", REFS), paths[:paths.index(("POST", "/releases"))])
        self.assertIn(("GET", resource), paths[last_file + 1:change])
        self.assertIn(("GET", REFS), paths[last_file + 1:change])
        self.assertIn(("GET", resource), paths[change + 1:])
        self.assertIn(("GET", REFS), paths[change + 1:])

    def test_preexisting_exact_tag_for_same_sha_is_accepted(self):
        self.api.refs[TAG] = SHA
        self.api.refs[TAG + "0"] = OTHER
        self.verify(self.run_publish())
        self.assertEqual(self.api.refs[TAG + "0"], OTHER)

    def test_draft_must_not_send_files_to_stable_upload_url(self):
        draft = self.draft()
        draft["upload_url"] = self.stable["upload_url"]
        self.refused()
        self.assertFalse(self.api.writes)

    def test_public_retry_and_rebuilt_zip_are_read_only(self):
        self.verify(self.run_publish())
        before = deepcopy(self.api.writes)
        self.verify(self.run_publish())
        fixture(self.folder, b"different timestamps")
        self.verify(self.run_publish(run_url=RUN + "0"))
        self.assertEqual(self.api.writes, before)

    def test_retry_uploads_only_missing_draft_files(self):
        def stop(api, method, path, query):
            if method == "POST" and path.endswith("/assets") and len(api.uploaded) == 2:
                raise InterruptedUpload("interrupted third upload")
        self.api.before = stop
        with self.assertRaises(InterruptedUpload):
            self.run_publish()
        self.assertFalse(self.api.publications)
        self.assertNotIn(TAG, self.api.refs)
        before = self.api.by_tag(TAG)[0]
        saved = deepcopy(before["assets"])
        self.api.before = None
        self.verify(self.run_publish())
        self.assertEqual(before["assets"][:2], saved)
        self.assertCountEqual(self.api.uploaded, self.files)

    def test_lost_upload_acknowledgment_does_not_duplicate_asset(self):
        def stop(api, method, path, data):
            if method == "POST" and path.endswith("/assets"):
                raise TimeoutError("server stored upload but response was lost")
        self.api.respond = stop
        with self.assertRaises(TimeoutError):
            self.run_publish()
        self.assertFalse(self.api.publications)
        self.api.respond = None
        self.verify(self.run_publish())
        self.assertCountEqual(self.api.uploaded, self.files)

    def test_lost_publish_acknowledgment_is_read_only_on_retry(self):
        def stop(api, method, path, data):
            if method == "PATCH":
                raise TimeoutError("publication already committed")
        self.api.respond = stop
        with self.assertRaises(TimeoutError):
            self.run_publish()
        writes = deepcopy(self.api.writes)
        self.api.respond = None
        self.verify(self.run_publish())
        self.assertEqual(self.api.writes, writes)

    def test_only_empty_owned_starter_can_be_recovered(self):
        draft = self.draft()
        self.api.add_asset(draft, FILES[0], self.files[FILES[0]])
        item = self.api.add_asset(draft, FILES[1], b"", state="starter")
        self.verify(self.run_publish())
        self.assertNotIn(item["id"], self.api.contents)
        self.assertEqual(self.api.uploaded, list(FILES[1:]) + [SUMS])
        self.assertEqual(sum(m == "DELETE" for m, *_ in self.api.calls), 1)

    def test_conflicting_draft_bytes_same_name_same_size(self):
        draft = self.draft()
        self.api.add_asset(draft, FILES[0], b"x" * len(self.files[FILES[0]]))
        old = deepcopy(draft)
        self.refused()
        self.assertEqual(old, draft)
        self.assertFalse(self.api.writes)

    def test_same_tag_different_pinned_sha_fails_without_writes(self):
        self.api.refs[TAG] = OTHER
        self.refused()
        self.assertFalse(self.api.writes)
        self.assertEqual(self.api.refs[TAG], OTHER)

    def test_foreign_identity_and_stable_are_untouched(self):
        draft = self.draft()
        for field, value in (("prerelease", False), ("body", None), ("target_commitish", OTHER)):
            with self.subTest(field=field):
                keep = draft[field]
                draft[field] = value
                self.refused()
                self.assertFalse(self.api.writes)
                draft[field] = keep
        draft.update(prerelease=False, draft=False)
        self.api.refs[TAG] = SHA
        self.refused()
        self.assertFalse(self.api.writes)

    def test_similar_tag_and_paginated_draft(self):
        draft = self.draft()
        for i in range(105):
            self.api.seed(TAG + str(i), OTHER, prerelease=False)
        self.verify(self.run_publish())
        self.assertEqual(self.api.by_tag(TAG)[0]["id"], draft["id"])
        self.assertTrue(any(q.get("page") == ["2"] for m, p, _, q in self.api.calls if m == "GET" and p == "/releases"))
        self.assertNotIn("create", [e[0] for e in self.api.events])

    def test_local_manifest_and_inputs_checked_before_any_call(self):
        for options in (dict(version="1.8-beta"), dict(build="64/test"), dict(sha="a"*39), dict(sha="F"*40)):
            with self.subTest(options=options):
                self.refused(**options)
        missing = self.folder / "missing"
        missing.mkdir()
        self.refused(directory=missing)
        for name, payload in ((FILES[0], b""), (FILES[1], b"altered"),
                              (SUMS, self.files[SUMS] * 2), (SUMS, b"bad\n")):
            with self.subTest(file=name):
                (self.folder / name).write_bytes(payload)
                self.refused()
                (self.folder / name).write_bytes(self.files[name])
        self.assertFalse(self.api.calls)

    def test_unknown_or_duplicate_draft_assets_fail_closed(self):
        draft = self.draft()
        saved = self.api.add_asset(draft, FILES[0], self.files[FILES[0]])
        for name, state, payload in (("notes.txt", "uploaded", b"x"), ("other", "starter", b""),
                                     (FILES[0], "uploaded", self.files[FILES[0]]), (FILES[1], "starter", b"partial")):
            with self.subTest(name=name):
                self.api.add_asset(draft, name, payload, state)
                self.refused()
                self.assertFalse(self.api.writes)
                draft["assets"] = [saved]
    def test_server_side_verification_failures_never_expose_draft(self):
        draft = self.draft()
        for name in FILES:
            self.api.add_asset(draft, name, self.files[name])
        cases = {
            "no digest": lambda a: a[0].pop("digest"),
            "wrong digest": lambda a: a[0].update(digest="sha256:" + "0" * 64),
            "wrong size": lambda a: a[0].update(size=1),
            "unfinished": lambda a: a[0].update(state="processing"),
            "missing": lambda a: a.pop(),
            "duplicate": lambda a: a.append(a[0]),
            "unknown": lambda a: a[0].update(name="unrelated"),
        }
        for label, mutate in cases.items():
            def corrupt(api, method, path, data):
                if (method == "GET" and path == "/releases/" + str(draft["id"])
                        and len(data["assets"]) == len(self.files)):
                    mutate(data["assets"])
            self.api.respond = corrupt
            with self.subTest(defect=label):
                writes = len(self.api.writes)
                self.refused()
                self.assertTrue(draft["draft"])
                self.assertEqual([m for m, *_ in self.api.writes[writes:]], ["POST"])
                uploaded = draft["assets"].pop()
                self.assertEqual(uploaded["name"], SUMS)
                del self.api.contents[uploaded["id"]]

    def test_server_upload_digest_mismatch_retains_private_draft(self):
        def corrupt(api, method, path, result):
            if method == "POST" and path.endswith("/assets"):
                api.by_tag(TAG)[0]["assets"][-1]["digest"] = "sha256:" + "f"*64
        self.api.respond = corrupt
        self.refused()
        self.assertTrue(self.api.by_tag(TAG)[0]["draft"])
        self.assertNotIn(TAG, self.api.refs)

    def test_draft_published_as_stable_by_another_writer(self):
        draft = self.draft()
        existing = self.api.add_asset(draft, FILES[0], b"", state="starter")
        def promote(api, method, path, result):
            if method == "GET" and path == "/releases":
                draft.update(draft=False, prerelease=False)
                api.refs[TAG] = SHA
        self.api.respond = promote
        self.refused()
        self.assertIn(existing, draft["assets"])
        self.assertFalse(self.api.writes)

    def test_finishing_starter_is_not_deleted(self):
        draft = self.draft()
        name = FILES[0]
        item = self.api.add_asset(draft, name, b"", state="starter")
        def finish(api, method, path, result):
            if method == "GET" and path == "/releases/" + str(draft["id"]):
                item.update(state="uploaded", size=len(self.files[name]),
                            digest="sha256:" + sha256(self.files[name]).hexdigest())
                api.contents[item["id"]] = self.files[name]
                api.respond = None
        self.api.respond = finish
        self.verify(self.run_publish())
        self.assertIn(item, draft["assets"])
        self.assertNotIn(name, self.api.uploaded)
        self.assertNotIn("DELETE", [m for m, *_ in self.api.calls])

    def test_tag_moves_while_uploading(self):
        def move(api, method, path, result):
            if method == "POST" and path.endswith("/assets"):
                api.refs[TAG] = OTHER
        self.api.respond = move
        self.refused()
        self.assertTrue(self.api.by_tag(TAG)[0]["draft"])
        self.assertEqual(self.api.refs[TAG], OTHER)

    def test_moved_or_missing_tag_after_patch_is_not_reported_as_success(self):
        def move(api, method, path, result):
            if method == "PATCH":
                del api.refs[TAG]
        self.api.respond = move
        # A third party modified the ref after publication. Never silently
        # claim success or modify the public release to compensate.
        with self.assertRaises(ValueError):
            self.run_publish()
        self.assertEqual(len(self.api.publications), 1)
        writes = deepcopy(self.api.writes)
        self.api.respond = None
        self.refused()
        self.assertEqual(self.api.writes, writes)

    def test_wrong_data_after_patch_is_not_reported_as_success(self):
        def stale_response(api, method, path, response):
            if method == "GET" and path.startswith("/releases/") and api.publications:
                response["assets"][0]["digest"] = "sha256:" + "0" * 64
        self.api.respond = stale_response
        with self.assertRaises(ValueError):
            self.run_publish()
        self.assertEqual(len(self.api.publications), 1)
        self.api.respond = None
        writes = deepcopy(self.api.writes)
        self.verify(self.run_publish())
        self.assertEqual(self.api.writes, writes)

    def test_public_release_requires_complete_valid_metadata(self):
        self.verify(self.run_publish())
        before = deepcopy(self.api.writes)
        row = self.api.by_tag(TAG)[0]
        complete = deepcopy(row["assets"])
        for label, change in (("missing", lambda a: a.pop()),("invalid", lambda a: a[0].update(digest="bad")),
                              ("empty", lambda a: a[0].update(size=0)),("duplicate", lambda a: a.append(a[0])),
                              ("pending", lambda a: a[0].update(state="starter"))):
            with self.subTest(label=label):
                row["assets"] = deepcopy(complete)
                change(row["assets"])
                self.refused()
                self.assertEqual(self.api.writes, before)


def main():
    global publisher
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("project", type=Path, help="Unpacked Tide root or the publish_beta.py file")
    source = parser.parse_args().project.resolve()
    if source.is_dir():
        source = source / "Scripts" / "publish_beta.py"
    spec = importlib.util.spec_from_file_location("_tide_publish_fixture", source)
    publisher = importlib.util.module_from_spec(spec)
    clean = {k: os.environ[k] for k in ("TEMP", "TMP", "TMPDIR", "SystemRoot") if k in os.environ}
    clean["GITHUB_REPOSITORY"] = REPO
    with ExitStack() as stack:
        stack.enter_context(patch.dict(os.environ, clean, clear=True))
        for member in ("socket.create_connection", "socket.getaddrinfo", "socket.socket.connect",
                       "socket.socket.connect_ex", "urllib.request.urlopen", "subprocess.Popen", "os.system"):
            stack.enter_context(patch(member, offline))
        spec.loader.exec_module(publisher)
        suite = unittest.defaultTestLoader.loadTestsFromTestCase(Beta)
        results = unittest.TextTestRunner(verbosity=2).run(suite)
        if not results.wasSuccessful():
            raise SystemExit(1)
        print(f"PASS: {results.testsRun} offline release scenarios, no GitHub calls")


if __name__ == "__main__":
    main()
