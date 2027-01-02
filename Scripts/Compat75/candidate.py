#!/usr/bin/env python3
"""Stage only a reviewed Beta 75 commit and inspect its *unsigned* device product."""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import stat
import subprocess
import zipfile

ROOT = Path(__file__).resolve().parents[2]
BASE = '710c1448985fb1614ba7b4b4b486d2ab3d665cf7'
PARENT = 'c8340e631fc350f49c194e07baa25989a44615f7'
BRANCH = 'feature/tide75-unified-restore2'
REPO = 'raycsec/Tide-iOS'
RECIPE = 'Scripts/Compat74/channel.py'
RECIPE_SHA256 = 'efd6a445468871b3d038868a80f6e91d469f407b3485cdddd5597ff9b7269190'
REQUIRED = {
    'App/QueueHistory.swift', 'App/QueueView.swift', 'App/DownloadSnapshotRow.swift',
    'App/RecordArchive.swift', 'App/RecordArchiveWire.swift', 'App/RecordBackupView.swift',
    'App/RecordCookieBackup.swift', 'App/RecordCookieBackupModel.swift', 'App/RecordStore.swift', 'Scripts/unified-model-checks.sh',
    'Tests/RecordCookieBackupTest.swift', 'Tests/QueueHistoryTest.swift', 'Tests/RecordImportControls.swift',
    'Tests/UnifiedArchive/ArchiveTest.swift', 'Tests/UnifiedArchive/FixtureModels.swift',
}
LANGS = ('zh-Hans', 'zh-Hant', 'en')
def must(test, why):
    if not test:
        raise ValueError(why)

def git(*args):
    return subprocess.check_output(['git', '-C', str(ROOT), *args])

def recipe():
    # The old guard/stager/74 verifier remain immutable for their old workflow.
    # Reuse only its exact, byte-pinned staging recipe in a private module instance.
    path = ROOT / RECIPE
    must(hashlib.sha256(path.read_bytes()).hexdigest() == RECIPE_SHA256, 'unexpected compatibility recipe')
    spec = importlib.util.spec_from_file_location('tide75_compat_recipe', path)
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m

def check_source(sha):
    must(re.fullmatch(r'[a-f0-9]{40}', sha) and git('rev-parse', 'HEAD').decode().strip() == sha, 'commit must be HEAD')
    parents = git('show', '-s', '--format=%P', sha).decode().strip()
    must(parents == PARENT and git('rev-parse', PARENT+'^').decode().strip() == BASE,
         'expected one fix on the immutable first candidate/compatibility base')
    fixpaths=set(git('diff','--name-only','--no-renames',PARENT,sha).decode().splitlines())
    must(fixpaths == {'App/RecordCookieBackup.swift','Tests/RecordCookieBackupTest.swift',
         'Scripts/unified-model-checks.sh','Scripts/Compat75/README.md','Scripts/Compat75/candidate.py',
         'Scripts/Compat75/test_candidate.py','.github/workflows/package.yml'},
         'unexpected fix-path set')
    spec = git('show', sha + ':project.yml')
    old = git('show', BASE + ':project.yml')
    must(old.count(b'CURRENT_PROJECT_VERSION: "74"') == 1 and
         spec == old.replace(b'CURRENT_PROJECT_VERSION: "74"', b'CURRENT_PROJECT_VERSION: "75"'), 'product identity, capabilities or versions drifted')
    must(git('show', sha + ':' + RECIPE) == git('show', BASE + ':' + RECIPE), 'legacy recipe drifted')
    # Protect all old native acceptance/workflows and all signing/config files.
    delta = set(git('diff', '--name-only', '--no-renames', '-z', BASE, sha).decode().split('\0')) - {''}
    allowed = REQUIRED | {'README.md', 'project.yml', 'Scripts/build.sh', '.github/workflows/package.yml',
                           'App/ImportedDownloads.swift'} | {f'Resources/{lang}.lproj/Localizable.strings' for lang in LANGS}
    unexpected = [p for p in sorted(delta - allowed)
                  if not p.startswith(('Scripts/Compat75/', 'Tests/UnifiedArchive/'))]
    must(not unexpected, 'unreviewed path changes: ' + ', '.join(unexpected))
    must(REQUIRED <= delta and '.github/workflows/package.yml' in delta, 'missing unified source/tests')
    before = git('show', BASE + ':Scripts/build.sh').splitlines()
    after = iter(git('show', sha + ':Scripts/build.sh').splitlines())
    must(all(any(line == oldline for line in after) for oldline in before), 'legacy build command removed/reordered')
    must(b'bash Scripts/unified-model-checks.sh' in git('show', sha + ':Scripts/build.sh'), 'missing native model gates')
    before = git('show', BASE + ':Tests/RecordImportControls.swift')
    must(git('show', sha + ':Tests/RecordImportControls.swift').startswith(before), 'existing native acceptance cases changed')
    return sha

