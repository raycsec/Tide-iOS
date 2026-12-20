import SwiftUI
import UIKit
import UniformTypeIdentifiers
import Photos

/// One element per share-sheet item. A Live Photo is never flattened into
/// independent attachments or silently replaced by its still image.
enum ShareProduct:Sendable {
    case file(URL)
    case live(PreviewPair)

    func stage(in folder:URL,stem:String)throws->URL {
        let fm=FileManager.default
        func copy(_ original:URL,to directory:URL)throws {
            try Task.checkCancellation()
            guard original.isFileURL, !original.pathExtension.isEmpty,
                  let info=try? original.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey]),
                  info.isRegularFile==true, info.isSymbolicLink != true, (info.fileSize ?? 0)>0 else{
                throw Problem("本机文件不完整，请重新下载。")
            }
            let file=directory.appendingPathComponent(stem).appendingPathExtension(original.pathExtension)
            try fm.copyItem(at:original,to:file)
        }
        switch self {
        case .file(let file):
            try copy(file,to:folder)
            return folder.appendingPathComponent(stem).appendingPathExtension(file.pathExtension)
        case .live(let pair):
            let package=folder.appendingPathComponent(stem+".pvt",isDirectory:true)
            try fm.createDirectory(at:package,withIntermediateDirectories:false)
            try copy(pair.still,to:package)
            try copy(pair.clip,to:package)
            let plist=try PropertyListSerialization.data(fromPropertyList:["PFVideoComplementMetadataVersionKey":"1"],
                                                        format:.binary,options:0)
            try plist.write(to:package.appendingPathComponent("metadata.plist"),options:.atomic)
            return package
        }
    }
}

final class QueueExport:Identifiable,Sendable {
    private static let disposal=DispatchQueue(label:"app.raysec.tide.export-cleanup",qos:.utility)
    let id:UUID
    let files:[URL]
    private let folder:URL
    private init(id:UUID,folder:URL,files:[URL]){
        self.id=id;self.folder=folder;self.files=files
    }
    static func prepare(_ products:[ShareProduct]) async throws->QueueExport {
        try Task.checkCancellation()
        let worker=Task.detached(priority:.userInitiated){() throws->QueueExport in
            guard !products.isEmpty else{throw Problem("本机文件不完整，请重新下载。")}
            let fm=FileManager.default,id=UUID()
            let root=URL.temporaryDirectory.appendingPathComponent("TideExports",isDirectory:true)
            let folder=root.appendingPathComponent(id.uuidString,isDirectory:true)
            try fm.createDirectory(at:folder,withIntermediateDirectories:true)
            do {
                var files=[URL]()
                for (index,product) in products.enumerated(){
                    let stem=String(format:"Tide-%04ld-",index+1)+String(id.uuidString.prefix(8))
                    files.append(try product.stage(in:folder,stem:stem))
                }
                try Task.checkCancellation()
                return QueueExport(id:id,folder:folder,files:files)
            }catch{
                try? fm.removeItem(at:folder)
                throw error
            }
        }
        return try await withTaskCancellationHandler {
            let result=try await worker.value
            try Task.checkCancellation()
            return result
        }onCancel:{worker.cancel()}
    }
    #if MAIN_APP
    static func logPackage(_ data:Data,name:String)async throws->QueueExport {
        try await Task.detached(priority:.userInitiated){
            let fm=FileManager.default,id=UUID()
            let folder=URL.temporaryDirectory.appendingPathComponent("TideExports",isDirectory:true)
                .appendingPathComponent(id.uuidString,isDirectory:true)
            try fm.createDirectory(at:folder,withIntermediateDirectories:true)
            do {
                let target=folder.appendingPathComponent(URL(fileURLWithPath:name).lastPathComponent)
                try data.write(to:target,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
                return QueueExport(id:id,folder:folder,files:[target])
            }catch{
                try? fm.removeItem(at:folder)
                throw error
            }
        }.value
    }
    #endif
    @MainActor func itemProviders()->[NSItemProvider] {
        files.map { url in
            let provider=NSItemProvider()
            provider.suggestedName=url.deletingPathExtension().lastPathComponent
            let identifiers:[String]
            if url.pathExtension=="pvt" {
                // Register the package type first so Photos can read the
                // original pair as one PHLivePhoto, including in mixed batches.
                let bundle=UTType(filenameExtension:"pvt")?.identifier ?? "com.apple.live-photo-bundle"
                identifiers=[bundle,"com.apple.live-photo-bundle",UTType.livePhoto.identifier]
            }else{
                identifiers=[UTType(filenameExtension:url.pathExtension)?.identifier ?? UTType.data.identifier]
            }
            var seen=Set<String>()
            for type in identifiers where seen.insert(type).inserted {
                provider.registerFileRepresentation(forTypeIdentifier:type,fileOptions:[],visibility:.all){complete in
                    complete(url,false,nil)
                    return nil
                }
            }
            return provider
        }
    }
    func cleanup(){
        let directory=folder
        Self.disposal.async {try? FileManager.default.removeItem(at:directory)}
    }
    deinit {cleanup()}
}

struct ShareFiles:Identifiable {
    let id=UUID()
    let files:[URL]
    var export:QueueExport?=nil
}
struct SystemShare:UIViewControllerRepresentable {
    let selection:ShareFiles
    func makeUIViewController(context:Context)->UIActivityViewController {
        let sheet:UIActivityViewController
        if let export=selection.export,export.files.contains(where:{$0.pathExtension=="pvt"}) {
            let configuration=UIActivityItemsConfiguration(itemProviders:export.itemProviders())
            sheet=UIActivityViewController(activityItemsConfiguration:configuration)
        }else{
            sheet=UIActivityViewController(activityItems:selection.files,applicationActivities:nil)
        }
        if let export=selection.export {
            sheet.completionWithItemsHandler={_,_,_,_ in export.cleanup()}
        }
        return sheet
    }
    func updateUIViewController(_ controller:UIActivityViewController,context:Context){}
}

/// Attach presentation to the containing screen so closing a menu does not
/// destroy the share request or release its files during handoff.
private struct LiveSharePresenter:ViewModifier {
    @Binding var item:Resource?
    @State private var sharing:ShareFiles?
    @State private var issue=""
    func body(content:Content)->some View {
        content
            .overlay{if item != nil {ProgressView("准备分享…").padding().background(.regularMaterial,in:.capsule)}}
            .task(id:item?.id) {
                guard let resource=item else{return}
                defer {if !Task.isCancelled {item=nil}}
                do {
                    guard let still=resource.urls.first,let clip=resource.motion.first,still.isFileURL,clip.isFileURL else{
                        throw Problem("本机文件不完整，请重新下载。")
                    }
                    let result=try await QueueExport.prepare([.live(PreviewPair(still:still,clip:clip))])
                    try Task.checkCancellation()
                    sharing=ShareFiles(files:result.files,export:result)
                } catch is CancellationError {return}
                catch {issue=error.localizedDescription}
            }
            .sheet(item:$sharing){SystemShare(selection:$0)}
            .alert(issue,isPresented:Binding(get:{!issue.isEmpty},set:{if !$0 {issue=""}})){
                Button("完成",role:.cancel){}
            }
    }
}
extension View {
    func liveShare(_ item:Binding<Resource?>)->some View {modifier(LiveSharePresenter(item:item))}
}
