"""Offline protocol fixtures, not Apple simulator or product tests."""
import copy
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
SCRIPT = ROOT / 'Scripts/record-runtime-proof.py'
spec = importlib.util.spec_from_file_location('proof', SCRIPT)
p = importlib.util.module_from_spec(spec); spec.loader.exec_module(p)


class ExercisedCLI(unittest.TestCase):
    def setUp(self):
        temp=tempfile.TemporaryDirectory();self.addCleanup(temp.cleanup)
        self.work=Path(temp.name);self.out=self.work/'out/record-import';self.out.mkdir(parents=True)
        self.group='ExternalFiles';self.uid=str(uuid4())
        self.env=patch.dict(os.environ, {'GITHUB_RUN_ID':'42','GITHUB_RUN_ATTEMPT':'1','GITHUB_SHA':'a'*40,
                'TRACE':str(self.work/'trace'),'FIX':str(self.work/'args.json'),
                'SUMMARY':str(self.work/'summary.json'),'SIMCTL_CHILD_SIMULATOR_UDID':'reject-if-inherited',
                'SIMULATOR_RUNTIME_BUILD_VERSION':'reject-if-inherited','PATH':str(self.work)+os.pathsep+os.environ['PATH']})
        self.env.start();self.addCleanup(self.env.stop)
        self.adm={**p.context(),'result':'runtime-registered','architecture':'arm64','phoneType':p.PHONE,
                 'observedRuntime':{'identifier':p.RUNTIME,'isAvailable':True,'version':'27.3','buildversion':'24C64'}}
        self.admission(self.adm);self.outputs();self.report=self.fixture();self.summary(self.report)
        exe=self.work/'xcrun'
        exe.write_text('#!'+sys.executable+'\n'+"""
import json, os, sys, time
a=sys.argv[1:];d=json.load(open(os.environ['FIX']))
with open(os.environ['TRACE'],'a') as f:print(json.dumps(a),file=f)
if a == ['xcresulttool','get','test-results','summary','--path','build/record-import/ExternalFiles.xcresult']:
    print(open(os.environ['SUMMARY']).read());sys.exit(d.get('resultExit',0))
if os.getenv('SIMCTL_CHILD_SIMULATOR_UDID') or os.getenv('SIMULATOR_RUNTIME_BUILD_VERSION'):sys.exit(2)
if a == ['simctl','create','TideImport-42-1-ExternalFiles','com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro',
         'com.apple.CoreSimulator.SimRuntime.iOS-27-3']:print(d['created']);sys.exit(0)
if len(a)==4 and a[:2]==['simctl','bootstatus'] and a[2].lower()==d['created'].lower() and a[3]=='-b':
    if d.get('bootDelay'):time.sleep(d['bootDelay'])
    sys.exit(d.get('bootExit',0))
sys.exit(99)
""")
        exe.chmod(0o700)

    def fixture(self):
        counts={'passedTests':2,'failedTests':0,'skippedTests':0,'expectedFailures':0}
        return {**counts,'totalTestCount':2,'result':'Passed','devicesAndConfigurations':[{**counts,'device':
                {'platform':'iOS Simulator','architecture':'arm64','osVersion':'27.3','osBuildNumber':'24C64',
                 'deviceId':self.uid.upper()}}]}
    def admission(self,rec): (self.out/'runtime-admission.json').write_text(json.dumps(rec))
    def outputs(self,**kw): (self.work/'args.json').write_text(json.dumps(dict(created=self.uid.upper(),**kw)))
    def summary(self,rec): (self.work/'summary.json').write_text(json.dumps(rec))
    def cmd(self,*args,ok=True):
        r=subprocess.run([sys.executable,str(SCRIPT),*args],cwd=self.work,capture_output=True,text=True,timeout=10)
        if ok:self.assertEqual(r.returncode,0,r.stderr)
        else:self.assertNotEqual(r.returncode,0)
        return r
    def create(self): self.assertEqual(self.cmd('create',self.group).stdout.strip(),self.uid.upper())
    def launch(self): self.create();self.cmd('boot',self.group,self.uid.upper())
    def receipt(self,suffix): return self.out/(self.group+suffix+'.json')
    def trace(self):return [json.loads(s) for s in (self.work/'trace').read_text().splitlines()]
    def result(self,ok=True):self.cmd('result',self.group,self.group,ok=ok)

    def test_boot_is_only_a_launch_not_a_pass(self):
        self.launch();r=json.loads(self.receipt('-boot').read_text())
        self.assertEqual(r['destinationVerification'],'pending-xcresult')
        self.assertNotIn('osBuild',r);self.assertFalse(self.receipt('-proof').exists())
        self.assertEqual([x[1] for x in self.trace()],['create','bootstatus'])
        self.assertEqual(self.trace()[1],['simctl','bootstatus',self.uid.upper(),'-b'])
        self.cmd('aggregate',ok=False)

    def test_actual_result_command_and_accepted_exact_schema(self):
        self.launch();self.result();r=json.loads(self.receipt('-proof').read_text())
        self.assertEqual(self.trace()[-1],['xcresulttool','get','test-results','summary','--path',
                                          'build/record-import/ExternalFiles.xcresult'])
        self.assertEqual((r['source'],r['simulatorUDID'],r['osBuild'],r['architecture'],r['passed']),
                         ('a'*40,self.uid,'24C64','arm64',2));self.result(ok=False)

    def test_mismatch_never_substituted_from_admission(self):
        self.launch()
        # The 27.2/24B8117 pair is a real observed older destination, not an acceptable 27.3 proof.
        for name,val in [('osVersion','27.2'),('osBuildNumber','24B8117'),('deviceId',str(uuid4())),
                         ('platform','iOS'),('architecture','x86_64')]:
            for missing in [False,True]:
                r=copy.deepcopy(self.report);d=r['devicesAndConfigurations'][0]['device']
                if missing:del d[name]
                else:d[name]=val
                with self.subTest(name=name,missing=missing):
                    self.summary(r);self.result(ok=False);self.assertFalse(self.receipt('-proof').exists())

    def test_missing_duplicate_destination_or_unexpected_counts(self):
        self.launch()
        for key,val in [('devicesAndConfigurations',[]),('devicesAndConfigurations',self.report['devicesAndConfigurations']*2),
                        ('passedTests',1),('skippedTests',1),('expectedFailures',1),('failedTests',1),('totalTestCount',3),
                        ('result','Failed')]:
            self.summary(dict(self.report,**{key:val}));self.result(ok=False)
            self.assertFalse(self.receipt('-proof').exists())

    def test_reject_ambiguous_group_or_non_current_evidence(self):
        self.launch();self.cmd('result','Legacy','ExternalFiles',ok=False)
        self.cmd('result','ExternalFiles-Publish','DocumentOpen',ok=False)
        with patch.dict(os.environ,GITHUB_RUN_ID='43'):self.result(ok=False)
        read=json.loads(self.receipt('-created').read_text());read['name']='Another simulator'
        self.receipt('-created').write_text(json.dumps(read));self.result(ok=False)
        self.assertFalse(self.receipt('-proof').exists());self.assertEqual(len(self.trace()),2)

    def test_failed_or_missing_result_artifact(self):
        self.launch();self.outputs(resultExit=5);self.result(ok=False)
        self.assertFalse(self.receipt('-proof').exists())
        self.outputs();(self.work/'summary.json').unlink();self.result(ok=False)
        self.assertFalse(self.receipt('-proof').exists())

    def test_failed_boot_never_admits_result(self):
        self.create();self.outputs(bootExit=9);self.cmd('boot',self.group,self.uid.upper(),ok=False)
        self.assertFalse(self.receipt('-boot').exists());self.result(ok=False)
        self.assertFalse(self.receipt('-proof').exists())

    def test_wrong_created_or_duplicate_device(self):
        self.create();self.cmd('create',self.group,ok=False);self.cmd('boot',self.group,str(uuid4()),ok=False)
        self.assertEqual(len(self.trace()),1)
        self.cmd('boot',self.group,self.uid.upper());self.cmd('boot',self.group,self.uid.upper(),ok=False)
        self.assertEqual(len(self.trace()),2)

    def test_stale_or_unobserved_registration(self):
        for k,v in [('runID','41'),('attempt','2'),('source','b'*40),('result','blocked'),
                    ('observedRuntime',{}),('architecture','x86_64'),('phoneType','iPhone')]:
            self.admission(dict(self.adm,**{k:v}));self.cmd('create',self.group,ok=False)
        self.assertFalse((self.work/'trace').exists())

    def test_real_boot_subprocess_timeout_no_retry(self):
        self.create();self.outputs(bootDelay=5)
        def short(args,*,timeout,stage,stream=False):
            return p.simctl(args,timeout=.2,stage=stage,stream=stream)
        with self.assertRaisesRegex(ValueError,'timed out'):p.prove_boot(self.out,self.group,self.uid.upper(),call=short)
        self.assertFalse(self.receipt('-boot').exists());self.assertEqual(len(self.trace()),2)

    def test_stale_or_forged_partial_aggregate_rejected(self):
        self.launch();self.result();data=json.loads(self.receipt('-proof').read_text())
        for k,v,expected in [('runID','31','Stale XCResult'),('simulatorUDID',str(uuid4()),'destination mismatch')]:
            self.receipt('-proof').write_text(json.dumps(dict(data,**{k:v})))
            self.assertIn(expected,self.cmd('aggregate',ok=False).stderr)
        self.assertFalse((self.out/'exact-acceptance.json').exists())

    def test_eight_real_method_filter_names_not_removed_by_launch_change(self):
        shell=(ROOT/'Scripts/record-import-check.sh').read_text()
        names=['testCrossContainerCopyAndOpenInPlace','testExternalFolderGrantListsAndReadsChild',
               'testActualExportThenLocalShelfCancelAndRelaunch','testOriginalPickerDiscardsPreviewWithoutWriting',
               'testFilesOpensExternalBackupForPreviewAndMerge','testPickerCancelAndRejectInvalidFiles',
               'testSelectValidatePreviewCancelMergeAndRepeat','testActualExportThenSystemFilesSelectionAndMerge']
        for name in names:self.assertEqual(shell.count(name),1,name)
        for witness in ('testPublishFixtureThroughSystemFiles','check_published_source.py',
                        'cmp -s "$out/$label-before.json" "$out/$label-after.json"','-parallel-testing-enabled NO',
                        'platform=iOS Simulator,id=$device','Executed ${expected} tests?, with 0 failures'):
            self.assertIn(witness,shell)

    def test_full_six_device_eight_report_assembly_and_swapped_fixture_rejected(self):
        # Only verifies receipt assembly; no synthetic source is treated as an
        # Apple XCResult in CI. The real verifier calls Apple's tool directly.
        for group in p.GROUPS:
            uid=str(uuid4());created={**p.context(),'group':group,'simulatorUDID':uid,
                'name':f'TideImport-42-1-{group}','requestedType':p.PHONE,'requestedRuntime':p.RUNTIME,'commandUDID':uid.upper()}
            for suffix,rec in [('-created',created),('-boot',p.boot_record(created))]:
                (self.out/(group+suffix+'.json')).write_text(json.dumps(rec))
            for label,n in (p.GROUPS|p.SETUP).items():
                if label.removesuffix('-Publish')!=group:continue
                r=self.fixture();r['totalTestCount']=r['passedTests']=n
                c=r['devicesAndConfigurations'][0];c['passedTests']=n;c['device']['deviceId']=uid
                proof=p.result(label,p.boot_record(created),r)
                (self.out/(label+'-proof.json')).write_text(json.dumps({**p.context(),**proof}))
        # A distinct real feature result is additionally required, never counted in the original 8.
        self.cmd('aggregate',ok=False)
        owned = {**p.context(), 'ownedRoute':'passed','nativePass':1,'originalFilesCasesProven':0,
                 'sourceBytesPreserved': True,'simulatorUDID':uid}
        (self.out/'owned-feature-acceptance.json').write_text(json.dumps(owned))
        self.cmd('aggregate',ok=False)  # no destination sharing
        owned['simulatorUDID']=str(uuid4())
        (self.out/'owned-feature-acceptance.json').write_text(json.dumps(owned))
        self.cmd('aggregate');a=json.loads((self.out/'exact-acceptance.json').read_text())
        self.assertEqual((a['nativePass'],a['separateSetupPass'],a['freshDeviceCount']),(8,2,6))
        (self.out/'exact-acceptance.json').unlink()
        f=self.out/'DocumentOpen-Publish-proof.json';swapped=json.loads(f.read_text())
        swapped['simulatorUDID']=uid;f.write_text(json.dumps(swapped));self.cmd('aggregate',ok=False)
        self.assertFalse((self.out/'exact-acceptance.json').exists())

    def test_literal_destination_through_actual_shell_to_xcodebuild_argv(self):
        # Exercise the actual production Bash function, not a Python recreation
        # of -destination. The subprocess fixture records argv; no Mac test is implied.
        src=(ROOT/'Scripts/record-import-check.sh').read_text()
        fn=src[src.index('new_device() {'):src.index('\nclean_device() {')]
        scripts=self.work/'Scripts';scripts.mkdir();(scripts/SCRIPT.name).symlink_to(SCRIPT)
        tool=self.work/'xcodebuild'
        tool.write_text('#!'+sys.executable+'\nimport json, sys\nprint(json.dumps(sys.argv[1:]))\n')
        tool.chmod(0o700)
        raw='3A40B40E-8C56-41FF-B93A-225A381786A7'  # public disposable run 53275367245
        for spelling in (raw,raw.lower(),raw[:8].lower()+raw[8:]):
            with self.subTest(spelling=spelling):
                (self.work/'args.json').write_text(json.dumps({'created':spelling}))
                r=subprocess.run(['bash','-eu','-o','pipefail','-c',fn+'''
exact=1; work="$PWD/build"; device=""
new_device ExternalFiles
xcodebuild "${args[@]}" build-for-testing
'''],cwd=self.work,text=True,capture_output=True,timeout=8)
                self.assertEqual(r.returncode,0,r.stderr)
                argv=json.loads(r.stdout.splitlines()[-1])
                self.assertEqual(argv[argv.index('-destination')+1],f'platform=iOS Simulator,id={spelling}')
                self.assertEqual(self.trace()[-1],['simctl','bootstatus',spelling,'-b'])
                rec=json.loads(self.receipt('-boot').read_text())
                self.assertEqual((rec['commandUDID'],rec['simulatorUDID']),(spelling,raw.lower()))
                for suffix in ('-created','-boot','-boot-stage'):self.receipt(suffix).unlink()

    def test_spelling_rewritten_in_transit_rejected(self):
        self.create()
        self.cmd('boot',self.group,self.uid.lower(),ok=False)
        self.assertEqual(len(self.trace()),1)
        self.assertFalse(self.receipt('-boot').exists())

    def test_reject_nonliteral_uuid_spellings_including_parseable_aliases(self):
        for raw in (self.uid.replace('-',''),'{'+self.uid+'}','urn:uuid:'+self.uid,'booted',self.uid+' extra',
                    self.uid+'\n'+self.uid):
            (self.work/'args.json').write_text(json.dumps({'created':raw}))
            self.cmd('create',self.group,ok=False)
            self.assertFalse(self.receipt('-created').exists())

    def test_raw_receipt_mismatch_never_binds_native_result(self):
        self.launch()
        c=json.loads(self.receipt('-created').read_text());c['commandUDID']=str(uuid4()).upper()
        self.receipt('-created').write_text(json.dumps(c));self.result(ok=False)
        self.assertFalse(self.receipt('-proof').exists())
