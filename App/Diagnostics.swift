import SwiftUI
import Combine
import UniformTypeIdentifiers

private enum LogAction:Equatable {case share,saveZip,saveText,copy}

@MainActor private final class LogOutput:ObservableObject {
    @Published var busy=false
    @Published var share:ShareFiles?
    @Published var file:DiagnosticFile?
    @Published var exporting=false
    @Published var message=""
    private(set) var filename=""
    private(set) var type=UTType.zip

    func run(_ action:LogAction,package:DiagnosticPackage) {
        guard !busy else{return}
        busy=true
        Task {
            defer {busy=false}
            let entries=await DiagnosticLog.entries(package:package.id)
            guard !entries.isEmpty else{message=tr("日志包已清理");return}
            let formatter=DateFormatter()
            formatter.locale=Locale(identifier:"en_US_POSIX")
            formatter.dateFormat="yyyyMMdd-HHmmss"
            let stem="Tide-"+formatter.string(from:package.start)+"-"+String(package.id.uuidString.prefix(5))
            do {
                let zipped=action == .share || action == .saveZip
                let bytes=await Task.detached(priority:.userInitiated){
                    let text=DiagnosticLog.report(entries)
                    return zipped ? DiagnosticArchive.zip(name:stem+".txt",text:text):Data(text.utf8)
                }.value
                switch action {
                case .share:
                    let export=try await QueueExport.logPackage(bytes,name:stem+".zip")
                    share=ShareFiles(files:export.files,export:export)
                case .saveZip,.saveText:
                    file=DiagnosticFile(bytes)
                    type=zipped ? .zip:.plainText
                    filename=stem+(zipped ? ".zip":".txt")
                    exporting=true
                case .copy:
                    UIPasteboard.general.string=String(decoding:bytes,as:UTF8.self)
                    message=tr("日志已复制")
                }
            } catch {message=tr("导出失败，请检查可用空间。")}
        }
    }
}

private struct OutputPresenter:ViewModifier {
    @ObservedObject var output:LogOutput
    func body(content:Content)->some View {
        content
            .sheet(item:$output.share){SystemShare(selection:$0)}
            .fileExporter(isPresented:$output.exporting,document:output.file,
                          contentType:output.type,defaultFilename:output.filename){result in
                if case .failure = result {output.message=tr("导出失败，请检查可用空间。")}
                output.file=nil
            }.onChange(of:output.exporting){_,active in if !active {output.file=nil}}
            .overlay{if output.busy {ProgressView("正在导出…").padding().background(.regularMaterial,in:.capsule)}}
            .alert(output.message,isPresented:Binding(get:{!output.message.isEmpty},set:{if !$0 {output.message=""}})){
                Button("完成",role:.cancel){}
            }
    }
}

private struct OutputOptions:View {
    let package:DiagnosticPackage
    let output:LogOutput
    var body:some View {
        Button("分享日志包",systemImage:"square.and.arrow.up"){output.run(.share,package:package)}
        Button("导出 ZIP",systemImage:"archivebox"){output.run(.saveZip,package:package)}
        Button("导出 TXT",systemImage:"doc.plaintext"){output.run(.saveText,package:package)}
        Button("复制日志",systemImage:"doc.on.doc"){output.run(.copy,package:package)}
    }
}

private struct PackageCard:View {
    let package:DiagnosticPackage
    private var duration:String {
        let seconds=max(0,Int(package.end.timeIntervalSince(package.start)))
        if seconds>=3600 {return String(format:"%ld:%02ld:%02ld",seconds/3600,seconds/60%60,seconds%60)}
        return String(format:"%02ld:%02ld",seconds/60,seconds%60)
    }
    var body:some View {
        HStack(spacing:12){
            Image(systemName:package.isExtension ? "square.and.arrow.up":"doc.zipper")
                .font(.title3).foregroundStyle(Color.tide)
                .frame(width:42,height:48).background(Color.tide.opacity(0.12),in:.rect(cornerRadius:11))
            VStack(alignment:.leading,spacing:5) {
                Text(package.start,format:.dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute().second())
                    .font(.headline).monospacedDigit()
                HStack(spacing:6){
                    Text(package.isExtension ? tr("分享扩展"):tr("主应用"))
                    Text("·")
                    Text(duration).monospacedDigit()
                    Text("·")
                    Text(DiskReport.bytes(package.bytes))
                }.font(.caption).foregroundStyle(.secondary)
                HStack(spacing:8) {
                    Text(fmt("%ld 条事件",package.count)).foregroundStyle(.secondary)
                    if package.problems>0 {
                        Label(fmt("%ld 条异常",package.problems),systemImage:"exclamationmark.triangle.fill")
                            .foregroundStyle(.orange).labelStyle(.titleAndIcon)
                    }
                }.font(.caption)
            }
        }.padding(.vertical,5).accessibilityElement(children:.combine)
    }
}

