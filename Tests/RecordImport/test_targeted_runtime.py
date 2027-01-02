"""Offline command-contract regression, not a simulator or product test."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch
from uuid import uuid4

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts" / "record-runtime-proof.py"
spec = importlib.util.spec_from_file_location("proof", SCRIPT)
p = importlib.util.module_from_spec(spec); spec.loader.exec_module(p)


class TargetedBootProof(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(); self.addCleanup(temp.cleanup)
        self.work = Path(temp.name)
        self.out = self.work / "out/record-import"; self.out.mkdir(parents=True)
        self.group = "ExternalFiles"; self.uid = str(uuid4())
        self.target = {"SIMULATOR_UDID": self.uid.upper(), "SIMULATOR_DEVICE_NAME": "TideImport-42-1-ExternalFiles",
                       "SIMULATOR_RUNTIME_VERSION": "27.3", "SIMULATOR_RUNTIME_BUILD_VERSION": "24C64"}
        home = {"GITHUB_RUN_ID": "42", "GITHUB_RUN_ATTEMPT": "1", "GITHUB_SHA": "a"*40,
                "TRACE": str(self.work / "trace"), "FAKE_OUTPUTS": str(self.work/"outputs"),
                "SIMCTL_CHILD_SIMULATOR_UDID":"must-not-be-inherited",
                "SIMULATOR_RUNTIME_BUILD_VERSION":"must-not-be-inherited",
                "PATH": str(self.work) + os.pathsep + os.environ["PATH"]}
        self.env = patch.dict(os.environ, home); self.env.start(); self.addCleanup(self.env.stop)
        self.adm = {**p.context(),"result":"runtime-registered","architecture":"arm64","phoneType":p.PHONE,
                    "observedRuntime":{"identifier":p.RUNTIME,"isAvailable":True,"version":"27.3","buildversion":"24C64"}}
        self.admission(self.adm); self.outputs(self.target)
        # A real child process accepts *only* specific commands for one
        # fixture UUID. No simctl inventory results or product successes are mocked as real.
        exe = self.work / "xcrun"
        exe.write_text(f"#!{sys.executable}\n" + """
import json, os, sys, time
a=sys.argv[1:]
with open(os.environ["TRACE"],"a") as f: print(json.dumps(a),file=f)
if os.getenv("SIMCTL_CHILD_SIMULATOR_UDID") or os.getenv("SIMULATOR_RUNTIME_BUILD_VERSION"): sys.exit(2)
data=json.load(open(os.environ["FAKE_OUTPUTS"]))
if a==["simctl","create","TideImport-42-1-ExternalFiles","com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro","com.apple.CoreSimulator.SimRuntime.iOS-27-3"]:
    print(data["created"]);sys.exit(0)
if len(a)!=4 or a[0]!="simctl" or a[2]!=data["created"].lower(): sys.exit(3)
if a[1:] == ["bootstatus",data["created"].lower(),"-b"]: sys.exit(data.get("bootExit",0))
if a[1]=="getenv" and a[3] in data["target"]:
    if data.get("delay"): time.sleep(data["delay"])
    print(data["target"][a[3]]);sys.exit(0)
