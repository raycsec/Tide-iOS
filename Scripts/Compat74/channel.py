#!/usr/bin/env python3
"""Create an isolated, unsigned test flavor from an immutable source archive."""
from pathlib import Path, PurePosixPath
import argparse, hashlib, io, json, os, plistlib, re, stat, struct, subprocess, sys, tarfile, zipfile

PRODUCT="9e007563ef2e4acc61b3a30bb39d1339e3d97cd8"
PARENT="ea4c988ab4919612894ee77f87b5e1e46f4d373b"
BRANCH="verify/tide74-compat-install2"
ID="com.raysec.tide.compat"
SCHEME="tide-compat"
TYPE="app.raysec.tide.records"
ORIGINAL="app.raysec.tide"
REPO=Path(__file__).resolve().parents[2]
NAMES={
    "Tide":("拾流测试版","拾流測試版","Tide Beta"),
    "TideShare":("用拾流测试版下载","用拾流測試版下載","Save with Tide Beta"),
    "TideActivity":("拾流测试进度","拾流測試進度","Tide Beta Progress")}
TARGETS=(("Tide","App",""),("TideShare","Share",".share"),("TideActivity","Widget",".activity"))
def require(value, why):
    if not value: raise ValueError(why)
def git(*args): return subprocess.check_output(["git","-C",str(REPO),*args])
def guard(request):
    sha=git("rev-parse","HEAD").decode().strip()
    require(sha==os.environ["GITHUB_SHA"] and request=="compat-ipa:"+sha,"wrong immutable dispatch")
    require(os.environ["GITHUB_REF"]=="refs/heads/"+BRANCH and os.environ["GITHUB_REPOSITORY"]=="raycsec/Tide-iOS" and os.environ["GITHUB_RUN_ATTEMPT"]=="1" and os.environ["GITHUB_EVENT_NAME"]=="workflow_dispatch","wrong run")
    require(git("rev-parse","HEAD^").decode().strip()==PARENT,"unexpected parent")
    files=git("diff","--name-only",PARENT,sha).decode().splitlines()
    require(set(files)=={"Scripts/Compat74/channel.py","Scripts/Compat74/test_channel.py","Scripts/Compat74/README.md",".github/workflows/package.yml"},"unexpected tracked changes")
def rep(data,old,new,count=1):
    require(data.count(old)==count,"unexpected pinned source "+repr(old[:90]))
    return data.replace(old,new)
def host_temp_spelling(raw,physical,platform):
    # Accept only the exact Apple system-root alias; never a link inside it.
    return (raw == physical or (platform == "darwin" and len(raw.parts)>2
            and raw.parts[1] in ("var","tmp") and physical == Path("/private")/raw.relative_to("/")))

def runner_root():
    # RUNNER_TEMP is the workflow runner's directory, not a dispatch input.
    root=Path(os.environ["RUNNER_TEMP"])
    require(root.is_absolute() and ".." not in root.parts and root!=Path("/")
            and root.is_dir() and not root.is_symlink(),"invalid runner temp")
    physical=root.resolve(strict=True)
    require(host_temp_spelling(root,physical,sys.platform),"untrusted runner temp alias")
    return physical

