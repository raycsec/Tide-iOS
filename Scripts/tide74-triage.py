#!/usr/bin/env python3
"""Manual Beta 74 observation/test artifact guard. Never publishes, signs, or accepts a release."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import platform
import re
import stat
import struct
import subprocess
import sys
import zipfile

SOURCE = "9e007563ef2e4acc61b3a30bb39d1339e3d97cd8"
RUN = "53299653524"
REF = "verify/tide74-owned-diagnostics-preview"
ART = "Tide-record-import-273-1"
NBYTES = 184941111
SHA = "0096003d1c65865f7e04a80888ee7b199789dabee759b95c2ae6df52a9e8b217"
ORIGINAL = "testOriginalPickerDiscardsPreviewWithoutWriting"
SIBLING = "testStandaloneSiblingAppContainerMarker"
FILE = "TidePickerValid.tidebackup"
OWNER = "raycsec/Tide-iOS"
def need(condition, message):
    if not condition: raise ValueError(message)

def instruction(mode):
    need(mode in ("provider-compare","test-ipa"), "unknown mode")
    return f"{mode}:{SOURCE}:{RUN}"

def host(mode, env, system, arch):
    expected = {"GITHUB_ACTIONS":"true", "RUNNER_ENVIRONMENT":"github-hosted", "RUNNER_OS":"macOS",
                "RUNNER_ARCH":"ARM64", "GITHUB_REPOSITORY":OWNER, "GITHUB_REF_NAME":REF,
                "GITHUB_REF":"refs/heads/"+REF, "GITHUB_EVENT_NAME":"workflow_dispatch", "GITHUB_RUN_ATTEMPT":"1"}
    need((system,arch)==("Darwin","arm64") and all(env.get(k)==v for k,v in expected.items()),"wrong host, ref or event")
    event = json.loads(Path(env["GITHUB_EVENT_PATH"]).read_text())
    need(event.get("repository",{}).get("private") is False and event["repository"].get("full_name")==OWNER
         and event.get("inputs",{}).get("build")==instruction(mode),"not the approved explicit public dispatch")

def git(*args):
    return subprocess.check_output(["git",*args],text=True).strip()

def guard(mode):
    host(mode,os.environ,platform.system(),platform.machine())
    need(git("rev-parse","HEAD")==os.environ["GITHUB_SHA"] and git("rev-parse","HEAD^")==SOURCE,
         "not the exact reviewed source ancestry")
    changed=set(git("diff","--name-only",SOURCE,"HEAD").splitlines())
    allowed={".github/workflows/package.yml","Scripts/tide74-triage.py","Scripts/record-runtime273.py",
             "Scripts/record-import-check.sh","Tests/RecordImportControls.swift","Tests/RecordImport/test_triage.py",
             "Tests/RecordImport/triage.md"}
    need(changed and changed<=allowed,"candidate changes a product or unreviewed file")

def load_script(name):
    spec=importlib.util.spec_from_file_location(name,Path(__file__).with_name(name+".py"))
    module=importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module

def evidence(z):
    def read(name):
        paths=[i for i in z.infolist() if i.filename=="out/record-import/"+name]
        need(len(paths)==1 and paths[0].file_size<1024*1024,"missing, oversized or duplicate evidence")
        return json.loads(z.read(paths[0]))
    ctx={"source":SOURCE,"runID":RUN,"attempt":"1"}
    owned=read("owned-feature-acceptance.json"); feat=read("OwnedLocal-feature.json")
    need(all(x.get(k)==v for x in (owned,feat) for k,v in ctx.items()),"wrong owned run")
    need(owned.get("ownedRoute")=="passed" and owned.get("sourceBytesPreserved") is True
         and owned.get("originalFilesCasesProven")==0 and (feat.get("passed"),feat.get("failed"),feat.get("skipped"))==(1,0,0)
         and (feat.get("architecture"),feat.get("osVersion"),feat.get("osBuild"))==("arm64","27.3","24C64")
         and feat["simulatorUDID"]==owned["simulatorUDID"],"no exact owned native evidence")
    for group in ("OriginalFiles","ExportFiles"):
        r=read(group+"-summary.json")
        need((r.get("result"),r.get("totalTestCount"),r.get("failedTests"),r.get("skippedTests"))==("Failed",1,1,0),
             "original failure is missing")
    return {"source":SOURCE,"evidenceRun":RUN,"evidenceArchiveSHA256":SHA,"ownedRoute":"passed",
            "originalFiles":"failed","deviceTested":False,"releaseAccepted":False}

def digest_file(path):
    h=hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda:f.read(1024*1024),b""): h.update(block)
    return h.hexdigest()

def verify_zip(path):
    need(path.stat().st_size==NBYTES and digest_file(path)==SHA,"different upstream evidence archive")
    with zipfile.ZipFile(path) as z: return evidence(z)

def artifact_id(run,listing):
    need(str(run.get("id"))==RUN and run.get("head_sha")==SOURCE and run.get("conclusion")=="failure" and
         run.get("repository",{}).get("full_name")==OWNER and run["repository"].get("private") is False and
         run.get("head_branch")=="verify/tide74-ios273-owned-first" and run.get("run_attempt")==1,
         "different checkout, repository, run or terminal outcome")
    matches=[a for a in listing.get("artifacts",[]) if a.get("name")==ART]
    need(len(matches)==1,"missing/ambiguous evidence")
    a=matches[0]
    need(a.get("expired") is False and a.get("digest")=="sha256:"+SHA and
         str(a.get("id","")).isdigit() and a.get("size_in_bytes")==NBYTES, "not the exact downloadable official artifact")
    return str(a["id"])

def snapshot(tide,publisher,strict=True):
    roots=[Path(tide),Path(publisher)]
    need(roots[0].resolve()!=roots[1].resolve(),"duplicate app containers")
    def ident(p):
        st=p.lstat()
        need(stat.S_ISDIR(st.st_mode),"not a literal directory")
        return hashlib.sha256(f"{st.st_dev}:{st.st_ino}".encode()).hexdigest()
    receipt={}
    for key,root,rel,expected in (
            ("receiver",roots[0],"记录备份/"+FILE,"9d73fb62e1deb82a131ae18c2dcd11f1b137c090ef57f20ce530f238043a831f"),
            ("publisher",roots[1],"Publisher.txt",hashlib.sha256(b"Synthetic test publisher. Actual backups are exported separately.").hexdigest())):
        docs=root/"Documents";file=docs/rel
        item={"container":ident(root),"documents":ident(docs),"marker":"missing"}
        try: st=file.lstat()
        except FileNotFoundError: pass
        else:
            # Never follow a replaced parent directory or read an unexpected
            # target outside the synthetic folder. A negative is evidence too.
            safe=stat.S_ISREG(st.st_mode) and 0<st.st_size<1024*1024 and file.resolve()==docs.resolve()/rel
            item["marker"]="exact" if safe and digest_file(file)==expected else "changed"
        if strict: need(item["marker"]=="exact","missing or altered synthetic marker")
        receipt[key]=item
    return receipt

def identities(before,after):
    need(set(before)==set(after)=={"receiver","publisher"},"missing observations")
    return {k:{"sameContainer":before[k]["container"]==after[k]["container"],
               "sameDocuments":before[k]["documents"]==after[k]["documents"],
               "sameMarker":before[k]["marker"]=="exact" and after[k]["marker"]=="exact"} for k in before}

def sibling(report,receipt,log,rc):
    configs=report.get("devicesAndConfigurations",[])
    need(len(configs)==1,"wrong configuration count"); c=configs[0];d=c.get("device",{})
    need((d.get("platform"),d.get("architecture"),d.get("osVersion"),d.get("osBuildNumber"))==
         ("iOS Simulator","arm64","27.3","24C64") and d.get("deviceId","").lower()==receipt["simulatorUDID"],
         "wrong diagnostic destination")
    passed=(rc==0 and report.get("result")=="Passed" and report.get("totalTestCount")==1 and
            all((x.get("passedTests"),x.get("failedTests"),x.get("skippedTests"),x.get("expectedFailures"))==(1,0,0,0)
                for x in (report,c)) and
            f"TIDEFILES diagnostic-only sibling-container-marker-visible; no-open-no-import" in log.splitlines() and
            len(re.findall(r"(?m)^Test Case '-\[TideViewerTests\.RecordImportControls "+SIBLING+r"\]' passed \([0-9.]+ seconds\)\.$",log))==1)
    return {"siblingMarker":"observed" if passed else "not-demonstrated","sameDevice":receipt["simulatorUDID"],
            "importAttempted":False,"releaseAccepted":False}

def inspect_ipa(path):
    # Scripts/build.sh already rejects incorrect SDK, entitlements and symbol mismatch.
    # Re-open the actual IPA and independently check each device executable.
    with zipfile.ZipFile(path) as z:
        names=z.namelist()
        need(len(names)==len(set(names)) and z.testzip() is None,"invalid archive")
        root="Payload/Tide.app/"
        need(not any(x.endswith("/embedded.mobileprovision") for x in names),"unexpected profile")
        products=[(root,"Tide",""),(root+"PlugIns/TideShare.appex/","TideShare",".share"),
                  (root+"PlugIns/TideActivity.appex/","TideActivity",".activity")]
        observed={x[:-len("Info.plist")] for x in names if x.endswith((".appex/Info.plist",".app/Info.plist"))}
        need(observed=={p for p,_,_ in products},"unexpected app/extension layout")
        for prefix,exe,suffix in products:
            info=plistlib.loads(z.read(prefix+"Info.plist"))
            need((info.get("CFBundleIdentifier"),info.get("CFBundleExecutable"),info.get("CFBundleVersion"),
                  info.get("CFBundleShortVersionString"),info.get("DTPlatformName"))==
                 ("app.raysec.tide"+suffix,exe,"74","1.9.1","iphoneos"),"wrong device product")
            binary=z.read(prefix+exe)
            need(len(binary)>32 and binary[:4]==bytes.fromhex("cffaedfe"),"not a thin 64-bit device Mach-O")
            _,cpu,_,kind,ncmds,cmdbytes,_,_=struct.unpack_from("<8I",binary)
            need(cpu==0x0100000c and kind==2 and cmdbytes<=len(binary)-32 and ncmds<=cmdbytes//8,"not arm64 executable")
            offset=32; platform_id=None
            for _ in range(ncmds):
                need(offset+8<=32+cmdbytes,"truncated load command header")
                cmd,size=struct.unpack_from("<II",binary,offset)
                need(size>=8 and offset+size<=32+cmdbytes,"invalid load commands")
                need(cmd!=0x1D,"unexpected executable code signature")
                if cmd==0x32:
                    need(size>=24 and platform_id is None,"bad platform command")
                    platform_id=struct.unpack_from("<I",binary,offset+8)[0]
                offset+=size
            need(platform_id==2 and offset==32+cmdbytes,"not an iPhone device executable")

def write(path,body):
    with Path(path).open("x",encoding="utf-8") as f: json.dump(body,f,indent=2); f.write("\n")

def main(a):
    mode=a[1]
    if mode=="guard":guard(a[2])
    elif mode=="admit":
        guard("provider-compare")
        return load_script("record-runtime273").main(lambda env,s,a:host("provider-compare",env,s,a))
    elif mode=="id":print(artifact_id(*(json.loads(Path(p).read_text()) for p in a[2:4])))
    elif mode=="evidence":write(a[3],verify_zip(Path(a[2])))
    elif mode=="ipa":inspect_ipa(Path(a[2]))
    elif mode=="snapshot":write(a[4],snapshot(a[2],a[3],Path(a[4]).name=="probe-before.json"))
    elif mode=="identities":
        root=Path(a[2]); before,mid,after=(json.loads((root/f"probe-{x}.json").read_text()) for x in ("before","after-original","after"))
        res={"originalXCTest":identities(before,mid),"standaloneComparisons":identities(mid,after)}
        write(root/"probe-comparison.json",{"observations":res,"isAcceptance":False})
    elif mode=="sibling":
        proof=load_script("record-runtime-proof"); root=Path("out/record-import")
        ref=proof.checked_launch(root,"OriginalFiles","OriginalFiles")
        raw=subprocess.check_output(["xcrun","xcresulttool","get","test-results","summary","--path",
                                     "build/record-import/SiblingFiles.xcresult"],timeout=120)
        res=sibling(json.loads(raw),ref,(root/"SiblingFiles.txt").read_text(),int(a[2]))
        write(root/"SiblingFiles-observation.json",{**proof.context(),**res})
        return 0 if res["siblingMarker"]=="observed" else 1
    else: raise ValueError("unknown mode")
    return 0
if __name__=="__main__": sys.exit(main(sys.argv))
