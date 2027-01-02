"""Synthetic file preparation and exact native-result validation; no app data collection."""
import argparse
import hashlib
import json
from pathlib import Path
import struct
import uuid

FILENAME = 'Tide75Mixed.tidebackup'
ROW = '5794E465-1DC2-4E90-A602-EF75BA354F6E'
CASE = 'testUnifiedMixedBackupInOrdinaryDownloadsAfterRelaunch'
ID = 'com.raysec.tide.compat'
def must(condition, message):
    if not condition:
        raise ValueError(message)

def fixture():
    records = [
        ('history', dict(source='https://example.org/unified75', title='Tide75 Synthetic History',
                         site='网页', summary='Synthetic favorite', date=780000000, favorite=True)),
        ('download', dict(id=ROW, title='Tide75 Synthetic Download', site='网页', date=780000001,
                          kind='video', status='已完成', saved=False, width=120, height=80, bytes=4096)),
    ]
    body = bytearray(b'Tide-Records/1\n')
    for kind, row in records:
        frame = json.dumps({kind: {'_0': row}}, ensure_ascii=False, separators=(',', ':')).encode()
        body += struct.pack('>I', len(frame)) + frame
    return bytes(body) + hashlib.sha256(body).digest()

def shelf(container, device):
    device = str(uuid.UUID(device)).lower()
    container = Path(container).resolve(strict=True)
    must(container.parts[-5:-1] == ('data','Containers','Data','Application'), 'not a disposable app container')
    must(container.parents[4].name.lower() == device and len(container.name) == 36, 'wrong device/container')
    docs = container / 'Documents'
    must(docs.is_dir() and not docs.is_symlink(), 'invalid documents')
    folder = docs / '记录备份'
    return folder

def seed(container, device):
    folder = shelf(container, device)
    folder.mkdir(mode=0o700, exist_ok=True)
    must(folder.is_dir() and not folder.is_symlink(), 'invalid shelf')
    data = fixture()
    f = folder / FILENAME
    with f.open('xb') as out:
        out.write(data)
    f.chmod(0o444)

def unchanged(container, device):
    folder = shelf(container, device)
    f = folder / FILENAME
    data = fixture()
    must(not folder.is_symlink() and not f.is_symlink() and f.is_file() and
         f.stat().st_size == len(data) and not(f.stat().st_mode & 0o222) and
         f.read_bytes() == data, 'fixture removed, replaced or modified during import')

def audit(summary, tests, device):
    matches = []
    def walk(node):
        if isinstance(node, dict):
            if node.get('nodeType') == 'Test Case':
                matches.append(node)
            for v in node.values():
                walk(v)
        elif isinstance(node, list):
            for v in node: walk(v)
    walk(tests)
    must(len(matches)==1 and matches[0].get('name') == CASE+'()' and
         matches[0].get('result') == 'Passed' and
         matches[0].get('nodeIdentifier') == 'RecordImportControls/'+CASE+'()', 'wrong or missing XCTest')
    must(summary.get('result') == 'Passed' and summary.get('totalTestCount')==1 and
         len(summary['devicesAndConfigurations'])==1, 'wrong test result/destination')
    config = summary['devicesAndConfigurations'][0]
    for row in [summary, config]:
        must(all(row.get(k)==v for k,v in {'passedTests':1,'failedTests':0,'skippedTests':0,'expectedFailures':0}.items()), 'skipped/extra/missing actual case')
    d = config['device']
    must(d.get('deviceId','').lower()==str(uuid.UUID(device)) and d.get('osVersion')=='27.3' and
         d.get('osBuildNumber')=='24C64' and d.get('architecture')=='arm64' and d.get('platform')=='iOS Simulator',
         'xcresult is not from our exact disposable simulator')
    return {'test':CASE,'result':'passed','runtime':'iOS Simulator 27.3 (24C64)','simulatorUDID':d['deviceId'],
            'evidence':'xcresulttool test-results summary and tests','total':1,'passed':1,'skipped':0,
            'physicalDeviceTested':False}

if __name__=='__main__':
    p = argparse.ArgumentParser()
    p.add_argument('mode',choices=('seed','unchanged','audit')); p.add_argument('device'); p.add_argument('path',type=Path)
    p.add_argument('tests',type=Path,nargs='?'); a=p.parse_args()
    if a.mode=='seed': seed(a.path,a.device)
    elif a.mode=='unchanged': unchanged(a.path,a.device)
    else: print(json.dumps(audit(json.loads(a.path.read_text()),json.loads(a.tests.read_text()),a.device),indent=2))