def create(dest):
    # New dir only. Never transform a working checkout or accept linked paths.
    dest=Path(dest).absolute()
    require(not dest.exists() and not dest.is_symlink() and dest.parent.resolve(strict=True)==dest.parent,"destination must be fresh")
    dest.mkdir(mode=0o700)
    tar=git("archive","--format=tar",PRODUCT)
    with tarfile.open(fileobj=io.BytesIO(tar),mode="r:") as archive:
        seen=set()
        for member in archive:
            name=PurePosixPath(member.name)
            require(name.parts and ".." not in name.parts and not name.is_absolute() and name not in seen and (member.isdir() or member.isfile()),"unexpected archive member")
            seen.add(name);p=dest/name
            if member.isdir(): p.mkdir(exist_ok=True,parents=True);continue
            p.parent.mkdir(exist_ok=True,parents=True)
            with p.open("xb") as writer: writer.write(archive.extractfile(member).read())
            p.chmod(0o755 if member.mode&0o111 else 0o644)
    def edit(name,fn):
        p=dest/name
        old=p.read_bytes()
        txt=old.decode()
        # Preserve the existing file's LF/CRLF format.
        crlf=b"\r\n" in old; normal=txt.replace("\r\n","\n")
        new=fn(normal);require(new!=normal,"empty edit "+name)
        p.write_bytes((new.replace("\n","\r\n") if crlf else new).encode())
    def model(s):
        anchor="/// A compact snapshot."
        ns='''/// Identity shared by the signed test app, share view, and ActivityKit widget.
enum TideTestChannel {
    static let scheme = "@SCHEME@"
    static func owns(_ url: URL) -> Bool { url.scheme?.lowercased() == scheme }
}

'''.replace("@SCHEME@",SCHEME)
        return rep(rep(s,anchor,ns+anchor),'url.scheme = "tide"','url.scheme = TideTestChannel.scheme')
    edit("Shared/ActivityModel.swift",model)
    edit("App/TideApp.swift",lambda s:rep(s,'url.scheme?.lowercased()=="tide"','TideTestChannel.owns(url)'))
    def transfers(s):
        s=rep(s,'static let group="group.app.raysec.tide"','// No shared App Group in the independent compatibility test channel.')
        s=rep(s,'static let shared=FileManager.default.containerURL(forSecurityApplicationGroupIdentifier:group)','static let shared: URL? = nil')
        s=rep(s,'static let defaults=shared == nil ? UserDefaults.standard : (UserDefaults(suiteName:group) ?? .standard)','static let defaults = UserDefaults.standard')
        s=rep(s,'            if Space.shared != nil {config.sharedContainerIdentifier=Space.group}\n','')
        return rep(rep(s,ORIGINAL+'.transfers"',ID+'.transfers"'),ORIGINAL+'.share.transfers"',ID+'.share.transfers"')
    edit("Shared/Transfers.swift",transfers)
    edit("Shared/SharePanel.swift",lambda s:rep(rep(s,'            Button("复制群组标识") { copy(Space.group) }\n',''),'Text(verbatim: note + "\\n\\n" + Space.group)','Text(verbatim: note)'))
    edit("App/Permissions.swift",lambda s:rep(s,'                LabeledContent("App 群组") {\n                    Text(verbatim:Space.group).font(.footnote.monospaced()).textSelection(.enabled)\n                }\n',''))
    def spec(s):
        s=rep(s,"  bundleIdPrefix: app.raysec","  bundleIdPrefix: com.raysec")
        for target,_,suffix in TARGETS:
            s=rep(s,"PRODUCT_BUNDLE_IDENTIFIER: "+ORIGINAL+suffix+"\n","PRODUCT_BUNDLE_IDENTIFIER: "+ID+suffix+"\n")
            if target!="TideActivity":
                s=rep(s,"        CODE_SIGN_ENTITLEMENTS: Entitlements/"+target+".entitlements\n","")
        for old,new in (("CFBundleDisplayName: 拾流\n","CFBundleDisplayName: "+NAMES["Tide"][0]+"\n"),("CFBundleDisplayName: 用拾流下载","CFBundleDisplayName: "+NAMES["TideShare"][0]),("CFBundleDisplayName: 拾流进度","CFBundleDisplayName: "+NAMES["TideActivity"][0]),("LSHandlerRank: Owner","LSHandlerRank: Alternate"),("UTExportedTypeDeclarations:","UTImportedTypeDeclarations:"),("CFBundleURLName: "+ORIGINAL,"CFBundleURLName: "+ID),("CFBundleURLSchemes: [tide]","CFBundleURLSchemes: ["+SCHEME+"]")):
            s=rep(s,old,new)
        # Fixture/test bundles are never in the IPA; prevent collisions in isolated tests too.
        return rep(rep(s,ORIGINAL+".test-import-source",ID+".test-import-source"),ORIGINAL+".viewerTests",ID+".viewerTests")
    edit("project.yml",spec)
    for target,folder,_ in TARGETS:
        for lang,label in zip(("zh-Hans","zh-Hant","en"),NAMES[target]):
            def label_edit(s):
                s,n=re.subn(r'^"CFBundleDisplayName" = "[^"\n]+";', '"CFBundleDisplayName" = "'+label+'";',s,flags=re.M)
                require(n==1,"unexpected localization");return s
            edit(f"{folder}/{lang}.lproj/InfoPlist.strings",label_edit)
    def tests(s):
        s=rep(s,'"tide://downloads','"'+SCHEME+'://downloads',3)
        return rep(s,'        let route = attrs.downloadURL', '''        precondition(TideTestChannel.owns(URL(string:"@SCHEME@://downloads")!))
        precondition(!TideTestChannel.owns(URL(string:"tide://downloads")!))
        precondition(!TideTestChannel.owns(URL(string:"https://example.invalid")!))
        let route = attrs.downloadURL'''.replace('@SCHEME@',SCHEME))
    edit("Tests/ActivityTest.swift",tests)
    def runner(s):
        start=s.index("identity='app.raysec.tide'");end=s.index("for target,suffix in [(app,",start)
        # This only changes packaging assertions on the *isolated staged project*.
        # No original branch workflow, original source tests or source CI gate changes.
        s=s[:start]+'''identity='@ID@'
project=Path("Tide.xcodeproj/project.pbxproj").read_text()
assert "Entitlements/Tide.entitlements" not in project and "Entitlements/TideShare.entitlements" not in project
assert 'static let shared: URL? = nil' in Path('Shared/Transfers.swift').read_text()
assert 'forSecurityApplicationGroupIdentifier' not in Path('Shared/Transfers.swift').read_text()
checks.append('Isolated test: no App Group; share foreground-only; original Files not accepted')
'''.replace('@ID@',ID)+s[end:]
        s=rep(s,"  # Check the built Info.plist, not just the XcodeGen spec.","  assert p['CFBundleURLTypes']==[{'CFBundleURLName':identity,'CFBundleURLSchemes':['"+SCHEME+"']}] and 'UTExportedTypeDeclarations' not in p")
        s=rep(s,"UTExportedTypeDeclarations',[]","UTImportedTypeDeclarations',[]")
        s=rep(s,"identity+'.records'","'"+TYPE+"'",2)
        s=rep(s,"d.get('CFBundleTypeRole')=='Viewer' and","d.get('CFBundleTypeRole')=='Viewer' and d.get('LSHandlerRank')=='Alternate' and")
        return s
    edit("Scripts/build.sh",runner)
    return dest

