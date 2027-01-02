"""Fixture protocol checks only. This suite cannot supply a native Files pass."""
import importlib.util
import io
from contextlib import redirect_stdout
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from uuid import uuid4
from check_owned_files import check as audit
from make_fixtures import archive

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("proof_owned", ROOT/"Scripts/record-runtime-proof.py")
p = importlib.util.module_from_spec(spec)
spec.loader.exec_module(p)


class Owned(unittest.TestCase):
    def test_original_fixture_bytes_do_not_change(self):
        import hashlib
        self.assertEqual(hashlib.sha256(archive()).hexdigest(),
                         "9d73fb62e1deb82a131ae18c2dcd11f1b137c090ef57f20ce530f238043a831f")

    def test_same_name_distinct_pristine_contents(self):
        with tempfile.TemporaryDirectory() as d:
            docs = Path(d)/"Documents"; docs.mkdir()
            a = audit(docs, create=True)
            self.assertEqual(a["root"]["count"], 1)
            self.assertEqual(a["nested"]["count"], 3)
            self.assertNotEqual(a["root"]["sha256"],a["nested"]["sha256"])
            self.assertEqual(a["root"]["name"],a["nested"]["name"])
            self.assertEqual(a["nested"]["mode"], "0o444")
            self.assertEqual(audit(docs), a)
            with self.assertRaises(FileExistsError): audit(docs, create=True)
            root = docs/a["root"]["name"]
            nested = docs/"QA Documents/二级目录"/a["nested"]["name"]
            nested.chmod(0o644)
            with self.assertRaises(ValueError): audit(docs)
            nested.write_bytes(root.read_bytes());nested.chmod(0o444)
            with self.assertRaises(ValueError): audit(docs)
            nested.unlink();nested.symlink_to(root)
            with self.assertRaises(ValueError): audit(docs)

    def test_feature_cannot_substitute_for_any_original(self):
        self.assertNotIn("OwnedLocal",p.GROUPS)
        self.assertNotIn("OwnedLocal",p.SETUP)
        self.assertEqual(sum(p.GROUPS.values()), 8)
        self.assertEqual(len(p.SETUP), 2)
        with self.assertRaises(ValueError): p.aggregate([{"group":"OwnedLocal"}])

    def test_same_run_exact_result_update_and_negative_receipts(self):
        with tempfile.TemporaryDirectory() as d:
            # Use the production receipt reader, without an Apple runtime.
            old=Path.cwd()
            try:
                os.chdir(d)
                r=Path("out/record-import");r.mkdir(parents=True)
                uid=str(uuid4());ctx={"runID":"51","attempt":"1","source":"8"*40}
                with patch.dict(os.environ,GITHUB_RUN_ID="51",GITHUB_RUN_ATTEMPT="1",GITHUB_SHA="8"*40), \
                     patch.object(p,"checked_launch",return_value={"simulatorUDID":uid}):
                    feature={**ctx,"group":"OwnedLocal","simulatorUDID":uid,"osVersion":"27.3","osBuild":"24C64",
                             "architecture":"arm64","platform":"iOS Simulator","evidence":"xcresulttool-test-results-summary",
                             "passed":1,"skipped":0,"failed":0}
                    (r/"OwnedLocal-feature.json").write_text(json.dumps(feature))
                    (r/"OwnedLocal.txt").write_text("Test Case '-[TideViewerTests.RecordImportControls testOwnedRootBrowseGenuineExport]' passed (60.002 seconds).\n")
                    docs=Path("fixture/Documents");docs.mkdir(parents=True)
                    checked=audit(docs,create=True)
                    for mode in ("before","after"):
                        (r/("OwnedLocal-"+mode+".json")).write_text(json.dumps(checked))
                    (r/"OwnedLocal-export.json").write_text(json.dumps(dict(source="Tide record export UI",
                                      headerAndChecksumVerified=True,syntheticRows=2)))
                    with redirect_stdout(io.StringIO()): p.main(["proof","owned"])
                    result=json.loads((r/"owned-feature-acceptance.json").read_text())
                    self.assertEqual(result["originalFilesCasesProven"],0)
                    (r/"owned-feature-acceptance.json").unlink()
                    for key,wrong in (("osBuild","wrong"),("source","9"*40),("failed",1),("skipped",1)):
                        (r/"OwnedLocal-feature.json").write_text(json.dumps(dict(feature,**{key:wrong})))
                        with self.assertRaises(ValueError):p.main(["proof","owned"])
                    (r/"OwnedLocal-feature.json").write_text(json.dumps(feature))
                    (r/"OwnedLocal.txt").write_text("test passed")
                    with self.assertRaises(ValueError):p.main(["proof","owned"])
                    self.assertFalse((r/"owned-feature-acceptance.json").exists())
            finally:os.chdir(old)

    def test_control_is_never_an_import_result(self):
        u=str(uuid4()); receipt={"simulatorUDID":u}
        conf={"device":{"platform":"iOS Simulator","architecture":"arm64","osVersion":"27.3","osBuildNumber":"24C64","deviceId":u.upper()}}
        summary={"devicesAndConfigurations":[conf],"totalTestCount":1,"result":"Passed","passedTests":1,"skippedTests":0,"failedTests":0,"expectedFailures":0}
        logs="TIDEFILES cross-process-only same-owned-document-visible; not-imported"
        logs+="\nTest Case '-[TideViewerTests.RecordImportControls testStandaloneFilesSeesSameOwnedBackup]' passed (6.720 seconds)."
        o=p.control_report(summary,receipt,logs,0)
        self.assertTrue(o["systemFilesRowVisible"])
        self.assertFalse(o["importAttempted"] or o["originalProductPass"])
        for result,log,exit_code in ((summary,"",0),(summary,logs,1),(dict(summary,failedTests=1),logs,0)):
            self.assertEqual(p.control_report(result,receipt,log,exit_code)["conclusion"],"not-demonstrated")
        conf["device"]["deviceId"]=str(uuid4())
        with self.assertRaises(ValueError): p.control_report(summary,receipt,logs,0)

    def test_real_native_plan_order_and_unchanged_limits(self):
        shell=(ROOT/"Scripts/record-import-check.sh").read_text(); wf=(ROOT/".github/workflows/record-import-273.yml").read_text()
        self.assertLess(shell.index("run_group OwnedLocal "),shell.index("run_group ExternalFiles "))
        for grp in ("ExternalFiles","OriginalFiles","ExportShelf","DocumentOpen","Legacy","ExportFiles"):
            self.assertIn("run_group "+grp+" ",shell)
        self.assertIn("IndependentFiles.xcresult",shell)
        self.assertIn("TIDE_COMPARE_OWN_PROVIDER: '1'",wf)
        self.assertIn("timeout-minutes: 118",wf)
        self.assertIn("timeout-minutes: 42",wf)
        self.assertIn("timeout-minutes: 180",wf)
        self.assertIn("[verify-tide74-owned-first]",wf)
        self.assertIn("github.event.created && !github.event.forced",wf)
        self.assertIn("3b44fca02dac0e8cdd366df4d4d0e561b93973e8",wf)