sys.exit(4)
""")
        exe.chmod(0o700)

    def admission(self, rec): (self.out/"runtime-admission.json").write_text(json.dumps(rec))
    def outputs(self, target, **kw):
        (self.work/"outputs").write_text(json.dumps(dict(created=self.uid.upper(), target=target, **kw)))
    def cmd(self, *args, ok=True):
        r=subprocess.run([sys.executable,str(SCRIPT),*args], cwd=self.work, capture_output=True,text=True, timeout=10)
        if ok: self.assertEqual(0,r.returncode,r.stderr)
        else: self.assertNotEqual(0,r.returncode)
        return r
    def create(self):
        self.assertEqual(self.cmd("create",self.group).stdout.strip(),self.uid)
    def stage(self): return json.loads((self.out/(self.group+"-boot-stage.json")).read_text())
    def trace(self): return [json.loads(line) for line in (self.work/"trace").read_text().splitlines()]
    def has_receipt(self): return (self.out/(self.group+"-boot.json")).exists()

    def test_exact_commands_and_observed_receipt(self):
        self.create(); self.cmd("boot",self.group,self.uid.upper())
        rec=json.loads((self.out/(self.group+"-boot.json")).read_text())
        self.assertEqual((rec["osBuild"],rec["osVersion"],rec["simulatorUDID"],rec["source"]),
                         ("24C64","27.3",self.uid,"a"*40))
        self.assertEqual(rec["evidence"],"target-getenv-after-bootstatus")
        self.assertEqual(self.stage()["result"],"verified")
        calls=self.trace();self.assertEqual(len(calls),6)
        self.assertNotIn("list",sum(calls,[]));self.assertNotIn("booted",sum(calls,[]))
        for call in calls[1:]: self.assertEqual(call[2],self.uid)

    def test_not_a_receipt_before_os_boot_and_queries(self):
        self.create(); self.outputs(self.target,bootExit=9)
        self.cmd("boot",self.group,self.uid,ok=False)
        self.assertFalse(self.stage()["bootstatusCompleted"])
        self.assertFalse(self.has_receipt());self.assertEqual(len(self.trace()),2)

    def test_wrong_build_not_replaced_by_expected(self):
        self.create(); self.outputs(dict(self.target,SIMULATOR_RUNTIME_BUILD_VERSION="24C5037i"))
        self.cmd("boot",self.group,self.uid,ok=False)
        self.assertTrue(self.stage()["bootstatusCompleted"])
        self.assertEqual(self.stage()["verifiedFields"],list(self.target)[:-1]); self.assertFalse(self.has_receipt())

    def test_missing_key_fails_closed(self):
        self.create(); target=dict(self.target);del target["SIMULATOR_RUNTIME_BUILD_VERSION"];self.outputs(target)
        self.cmd("boot",self.group,self.uid,ok=False)
        self.assertFalse(self.has_receipt())

    def test_wrong_runtime_version_refused(self):
        self.create(); self.outputs(dict(self.target,SIMULATOR_RUNTIME_VERSION="27.2"))
        self.cmd("boot",self.group,self.uid,ok=False); self.assertFalse(self.has_receipt())

    def test_another_device_cannot_substitute(self):
        self.create(); self.cmd("boot",self.group,str(uuid4()),ok=False)
        self.assertFalse(self.has_receipt());self.assertEqual(len(self.trace()),1)
        self.outputs(dict(self.target,SIMULATOR_UDID=str(uuid4())))
        self.cmd("boot",self.group,self.uid,ok=False);self.assertFalse(self.has_receipt())

    def test_wrong_device_name_rejected(self):
        self.create();self.outputs(dict(self.target,SIMULATOR_DEVICE_NAME="Different or cloned phone"))
        self.cmd("boot",self.group,self.uid,ok=False);self.assertFalse(self.has_receipt())

    def test_stale_or_unobserved_registration(self):
        for key,val in (("runID","41"),("attempt","2"),("source","b"*40),("result","blocked"),
                        ("observedRuntime",{}),("architecture","x86_64"),("phoneType","iPhone")):
            with self.subTest(key=key):
                self.admission(dict(self.adm,**{key:val})); self.cmd("create",self.group,ok=False)
        self.assertFalse((self.work/"trace").exists())

    def test_old_or_duplicate_boot_proof_not_reused(self):
        self.create();self.cmd("create",self.group,ok=False)
        self.cmd("boot",self.group,self.uid);self.cmd("boot",self.group,self.uid,ok=False)
        self.assertEqual(len(self.trace()),6)
        self.cmd("boot","unknown",self.uid,ok=False)

    def test_real_targeted_subprocess_timeout_no_retry(self):
        self.create();self.outputs(self.target,delay=4)
        def short(args, *, timeout, stage, stream=False):
            return p.simctl(args,timeout=.15 if args[0]=="getenv" else timeout,stage=stage,stream=stream)
        start=time.monotonic()
        with self.assertRaisesRegex(ValueError,"timed out"):
            p.prove_boot(self.out,self.group,self.uid,call=short)
        self.assertLess(time.monotonic()-start,2)
        self.assertTrue(self.stage()["bootstatusCompleted"]);self.assertEqual(len(self.trace()),3)
        self.assertFalse(self.has_receipt())
