import hashlib
import json
import os
from pathlib import Path
import plistlib
import struct
import subprocess
import tempfile
import unittest
from unittest import mock
import uuid
import zipfile

import candidate as c
import ui


class CandidateTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.tmp = Path(self.temp.name).resolve()

    def test_stage_complete_current_candidate_not_legacy_tree(self):
        # A scratch index and object database create a tree but NO commit and
        # never write to the source repo/index. Applies to a local uncommitted
        # candidate too. Exercise exactly the real transformation/blob audit.
        objects = self.tmp / 'objects'
        objects.mkdir()
        local = c.git('rev-parse', '--absolute-git-dir').decode().strip() + '/objects'
        with mock.patch.dict(os.environ, {'GIT_INDEX_FILE':str(self.tmp/'index'),
              'GIT_OBJECT_DIRECTORY':str(objects), 'GIT_ALTERNATE_OBJECT_DIRECTORIES':local}):
            c.git('read-tree','HEAD')
            c.git('add','-A','--','.')
            tree = c.git('write-tree').decode().strip()
            self.assertNotEqual(tree,c.recipe().PRODUCT)
            # Only simulate commit metadata (write-tree does not create HEAD/parents).
            original = c.git
            def read(*args):
                if args == ('rev-parse','HEAD'): return tree.encode()
                if args == ('show','-s','--format=%P',tree): return c.PARENT.encode()
                return original(*args)
            with mock.patch.object(c,'git',side_effect=read):
                out = c.stage(tree,self.tmp/'staged')
            self.assertNotIn('group.app.raysec.tide',(out/'Shared/Transfers.swift').read_text())
            r = (out/'Scripts/build.sh').read_text()
            for marker in ('bash Scripts/unified-model-checks.sh','check_model build/check-record-import','Mismatched dSYM'):
                self.assertIn(marker,r)
            for src in c.REQUIRED | {f'Resources/{lang}.lproj/Localizable.strings' for lang in c.LANGS}:
                self.assertEqual((out/src).read_bytes(), original('show',tree+':'+src))
            self.assertIn('tide-compat', (out/'project.yml').read_text())

    def test_legacy_immutable_and_job_isolated(self):
        self.assertEqual((c.ROOT/c.RECIPE).read_bytes(), c.git('show',c.BASE+':'+c.RECIPE))
        legacy=c.git('show',c.BASE+':.github/workflows/package.yml').decode()
        workflow=(c.ROOT/'.github/workflows/package.yml').read_text()
        prefix=workflow[:workflow.index('  # No default-branch edit')].rstrip()
        self.assertEqual(legacy.rstrip(),prefix.replace(" && github.ref != 'refs/heads/feature/tide75-unified-restore'","").replace(" && github.ref != 'refs/heads/"+c.BRANCH+"'",""))
        job=workflow.split('  unified75-candidate:\n',1)[1]
        for string in ('permissions: {contents: read}','github.sha','github.repository_owner','persist-credentials: false','test-without-building'):
            self.assertIn(string,job+(c.ROOT/'Scripts/Compat75/ui.sh').read_text())
        for string in ('actions: write','contents: write','secrets.','resign-package','publish_beta','continue-on-error'):
            self.assertNotIn(string,job)

    def test_guard_context_and_refusals(self):
        sha='a'*40
        for cmd in ('unified75:','unified75-ui:'):
            request=cmd+sha
            evt={'repository':{'full_name':c.REPO,'private':False},'sender':{'login':'raycsec'},'inputs':{'build':request}}
            p=self.tmp/'event';p.write_text(json.dumps(evt))
            env={'GITHUB_SHA':sha,'GITHUB_EVENT_PATH':str(p),'GITHUB_REF':'refs/heads/'+c.BRANCH,'GITHUB_ACTOR':'raycsec',
                 'GITHUB_EVENT_NAME':'workflow_dispatch','GITHUB_RUN_ATTEMPT':'1','GITHUB_REPOSITORY':c.REPO}
            with mock.patch.dict(os.environ,env), mock.patch.object(c,'check_source',return_value=sha):
                self.assertEqual(c.guard(request),sha)
                for key,val in (('GITHUB_REF','refs/heads/main'),('GITHUB_REF','refs/heads/feature/tide75-unified-restore'),('GITHUB_ACTOR','user'),('GITHUB_EVENT_NAME','push'),
                                ('GITHUB_RUN_ATTEMPT','2'),('GITHUB_REPOSITORY','fork/Tide-iOS'),('GITHUB_SHA',c.BASE)):
                    with mock.patch.dict(os.environ,{key:val}), self.assertRaises(ValueError): c.guard(request)
                evt['repository']['private']=True;p.write_text(json.dumps(evt))
                with self.assertRaises(ValueError): c.guard(request)
        with self.assertRaises(ValueError): c.check_source(c.BASE)

    def test_real_built_identity_attestations(self):
        m=c.recipe()
        rows={}
        macho=struct.pack('<8I6I',0xfeedfacf,0x0100000c,0,2,1,24,0,0,0x32,24,2,0x1b0300,0x1b0300,0)
        for t,_,s in m.TARGETS:
            root='Payload/Tide.app/'+('PlugIns/'+t+'.appex/' if s else '')
            info=dict(CFBundleIdentifier=m.ID+s,CFBundleExecutable=t,CFBundleVersion='75',CFBundleShortVersionString='1.9.1',
                      MinimumOSVersion='27.3',CFBundleDisplayName=m.NAMES[t][0])
            if s: info.update(NSExtension=dict(NSExtensionPointIdentifier='com.apple.share-services' if s=='.share' else 'com.apple.widgetkit-extension'))
            else:
                info.update(CFBundleURLTypes=[dict(CFBundleURLName=m.ID,CFBundleURLSchemes=[m.SCHEME])],
                            BGTaskSchedulerPermittedIdentifiers=[m.ID+'.finalize'],UIFileSharingEnabled=True,LSSupportsOpeningDocumentsInPlace=True,
                            CFBundleDocumentTypes=[dict(CFBundleTypeRole='Viewer',LSHandlerRank='Alternate',LSItemContentTypes=[m.TYPE])],
                            UTImportedTypeDeclarations=[dict(UTTypeIdentifier=m.TYPE,UTTypeConformsTo=['public.content','public.data'],
                                                            UTTypeTagSpecification={'public.filename-extension':['tidebackup']})])
            rows[root+'Info.plist']=info;rows[root+t]=macho
            for lang,name in zip(c.LANGS,m.NAMES[t]):rows[root+lang+'.lproj/InfoPlist.strings']={'CFBundleDisplayName':name}
        def verify(replacements):
            f=self.tmp/'Tide.ipa'
            with zipfile.ZipFile(f,'w') as z:
                for k,v in {**rows,**replacements}.items():z.writestr(k,v if isinstance(v,bytes) else plistlib.dumps(v))
            return c.verify(f,'a'*40)
        self.assertFalse(verify({})['physicalDeviceTested'])
        main='Payload/Tide.app/Info.plist'
        share='Payload/Tide.app/PlugIns/TideShare.appex/Info.plist'
        for bad in ({main:{**rows[main],'CFBundleVersion':'74'}},{share:{**rows[share],'CFBundleIdentifier':m.ORIGINAL+'.share'}},
                    {main:{**rows[main],'CFBundleURLTypes':[]}},{main:{**rows[main],'CFBundleDocumentTypes':[]}},
                    {'Payload/Tide.app/embedded.mobileprovision':b'test-only'}, {'Payload/Tide.app/rogue':macho}):
            with self.assertRaises(ValueError): verify(bad)

    def test_ui_seed_is_bounded_mixed_uncredentialed_and_never_overwrites(self):
        device,container=str(uuid.uuid4()),str(uuid.uuid4())
        data=self.tmp/device/'data'/'Containers'/'Data'/'Application'/container
        (data/'Documents').mkdir(parents=True)
        ui.seed(data,device)
        f=data/'Documents/记录备份'/ui.FILENAME
        b=f.read_bytes();body=b[:-32];self.assertEqual(hashlib.sha256(body).digest(),b[-32:])
        first=len(b'Tide-Records/1\n'); frames=[]
        while first<len(body):
            n=struct.unpack_from('>I',body,first)[0]; first+=4; frames.append(json.loads(body[first:first+n])); first+=n
        self.assertEqual(len(frames),2);self.assertTrue(frames[0]['history']['_0']['favorite'])
        self.assertEqual(frames[1]['download']['_0']['id'],ui.ROW)
        ui.unchanged(data,device)
        with self.assertRaises(FileExistsError):ui.seed(data,device)
        f.chmod(0o600)
        with self.assertRaises(ValueError):ui.unchanged(data,device)
        with self.assertRaises(ValueError):ui.seed(data,str(uuid.uuid4()))

    def test_ui_proof_is_bound_to_case_and_runtime(self):
        device=str(uuid.uuid4());counts=dict(passedTests=1,failedTests=0,skippedTests=0,expectedFailures=0)
        config={**counts,'device':dict(deviceId=device,osVersion='27.3',osBuildNumber='24C64',architecture='arm64',platform='iOS Simulator')}
        summary={**counts,'result':'Passed','totalTestCount':1,'devicesAndConfigurations':[config]}
        case=dict(nodeType='Test Case',name=ui.CASE+'()',nodeIdentifier='RecordImportControls/'+ui.CASE+'()',result='Passed')
        self.assertEqual(ui.audit(summary,[case],device)['result'],'passed')
        for s,t,d in (({**summary,'skippedTests':1},[case],device),(summary,[{**case,'name':'anotherTest()'}],device),
                      (summary,[case,case],device),(summary,[case],str(uuid.uuid4())),(summary,[],device)):
            with self.assertRaises(ValueError):ui.audit(s,t,d)
