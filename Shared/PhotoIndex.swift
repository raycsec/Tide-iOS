import Foundation
import Photos
import CryptoKit

// Keep only references returned by PhotoKit for creations from this app.
// Neither the library nor its totals are inferred from download rows.
enum PhotoIndex {
    struct Reference:Codable {
        var transfer:UUID
        var asset:String
    }
    final class Pending:@unchecked Sendable {
        // Written in PhotoKit's change block and read after its completion.
        var id:String?
    }
    static var root:URL {Space.root.appendingPathComponent("PhotoRefs",isDirectory:true)}
    static func append(_ id:String,transfer:UUID) {
        guard !id.isEmpty else{return}
        let key=SHA256.hash(data:Data(id.utf8)).map{String(format:"%02x",$0)}.joined()
        let item=Reference(transfer:transfer,asset:id)
        try? FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        try? JSONEncoder().encode(item).write(to:root.appendingPathComponent(key+".json"),options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
    }
    static func all()->[Reference]{
        let urls=(try? FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:nil)) ?? []
        return urls.compactMap{url in
            guard let bytes=try? Data(contentsOf:url) else{return nil}
            return try? JSONDecoder().decode(Reference.self,from:bytes)
        }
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
