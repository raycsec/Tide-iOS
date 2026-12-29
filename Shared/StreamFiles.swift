import Foundation
import CommonCrypto

/// Use system AES-CBC for the identity keys defined by RFC 8216. Ciphertext
/// stays in the work folder until a complete file is ready. Clear key material
/// is kept only in local memory for the current assembly.
enum StreamFiles {
    typealias KeyProvider = @Sendable (URL) async throws -> Data
    static func part(_ folder:URL,_ index:Int)->URL {folder.appendingPathComponent("s\(index)")}
    static func directory(_ folder:URL)->URL {folder.appendingPathComponent("stream-parts",isDirectory:true)}

    private struct WritePlan {
        let folder:URL
        var sizes=[Int64]()
        var remaining:Int64=0
        var untilCheck:Int64=0

        init(_ plan:StreamPlan,folder:URL)throws {
            self.folder=folder
            sizes.reserveCapacity(plan.count)
            for i in 0..<plan.count {
                try Task.checkCancellation()
                guard let size=try? StreamOutput.length(part(folder,i)),
                      plan[i].range.map({$0.count==size}) ?? true else{throw StreamIssue.malformed}
                guard size<=DownloadBudget.maximumTransferBytes-remaining else{throw DownloadBudget.Failure.tooLarge}
                sizes.append(size);remaining+=size
            }
            try check(0)
        }
        mutating func check(_ n:Int64)throws {
            guard n<=remaining else{throw StreamIssue.malformed}
            if untilCheck<=0 {
                guard DownloadBudget.permitsWrite(remaining,at:folder) else{throw DownloadBudget.Failure.space}
                untilCheck=8*1024*1024
            }
            untilCheck-=n
            remaining-=n
        }
    }

    private static func copy(_ file:URL,into output:FileHandle,size:Int64,budget:inout WritePlan,key:Data?,iv:Data?)throws {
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
        var left=size
        while left>0 {
            try Task.checkCancellation()
            guard let bytes=try source.read(upToCount:Int(min(left,262144))),!bytes.isEmpty else{throw StreamIssue.malformed}
            try budget.check(Int64(bytes.count))
            left-=Int64(bytes.count)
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
        guard try source.read(upToCount:1)?.isEmpty != false else{throw StreamIssue.malformed}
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
    private static func copySlice(_ source:URL,into sink:FileHandle,at out:URL,size:Int64,budget:WritePlan,
                                  key:Data?,iv:Data?)async throws->WritePlan {
        // Network waits and the final media export never hold a disk slot.
        try await MediaAssembly.writers.run(bytes:budget.remaining,at:out) {
            var updated=budget
            try copy(source,into:sink,size:size,budget:&updated,key:key,iv:iv)
            return updated
        }
    }
    private static func remux(_ source:URL,to dest:URL,audioOnly:Bool=false)async throws {
        try await MediaAssembly.writers.run(bytes:StreamOutput.length(source),at:dest) {
            try TransportMux.remux(source,to:dest,audioOnly:audioOnly)
        }
    }
    private static func join(_ slices:[StreamSlice],offset:Int,folder:URL,out:URL,budget:inout WritePlan,key:KeyProvider)async throws{
        try Data().write(to:out,options:.withoutOverwriting)
        let sink=try FileHandle(forWritingTo:out)
        defer{try? sink.close()}
        var lastURL:URL?,secret:Data?
        for (i,slice) in slices.enumerated() {
            try Task.checkCancellation()
            let source=part(folder,offset+i)
            let size=budget.sizes[offset+i]
            if let protection=slice.protection {
                if lastURL != protection.locator {
                    secret=try await key(protection.locator)
                    lastURL=protection.locator
                }
                budget=try await copySlice(source,into:sink,at:out,size:size,budget:budget,key:secret,iv:protection.iv)
            }else{budget=try await copySlice(source,into:sink,at:out,size:size,budget:budget,key:nil,iv:nil)}
        }
        try Task.checkCancellation()
        try sink.synchronize()
        try sink.close()
    }

    /// Returns the extension of the complete result. Exports do not transcode.
    static func assemble(_ plan:StreamPlan,folder:URL,to destination:URL,key:KeyProvider={ url in try await WebNetwork.identity(url) })async throws->String {
        let fm=FileManager.default
        guard StorageMaintenance.directory(folder) else{throw StreamIssue.malformed}
        let temporary=folder.appendingPathComponent("assembly",isDirectory:true)
        #if MAIN_APP && os(iOS)
        let preview = folder.deletingLastPathComponent().lastPathComponent == "TideMovies"
        #endif
        if fm.fileExists(atPath:temporary.path) {
            #if MAIN_APP && os(iOS)
            if preview { throw StreamIssue.malformed }
            #endif
            try fm.removeItem(at:temporary)
        }
        try Task.checkCancellation()
        var budget=try WritePlan(plan.validated(),folder:folder)
        try fm.createDirectory(at:temporary,withIntermediateDirectories:false)
        defer {
            #if MAIN_APP && os(iOS)
            if !preview || LocalFiles.ownsAssembly(temporary) { try? fm.removeItem(at:temporary) }
            #else
            try? fm.removeItem(at:temporary)
            #endif
        }
        let raw=temporary.appendingPathComponent("primary.mp4")
        try await join(plan.video,offset:0,folder:folder,out:raw,budget:&budget,key:key)
        let data=try prefix(raw)
        var movie=raw,ext="mp4"
        if ts(data) {
            let converted=temporary.appendingPathComponent("remuxed.mp4")
            do {
                try await remux(raw,to:converted)
                movie=converted
                try fm.removeItem(at:raw)
            }
            catch let issue as StreamIssue where issue == .conversion && plan.sound.isEmpty {
                // Keep the complete original stream for players supporting its codec.
                ext="ts"
            }
        }else if !iso(data) {throw StreamIssue.malformed}
        if !plan.sound.isEmpty {
            let audio=temporary.appendingPathComponent("audio.m4a")
            budget.untilCheck=0
            try await join(plan.sound,offset:plan.video.count,folder:folder,out:audio,budget:&budget,key:key)
            let header=try prefix(audio)
            var track=audio
            if ts(header) {
                track=temporary.appendingPathComponent("remuxed.m4a")
                try await remux(audio,to:track,audioOnly:true)
                try fm.removeItem(at:audio)
            } else if !iso(header) {
                guard header.count>7,header[0]==255,header[1]&0xf6==0xf0 else{throw StreamIssue.conversion}
                track=temporary.appendingPathComponent("audio.aac")
                try fm.moveItem(at:audio,to:track)
            }
            let combined=temporary.appendingPathComponent("merged.mov")
            let mainBytes=try StreamOutput.length(movie),trackBytes=try StreamOutput.length(track)
            guard mainBytes<=DownloadBudget.maximumTransferBytes-trackBytes else{throw DownloadBudget.Failure.tooLarge}
            guard DownloadBudget.permitsWrite(mainBytes+trackBytes,at:temporary) else{throw DownloadBudget.Failure.space}
            try Task.checkCancellation()
            try await Library.merge(movie,audio:track,out:combined)
            guard iso(try prefix(combined)) else{throw StreamIssue.conversion}
            movie=combined;ext="mov"
        }
        try Task.checkCancellation()
        guard budget.remaining==0 else{throw StreamIssue.malformed}
        guard try StreamOutput.length(movie)<=DownloadBudget.maximumTransferBytes else{throw DownloadBudget.Failure.tooLarge}
        let file=destination.appendingPathExtension(ext)
        try StreamOutput.install(movie,at:file)
        return ext
    }
}
