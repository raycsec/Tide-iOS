import Foundation

@main enum StorageInventoryTest {
    static func main() throws {
        func home(_ path: String) -> StorageArea {
            StorageArea.home(path.split(separator:"/").map(String.init)[...])
        }
        precondition(home("Library/Caches/WebKit/NetworkCache/Blob") == .cache(.web))
        precondition(home("Library/WebKit/WebsiteData/Default/CacheStorage/Blob") == .cache(.web))
        precondition(home("Library/Caches/com.apple.WebKit.Networking/Cache.db") == .cache(.web))
        precondition(home("Library/WebKit/WebsiteData/LocalStorage/Cache.db") == .websiteData)
        precondition(home("Library/WebKit/WebsiteData/IndexedDB/X") == .websiteData)
        precondition(home("Library/Cookies/Cookies.binarycookies") == .websiteData)
        precondition(home("Library/Caches/com.apple.nsurlsessiond/Cache.db") == .systemTransfers)
        precondition(home("Library/Preferences/settings.plist") == .settings)
        precondition(home("Library/Caches/app/Cache.db") == .managedCaches)
        precondition(home("tmp/Tide-Result-Previews/a.jpg") == .busyThumbnails)
        precondition(home("tmp/CFNetworkDownload_123.tmp") == .systemTransfers)
        precondition(home("tmp/unknown") == .temporary)
        precondition(home("Documents/WebKit/NetworkCache/a") == .documents)
        precondition(home("Documents/记录备份/拾流记录.tidebackup") == .backups)
        var relative = RelativeFileRoute()
        precondition(relative.visit("Library", level: 1) != nil)
        precondition(relative.visit("Preferences", level: 2) != nil)
        let filePath = relative.visit("settings.plist", level: 3)!
        precondition(StorageArea.home(filePath) == .settings)
        precondition(relative.visit("Unexpected", level: 5) == nil)
        precondition(relative.visit("..", level: 2) == nil)
        precondition(relative.visit("history.sqlite", level: 1) == ["history.sqlite"])
        var large = DiskReport()
        for i in 1...50 {
            large.noteUnknown(["file\(i)?secret=1"][...], under: "Home", bytes: Int64(i))
        }
        precondition(large.unknownFiles == 50 && large.largest.count == 32)
        precondition(large.largest.first?.path == "Home/file50" && large.largest.last?.bytes == 19)
        precondition(StorageArea.rootFile("history.sqlite-wal") == .history)
        precondition(StorageArea.rootFile("history.json") == .legacy)
        precondition(StorageArea.rootFile("unknown.json") == .unknown)
        precondition(CacheKind.scratch("TideMovies") == .previews)
        precondition(CacheKind.scratch("TidePictures") == .previews)
        precondition(CacheKind.scratch("TideExports") == .exports)
        precondition(CacheKind.scratch("Documents") == nil)
        precondition(!CacheKind.standard.contains(.stalePhotoIndex))
        precondition(StreamRetirement.owns("stream-parts-" + UUID().uuidString))
        precondition(!StreamRetirement.owns("stream-parts-backup"))
        precondition(!StreamRetirement.owns("stream-parts"))
        print("PASS storage separates WebKit caches, credentials, system transfers and unknown files")

        func row(_ file: String, busy: Bool = false, partial: Bool = false,
                 nested: Bool = false, retired: Bool = false) -> StorageArea {
            StorageArea.transfer(file,nested:nested,active:busy,unfinished:partial,disposable:retired)
        }
        precondition(row("task.json") == .taskRecords)
        precondition(row("interrupted.json",partial:true) == .taskRecords)
        precondition(row("video.mp4") == .downloads)
        precondition(row("video.mp4",partial:true) == .checkpoints)
        precondition(row("thumbnail.png") == .cache(.thumbnails))
        precondition(row("thumbnail.png",busy:true) == .busyThumbnails)
        precondition(row("thumbnail.png",nested:true) == .downloads)
        precondition(row("part-0",partial:true) == .checkpoints)
        precondition(row("stream-parts",nested:true) == .checkpoints)
        precondition(row("part-0.incoming",retired:true) == .cache(.fragments))
        precondition(row("part-0.incoming",partial:true,retired:true) == .busyFiles)
        precondition(row("assembled.tmp",busy:true,retired:true) == .busyFiles)
        precondition(row("assembled.tmp",retired:false) == .busyFiles)
        precondition(row("photo.jpg.incoming",retired:true) == .downloads)
        print("PASS retained task records, active work, resumable downloads and disposable intermediates")

        let domains = DownloadCacheSites.domains(URL(string:"https://A.Post.Example.co.uk/path?token=private")!)
        precondition(domains.contains("example.co.uk") && domains.contains("a.post.example.co.uk"))
        precondition(!domains.contains("notexample.co.uk") && !domains.contains("uk"))
        precondition(!domains.contains(where: { $0.contains("private") }))
        precondition(DownloadCacheSites.domains(URL(string:"file:///tmp/file.jpg")!).isEmpty)
        precondition(DownloadCacheSites.domains(URL(string:"https://127.0.0.1/video")!) == ["127.0.0.1"])
        var sites = DownloadCacheSites(["not-a-digest"])
        let keys = Set((0...700).map { String(format:"%064x",$0) })
        precondition(sites.keys.isEmpty && sites.include(keys))
        precondition(sites.keys.count == DownloadCacheSites.limit && !sites.include(keys))
        print("PASS bounded website cleanup scope, domain label boundaries and no stored URLs")

        var r = DiskReport()
        precondition(r.available == [.web])
        r.networkInMemory = true
        precondition(r.available == [.web,.network])
        r.add(.managedCaches,300)
        r.add(.websiteData,1_024)
        r.add(.cache(.web),500)
        r.add(.photoIndex,150)
        r.add(.cache(.logs),10)
        r.add(.unknown,-1)
        let total = r.total
        r.assign(700,from:.managedCaches,to:.network)
        r.assign(50,from:.photoIndex,to:.stalePhotoIndex)
        precondition(r.total == total && r[.managedCaches] == 0 && r[.photoIndex] == 100)
        precondition(r.cache == 860 && r.bytes(in:CacheKind.standard) == 810)
        precondition(r.bytes(in:[.logs,.web]) == 510)
        var after = DiskReport()
        after.add(.cache(.web),40)
        after.add(.cache(.logs),1_000)
        precondition(after.decrease(from:r,selected:[.web]) == 460)
        precondition(after.decrease(from:r,selected:[.logs]) == 0)
        r.add(.cache(.web),Int64.max)
        precondition(r.total == Int64.max && r.cache == Int64.max)
        print("PASS estimates do not double count, reductions follow only selected categories")

        try independentFolders()
        try finalizedWork()
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? fm.removeItem(at:root) }
        let idle = UUID(), active = UUID(), newlyArrived = UUID()
        func poster(_ id: UUID) -> URL {
            root.appendingPathComponent(id.uuidString,isDirectory:true).appendingPathComponent("thumbnail.png")
        }
        for id in [idle,active,newlyArrived] {
            let file = poster(id)
            try fm.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
            try Data([1]).write(to:file)
        }
        StorageMaintenance.trimThumbnails(in:root,all:true,keeping:[active],allowing:[idle,active])
        precondition(!fm.fileExists(atPath:poster(idle).path))
        precondition(fm.fileExists(atPath:poster(active).path))
        precondition(fm.fileExists(atPath:poster(newlyArrived).path))
        print("PASS thumbnail cleanup only visits confirmed inactive transfer folders")
    }

    private static func independentFolders() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory:true)
        defer { try? fm.removeItem(at:root) }
        let separate = ["Library/Application Support/Transfers", "Documents/缓存/TideMovies", "Documents/日志"]
        let visible = ["Documents/记录备份/archive.tidebackup", "Documents/personal.txt", "Library/Preferences/settings.plist"]
        let paths = visible + separate.map { $0 + "/separate.bin" }
        for name in paths {
            let file = root.appendingPathComponent(name)
            try fm.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
            try Data(repeating:7,count:8192).write(to:file)
        }
        let skip = Set(separate.map { root.appendingPathComponent($0,isDirectory:true).resolvingSymlinksInPath().path })
        var seen = [String]()
        var report = DiskReport()
        StorageWalker.scan(root,skipping:skip,report:&report) { _, parts in
            seen.append(parts.joined(separator:"/"))
            return StorageArea.home(parts)
        }
        precondition(!report.incomplete && seen.sorted() == visible.sorted())
        precondition(report[.backups] > 0 && report[.documents] > 0 && report[.settings] > 0)
        print("PASS independently scanned roots never hide adjacent folders or double-count files")
    }

    private static func finalizedWork() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        let id = UUID(), generation = UUID()
        let folder = root.appendingPathComponent(id.uuidString,isDirectory:true)
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        defer { try? fm.removeItem(at:root) }
        func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
        func exists(_ name: String) -> Bool { fm.fileExists(atPath:file(name).path) }
        func create(_ names: [String]) throws {
            for name in names {
                try Data([1,2,3]).write(to:file(name))
                try fm.setAttributes([.modificationDate:Date().addingTimeInterval(-20)],ofItemAtPath:file(name).path)
            }
        }
        func checkpoint(_ phase: String, plan: Bool = false) throws {
            var fields = ["id":id.uuidString,"generation":generation.uuidString,"phase":phase]
            if plan { fields["plan"] = "not retired" }
            try JSONEncoder().encode(fields).write(to:file("task.json"),options:.atomic)
        }
        func trim(_ kind: StorageMaintenance.Publication, token: UUID = generation) {
            StorageMaintenance.trimCompleted(folder,outputs:[file("video.mp4")],generation:token,
                finishedPhase:"finished",publication:kind)
        }
        let media = ["video.mp4","audio.m4a","image.jpg","motion.mp4","part-9","part-backup","unknown.tmp"]
        let scratch = ["part-0","part-8","video.mp4.incoming","assembled.tmp","merged.mov.building.mov"]
        try create(media + scratch)
        try checkpoint("paused")
        trim(.video)
        precondition(scratch.allSatisfy(exists))
        try checkpoint("finished",plan:true)
        trim(.video)
        precondition(scratch.allSatisfy(exists))
        try checkpoint("finished")
        trim(.video,token:UUID())
        precondition(scratch.allSatisfy(exists))
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(60)],ofItemAtPath:file("part-8").path)
        trim(.video)
        precondition(exists("part-8") && !exists("part-0") && media.allSatisfy(exists))
        precondition(!exists("assembled.tmp") && !exists("video.mp4.incoming") && !exists("merged.mov.building.mov"))
        let stream = file("stream-parts")
        try fm.createDirectory(at:stream,withIntermediateDirectories:false)
        try create(["stream-parts/plan.json","stream-parts/s0","stream-parts/personal.txt"])
        try checkpoint("finished")
        trim(.stream)
        precondition(exists("stream-parts/personal.txt"))
        try fm.removeItem(at:file("stream-parts/personal.txt"))
        try checkpoint("finished")
        trim(.stream)
        precondition(!exists("stream-parts") && media.allSatisfy(exists))
        precondition(StorageArea.transfer("stream-parts",nested:true,active:false,unfinished:false,
                                          disposable:true) == .cache(.fragments))
        precondition(StorageArea.transfer("part-8",nested:false,active:true,unfinished:false,
                                          disposable:true) == .checkpoints)
        print("PASS immediate transfer cleanup, checkpoints, racing retries, fresh replacements, media and unknown files")
    }
}
