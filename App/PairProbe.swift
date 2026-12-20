#if DEBUG && targetEnvironment(simulator)
import UIKit
import WebKit
import Photos
import AVFoundation

@MainActor enum PairProbe {
    // This fixture runs the standalone shortcut's offline packager on generated
    // simulator media. It is excluded from the iPhone release.
    static let source = #"""
'use strict';
// Local binary packager. Inputs and output are Base64. No network operations.
function buildPair(still,film,uuid) {
 const U=Uint8Array, zeros=n=>new U(n), ascii=s=>new TextEncoder().encode(s);
 const decode=s=>U.from(atob(s),c=>c.charCodeAt(0));
 const join=(...parts)=>{
   const out=new U(parts.reduce((n,p)=>n+p.length,0));let at=0;
   for(const part of parts){out.set(part,at);at+=part.length}return out;
 };
 const n32=(n,le=false)=>{const arr=zeros(4);new DataView(arr.buffer).setUint32(0,n,le);return arr};
 const n16=(n,le=false)=>{const arr=zeros(2);new DataView(arr.buffer).setUint16(0,n,le);return arr};
 const words=(...nums)=>join(...nums.map(n=>n32(n)));
 const check=(ok,msg)=>{if(!ok)throw new Error(msg)};
 const type=(v,i)=>String.fromCharCode(...v.subarray(i,i+4));
 const box=(name,...parts)=>{const payload=join(...parts);return join(n32(payload.length+8),typeof name==='string'?ascii(name):n32(name),payload)};
 check(/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(uuid),'ID');
 const id=ascii(uuid.toUpperCase());
 function photo(file){
   check(file[0]===255 && file[1]===216,'JPEG');
   let insert=2,end=2,pos=2,exif;
   while(pos+4<file.length && file[pos]===255){
     const tag=file[pos+1];if(tag===218)break;
     if(tag===255){pos++;continue}
     const len=file[pos+2]*256+file[pos+3],next=pos+2+len;
     check(len>=2 && next<=file.length,'JPEG size');
     if(pos===2 && tag===224) insert=end=next;
     if(tag===225 && type(file,pos+4)==='Exif'){
       check(!exif,'duplicate Exif');exif=file.slice(pos+10,next);insert=pos;end=next
     }
     pos=next;
   }
   check(file[pos+1]===218,'JPEG scan');
   const base=exif||U.of(77,77,0,42,0,0,0,0),d=new DataView(base.buffer);
   const le=base[0]===73,short=n=>n16(n,le),long=n=>n32(n,le);
   check((le||base[0]===77)&&base[0]===base[1]&&d.getUint16(2,le)===42,'TIFF');
   const read=o=>{
     const entries=new Map();if(o===0)return {entries,next:0};
     const count=d.getUint16(o,le);let p=o+2;
     check(p+count*12+4<=base.length,'TIFF directory');
     for(let i=0;i<count;i++,p+=12)entries.set(d.getUint16(p,le),base.slice(p,p+12));
     return {entries,next:d.getUint32(p,le)};
   };
   const root=read(d.getUint32(4,le)),ptr=root.entries.get(0x8769);
   const details=read(ptr?new DataView(ptr.buffer).getUint32(8,le):0);
   const maker=join(ascii('Apple iOS\0'),n16(1),ascii('MM'),n16(1),n16(17),n16(2),words(37,32,0),id,zeros(1));
   let buf=join(base,zeros(base.length%2));
   const write=dir=>join(short(dir.entries.size),...[...dir.entries].sort((a,b)=>a[0]-b[0]).map(x=>x[1]),long(dir.next));
   details.entries.set(0x927c,join(short(0x927c),short(7),long(maker.length),long(buf.length)));
   buf=join(buf,maker,zeros(maker.length%2));
   root.entries.set(0x8769,join(short(0x8769),short(4),long(1),long(buf.length)));
   buf=join(buf,write(details));
   buf.set(long(buf.length),4);buf=join(buf,write(root));
   check(buf.length+8<=65535,'Exif size');
   return join(file.subarray(0,insert),U.of(255,225),n16(buf.length+8),ascii('Exif\0\0'),buf,file.subarray(end));
 }
 function movie(file){
   const d=new DataView(file.buffer,file.byteOffset,file.byteLength);
   const u=o=>d.getUint32(o);
   function parse(lo,hi){
     const entries=[];
     for(let i=lo;i<hi;){
       check(i+8<=hi,'box');let n=u(i),header=8;
       if(n===1){check(!u(i+8),'large movie');n=u(i+12);header=16}
       else if(!n){n=hi-i;d.setUint32(i,n)}
       check(n>=header && i+n<=hi && entries.length<4096,'atom size');
       entries.push({at:i,start:i+header,end:i+n,name:type(file,i+4)});i+=n;
     }return entries;
   }
   const child=(a,name)=>parse(a.start,a.end).find(e=>e.name===name);
   const root=parse(0,file.length),moov=root.find(e=>e.name==='moov'),ftyp=root.find(e=>e.name==='ftyp');
   check(moov && root.some(e=>e.name==='mdat') && !root.some(e=>e.name==='moof'),'not flat');
   const headers=parse(moov.start,moov.end),mvhd=headers.find(e=>e.name==='mvhd');
   check(mvhd,'movie header');
   const v1=file[mvhd.start]===1,offset=mvhd.start+(v1?20:12);
   const scale=u(offset),duration=u(offset+(v1?8:4));
   check(scale>0 && duration>0 && duration/scale<120,'duration');
   let video=0,last=0;
   for(const tr of headers.filter(e=>e.name==='trak')){
     const head=child(tr,'tkhd'),handler=child(child(tr,'mdia'),'hdlr');
     const t=u(head.start+(file[head.start]?20:12));
     if(type(file,handler.start+8)==='vide' && !video)video=t;
     last=Math.max(last,t);
   }
   check(video && last<0xfffffffe,'video');d.setUint32(mvhd.end-4,last+2);
   const handler=(sub,role)=>box('hdlr',n32(0),ascii('mhlr'),ascii(sub),zeros(12),U.of(role.length),ascii(role));
   const info=box('meta',box('hdlr',zeros(8),ascii('mdta'),zeros(13)),
     box('keys',words(0,1),box('mdta',ascii('com.apple.quicktime.content.identifier'))),
     box('ilst',box(1,box('data',words(1,0),id))));
   const mark=Math.floor(duration/2),ticks=Math.min(duration-mark,Math.max(1,Math.round(scale/30)));
   const sample=box(1,U.of(255));
   const trackHeader=box('tkhd',words(3,0,0,last+1,0,mark+ticks),zeros(16),
     words(65536,0,0,0,65536,0,0,0,0x40000000,0,0));
   const edits=box('edts',box('elst',words(0,2,mark,0xffffffff,65536,ticks,0,65536)));
   const desc=box('mebx',zeros(6),n16(1),box('keys',box(1,
      box('keyd',ascii('mdta'),ascii('com.apple.quicktime.still-image-time')),box('dtyp',words(0,65)))));
   const table=box('stbl',box('stsd',words(0,1),desc),box('stts',words(0,1,1,ticks)),
     box('stsc',words(0,1,1,1,1)),box('stsz',words(0,sample.length,1)),box('stco',words(0,1,file.length+8)));
   const mediaInfo=box('minf',box('gmhd',box('gmin',words(0,0x00408000,0x80008000,0))),
     box('dinf',box('dref',words(0,1),box('url ',n32(1)))),table);
   const media=box('mdia',box('mdhd',words(0,0,0,scale,ticks,0)),handler('meta','Metadata'),mediaInfo);
   const track=box('trak',trackHeader,box('tref',box('cdsc',n32(video))),edits,media);
   const rebuilt=box('moov',...headers.filter(e=>e.name!=='meta').map(e=>file.subarray(e.at,e.end)),info,track);
   // Retire the old header in place so sample chunk offsets remain unchanged.
   file.set(ascii('free'),moov.at+4);file.fill(0,moov.start,moov.end);
   if(ftyp && ftyp.end-ftyp.start>=8)file.set(ascii('qt  '),ftyp.start);
   return join(file,box('mdat',sample),rebuilt);
 }
 const directory='IMG_'+uuid.slice(0,8).toUpperCase();
 const name=directory+'.pvt/';
 const list=[
   [name,zeros(0)],
   [name+directory+'.JPG',photo(decode(still))],
   [name+directory+'.MOV',movie(decode(film))],
   [name+'metadata.plist',ascii('<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>PFVideoComplementMetadataVersionKey</key><string>1</string></dict></plist>')]
 ];
 const table=Array.from({length:256},(_,i)=>{for(let j=0;j<8;j++)i=(i&1?0xedb88320:0)^(i>>>1);return i});
 const h=x=>n16(x,true),l=x=>n32(x,true);
 const body=[],central=[];let cursor=0;
 for(const [path,data] of list){
   const f=ascii(path);let crc=0xffffffff;
   for(let i=0;i<data.length;i++)crc=table[(crc^data[i])&255]^(crc>>>8);
   const head=join(h(20),h(0),h(0),h(0),h(33),l(crc^0xffffffff),l(data.length),l(data.length),h(f.length),h(0));
   const local=join(l(0x04034b50),head,f);
   body.push(local,data);
   central.push(join(l(0x02014b50),h(20),head,zeros(6),l(path.endsWith('/')?16:0),l(cursor),f));
   cursor+=local.length+data.length;
 }
 const dir=join(...central);
 const bytes=join(...body,dir,l(0x06054b50),zeros(4),h(list.length),h(list.length),l(dir.length),l(cursor),h(0));
 const out=[];
 for(let i=0;i<bytes.length;i+=24576)out.push(btoa(String.fromCharCode(...bytes.subarray(i,i+24576))));
 return out.join('');
}
"""#
    static func run(_ jpeg:Data,_ video:URL)async throws->String {
        let config=WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web=WKWebView(frame:.zero,configuration:config)
        let id=UUID().uuidString
        let clip=try Data(contentsOf:video)
        let expression="(() => {\n"+source+"\nreturn buildPair('"+jpeg.base64EncodedString()+"','"+clip.base64EncodedString()+"','"+id+"')})()"
        let raw=try await web.evaluateJavaScript(expression)
        guard let text=raw as? String,let zip=Data(base64Encoded:text) else{throw Problem("Pair encoding")}
        let dir=URL.temporaryDirectory.appendingPathComponent(id+".pvt",isDirectory:true)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:dir)}
        var files=[String:URL]()
        var p=0
        func n(_ i:Int)->Int {Int(zip[p+i])+256*Int(zip[p+i+1])}
        while p+30<=zip.count,n(0)==0x4b50,n(2)==0x0403 {
            let count=n(18)+65536*n(20),at=p+30+n(26)+n(28)
            guard at+count<=zip.count else{throw Problem("Invalid package")}
            let path=String(decoding:zip[(p+30)..<(p+30+n(26))],as:UTF8.self)
            if count>0 {
                let url=dir.appendingPathComponent((path as NSString).lastPathComponent)
                try zip[at..<(at+count)].write(to:url)
                files[url.pathExtension]=url
            }
            p=at+count
        }
        guard let still=files["JPG"],let mov=files["MOV"],files["plist"] != nil,
              LiveJPEG.identifier(try Data(contentsOf:still))==id else{throw Problem("Pair JPEG id")}
        let asset=AVURLAsset(url:mov)
        let metadata=try await asset.load(.metadata)
        let tracks=try await asset.loadTracks(withMediaType:.metadata)
        let match=metadata.first{$0.identifier == .quickTimeMetadataContentIdentifier}
        let content=try await match?.load(.stringValue)
        guard content==id,!tracks.isEmpty else{throw Problem("Pair MOV metadata")}
        let photo=await PreviewPair(still:still,clip:mov).load(pixels:500)
        guard photo != nil else{throw Problem("Pair PhotoKit preview")}
        return "PASS: standalone WebKit PVT, JPEG and MOV pair accepted by PHLivePhoto"
    }
}
#endif