struct DiagnosticLogView:View {
    @StateObject private var output=LogOutput()
    @State private var packages=[DiagnosticPackage]()
    @State private var enabled=DiagnosticLog.isEnabled
    @State private var loaded=false
    @State private var clear=false
    @State private var depth=ListDepth()
    @State private var revision=0
    @Environment(\.scenePhase) private var phase
    private var total:Int64 {packages.reduce(Int64(0)){$0+Int64($1.bytes)}}

    var body:some View {
        List {
            Section {
                TideToggle("记录诊断日志",isOn:$enabled)
                    .onChange(of:enabled){_,value in DiagnosticLog.setEnabled(value)}
                LabeledContent("日志缓存",value:DiskReport.bytes(total)+" / 20 MB")
            } footer:{
                Text("仅在本机记录，保留 7 天，最多 20 MB。")
            }
            if !loaded {
                ProgressView()
            } else if packages.isEmpty {
                ContentUnavailableView("暂无日志",systemImage:"doc.text.magnifyingglass")
                    .listRowBackground(Color.clear)
            }else{
                ForEach(packages.enumerated(),id:\.element.id){index,package in
                    Section {
                        NavigationLink(value:SettingsPage.logDetail(package.id)){
                            PackageCard(package:package)
                        }
                        .observeDepth(depth,id:package.id,offset:index)
                        .swipeActions(edge:.trailing,allowsFullSwipe:false){
                            Button("删除",systemImage:"trash",role:.destructive){remove(package)}
                        }
                        .swipeActions(edge:.leading,allowsFullSwipe:true){
                            Button("分享",systemImage:"square.and.arrow.up"){output.run(.share,package:package)}.tint(.action)
                        }
                        .contextMenu{
                            OutputOptions(package:package,output:output)
                            Divider()
                            Button("删除日志包",systemImage:"trash",role:.destructive){remove(package)}
                        }
                    }
                }
            }
        }
        .jumpToTop(depth,first:packages.first?.id,last:packages.last?.id,count:packages.count)
        .listStyle(.insetGrouped).listSectionSpacing(12)
        .navigationTitle("诊断日志").navigationBarTitleDisplayMode(.inline)
        .toolbar{
            ToolbarItem(placement:.topBarTrailing){
                Button("清空日志",systemImage:"trash"){clear=true}.disabled(packages.isEmpty || output.busy)
            }
        }
        .confirmationDialog("清空所有日志包？",isPresented:$clear,titleVisibility:.visible){
            Button("清空日志",role:.destructive){
                Task {
                    if !(await DiagnosticLog.clear()) {output.message=tr("清理失败，请重试。")}
                    revision+=1
                }
            }
        }
        .modifier(OutputPresenter(output:output))
        .onReceive(NotificationCenter.default.publisher(for:DiagnosticLog.changed)
            .debounce(for:.milliseconds(380),scheduler:RunLoop.main)){_ in revision+=1}
        .onChange(of:phase){_,state in if state == .active{revision+=1}}
        .task(id:revision){await refresh()}
        .refreshable{await refresh()}
    }
    private func refresh()async {
        let result=await DiagnosticLog.packages()
        guard !Task.isCancelled else{return}
        packages=result
        loaded=true
    }
    private func remove(_ package:DiagnosticPackage){
        Task {
            if await DiagnosticLog.removePackage(package.id){packages.removeAll{$0.id==package.id}}
            else {output.message=tr("清理失败，请重试。")}
            revision+=1
        }
    }
}

