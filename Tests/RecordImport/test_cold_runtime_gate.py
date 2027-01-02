"""The cold prerequisite must never count as any product acceptance case."""
import importlib.util
from pathlib import Path
import unittest

SCRIPT = Path(__file__).resolve().parents[2] / "Scripts" / "record-cold-prerequisite.py"
spec = importlib.util.spec_from_file_location("cold", SCRIPT)
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)

class ColdGate(unittest.TestCase):
    method = "testCrossContainerCopyAndOpenInPlace"
    def entry(self, text, audited=True):
        return gate.inspect("ExternalFiles", text, audited)
    @property
    def start(self):
        return "Test Case '-[TideViewerTests.RecordImportControls " + self.method + "]' started."
    marker = "TIDEFILES first-verified-row Tide QA Backups | TideExternalCopy"
    def test_fixture_must_have_published_and_passed_audit(self):
        self.assertEqual(self.entry(self.start+"\n"+self.marker, False)["stage"], "external-fixture-unavailable")
    def test_scoped_case_entry_required(self):
        for text in (self.marker,
                     self.start.replace(self.method,"testOther")+"\n"+self.marker,
                     self.start+"\n"+self.start.replace("started.", "failed")+"\n"+self.marker,
                     self.start+"\n"+self.marker.replace(" QA"," wrong QA"),
                     self.start+"\n"+self.marker.replace("Copy","Original"),
                     self.start+"\nTIDEFILES missing-folder-Tide QA Backups\n"+self.marker,
                     self.start+"\n"+self.start+"\n"+self.marker):
            with self.subTest(text=text):
                self.assertEqual(self.entry(text)["status"], "blocked")
    def test_first_visible_file_is_not_a_product_pass(self):
        self.assertEqual(self.entry(self.start+"\n"+self.marker),
                         dict(status="ready",stage="native-file-visible",productOutcome="not-established"))
    def test_native_origin_case_needs_its_own_document(self):
        base=self.start.replace(self.method,"testOriginalPickerDiscardsPreviewWithoutWriting")
        self.assertEqual(gate.inspect("OriginalFiles",base+"\n"+self.marker,True)["status"],"blocked")
        self.assertEqual(gate.inspect("OriginalFiles",base+"\nTIDEFILES first-verified-row Tide/记录备份 | TidePickerValid",False)["status"],"ready")

class CompactFailureEvidence(unittest.TestCase):
    def setUp(self):
        path = SCRIPT.with_name("record-files-diagnostics.py")
        spec = importlib.util.spec_from_file_location("diag", path)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        self.extract = module.extract

    def test_preserve_first_bounded_ui_excerpt_only(self):
        lines = ["unrelated host log", "TIDEFILES file-enabled-in-verified-folder X",
                 "TIDEFILES missing-local-provider-root", "bar: example",
                 "provider: com.apple.FileProvider.LocalStorage", "Query chain:", "unrelated tail"]
        self.assertEqual(self.extract(lines), "\n".join(lines[2:5]))
        self.assertEqual(self.extract(lines[:2]), "")
        self.assertLessEqual(len(self.extract(lines, limit=33)), 33)