def guard(request):
    sha = os.environ.get('GITHUB_SHA', '')
    evt = json.loads(Path(os.environ['GITHUB_EVENT_PATH']).read_bytes())
    must(os.environ.get('GITHUB_REF') == 'refs/heads/' + BRANCH and
         os.environ.get('GITHUB_REPOSITORY') == REPO and os.environ.get('GITHUB_RUN_ATTEMPT') == '1' and
         os.environ.get('GITHUB_EVENT_NAME') == 'workflow_dispatch' and
         evt['repository']['full_name'] == REPO and evt['repository']['private'] is False and
         os.environ.get('GITHUB_ACTOR', '').lower() == REPO.split('/')[0] and
         evt['sender']['login'].lower() == REPO.split('/')[0] and
         evt['inputs']['build'] == request and request in ('unified75:' + sha, 'unified75-ui:' + sha),
         'wrong dispatch, repository, owner, ref, request or attempt')
    return check_source(sha)

def runner_path():
    return recipe().runner_root() / 'tide75-candidate'

def stage(sha, dest):
    check_source(sha)
    m = recipe()
    m.PRODUCT = sha  # critical: NOT the build 74 product pinned in that separate job
    tree = m.create(dest)
    changes = {'Shared/ActivityModel.swift','Shared/Transfers.swift','Shared/SharePanel.swift',
               'App/Permissions.swift','App/TideApp.swift','Tests/ActivityTest.swift','Scripts/build.sh','project.yml'}
    changes |= {f'{folder}/{lang}.lproj/InfoPlist.strings' for _, folder, _ in m.TARGETS for lang in LANGS}
    # git blob IDs certify every new and existing non-transformed source byte.
    listed = {p.relative_to(tree).as_posix() for p in tree.rglob('*') if p.is_file()}
    changed = set()
    seen = set()
    for entry in git('ls-tree','-r','-z',sha).split(b'\0'):
        if not entry:
            continue
        info, path = entry.split(b'\t', 1)
        mode, kind, oid = info.split()
        rel = path.decode()
        must(kind == b'blob' and mode in (b'100644', b'100755') and rel in listed, 'unsupported Git entry')
        data = (tree / rel).read_bytes()
        if hashlib.sha1(b'blob %d\0' % len(data) + data).hexdigest().encode() != oid:
            changed.add(rel)
        seen.add(rel)
    must(listed == seen and changed == changes and REQUIRED <= seen, 'source omitted or transformed outside reviewed recipe')
    spec = (tree / 'project.yml').read_text()
    must('CURRENT_PROJECT_VERSION: "75"' in spec and 'CODE_SIGN_ENTITLEMENTS:' not in spec and
         'App/ImportedDownloads.swift' not in seen, 'wrong staged product')
    for _, _, suffix in m.TARGETS:
        must('PRODUCT_BUNDLE_IDENTIFIER: ' + m.ID + suffix + '\n' in spec, 'wrong component identity')
    return tree