def macho_unsigned(data):
    require(len(data)>32 and data[:4]==b"\xcf\xfa\xed\xfe","not native 64-bit Mach-O")
    cpu,_,kind,n,size=struct.unpack_from("<5I",data,4); require(cpu==0x0100000c and kind==2 and 0<n<4000 and 32+size<=len(data),"wrong executable")
    pos=32;platforms=[]
    for _ in range(n):
        require(pos+8<=32+size,"short load command")
        cmd,length=struct.unpack_from("<II",data,pos)
        require(length>=8 and pos+length<=32+size and cmd!=0x1d,"bad load command or signature present")
        if cmd==0x32:
            require(length>=24,"missing deployment info")
            platforms.append(struct.unpack_from("<I",data,pos+8)[0])
        pos+=length
    require(pos==32+size and platforms==[2],"wrong device platform")

def attest(ipa):
    with zipfile.ZipFile(ipa) as z:
        names=z.namelist();require(len(set(names))==len(names) and 0<len(names)<2048 and sum(i.file_size for i in z.infolist())<128*1024*1024 and z.testzip() is None,"CRC or duplicate")
        for i in z.infolist():
            p=PurePosixPath(i.filename)
            require(not p.is_absolute() and ".." not in p.parts and len(p.parts)>0 and p.parts[0]=="Payload" and not stat.S_ISLNK(i.external_attr>>16),"bad archive path")
        require(not any(x.endswith('/embedded.mobileprovision') or '/_CodeSignature/' in x for x in names),"unexpected signing material")
        infos={x for x in names if x.endswith('/Info.plist')};expected=set();executables=set()
        for target,_,suffix in TARGETS:
            root='Payload/Tide.app/'+('PlugIns/'+target+'.appex/' if suffix else '')
            path=root+'Info.plist';expected.add(path);info=plistlib.loads(z.read(path));exe=root+target;executables.add(exe)
            require(info['CFBundleIdentifier']==ID+suffix and info['CFBundleExecutable']==target and (info['CFBundleShortVersionString'],info['CFBundleVersion'])==('1.9.1','74') and info['MinimumOSVersion']=='27.3',"built identity")
            require(info.get('CFBundleDisplayName')==NAMES[target][0],"base name")
            macho_unsigned(z.read(exe))
            for lang,n in zip(('zh-Hans','zh-Hant','en'),NAMES[target]):
                require(plistlib.loads(z.read(root+lang+'.lproj/InfoPlist.strings'))['CFBundleDisplayName']==n,"localized name")
            if suffix:
                require(info['NSExtension']['NSExtensionPointIdentifier']==('com.apple.share-services' if suffix=='.share' else 'com.apple.widgetkit-extension'),"lost extension")
            else:
                require(info['CFBundleURLTypes']==[{'CFBundleURLName':ID,'CFBundleURLSchemes':[SCHEME]}] and info['BGTaskSchedulerPermittedIdentifiers']==[ID+'.finalize'],"route or scheduler")
                require(info.get('UIFileSharingEnabled') and info.get('LSSupportsOpeningDocumentsInPlace') and not info.get('UTExportedTypeDeclarations'),"document behavior")
                require(any(d['LSHandlerRank']=='Alternate' and TYPE in d['LSItemContentTypes'] for d in info['CFBundleDocumentTypes']),"not alternate")
                require(any(d['UTTypeIdentifier']==TYPE and 'tidebackup' in d['UTTypeTagSpecification']['public.filename-extension'] for d in info['UTImportedTypeDeclarations']),"imported type")
        require(infos==expected,"unexpected embedded target")
        for n in names:
            if n.endswith('/'): continue
            with z.open(n) as f: magic=f.read(4)
            if magic in (b'\xcf\xfa\xed\xfe',b'\xca\xfe\xba\xbe',b'\xca\xfe\xba\xbf'):require(n in executables,"unexpected embedded native code")
    return dict(build=74,channel="compatibility-test-only",originalProduct=PRODUCT,acceptedOriginalFiles=False,physicalDeviceTested=False,signed=False,originalDataShared=False,scheme=SCHEME,sha256=hashlib.sha256(Path(ipa).read_bytes()).hexdigest(),bytes=Path(ipa).stat().st_size)
if __name__=="__main__":
    p=argparse.ArgumentParser(); p.add_argument("action",choices=["stage","guard","verify","runner-root"]);p.add_argument("arg",nargs="?");a=p.parse_args()
    if (a.action=="runner-root")!=(a.arg is None):p.error("runner-root takes no argument; other commands take one")
    if a.action=="runner-root":print(runner_root());sys.exit(0)
    if a.action=="stage":print(create(a.arg))
    elif a.action=="guard":guard(a.arg)
    else: print(json.dumps(attest(a.arg),indent=2))
