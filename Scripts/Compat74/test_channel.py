import hashlib, json, os, plistlib, struct, subprocess, tempfile, unittest, zipfile
from pathlib import Path
from unittest import mock
import channel as c

def mach(platform=2,sig=False):
    cmd=struct.pack('<6I',0x32,24,platform,0x1b0300,0x1b0300,0)
    if sig: cmd+=struct.pack('<4I',0x1d,16,0,0)
    return struct.pack('<8I',0xfeedfacf,0x0100000c,0,2,1+int(sig),len(cmd),0,0)+cmd

def fixture(path,alter=lambda rows:None):
    rows={}
    for target,_,suffix in c.TARGETS:
        root='Payload/Tide.app/'+('PlugIns/'+target+'.appex/' if suffix else '')
        inf={'CFBundleIdentifier':c.ID+suffix,'CFBundleExecutable':target,'CFBundleVersion':'74','CFBundleShortVersionString':'1.9.1','MinimumOSVersion':'27.3','CFBundleDisplayName':c.NAMES[target][0]}
        if suffix:
            inf['NSExtension']={'NSExtensionPointIdentifier':'com.apple.share-services' if suffix=='.share' else 'com.apple.widgetkit-extension'}
        else:
            inf.update(CFBundleURLTypes=[dict(CFBundleURLName=c.ID,CFBundleURLSchemes=[c.SCHEME])],BGTaskSchedulerPermittedIdentifiers=[c.ID+'.finalize'],UIFileSharingEnabled=True,LSSupportsOpeningDocumentsInPlace=True,UTImportedTypeDeclarations=[dict(UTTypeIdentifier=c.TYPE,UTTypeTagSpecification={'public.filename-extension':['tidebackup']})],CFBundleDocumentTypes=[dict(LSHandlerRank='Alternate',LSItemContentTypes=[c.TYPE])])
        rows[root+'Info.plist']=inf;rows[root+target]=mach()
        for lang,name in zip(('zh-Hans','zh-Hant','en'),c.NAMES[target]):rows[root+lang+'.lproj/InfoPlist.strings']={'CFBundleDisplayName':name}
    alter(rows)
    with zipfile.ZipFile(path,'w') as z:
        for k,v in rows.items():z.writestr(k,plistlib.dumps(v,fmt=plistlib.FMT_BINARY) if isinstance(v,dict) else v)

