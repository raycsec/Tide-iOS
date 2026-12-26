import Foundation
import CommonCrypto

/// Use system AES-CBC for the identity keys defined by RFC 8216. Ciphertext
/// stays in the work folder until a complete file is ready. Clear key material
/// is kept only in local memory for the current assembly.
enum StreamFiles {
    typealias KeyProvider = @Sendable (URL) async throws -> Data
    static func part(_ folder:URL,_ index:Int)->URL {folder.appendingPathComponent("s\(index)")}
    static func directory(_ folder:URL)->URL {folder.appendingPathComponent("stream-parts",isDirectory:true)}

    static func copy(_ file:URL,into output:FileHandle,key:Data?,iv:Data?)throws {
        let source=try FileHandle(forReadingFrom:file)
        defer{try? source.close()}
        var cipher:CCCryptorRef?
        if let key,let iv {
            guard key.count==kCCKeySizeAES128,iv.count==kCCBlockSizeAES128 else{throw StreamIssue.missingKey}
            let status=key.withUnsafeBytes{secret in iv.withUnsafeBytes{vector in
                CCCryptorCreate(CCOperation(kCCDecrypt),CCAlgorithm(kCCAlgorithmAES),CCOptions(kCCOptionPKCS7Padding),
                                secret.baseAddress,key.count,vector.baseAddress,&cipher)
            }}
            guard status==kCCSuccess,cipher != nil else{throw StreamIssue.failed}
        } else if key != nil || iv != nil {throw StreamIssue.missingKey}
        defer{if let cipher {CCCryptorRelease(cipher)}}
        while let bytes=try source.read(upToCount:262144),!bytes.isEmpty {
            try Task.checkCancellation()
            guard let cipher else{try output.write(contentsOf:bytes);continue}
            var buffer=Data(count:bytes.count+2*kCCBlockSizeAES128)
            var produced=0
            let status=bytes.withUnsafeBytes{src in
                buffer.withUnsafeMutableBytes{dest in
                    CCCryptorUpdate(cipher,src.baseAddress,src.count,dest.baseAddress,dest.count,&produced)
                }
            }
            guard status==kCCSuccess else{throw StreamIssue.failed}
            try output.write(contentsOf:buffer.prefix(produced))
        }
        if let cipher {
            var last=Data(count:kCCBlockSizeAES128),produced=0
            let status=last.withUnsafeMutableBytes{dest in CCCryptorFinal(cipher,dest.baseAddress,dest.count,&produced)}
            guard status==kCCSuccess else{throw StreamIssue.failed}
            try output.write(contentsOf:last.prefix(produced))
        }
    }

    static func prefix(_ u:URL)throws->Data {
        let f=try FileHandle(forReadingFrom:u)
        defer{try? f.close()}
        return try f.read(upToCount:2048) ?? Data()
    }
    static func iso(_ data:Data)->Bool {
        guard data.count>=12 else{return false}
        let type=String(decoding:data[4..<8],as:UTF8.self)
        return ["ftyp","styp","moof","moov","mdat","free","wide"].contains(type)
    }
    static func ts(_ data:Data)->Bool {
        data.count>=376 && data[0]==0x47 && data[188]==0x47
    }
    static func originalType(_ data:Data,from link:URL?,mime:String)->String? {
        let ext=link?.pathExtension.lowercased() ?? ""
        if iso(data) {return ["mov","m4v","3gp"].contains(ext) ? ext:"mp4"}
        if ts(data) {return "ts"}
        if data.count>384 && data[4]==0x47 && data[196]==0x47 {return "m2ts"}
        if data.starts(with:[0x1a,0x45,0xdf,0xa3]){
            return ext=="webm" || mime=="video/webm" || data.prefix(128).range(of:Data("webm".utf8)) != nil ? "webm":"mkv"
        }
        if data.count>=12,data.starts(with:Data("RIFF".utf8)),data[8..<12]==Data("AVI ".utf8) {return "avi"}
        if data.starts(with:[0,0,1,0xba]) {return "mpg"}
        if data.starts(with:Data("OggS".utf8)) {return "ogv"}
        return nil
    }
    private static func join(_ slices:[StreamSlice],offset:Int,folder:URL,out:URL,key:KeyProvider)async throws{
        let fm=FileManager.default
        guard fm.createFile(atPath:out.path,contents:nil) else{throw StreamIssue.conversion}
        let sink=try FileHandle(forWritingTo:out)
        defer{try? sink.close()}
        var lastURL:URL?,secret:Data?
        for (i,slice) in slices.enumerated() {
            try Task.checkCancellation()
            let source=part(folder,offset+i)
            guard let bytes=try source.resourceValues(forKeys:[.fileSizeKey]).fileSize,bytes>0,
                  slice.range.map({$0.count==Int64(bytes)}) ?? true else{throw StreamIssue.malformed}
            if let protection=slice.protection {
                if lastURL != protection.locator {
                    secret=try await key(protection.locator)
                    lastURL=protection.locator
                }
                try copy(source,into:sink,key:secret,iv:protection.iv)
            }else{try copy(source,into:sink,key:nil,iv:nil)}
        }
        try sink.synchronize()
    }

    /// Returns the extension of the complete result. Exports do not transcode.
    static func assemble(_ plan:StreamPlan,folder:URL,to destination:URL,key:KeyProvider={ url in try await WebNetwork.identity(url) })async throws->String {
        let fm=FileManager.default
        let temporary=folder.appendingPathComponent("assembly",isDirectory:true)
        if fm.fileExists(atPath:temporary.path){try fm.removeItem(at:temporary)}
        try fm.createDirectory(at:temporary,withIntermediateDirectories:false)
        defer{try? fm.removeItem(at:temporary)}
        let raw=temporary.appendingPathComponent("primary.mp4")
        try await join(plan.video,offset:0,folder:folder,out:raw,key:key)
        let data=try prefix(raw)
        var movie=raw,ext="mp4"
        if ts(data) {
            let converted=temporary.appendingPathComponent("remuxed.mp4")
            do {try TransportMux.remux(raw,to:converted);movie=converted}
            catch let issue as StreamIssue where issue == .conversion && plan.sound.isEmpty {
                // Keep the complete original stream for players supporting its codec.
                ext="ts"
            }
        }else if !iso(data) {throw StreamIssue.malformed}
        if !plan.sound.isEmpty {
            let audio=temporary.appendingPathComponent("audio.m4a")
            try await join(plan.sound,offset:plan.video.count,folder:folder,out:audio,key:key)
            let header=try prefix(audio)
            var track=audio
            if ts(header) {
                track=temporary.appendingPathComponent("remuxed.m4a")
                try TransportMux.remux(audio,to:track,audioOnly:true)
            } else if !iso(header) {
                guard header.count>7,header[0]==255,header[1]&0xf6==0xf0 else{throw StreamIssue.conversion}
                track=temporary.appendingPathComponent("audio.aac")
                try fm.moveItem(at:audio,to:track)
            }
            let combined=temporary.appendingPathComponent("merged.mov")
            try await Library.merge(movie,audio:track,out:combined)
            movie=combined;ext="mov"
        }
        try Task.checkCancellation()
        let file=destination.appendingPathExtension(ext)
        if fm.fileExists(atPath:file.path) {try fm.removeItem(at:file)}
        try fm.moveItem(at:movie,to:file)
        return ext
    }
}
