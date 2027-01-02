"""Offline acceptance of admission/fail-closed logic. Never downloads or boots iOS."""
import copy
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
from tempfile import TemporaryDirectory
import json
import sys
import time
import unittest
from uuid import uuid4

ROOT = Path(__file__).resolve().parents[2]
def module(name):
    spec = spec_from_file_location(name, ROOT / "Scripts" / (name + ".py"))
    m = module_from_spec(spec); spec.loader.exec_module(m); return m
admit, proof = module("record-runtime273"), module("record-runtime-proof")

REG = {"runtimes": [{"identifier": admit.RUNTIME, "isAvailable": True, "buildversion": admit.BUILD,
                     "version": admit.VERSION}]}
ABSENT = {"runtimes": [{"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-2", "isAvailable": True,
                        "buildversion": "24B8117", "version": "27.2"}]}
SPARE = {"workspace": 44*admit.GIB, "library": 54*admit.GIB, "runnerTemp": 42*admit.GIB,
         "homeLibrary": 42*admit.GIB}


class RuntimeAdmission(unittest.TestCase):
    def test_host_private_rerun_or_wrong_ref(self):
        with TemporaryDirectory() as tmp:
            receipt = Path(tmp) / "event"
            event = {"repository":{"private":False, "full_name":"raycsec/Tide-iOS"}}
            receipt.write_text(json.dumps(event))
            env = {"GITHUB_ACTIONS":"true", "RUNNER_ENVIRONMENT":"github-hosted", "RUNNER_OS":"macOS",
                   "RUNNER_ARCH":"ARM64", "GITHUB_REPOSITORY":"raycsec/Tide-iOS", "GITHUB_REF_NAME":admit.BRANCH,
                   "GITHUB_EVENT_NAME":"push", "GITHUB_RUN_ATTEMPT":"1", "GITHUB_EVENT_PATH":str(receipt)}
            admit.checked_host(env, "Darwin", "arm64")
            for field, wrong in (("RUNNER_ENVIRONMENT","self-hosted"), ("GITHUB_REF_NAME","main"),
                                 ("RUNNER_ARCH","X64"), ("GITHUB_RUN_ATTEMPT","2"),
                                 ("GITHUB_REPOSITORY","another/repo"), ("GITHUB_EVENT_NAME","workflow_dispatch")):
                with self.subTest(field=field), self.assertRaises(admit.Blocked):
                    admit.checked_host(dict(env, **{field:wrong}),"Darwin","arm64")
            event["repository"]["private"] = True;receipt.write_text(json.dumps(event))
            with self.assertRaises(admit.Blocked):
                admit.checked_host(env,"Darwin","arm64")

    def test_refuse_beta_unavailable_or_ambiguous(self):
        self.assertFalse(admit.installed(ABSENT));self.assertTrue(admit.installed(REG))
        for change in ({"buildversion":"24C5037i"}, {"version":"27.2"}, {"isAvailable":False}):
            invalid = copy.deepcopy(REG); invalid["runtimes"][0].update(change)
            with self.assertRaises(admit.Blocked):
                admit.installed(invalid)
        with self.assertRaises(admit.Blocked):
            admit.installed({"runtimes":REG["runtimes"]*2})

    def test_one_shared_volume_under_floor_prevents_any_download(self):
        report, calls = {}, []
        with TemporaryDirectory() as tmp, self.assertRaisesRegex(admit.Blocked, "free-space"):
            admit.provision(report,tmp,lambda:dict(SPARE,library=14*admit.GIB),lambda:ABSENT,
                            lambda *args: calls.append(args))
        self.assertEqual(calls,[]);self.assertEqual(report["downloadAttempts"], 0)

    def test_preinstalled_does_not_download_or_even_create_export_directory(self):
        report, calls = {}, []
        with TemporaryDirectory() as tmp:
            admit.provision(report,tmp,lambda:{"workspace":13*admit.GIB},lambda:REG,lambda *args:calls.append(args))
            self.assertEqual(list(Path(tmp).iterdir()),[])
        self.assertEqual(calls,[]);self.assertTrue(report["alreadyInstalled"])

    def test_one_export_one_import_no_file_in_workspace(self):
        report,calls,state = {},[],[ABSENT]
        with TemporaryDirectory() as tmp:
            def run(args,stage,ceiling,space):
                calls.append(stage)
                self.assertIn(stage, ("download","import"));self.assertLessEqual(ceiling,24*60)
                if stage == "download":
                    self.assertIn("arm64",args);self.assertIn("27.3",args)
                    Path(args[-1],"official-test-only.dmg").write_text("test fixture, not a runtime")
                else:
                    self.assertTrue(Path(args[-1]).is_file());state[0] = REG
            admit.provision(report,tmp,lambda:SPARE,lambda:state[0],run)
            self.assertEqual(list(Path(tmp).iterdir()),[])
        self.assertEqual(calls,["download","import"])
        self.assertEqual((report["downloadAttempts"], report["importAttempts"]), (1,1))

    def test_failed_export_never_imports_or_retries(self):
        report,calls={},[]
        with TemporaryDirectory() as tmp:
            def fail(_,stage,*args):
                calls.append(stage);raise admit.Blocked("download-unavailable")
            with self.assertRaisesRegex(admit.Blocked,"download-unavailable"):
                admit.provision(report,tmp,lambda:SPARE,lambda:ABSENT,fail)
            self.assertEqual(list(Path(tmp).iterdir()),[])
        self.assertEqual(calls,["download"])

    def test_malformed_exports_not_imported(self):
        with TemporaryDirectory() as tmp:
            root=Path(tmp).resolve()
            with self.assertRaises(admit.Blocked):admit.choose_dmg(root)
            (root/"one.dmg").write_bytes(b"");self.assertRaises(admit.Blocked,admit.choose_dmg,root)
            (root/"one.dmg").write_bytes(b"fixture")
            (root/"second.dmg").symlink_to(root/"one.dmg");self.assertRaises(admit.Blocked,admit.choose_dmg,root)

    def test_real_timeout_exit_and_disk_guard_without_xcode(self):
        start=time.monotonic()
        for seconds, cmd, space, reason in ((.08, "import time;time.sleep(12)",lambda:SPARE, "timeout"),
                                             (2, "print('not enough disk space in /private/path');raise SystemExit(17)",lambda:SPARE, "exit-17:out-of-space"),
                                             (4, "import time;time.sleep(12)",lambda:{"workspace":1}, "free-space")):
            with self.assertRaisesRegex(admit.Blocked,reason):
                admit.bounded([sys.executable,"-c",cmd],"fixture",seconds,space,poll=.01)
        self.assertLess(time.monotonic()-start,5)


