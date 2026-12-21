import Foundation
import Photos
import CryptoKit

// Keep only references returned by PhotoKit for creations from this app.
// Neither the library nor its totals are inferred from download rows.
enum PhotoIndex {
    struct Reference:Codable {
        var transfer:UUID
        var asset:String
        var identity:AlbumDuplicates.Identity?=nil
    }
    final class Pending:@unchecked Sendable {
        // Written in PhotoKit's change block and read after its completion.
        var id:String?
    }
    static var root:URL {Space.root.appendingPathComponent("PhotoRefs",isDirectory:true)}
    static func append(_ id:String,transfer:Transfer) {
        guard !id.isEmpty else{return}
        let identity=AlbumDuplicates.identity(transfer.asset,site:transfer.site,source:transfer.source)
        let item=Reference(transfer:transfer.id,asset:id,identity:identity)
        try? save(item)
    }
    private static func fallback(_ id:UUID)->URL {
        root.appendingPathComponent(id.uuidString+".identity")
    }
    // Deleting a legacy task before the first library check would otherwise
    // lose its media identity. Do not enumerate PhotoRefs or call PhotoKit here.
    static func preserveBeforeRemoval(_ item:Transfer) {
        guard item.saved,
              let identity=AlbumDuplicates.identity(item.asset,site:item.site,source:item.source) else{return}
        try? FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        try? JSONEncoder().encode(identity).write(to:fallback(item.id),options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
    }
    private static func legacyIdentity(_ id:UUID,decoder:JSONDecoder)->AlbumDuplicates.Identity? {
        let task=Space.root.appendingPathComponent(id.uuidString).appendingPathComponent("task.json")
        if let data=try? Data(contentsOf:task),let t=try? decoder.decode(Transfer.self,from:data),
           t.id==id,let identity=AlbumDuplicates.identity(t.asset,site:t.site,source:t.source) {
            return identity
        }
        guard let bytes=try? Data(contentsOf:fallback(id)) else{return nil}
        return try? decoder.decode(AlbumDuplicates.Identity.self,from:bytes)
    }
    // A gallery may be opened before the first storage check after an upgrade.
    // Recover the identity for old references without modifying the index.
    static func forPreview(_ reference:Reference)->Reference {
        guard reference.identity==nil else{return reference}
        var item=reference
        item.identity=legacyIdentity(item.transfer,decoder:JSONDecoder())
        return item
    }
    private static func save(_ item:Reference)throws {
        // The digest prefix avoids opening every reference on each download.
        // Keep one file per PhotoKit asset, including deliberately saved copies.
        let prefix=item.identity.map{$0.key+"_"} ?? ""
        let key=SHA256.hash(data:Data(item.asset.utf8)).map{String(format:"%02x",$0)}.joined()
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        try JSONEncoder().encode(item).write(to:root.appendingPathComponent(prefix+key+".json"),options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
    }
    static func all(matching keys:Set<String>?=nil)->[Reference]{
        let fm=FileManager.default
        let urls=(try? fm.contentsOfDirectory(at:root,includingPropertiesForKeys:nil,options:.skipsHiddenFiles)) ?? []
        var result=[Reference]()
        let decoder=JSONDecoder()
        var canPrune=true
        var unresolved=Set<UUID>()
        for url in urls where url.pathExtension=="json" {
            if Task.isCancelled {break}
            let name=url.lastPathComponent
            if let keys,let separator=name.firstIndex(of:"_"),
               !keys.contains(String(name[..<separator])) {continue}
            guard let bytes=try? Data(contentsOf:url),
                  var ref=try? decoder.decode(Reference.self,from:bytes) else{canPrune=false;continue}
            // Only a real legacy PhotoKit reference may consume a fallback.
            if ref.identity==nil,let identity=legacyIdentity(ref.transfer,decoder:decoder) {
                ref.identity=identity
                do {
                    try save(ref)
                    if !name.contains("_") {try fm.removeItem(at:url)}
                }catch {canPrune=false}
            }
            if ref.identity==nil {unresolved.insert(ref.transfer)}
            if let keys,ref.identity.map({keys.contains($0.key)}) != true {continue}
            result.append(ref)
        }
        // Every legacy row is inspected even in a filtered lookup. Remove
        // temporary identities only after a complete, successful migration.
        if canPrune && !Task.isCancelled {
            for url in urls where url.pathExtension=="identity" {
                guard let id=UUID(uuidString:url.deletingPathExtension().lastPathComponent),
                      !unresolved.contains(id) else{continue}
                try? fm.removeItem(at:url)
            }
        }
        return result
    }
    struct Totals {
        var access:PHAuthorizationStatus
        var bytes:Int64=0
        var visible=0
        var missing=0
        var uncertain=0
        var unknownSize=0
        var old=0
    }
    static func inspect()->Totals{
        let access=PHPhotoLibrary.authorizationStatus(for:.readWrite)
        var result=Totals(access:access)
        let recorded=all()
        let legacy=Set(recorded.map(\.transfer))
        result.old=Transfer.readAll().filter{$0.saved && !legacy.contains($0.id)}.count
        let ids=Array(Set(recorded.map(\.asset)))
        guard access == .authorized || access == .limited else{result.uncertain=ids.count;return result}
        for start in stride(from:0,to:ids.count,by:150) {
            if Task.isCancelled {break}
            let chunk=Array(ids[start..<min(start+150,ids.count)])
            let assets=PHAsset.fetchAssets(withLocalIdentifiers:chunk,options:nil)
            if access == .limited {result.uncertain += chunk.count-assets.count}
            else {result.missing += chunk.count-assets.count}
            for i in 0..<assets.count {
                let a=assets.object(at:i)
                let parts=PHAssetResource.assetResources(for:a).filter{[.photo,.video,.pairedVideo].contains($0.type)}
                result.visible+=1
                if #available(iOS 27.0,*) {
                    let sizes=parts.compactMap{$0.dataSize}
                    if sizes.count != parts.count || parts.isEmpty {result.unknownSize+=1}
                    result.bytes+=sizes.reduce(Int64(0)){$0+Int64($1)}
                }else {result.unknownSize+=1}
            }
        }
        return result
    }
}
