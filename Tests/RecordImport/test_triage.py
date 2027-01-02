"""Portable manual test workflow guards; these synthetic tests are not iOS runs."""
import copy, hashlib, importlib.util, io, json, os, plistlib, struct, sys, tempfile, unittest, zipfile
from pathlib import Path
from uuid import uuid4
from make_fixtures import archive
ROOT=Path(__file__).resolve().parents[2]
sp=importlib.util.spec_from_file_location("triage",ROOT/"Scripts"/"tide74-triage.py");t=importlib.util.module_from_spec(sp);sp.loader.exec_module(t)

class Triage(unittest.TestCase):
    def test_actual_evidence_must_include_both_failures(self):
        u=str(uuid4());ctx={"source":t.SOURCE,"attempt":"1","runID":t.RUN}
        files={"owned-feature-acceptance":{"ownedRoute":"passed","sourceBytesPreserved":True,"originalFilesCasesProven":0,"simulatorUDID":u,**ctx},
               "OwnedLocal-feature":dict(passed=1,failed=0,skipped=0,architecture="arm64",osVersion="27.3",osBuild="24C64",simulatorUDID=u,**ctx)}
        for group in ("OriginalFiles-summary","ExportFiles-summary"):
            files[group]=dict(result="Failed",totalTestCount=1,failedTests=1,skippedTests=0)
        def run(src):
            buf=io.BytesIO()
            with zipfile.ZipFile(buf,"w") as z:
                for k,v in src.items(): z.writestr("out/record-import/"+k+".json",json.dumps(v))
            with zipfile.ZipFile(buf) as z:return t.evidence(z)
        self.assertFalse(run(files)["releaseAccepted"])
        for key,field,value in (("OwnedLocal-feature","osBuild","unknown"),("OwnedLocal-feature","source","0"*40),
                                ("owned-feature-acceptance","originalFilesCasesProven",8),("OriginalFiles-summary","result","Passed"),
                                ("ExportFiles-summary","skippedTests",1)):
            bad=copy.deepcopy(files);bad[key][field]=value
            with self.assertRaises(ValueError):run(bad)
    def test_official_input_and_artifact_identity(self):
        r={"id":int(t.RUN),"head_sha":t.SOURCE,"conclusion":"failure","head_branch":"verify/tide74-ios273-owned-first",
           "run_attempt":1,"repository":{"full_name":t.OWNER,"private":False}}
        a={"id":123,"name":t.ART,"digest":"sha256:"+t.SHA,"expired":False,"size_in_bytes":t.NBYTES}
        self.assertEqual(t.artifact_id(r,{"artifacts":[a]}),"123")
        for bad in (dict(a,expired=True),dict(a,size_in_bytes=7),dict(a,digest="wrong"),dict(a,name="other")):
            with self.assertRaises(ValueError):t.artifact_id(r,{"artifacts":[bad]})
        for bad in (dict(r,head_sha="3"*40),dict(r,conclusion="success"),dict(r,run_attempt=2)):
            with self.assertRaises(ValueError):t.artifact_id(bad,{"artifacts":[a]})
        with self.assertRaises(ValueError):t.artifact_id(r,{"artifacts":[a,a]})
    def test_exact_manual_host_only(self):
        with tempfile.TemporaryDirectory() as d:
            path=Path(d)/"event";base={"repository":{"private":False,"full_name":t.OWNER},"inputs":{"build":t.instruction("test-ipa")}}
            path.write_text(json.dumps(base))
            env=dict(GITHUB_ACTIONS="true",RUNNER_ENVIRONMENT="github-hosted",RUNNER_OS="macOS",RUNNER_ARCH="ARM64",GITHUB_REPOSITORY=t.OWNER,
                     GITHUB_EVENT_NAME="workflow_dispatch",GITHUB_EVENT_PATH=str(path),GITHUB_REF_NAME=t.REF,GITHUB_REF="refs/heads/"+t.REF,GITHUB_RUN_ATTEMPT="1")
            t.host("test-ipa",env,"Darwin","arm64")
            for bad in (dict(env,GITHUB_EVENT_NAME="push"),dict(env,GITHUB_RUN_ATTEMPT="2"),dict(env,GITHUB_REF="refs/heads/main")):
                with self.assertRaises(ValueError):t.host("test-ipa",bad,"Darwin","arm64")
            with self.assertRaises(ValueError):t.host("provider-compare",env,"Darwin","arm64")
            base["repository"]["private"]=True;path.write_text(json.dumps(base))
            with self.assertRaises(ValueError):t.host("test-ipa",env,"Darwin","arm64")
    def test_source_identities_are_measured_not_assumed(self):
        with tempfile.TemporaryDirectory() as d:
            a,b=(Path(d)/i for i in ("a","b"));backup=a/"Documents/记录备份";backup.mkdir(parents=True)
            (b/"Documents").mkdir(parents=True)
            (backup/t.FILE).write_bytes(archive()); marker=b/"Documents/Publisher.txt"
            marker.write_bytes(b"Synthetic test publisher. Actual backups are exported separately.")
            x=t.snapshot(a,b);self.assertNotIn(d,json.dumps(x))
            self.assertTrue(all(all(row.values()) for row in t.identities(x,t.snapshot(a,b)).values()))
            os.rename(a/"Documents",a/"old");(a/"Documents/记录备份").mkdir(parents=True);(backup/t.FILE).write_bytes(archive())
            self.assertFalse(t.identities(x,t.snapshot(a,b))["receiver"]["sameDocuments"])
            marker.write_bytes(b"different")
            with self.assertRaises(ValueError):t.snapshot(a,b)
            self.assertEqual(t.snapshot(a,b,strict=False)["publisher"]["marker"],"changed")
            marker.unlink()
            self.assertEqual(t.snapshot(a,b,strict=False)["publisher"]["marker"],"missing")
    def test_sibling_control_never_claims_import(self):
        u=str(uuid4());counts=dict(passedTests=1,failedTests=0,skippedTests=0,expectedFailures=0)
        dev=dict(platform="iOS Simulator",architecture="arm64",osVersion="27.3",osBuildNumber="24C64",deviceId=u.upper())
        report=dict(devicesAndConfigurations=[dict(device=dev,**counts)],totalTestCount=1,result="Passed",**counts)
        log="TIDEFILES diagnostic-only sibling-container-marker-visible; no-open-no-import\nTest Case '-[TideViewerTests.RecordImportControls "+t.SIBLING+"]' passed (20.111 seconds)."
        result=t.sibling(report,{"simulatorUDID":u},log,0)
        self.assertEqual(result["siblingMarker"],"observed");self.assertFalse(result["releaseAccepted"] or result["importAttempted"])
        for bad_log,rc in (("",0),(log,1),(log.replace(t.SIBLING,t.ORIGINAL),0)):
            self.assertEqual(t.sibling(report,{"simulatorUDID":u},bad_log,rc)["siblingMarker"],"not-demonstrated")
        with self.assertRaises(ValueError):t.sibling(report,{"simulatorUDID":str(uuid4())},log,0)
    def test_ipa_rejects_wrong_platform_signature_and_structure(self):
        def fixture(path,platform=2,signature=False,extra=False):
            cmd=struct.pack("<6I",0x32,24,platform,0,0,0)+(struct.pack("<4I",0x1d,16,1000,15) if signature else b"")
            macho=struct.pack("<8I",0xfeedfacf,0x100000c,0,2,1+int(signature),len(cmd),0,0)+cmd
            with zipfile.ZipFile(path,"w") as z:
                for name,suf in (("Tide",""),("TideShare",".share"),("TideActivity",".activity")):
                    prefix="Payload/Tide.app/"+("PlugIns/"+name+".appex/" if suf else "")
                    z.writestr(prefix+name,macho);z.writestr(prefix+"Info.plist",plistlib.dumps(dict(CFBundleExecutable=name,CFBundleIdentifier="app.raysec.tide"+suf,
                                                CFBundleVersion="74",CFBundleShortVersionString="1.9.1",DTPlatformName="iphoneos")))
                if extra: z.writestr("Payload/Tide.app/embedded.mobileprovision",b"a")
        with tempfile.TemporaryDirectory() as d:
            path=Path(d)/"x.ipa";fixture(path);t.inspect_ipa(path)
            for options in (dict(platform=7),dict(signature=True),dict(extra=True)):
                fixture(path,**options)
                with self.assertRaises(ValueError): t.inspect_ipa(path)
    def test_untouched_original_flow_and_isolated_output(self):
        wf=(ROOT/".github/workflows/package.yml").read_text()
        plan=wf[wf.index("  tide74-manual:"):]
        self.assertNotIn("contents: write",plan);self.assertNotIn("publish_beta",plan)
        self.assertNotIn("on: push",wf);self.assertIn("path: pinned-product",plan)
        self.assertIn("working-directory: pinned-product",plan);self.assertIn("run: |",plan)
        self.assertIn("bash Scripts/build.sh",plan);self.assertNotIn("Scripts/resign-package.sh",plan)
        orig=(ROOT/".github/workflows/record-import-273.yml").read_text()
        self.assertNotIn("paired-observation",orig)
        main=(ROOT/"Scripts/record-import-check.sh").read_text()
        self.assertIn('exit "$status"',main.split('if [[ "${1:-all}" == paired-observation ]]; then')[-1].split('# Prioritize')[0])
        self.assertEqual(main.count("run_original_files\n"),2)
