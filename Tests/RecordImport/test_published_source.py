"""Portable tests of the *evidence* guard, not substitutes for Apple Files."""
import json
import tempfile
import unittest
import hashlib
from pathlib import Path
from check_published_source import check, STEMS, SHELF
from make_fixtures import archive


class PublicationAudit(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.tmp = Path(scratch.name)
        self.data = self.tmp/"device/data"
        self.sender = self.data/"Apps/Sender"
        self.target = self.data/"Apps/Tide"
        self.published = self.data/"Provider"/SHELF
        self.published.mkdir(parents=True)
        self.support = self.sender/"Library/Application Support"
        self.support.mkdir(parents=True)
        local = self.target/"Documents/记录备份/TidePickerValid.tidebackup"
        local.parent.mkdir(parents=True)
        self.content = archive()
        local.write_bytes(self.content)
        self.record = {"destination":str(self.published), "folder":SHELF, "count":len(STEMS),
                       "sha256":hashlib.sha256(self.content).hexdigest()}
        self.write_receipt()
        for stem in STEMS:
            f = self.published/(stem+".tidebackup")
            f.write_bytes(self.content)
            f.chmod(0o444)

    def write_receipt(self):
        (self.support/"qa-publication.json").write_text(json.dumps(self.record))

    def audit(self):
        return check(self.data, self.sender, self.target)

    def test_external_same_bytes(self):
        self.assertEqual(self.audit()["published_by"],"system-export")
        self.assertEqual(len(self.audit()["files"]),3)

    def test_not_inside_source_app(self):
        f=self.sender/SHELF;self.published.rename(f);self.record['destination']=str(f)
        self.write_receipt()
        with self.assertRaises(AssertionError): self.audit()

    def test_not_inside_target_app(self):
        f=self.target/SHELF;self.published.rename(f);self.record['destination']=str(f)
        self.write_receipt()
        with self.assertRaises(AssertionError): self.audit()

    def test_not_outside_simulator(self):
        f=self.tmp/SHELF;self.published.rename(f);self.record['destination']=str(f)
        self.write_receipt()
        with self.assertRaises(AssertionError): self.audit()

    def test_changed_bytes(self):
        f=self.published/(STEMS[0]+".tidebackup");f.chmod(0o644);f.write_bytes(b'not the original');f.chmod(0o444)
        with self.assertRaises(AssertionError): self.audit()

    def test_writable_or_link(self):
        f=self.published/(STEMS[0]+".tidebackup");f.chmod(0o644)
        with self.assertRaises(AssertionError): self.audit()
        f.unlink();f.symlink_to(self.published/(STEMS[1]+".tidebackup"))
        with self.assertRaises(AssertionError): self.audit()