def verify(ipa, sha):
    m = recipe()
    with zipfile.ZipFile(ipa) as z:
        infos = z.infolist()
        names = z.namelist()
        must(0 < len(names) < 2048 and len(set(names)) == len(names) and
             sum(i.file_size for i in infos) <= 128*1024*1024 and z.testzip() is None, 'invalid IPA')
        for i in infos:
            p = PurePosixPath(i.filename)
            must(not p.is_absolute() and '..' not in p.parts and p.parts[:1] == ('Payload',) and
                 not stat.S_ISLNK(i.external_attr >> 16) and not {'embedded.mobileprovision', '_CodeSignature'} & set(p.parts), 'unexpected IPA member/signing material')
        plists, executables = set(), set()
        for target, _, suffix in m.TARGETS:
            base = 'Payload/Tide.app/' + ('PlugIns/' + target + '.appex/' if suffix else '')
            plists.add(base + 'Info.plist')
            executables.add(base + target)
            p = plistlib.loads(z.read(base + 'Info.plist'))
            must((p['CFBundleIdentifier'],p['CFBundleExecutable'],p['CFBundleShortVersionString'],p['CFBundleVersion'],
                  p['MinimumOSVersion'],p['CFBundleDisplayName']) ==
                 (m.ID+suffix,target,'1.9.1','75','27.3',m.NAMES[target][0]), 'wrong built target/version/name')
            m.macho_unsigned(z.read(base + target))
            for lang, name in zip(LANGS, m.NAMES[target]):
                must(plistlib.loads(z.read(base+lang+'.lproj/InfoPlist.strings'))['CFBundleDisplayName'] == name, 'wrong localized target name')
            if suffix:
                must(p['NSExtension']['NSExtensionPointIdentifier'] == ('com.apple.share-services' if suffix == '.share' else 'com.apple.widgetkit-extension'), 'wrong extension')
            else:
                must(p['CFBundleURLTypes'] == [dict(CFBundleURLName=m.ID,CFBundleURLSchemes=[m.SCHEME])] and
                     p['BGTaskSchedulerPermittedIdentifiers'] == [m.ID+'.finalize'] and
                     p['UIFileSharingEnabled'] and p['LSSupportsOpeningDocumentsInPlace'] and 'UTExportedTypeDeclarations' not in p, 'unexpected route/capability')
                must(any(d.get('LSHandlerRank')=='Alternate' and d.get('CFBundleTypeRole')=='Viewer' and m.TYPE in d['LSItemContentTypes']
                         for d in p['CFBundleDocumentTypes']), 'wrong document handler')
                must(any(d.get('UTTypeIdentifier')==m.TYPE and 'tidebackup' in d['UTTypeTagSpecification']['public.filename-extension'] and
                         {'public.data','public.content'} <= set(d['UTTypeConformsTo']) for d in p['UTImportedTypeDeclarations']), 'wrong UTI')
        must({n for n in names if n.endswith('/Info.plist')} == plists, 'unexpected embedded target')
        for n in names:
            if n.endswith('/'): continue
            with z.open(n) as f:
                if f.read(4) in (b'\xcf\xfa\xed\xfe', b'\xca\xfe\xba\xbe', b'\xca\xfe\xba\xbf'):
                    must(n in executables, 'unexpected embedded code')
    return dict(channel='compatibility-test-only',base=BASE,source=sha,build=75,bundleIDs=[m.ID+s for _,_,s in m.TARGETS],
                signed=False,releaseAccepted=False,physicalDeviceTested=False,originalFilesAcceptance=False,
                bytes=ipa.stat().st_size,sha256=hashlib.sha256(ipa.read_bytes()).hexdigest())

if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command',choices=('guard','stage','verify'))
    parser.add_argument('request')
    parser.add_argument('ipa',nargs='?',type=Path)
    args = parser.parse_args()
    sha = guard(args.request)
    if args.command == 'verify':
        must(args.ipa is not None, 'missing final IPA')
        print(json.dumps(verify(args.ipa, sha),indent=2))
    elif args.command == 'stage':
        print(stage(sha,runner_path()))
    else:
        print(sha)