struct DiagnosticDetailView:View {
    let id:UUID
    @StateObject private var output=LogOutput()
    @State private var package:DiagnosticPackage?
    @State private var rows=[DiagnosticEntry]()
    @State private var problemsOnly=false
    @State private var filter:String?
    @State private var limit=150
    @State private var loading=true
    @State private var depth=ListDepth()
    @State private var revision=0
    @Environment(\.scenePhase) private var phase
    private var visible:[DiagnosticEntry] {
        if filter==nil && !problemsOnly {return rows}
        return rows.filter{(!problemsOnly || $0.event.isProblem) && (filter==nil || $0.task==filter)}
    }
    var body:some View {
        let events=visible
        List {
            if let package {
                Section{
                    PackageCard(package:package)
                    if let filter {
                        Button {self.filter=nil} label:{
                            HStack{
                                Text("#"+filter).monospacedDigit()
                                Spacer()
                                Label("清除筛选",systemImage:"xmark.circle.fill").labelStyle(.iconOnly)
                            }
                        }
                    }
                    Picker("事件",selection:$problemsOnly){
                        Text("全部事件").tag(false)
                        Text("异常").tag(true)
                    }.pickerStyle(.segmented)
                } footer:{
                    Text("日志包不含链接、文案或账号凭据。")
                }
                Section {
                    ForEach(events.enumerated(),id:\.element.id){index,entry in
                        EventRow(entry:entry)
                            .observeDepth(depth,id:entry.id,offset:index)
                            .contextMenu{
                                if let task=entry.task {
                                    Button("只看此任务",systemImage:"line.3.horizontal.decrease"){
                                        problemsOnly=false
                                        filter=task
                                    }
                                }
                                Button("复制",systemImage:"doc.on.doc"){UIPasteboard.general.string=entry.line}
                            }
                    }
                    if !loading && events.isEmpty {Text("没有匹配事件").foregroundStyle(.secondary)}
                    if !problemsOnly && filter==nil && rows.count<package.count {
                        Button("加载更多"){limit+=150;revision+=1}.disabled(loading)
                    }
                }
            } else if !loading {
                ContentUnavailableView("日志包已清理",systemImage:"doc.badge.clock")
            }
            if loading {ProgressView()}
        }
        .jumpToTop(depth,first:events.first?.id,last:events.last?.id,count:events.count)
        .navigationTitle("日志详情").navigationBarTitleDisplayMode(.inline)
        .toolbar{
            if let package {
                ToolbarItem(placement:.topBarTrailing){
                    Menu {
                        OutputOptions(package:package,output:output)
                    }label:{Label("导出日志",systemImage:"square.and.arrow.up")}
                    .disabled(output.busy)
                }
            }
        }
        .modifier(OutputPresenter(output:output))
        .onChange(of:problemsOnly){_,_ in revision+=1}
        .onChange(of:filter){_,_ in revision+=1}
        .onChange(of:phase){_,state in if state == .active {revision+=1}}
        .task(id:revision){await reload()}
        .refreshable{await reload()}
    }
    private func reload()async{
        loading=true
        let value=await DiagnosticLog.packages().first{$0.id==id}
        let amount=(problemsOnly || filter != nil) ? Int.max:limit
        let entries=await DiagnosticLog.entries(package:id,limit:amount)
        guard !Task.isCancelled else{return}
        package=value;rows=entries;loading=false
    }
}

private struct EventRow:View {
    let entry:DiagnosticEntry
    private var details:String {
        var fields=[String]()
        if let id=entry.task {fields.append("#"+id)}
        if let n=entry.count {fields.append(fmt("%ld 项",n))}
        if let n=entry.attempt {fields.append(fmt("尝试 %ld",n))}
        if let n=entry.bytes {fields.append(DiskReport.bytes(n))}
        if let ms=entry.elapsedMS {fields.append("\(ms) ms")}
        if let code=entry.code {fields.append(String(format:tr("代码 %ld"),code))}
        return fields.joined(separator:" · ")
    }
    var body:some View {
        HStack(alignment:.top,spacing:12){
            Image(systemName:entry.event.isProblem ? "exclamationmark.triangle.fill":"circle.fill")
                .font(entry.event.isProblem ? .caption:.system(size:8))
                .foregroundStyle(entry.event.isProblem ? Color.orange:Color.tide)
                .frame(width:16,height:22)
            VStack(alignment:.leading,spacing:5) {
                HStack {
                    Text(entry.event.label).font(.body.weight(.medium))
                    Spacer(minLength:4)
                    Text(entry.date,format:.dateTime.hour().minute().second())
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
                let fields=details
                if !fields.isEmpty {Text(fields).font(.caption).monospacedDigit().foregroundStyle(.secondary)}
            }
        }.padding(.vertical,4).accessibilityElement(children:.combine)
    }
}