class Channel(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp=tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.tmp.cleanup)
        # Canonicalize our newly-created private fixture, not a user-provided destination.
        cls.root=Path(cls.tmp.name).resolve(strict=True)
        cls.tree=c.create(cls.root/'staged')
    def test_runner_root_alias_contract(self):
        for prefix in ("var","tmp"):
            raw=Path("/")/prefix/"runner"/"temp"
            physical=Path("/private")/prefix/"runner"/"temp"
            self.assertTrue(c.host_temp_spelling(raw,physical,"darwin"))
            self.assertFalse(c.host_temp_spelling(raw,physical,"linux"))
            self.assertFalse(c.host_temp_spelling(raw,physical.parent/"other","darwin"))
        with mock.patch.dict(os.environ,{"RUNNER_TEMP":str(self.root)}):
            self.assertEqual(c.runner_root(),self.root)
    def test_user_controlled_alias_and_replacement_rejected(self):
        # Two actual paths to the same directory, not just string mocks.
        link=self.root/"link"; link.symlink_to(self.root,target_is_directory=True)
        self.assertEqual(link.resolve(strict=True),self.root)
        with mock.patch.dict(os.environ,{"RUNNER_TEMP":str(link)}):
            self.assertRaises(ValueError,c.runner_root)
        self.assertRaises(ValueError,c.create,link/"new")
        broken=self.root/"dangling";broken.symlink_to(self.root/"absent")
        self.assertRaises(ValueError,c.create,broken)
        self.assertFalse((self.root/"new").exists())
    def test_schema_and_routes(self):
        s=(self.tree/'project.yml').read_text();self.assertEqual(s.count('CFBundleURLSchemes: ['+c.SCHEME+']'),1);self.assertNotIn('CFBundleURLSchemes: [tide]',s);self.assertIn('LSHandlerRank: Alternate',s);self.assertNotIn('UTExportedTypeDeclarations:',s);self.assertIn('UTImportedTypeDeclarations:',s);self.assertIn('public.filename-extension: [tidebackup]',s);self.assertNotIn('LSHandlerRank: Owner',s)
    def test_multiple_extensions(self):
        s=(self.tree/'project.yml').read_text()
        for _,_,suffix in c.TARGETS:self.assertIn('PRODUCT_BUNDLE_IDENTIFIER: '+c.ID+suffix+'\n',s)
        self.assertIn('com.apple.share-services',s);self.assertIn('com.apple.widgetkit-extension',s)
    def test_sharing(self):
        s=(self.tree/'Shared/Transfers.swift').read_text();self.assertIn('static let shared: URL? = nil',s);self.assertIn('shared ?? URL.applicationSupportDirectory',s);self.assertNotIn('forSecurityApplicationGroupIdentifier',s);self.assertNotIn('UserDefaults(suiteName:',s);self.assertNotIn('Space.group',s);self.assertNotIn('sharedContainerIdentifier',s);self.assertTrue(all(c.ID+x in s for x in ('.transfers','.share.transfers')))
        self.assertNotIn('CODE_SIGN_ENTITLEMENTS: Entitlements/',(self.tree/'project.yml').read_text());self.assertIn('Space.shared == nil',(self.tree/'Shared/ShareAccess.swift').read_text())
    def test_real_shared_route(self):
        model=(self.tree/'Shared/ActivityModel.swift').read_text(); app=(self.tree/'App/TideApp.swift').read_text()
        self.assertIn('url.scheme = TideTestChannel.scheme',model);self.assertNotIn('url.scheme = "tide"',model);self.assertIn('guard TideTestChannel.owns(url)',app);self.assertIn('static let scheme = "'+c.SCHEME+'"',model)
    def test_names(self):
        for target,folder,_ in c.TARGETS:
            for lang,label in zip(('zh-Hans','zh-Hant','en'),c.NAMES[target]):
                self.assertIn('"CFBundleDisplayName" = "'+label+'";',(self.tree/folder/(lang+'.lproj/InfoPlist.strings')).read_text())
    def test_build_and_all_original_assertions_stay(self):
        sample=(self.tree/'Scripts/build.sh').read_text()
        self.assertIn('Metadata.appintents/extract.actionsdata',sample);self.assertIn('TideShare.appex',sample);self.assertIn('TideActivity.appex',sample);self.assertIn('mismatched',sample.lower());self.assertIn('check_model build/check-record-import',sample)
        subprocess.run(['bash','-n',str(self.tree/'Scripts/build.sh')],check=True)
        # No changes to any original import tests, source code under test, or workflow.
        original=c.git('ls-tree','-r','--name-only',c.PRODUCT).decode().splitlines()
        allowable={'Shared/ActivityModel.swift','Shared/Transfers.swift','Shared/SharePanel.swift','App/Permissions.swift','App/TideApp.swift','Tests/ActivityTest.swift','Scripts/build.sh','project.yml'}
        allowable|={folder+'/'+lang+'.lproj/InfoPlist.strings' for _,folder,_ in c.TARGETS for lang in ('en','zh-Hans','zh-Hant')}
        changed=set()
        for path in original:
            blob=(self.tree/path).read_bytes()
            if blob!=c.git('show',c.PRODUCT+':'+path):changed.add(path)
        self.assertEqual(changed,allowable)
        s=(self.tree/'Tests/ActivityTest.swift').read_text();self.assertEqual(s.count('"tide-compat://downloads'),4);self.assertIn('!TideTestChannel.owns(URL(string:"tide://downloads")!)',s)
    def test_staging_is_idempotent_and_original_untouched(self):
        self.assertRaises(ValueError,c.create,self.tree)
        other=c.create(self.root/'staged-twice')
        for p in self.tree.rglob('*'):
            if p.is_file():self.assertEqual(p.read_bytes(),(other/p.relative_to(self.tree)).read_bytes())
        self.assertIn('CFBundleURLSchemes: [tide]',c.git('show',c.PRODUCT+':project.yml').decode())
    def test_exact_macho(self): c.macho_unsigned(mach())
    def test_unexpected_macho(self):
        for data in (b'x',mach(7),mach(sig=True),mach()[:36]):self.assertRaises((ValueError,struct.error),c.macho_unsigned,data)
    def test_bundle_verification(self):
        with tempfile.TemporaryDirectory() as tmp:
            ipa=Path(tmp)/'fixture.zip';fixture(ipa);report=c.attest(ipa);self.assertFalse(report['releaseAccepted'] if 'releaseAccepted' in report else report['acceptedOriginalFiles']);self.assertFalse(report['physicalDeviceTested']);self.assertEqual(report['sha256'],hashlib.sha256(ipa.read_bytes()).hexdigest())
    def test_rejects_coexistence_regressions(self):
        with tempfile.TemporaryDirectory() as tmp:
            ipa=Path(tmp)/'fixture.zip';m='Payload/Tide.app/Info.plist'
            cases=[
               lambda r:r[m].update(CFBundleIdentifier=c.ORIGINAL),
               lambda r:r[m].update(CFBundleURLTypes=[dict(CFBundleURLName=c.ID,CFBundleURLSchemes=['tide'])]),
               lambda r:r[m]['CFBundleDocumentTypes'][0].update(LSHandlerRank='Owner'),
               lambda r:r[m].update(UTExportedTypeDeclarations=[{'UTTypeIdentifier':c.TYPE}]),
               lambda r:r[m].update(BGTaskSchedulerPermittedIdentifiers=[c.ORIGINAL+'.finalize']),
               lambda r:r[m].update(LSSupportsOpeningDocumentsInPlace=False),
               lambda r:r[m].update(CFBundleVersion='73'),
               lambda r:r['Payload/Tide.app/zh-Hans.lproj/InfoPlist.strings'].update(CFBundleDisplayName='拾流'),
               lambda r:r.update({'Payload/Tide.app/embedded.mobileprovision':b'not allowed'}),
               lambda r:r.update({'Payload/Tide.app/_CodeSignature/CodeResources':b'not allowed'}),
               lambda r:r.update({'Payload/Tide.app/not-listed':mach()}),
               lambda r:r.update({'../outside/file':b'never extract'}),
               lambda r:r.update({'Payload/Tide.app/PlugIns/TideShare.appex/TideShare':mach(7)})]
            for modify in cases:
                with self.subTest(mutation=modify):
                    fixture(ipa,modify);self.assertRaises((ValueError,KeyError),c.attest,ipa)
if __name__=='__main__':unittest.main()
