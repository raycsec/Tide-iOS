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
    static func readReference(_ url:URL)->Reference? {
        guard StorageMaintenance.directory(Space.root),
              url.deletingLastPathComponent().standardizedFileURL.path==root.standardizedFileURL.path,
              let bytes=StorageMaintenance.read(url,limit:StorageMaintenance.referenceLimit),
              let ref=try? JSONDecoder().decode(Reference.self,from:bytes), !ref.asset.isEmpty,
              ref.identity.map({StorageMaintenance.digest($0.key)}) ?? true else{return nil}
        return ref
    }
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
        guard StorageMaintenance.directory(Space.root),
              (try? StorageMaintenance.ensureDirectory(root)) != nil,
              let bytes=try? JSONEncoder().encode(identity),bytes.count<=StorageMaintenance.referenceLimit else{return}
        try? bytes.write(to:fallback(item.id),options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
    }
    private static func legacyIdentity(_ id:UUID,decoder:JSONDecoder)->AlbumDuplicates.Identity? {
        let task=Space.root.appendingPathComponent(id.uuidString).appendingPathComponent("task.json")
        guard StorageMaintenance.directory(Space.root) else{return nil}
        if let data=StorageMaintenance.read(task,limit:StorageMaintenance.snapshotLimit),let t=try? decoder.decode(Transfer.self,from:data),
           t.id==id,let identity=AlbumDuplicates.identity(t.asset,site:t.site,source:t.source) {
            return identity
        }
        guard let bytes=StorageMaintenance.read(fallback(id),limit:StorageMaintenance.referenceLimit),
              let identity=try? decoder.decode(AlbumDuplicates.Identity.self,from:bytes),
              StorageMaintenance.digest(identity.key) else{return nil}
        return identity
    }
    // A gallery may be opened before the first storage check after an upgrade.
    // Recover the identity for old references without modifying the index.
    static func forPreview(_ reference:Reference)->Reference {
        guard reference.identity==nil else{return reference}
        var item=reference
        item.identity=legacyIdentity(item.transfer,decoder:JSONDecoder())
        return item
    }
    private static func referenceFile(_ item:Reference) -> URL {
        // The digest prefix avoids opening every reference on each download.
        // Keep one file per PhotoKit asset, including deliberately saved copies.
        let prefix=item.identity.map{$0.key+"_"} ?? ""
        let key=SHA256.hash(data:Data(item.asset.utf8)).map{String(format:"%02x",$0)}.joined()
        return root.appendingPathComponent(prefix+key+".json")
    }
    private static func save(_ item:Reference)throws {
        let bytes=try JSONEncoder().encode(item)
        guard StorageMaintenance.directory(Space.root),bytes.count<=StorageMaintenance.referenceLimit,
              item.identity.map({StorageMaintenance.digest($0.key)}) ?? true else{throw CocoaError(.fileWriteUnknown)}
        try StorageMaintenance.ensureDirectory(root)
        try bytes.write(to:referenceFile(item),options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
    }
    static func all(matching keys:Set<String>?=nil, migrate:Bool=true)->[Reference]{
        let fm=FileManager.default
        guard StorageMaintenance.directory(Space.root),StorageMaintenance.directory(root) else{return []}
        let started=Date()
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
            guard var ref=readReference(url) else{canPrune=false;continue}
            // Only a real legacy PhotoKit reference may consume a fallback.
            if migrate, ref.identity==nil,let identity=legacyIdentity(ref.transfer,decoder:decoder) {
                ref.identity=identity
                let stamp=StorageMaintenance.Stamp(url)
                do {
                    try save(ref)
                    if !name.contains("_"),let stamp,StorageMaintenance.directory(Space.root) {
                        StorageMaintenance.remove(url,ifUnchanged:stamp)
                    }
                }catch {canPrune=false}
            }
            if ref.identity==nil {unresolved.insert(ref.transfer)}
            if let keys,ref.identity.map({keys.contains($0.key)}) != true {continue}
            result.append(ref)
        }
        // Only an unfiltered, successful migration can prove that no old
        // reference still depends on a fallback. A limited Photos permission
        // is never evidence that an asset can be forgotten.
        if migrate && keys==nil && canPrune && !Task.isCancelled {
            for url in urls where url.pathExtension=="identity" {
                guard let id=UUID(uuidString:url.deletingPathExtension().lastPathComponent),
                      !unresolved.contains(id),let stamp=StorageMaintenance.Stamp(url),
                      stamp.modified<started,StorageMaintenance.directory(Space.root) else{continue}
                StorageMaintenance.remove(url,ifUnchanged:stamp)
            }
        }
        return result
    }
    static func maintain() {
        guard !Task.isCancelled, StorageMaintenance.directory(Space.root),StorageMaintenance.directory(root),
              let files=try? FileManager.default.contentsOfDirectory(atPath:root.path),
              files.contains(where:{$0.hasSuffix(".identity")}) else{return}
        _=all()
    }
    private static func legacyCount(excluding known:Set<UUID>)->Int {
        struct Flags:Decodable {let id:UUID;let saved:Bool}
        guard StorageMaintenance.directory(Space.root),
              let names=try? FileManager.default.contentsOfDirectory(atPath:Space.root.path) else{return 0}
        var count=0
        let decoder=JSONDecoder()
        for name in names {
            if Task.isCancelled {break}
            guard let id=UUID(uuidString:name),!known.contains(id),
                  let data=StorageMaintenance.read(Space.root.appendingPathComponent(name).appendingPathComponent("task.json"),
                                                   limit:StorageMaintenance.snapshotLimit),
                  let flags=try? decoder.decode(Flags.self,from:data),flags.id==id,flags.saved else{continue}
            count+=1
        }
        return count
    }
    // A missing asset under limited access says nothing about whether it
    // still exists. Never edit Photos or delete records newly created by
    // another process, and never guess the owner of an unfamiliar file.
    struct UnusedReference: Sendable {
        let file: URL
        let asset: String
        let stamp: StorageMaintenance.Stamp
    }

    private static var canVerify: Bool {
        PHPhotoLibrary.authorizationStatus(for:.readWrite) == .authorized &&
            PHPhotoLibrary.shared().unavailabilityReason == nil
    }

    private static func options() -> PHFetchOptions {
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        options.includeAllBurstAssets = true
        return options
    }

    private static func eligible(_ reference: Reference, before cutoff: Date) -> UnusedReference? {
        let file = referenceFile(reference)
        guard let stamp = StorageMaintenance.Stamp(file), stamp.modified < cutoff,
              let confirmed = readReference(file), confirmed.asset == reference.asset,
              confirmed.transfer == reference.transfer, referenceFile(confirmed) == file,
              StorageMaintenance.Stamp(file) == stamp else { return nil }
        return UnusedReference(file:file, asset:reference.asset, stamp:stamp)
    }

    static func clearUnused(_ candidates: [UnusedReference]) -> Bool {
        guard !candidates.isEmpty else { return true }
        var succeeded = true
        for start in stride(from:0,to:candidates.count,by:150) {
            guard !Task.isCancelled, canVerify else { return false }
            let chunk = candidates[start..<min(start+150,candidates.count)]
            let assets = PHAsset.fetchAssets(withLocalIdentifiers:chunk.map(\.asset),options:options())
            var present = Set<String>()
            for i in 0..<assets.count { present.insert(assets.object(at:i).localIdentifier) }
            for item in chunk where !present.contains(item.asset) {
                guard !Task.isCancelled, canVerify else { return false }
                guard let reference = readReference(item.file), reference.asset == item.asset,
                      referenceFile(reference) == item.file,
                      StorageMaintenance.remove(item.file,ifUnchanged:item.stamp) else {
                    succeeded = false
                    continue
                }
            }
        }
        return succeeded
    }

    struct Totals: Sendable {
        var access:PHAuthorizationStatus
        var bytes:Int64=0
        var visible=0
        var missing=0
        var uncertain=0
        var unknownSize=0
        var old=0
        var unused = [UnusedReference]()
        var unusedBytes: Int64 = 0
    }
    static func inspect()->Totals{
        let access=PHPhotoLibrary.authorizationStatus(for:.readWrite)
        var result=Totals(access:access)
        // A storage refresh is read-only. Legacy normalization runs during
        // housekeeping, never merely because the user selected another cache.
        let recorded=all(migrate:false)
        let ids=Array(Set(recorded.map(\.asset)))
        guard access == .authorized || access == .limited else{result.uncertain=ids.count;return result}
        result.old=legacyCount(excluding:Set(recorded.map(\.transfer)))
        var missing = Set<String>()
        for start in stride(from:0,to:ids.count,by:150) {
            if Task.isCancelled {break}
            let chunk=Array(ids[start..<min(start+150,ids.count)])
            if Task.isCancelled { return result }
            let assets=PHAsset.fetchAssets(withLocalIdentifiers:chunk,options:options())
            if access == .limited {result.uncertain += chunk.count-assets.count}
            else if assets.count < chunk.count {
                result.missing += chunk.count-assets.count
                missing.formUnion(chunk)
            }
            for i in 0..<assets.count {
                let a=assets.object(at:i)
                missing.remove(a.localIdentifier)
                let parts=PHAssetResource.assetResources(for:a).filter{[.photo,.video,.pairedVideo].contains($0.type)}
                result.visible+=1
                if #available(iOS 27.0,*) {
                    let sizes=parts.compactMap{$0.dataSize}
                    if sizes.count != parts.count || parts.isEmpty {result.unknownSize+=1}
                    for size in sizes {
                        let bytes=max(0,Int64(clamping:size))
                        result.bytes+=min(bytes,Int64.max-result.bytes)
                    }
                }else {result.unknownSize+=1}
            }
        }
        if !missing.isEmpty, canVerify {
            let cutoff = Date().addingTimeInterval(-86400)
            var seen = Set<URL>()
            for ref in recorded where missing.contains(ref.asset) {
                if Task.isCancelled { return result }
                guard let candidate = eligible(ref,before:cutoff), seen.insert(candidate.file).inserted,
                      let info = try? candidate.file.resourceValues(forKeys:[.totalFileAllocatedSizeKey,.fileAllocatedSizeKey])
                else { continue }
                let size = Int64(info.totalFileAllocatedSize ?? info.fileAllocatedSize ?? Int(candidate.stamp.bytes))
                result.unusedBytes += min(Int64.max-result.unusedBytes,max(0,size))
                result.unused.append(candidate)
            }
        }
        return result
    }
}