class NativeProof(unittest.TestCase):
    def fixture(self,label,uid):
        n=(proof.GROUPS|proof.SETUP)[label]
        r={"result":"Passed","totalTestCount":n,"passedTests":n,"failedTests":0,"skippedTests":0,"expectedFailures":0}
        r["devicesAndConfigurations"]=[dict(passedTests=n,failedTests=0,skippedTests=0,expectedFailures=0,
                                              device=dict(platform="iOS Simulator",architecture="arm64",osVersion="27.3",
                                                          osBuildNumber="24C64",deviceId=uid))]
        return {"simulatorUDID":uid.lower()},r

    def test_proof_of_real_boot_on_exact_device(self):
        uid=str(uuid4()).upper()
        devices={"devices":{admit.RUNTIME:[dict(udid=uid,isAvailable=True,state="Booted",deviceTypeIdentifier=admit.PHONE)]}}
        self.assertEqual(proof.booted(uid,REG,devices)["simulatorUDID"],uid.lower())
        for key,val in (("udid",str(uuid4())),("state","Shutdown"),("deviceTypeIdentifier","some-other-phone")):
            wrong=copy.deepcopy(devices);wrong["devices"][admit.RUNTIME][0][key]=val
            with self.assertRaises(ValueError):proof.booted(uid,REG,wrong)

    def test_native_totals_and_destination(self):
        uid=str(uuid4());b,r=self.fixture("ExternalFiles",uid)
        self.assertEqual(proof.result("ExternalFiles",b,r)["passed"],2)
        for key,val in (("skippedTests",1),("failedTests",1),("passedTests",1),("totalTestCount",1),("result","Failed")):
            with self.assertRaises(ValueError):proof.result("ExternalFiles",b,dict(r,**{key:val}))
        for key,val in (("osVersion","27.2"),("osBuildNumber","24C5049d"),("architecture","x86_64"),
                        ("deviceId",str(uuid4())),("platform","iOS")):
            other=copy.deepcopy(r);other["devicesAndConfigurations"][0]["device"][key]=val
            with self.assertRaises(ValueError):proof.result("ExternalFiles",b,other)

    def test_aggregate_preserves_exact_groups_and_isolated_state(self):
        real={g:str(uuid4()) for g in proof.GROUPS}
        rows=[]
        for key in proof.GROUPS | proof.SETUP:
            rows.append(proof.result(key,*self.fixture(key,real[key.removesuffix("-Publish")])))
        self.assertEqual(proof.aggregate(rows)["nativePass"],8)
        self.assertEqual(proof.aggregate(rows)["separateSetupPass"],2)
        for invalid in (rows[:-1],rows+[rows[0]]):
            with self.assertRaises(ValueError):proof.aggregate(invalid)
        for a,b in [(0,1),(0,len(rows)-1)]:
            reused=copy.deepcopy(rows);reused[b]["simulatorUDID"]=reused[a]["simulatorUDID"]
            with self.assertRaises(ValueError):proof.aggregate(reused)

    def test_environment_and_artifact_scope(self):
        workflow=(ROOT/".github/workflows/record-import-273.yml").read_text()
        for required in ("runs-on: xcode-27\n","branches: [verify/tide74-ios273]","github.event.repository.private == false",
                         "github.run_attempt == '1'","TIDE_EXACT_RUNTIME273: '1'","record-import-check.sh all",
                         "timeout-minutes: 180","out/record-import/","build/record-import/*.xcresult"):
            self.assertIn(required,workflow)
        for prohibited in ("xlarge","workflow_dispatch","actions/cache","contents: write","RUNNER_TEMP/","matrix:"):
            self.assertNotIn(prohibited,workflow)
        shell=(ROOT/"Scripts/record-import-check.sh").read_text()
        for point in ("new_device ExternalFiles","record-runtime-proof.py boot","record-runtime-proof.py result",
                      "record-runtime-proof.py aggregate","check_published_source.py",'cmp -s "$out/$label-before.json"'):
            self.assertIn(point,shell)
