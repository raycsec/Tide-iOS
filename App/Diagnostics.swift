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

    func run(_ action:LogAction,package:DiagnosticPackage?,matching filter:LogQuery?=nil) {
        guard !busy else{return}
        busy=true
        Task {
            defer {busy=false}
            let entries:[DiagnosticEntry]
            if let filter {
                let target=filter.connected ? nil:package?.id
                guard filter.connected || target != nil else{return}
                entries=await DiagnosticLog.matching(package:target,limit:Int.max,lookup:filter.lookup) {filter.accepts($0)}
            }else if let package {entries=await DiagnosticLog.entries(package:package.id)}
            else{return}
            guard !entries.isEmpty else{message=tr("日志包已清理");return}
            let formatter=DateFormatter()
            formatter.locale=Locale(identifier:"en_US_POSIX")
            formatter.dateFormat="yyyyMMdd-HHmmss"
            let start=filter == nil ? package?.start:entries.last?.date
            let identifier=package?.id ?? entries.first?.id ?? UUID()
            let stem=(filter == nil ? "Tide-":"Tide-Trace-")+formatter.string(from:start ?? Date())+"-"+String(identifier.uuidString.prefix(5))
            do {
                let zipped=action == .share || action == .saveZip
                let bytes=try await Task.detached(priority:.userInitiated){
                    if zipped {return try DiagnosticArchive.package(name:stem+".txt",entries:entries)}
                    return Data(DiagnosticLog.report(entries).utf8)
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
            } catch {
                DiagnosticLog.record(.operationError,code:(error as NSError).code,
                    fields:RequestTrace.error(error).merging(["operation":"diagnostics.export"]){$1})
                message=tr("导出失败，请检查可用空间。")
            }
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
                Text(package.highlight).font(.headline).lineLimit(2)
                Text(package.start,format:.dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute().second())
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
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
                Text("本机最多保留 7 天、20 MB，空间不足时会提前清理。分享前请检查请求、操作和系统报告。")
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
        .alert("清空所有日志包？",isPresented:$clear){
            Button("取消",role:.cancel){}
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

private enum EventScope:String,CaseIterable {
    case all,issues,parse,http,transfer,action,system
    var label:String {
        switch self {
        case .all:return tr("全部事件")
        case .issues:return tr("异常")
        case .parse:return tr("解析")
        case .http:return "HTTP"
        case .transfer:return tr("下载")
        case .action:return tr("操作")
        case .system:return tr("系统诊断")
        }
    }
}

private struct LogQuery:Equatable,Sendable {
    var scope=EventScope.all
    var term=""
    var task:String?
    var trace:String?
    var request:String?
    var context:DiagnosticContext?
    var limit=150
    var revision=0
    var connected:Bool {trace != nil || task != nil || request != nil || context != nil}
    var lookup:DiagnosticLookup? {DiagnosticLookup(request:request,trace:trace,task:task)}
    var label:String? {
        if let context {return String(context.eventID.uuidString.prefix(8))+" · "+tr("前后操作")}
        return trace ?? task ?? request
    }
    func accepts(_ row:DiagnosticEntry)->Bool {
        if let context,!context.includes(row) {return false}
        if let trace,row.trace != trace {return false}
        if let task,!row.matchesTask(task) {return false}
        if let request,row.fields?["request_id"] != request {return false}
        switch scope {
        case .all:break
        case .issues:if !row.event.isProblem{return false}
        default:if row.category != scope.rawValue{return false}
        }
        if !term.isEmpty {
            return row.event.label.localizedCaseInsensitiveContains(term) || row.technical.localizedCaseInsensitiveContains(term)
        }
        return true
    }
    func load(_ package:UUID?)async->([DiagnosticEntry],Bool) {
        let found=await DiagnosticLog.matching(package:connected ? nil:package,limit:limit+1,lookup:lookup) {accepts($0)}
        return (Array(found.prefix(limit)),found.count>limit)
    }
}

struct DiagnosticDetailView:View {
    private let id:UUID?
    private let taskKey:String?
    init(id:UUID){self.id=id;self.taskKey=nil;_query=State(initialValue:LogQuery())}
    init(taskKey key:String){
        self.id=nil
        self.taskKey=key
        _query=State(initialValue:LogQuery(task:key))
    }
    @StateObject private var output=LogOutput()
    @State private var package:DiagnosticPackage?
    @State private var rows=[DiagnosticEntry]()
    @State private var query:LogQuery
    @State private var loading=true
    @State private var more=false
    @State private var selected:DiagnosticEntry?
    @State private var depth=ListDepth()
    @Environment(\.scenePhase) private var phase

    private func focus(trace:String?=nil,task:String?=nil,request:String?=nil,context:DiagnosticContext?=nil) {
        selected=nil
        if trace==nil && task==nil && request==nil && context==nil {
            query=LogQuery(task:taskKey)
        } else {query=LogQuery(task:task,trace:trace,request:request,context:context)}
    }
    private var hasFilter:Bool {query.connected || query.scope != .all || !query.term.isEmpty}
    private var atTaskRoot:Bool {taskKey != nil && query.task==taskKey}
    var body:some View {
        List {
            if package != nil || taskKey != nil {
                Section {
                    if let package {PackageCard(package:package)}
                    if let taskKey {
                        LabeledContent("任务日志"){
                            Text(verbatim:"#"+taskKey).font(.system(.subheadline,design:.monospaced)).textSelection(.enabled)
                        }
                    }
                    Picker("事件",selection:$query.scope) {
                        ForEach(EventScope.allCases,id:\.self){scope in Text(scope.label).tag(scope)}
                    }.pickerStyle(.menu)
                    if let filter=query.label,!atTaskRoot {
                        Button {focus()} label:{
                            HStack{
                                Text("#"+filter).monospacedDigit()
                                Spacer()
                                Label("清除筛选",systemImage:"xmark.circle.fill").labelStyle(.iconOnly)
                            }
                        }
                    }
                }footer:{
                    if query.context != nil {
                        Text("包含事件前 60 秒和后 10 秒。系统报告按实际发生时段查找。")
                    } else {
                        Text(query.connected ? tr("正在查看所有日志包中的关联事件。"):tr("点按事件查看原始字段。ZIP 含 TXT、JSONL 和可用的系统报告。"))
                    }
                }
                Section {
                    ForEach(rows.enumerated(),id:\.element.id){index,entry in
                        Button {selected=entry} label:{EventRow(entry:entry).contentShape(.rect)}
                            .buttonStyle(.plain)
                            #if DEBUG && targetEnvironment(simulator)
                            .onAppear {
                                let args=ProcessInfo.processInfo.arguments
                                if index==0,args.contains("-TideUITest"),args.contains("-LogDetailProbe") || args.contains("-TaskLogProbe") {
                                    try? Data([1]).write(to:URL.documentsDirectory.appendingPathComponent("log-detail-ready"),options:.atomic)
                                }
                            }
                            #endif
                            .observeDepth(depth,id:entry.id,offset:index)
                            .contextMenu{
                                if let trace=entry.trace {
                                    Button("追踪本次解析",systemImage:"link"){focus(trace:trace)}
                                }
                                if let task=entry.fields?["transfer_id"] ?? entry.task {
                                    Button("只看此任务",systemImage:"line.3.horizontal.decrease"){focus(task:task)}
                                }
                                if let request=entry.fields?["request_id"] {
                                    Button("只看此请求",systemImage:"network"){focus(request:request)}
                                }
                                Button("复制",systemImage:"doc.on.doc"){UIPasteboard.general.string=entry.line}
                            }
                    }
                    if !loading && rows.isEmpty {
                        if atTaskRoot && query.scope == .all && query.term.isEmpty {
                            Text("本机没有此任务的日志").foregroundStyle(.secondary)
                        } else {Text("没有匹配事件").foregroundStyle(.secondary)}
                    }
                    if more {Button("加载更多"){query.limit+=150}.disabled(loading)}
                }
            }else if !loading {
                ContentUnavailableView("日志包已清理",systemImage:"doc.badge.clock")
            }
            if loading {ProgressView()}
        }
        .jumpToTop(depth,first:rows.first?.id,last:rows.last?.id,count:rows.count)
        .navigationTitle("日志详情").navigationBarTitleDisplayMode(.inline)
        .searchable(text:$query.term,prompt:"搜索主机、错误码或任务编号")
        .toolbar{
            if package != nil || taskKey != nil {
                ToolbarItem(placement:.topBarTrailing){
                    Menu {
                        if hasFilter {
                            Section("当前筛选"){
                                Button("分享关联事件",systemImage:"link"){output.run(.share,package:package,matching:query)}
                                Button("导出关联事件 ZIP",systemImage:"archivebox"){output.run(.saveZip,package:package,matching:query)}
                            }.disabled(loading || rows.isEmpty)
                        }
                        if let package {OutputOptions(package:package,output:output)}
                    }label:{Label("导出日志",systemImage:"square.and.arrow.up")}
                    .disabled(output.busy || (package==nil && (loading || rows.isEmpty)))
                }
            }
        }
        .sheet(item:$selected){entry in
            EventInspector(entry:entry){trace,task,request,context in
                focus(trace:trace,task:task,request:request,context:context)
            }
        }
        .modifier(OutputPresenter(output:output))
        .onChange(of:phase){_,state in if state == .active{query.revision+=1}}
        .onChange(of:query.scope){_,_ in query.limit=150}
        .onChange(of:query.term){_,_ in query.limit=150}
        .onReceive(NotificationCenter.default.publisher(for:DiagnosticLog.changed)
            .debounce(for:.milliseconds(700),scheduler:RunLoop.main)){_ in
                if selected==nil && query.term.isEmpty {query.revision+=1}
            }
        .task(id:query){
            if !query.term.isEmpty {
                do {try await Task.sleep(for:.milliseconds(220))} catch {return}
            }
            await reload()
        }
        .refreshable{await reload()}
        #if DEBUG && targetEnvironment(simulator)
        .task {
            let args=ProcessInfo.processInfo.arguments
            if args.contains("-TideUITest"),args.contains("-LogDetailProbe") || args.contains("-TaskLogProbe"),
               await SimulatorProbe.awaitSignal("openLogEvent") {
                let status=taskKey==nil ? 403:503
                selected=rows.first(where:{$0.event == .httpFailure && $0.code==status}) ?? rows.first(where:{$0.event.isProblem})
            }
        }
        #endif
    }
    private func reload()async{
        let pending=query
        loading=true
        var value:DiagnosticPackage?
        if let id {value=await DiagnosticLog.packages().first{$0.id==id}}
        guard !Task.isCancelled,query==pending else{return}
        let result=await pending.load(id)
        guard !Task.isCancelled,query==pending else{return}
        package=value;rows=result.0;more=result.1;loading=false
    }
}

private struct EventInspector:View {
    let entry:DiagnosticEntry
    let select:(String?,String?,String?,DiagnosticContext?)->Void
    @Environment(\.dismiss) private var dismiss
    @State private var json=""
    @State private var measurements=[DiagnosticEntry]()
    private var content:String {
        let detail=String(decoding:entry.systemReport ?? Data(),as:UTF8.self)
        return (json.isEmpty ? entry.line:json)+(detail.isEmpty ? "":"\n"+detail)
    }
    var body:some View {
        NavigationStack {
            List {
                Section {
                    EventRow(entry:entry)
                    if let trace=entry.trace {Button("追踪本次解析"){select(trace,nil,nil,nil)}}
                    if let task=entry.fields?["transfer_id"] ?? entry.task {Button("只看此任务"){select(nil,task,nil,nil)}}
                    if let request=entry.fields?["request_id"] {Button("只看此请求"){select(nil,nil,request,nil)}}
                    if entry.event.isProblem || entry.hasReport {
                        Button("查看前后操作"){select(nil,nil,nil,DiagnosticContext(entry))}
                    }
                }
                if !measurements.isEmpty {
                    Section("网络耗时明细") {
                        ForEach(measurements){metric in
                            NetworkMeasurements(entry:metric)
                        }
                    }
                }
                Section("技术字段") {
                    Text(verbatim:entry.technical)
                        .font(.system(.footnote,design:.monospaced)).textSelection(.enabled)
                        .fixedSize(horizontal:false,vertical:true)
                }
                if entry.hasReport {
                    Section("MetricKit") {
                        DisclosureGroup("系统报告"){
                            Text(verbatim:String(decoding:(entry.systemReport ?? Data()).prefix(24576),as:UTF8.self))
                                .font(.system(.caption,design:.monospaced)).textSelection(.enabled)
                        }
                        if (entry.systemReport?.count ?? 0)>24576 {Text("完整报告可从 ZIP 导出。").foregroundStyle(.secondary)}
                    }
                }
                if !json.isEmpty {
                    Section("JSON") {
                        Text(verbatim:json).font(.system(.caption,design:.monospaced)).textSelection(.enabled)
                    }
                }
            }.navigationTitle("事件详情").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.topBarLeading){
                    Button("复制",systemImage:"doc.on.doc"){UIPasteboard.general.string=content}
                }
                ToolbarItem(placement:.confirmationAction){Button("完成"){dismiss()}}
            }
        }
        .task {
            if let data=try? DiagnosticLog.jsonLines([entry]),
               let object=try? JSONSerialization.jsonObject(with:data),
               let pretty=try? JSONSerialization.data(withJSONObject:object,options:[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]) {
                json=String(decoding:pretty,as:UTF8.self)
            }
        }
        .task(id:entry.id) {
            guard let key=entry.fields?["request_id"] else{return}
            let values=await DiagnosticLog.matching(package:nil,limit:6,lookup:DiagnosticLookup(request:key)) {
                $0.event == .metrics && $0.fields?["request_id"]==key
            }
            guard !Task.isCancelled else{return}
            measurements=values.reversed().filter{NetworkMeasurements.hasTiming($0)}
            #if DEBUG && targetEnvironment(simulator)
            let args=ProcessInfo.processInfo.arguments
            if args.contains("-TideUITest"),args.contains("-TaskLogProbe"),entry.code==503,!measurements.isEmpty {
                try? Data([1]).write(to:URL.documentsDirectory.appendingPathComponent("task-timing-ready"),options:.atomic)
            }
            #endif
        }
        .presentationDragIndicator(.visible)
    }
}

private struct NetworkMeasurements:View {
    let entry:DiagnosticEntry
    // These intervals do not overlap within one transaction. DNS, connect
    // and TLS may overlap them, so retain those values only in the raw data.
    private static let components=[
        ("before_request_ms","请求前"),("ttfb_ms","等待首字节"),("download_ms","接收响应")
    ]
    static func hasTiming(_ row:DiagnosticEntry)->Bool {
        components.contains{(row.fields?[$0.0]).flatMap(Int.init) != nil}
    }
    private var values:[Int] {
        Self.components.map{(entry.fields?[$0.0]).flatMap(Int.init) ?? -1}
    }
    var body:some View {
        let data=values
        let maxValue=Double(max(data.max() ?? 0,1))
        VStack(alignment:.leading,spacing:9){
            if let id=entry.fields?["transaction"],entry.fields?["transactions"] != "1" {
                Text(verbatim:"transaction=" + id)
                    .font(.system(.caption,design:.monospaced)).foregroundStyle(.secondary)
            }
            ForEach(Self.components.indices,id: \.self){index in
                if data[index]>=0 {
                    VStack(spacing:4){
                        LabeledContent(tr(Self.components[index].1),value:String(data[index])+" ms")
                            .font(.subheadline).monospacedDigit()
                        ProgressView(value:Double(data[index]),total:maxValue).tint(.action)
                            .accessibilityHidden(true)
                    }
                }
            }
        }.padding(.vertical,4)
    }
}

private struct EventRow:View {
    let entry:DiagnosticEntry
    private var symbol:String {
        if entry.event.isProblem {return "exclamationmark.triangle.fill"}
        if entry.fields?["operation"]=="background.system_task" {return "network"}
        switch entry.category {
        case "http":return "network"
        case "parse":return "doc.text.magnifyingglass"
        case "transfer":return "arrow.down.circle"
        case "system":return "waveform.path.ecg"
        default:return "hand.tap"
        }
    }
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
            Image(systemName:symbol).font(.subheadline)
                .foregroundStyle(entry.event.isProblem ? Color.orange:Color.tide)
                .frame(width:20,height:22)
            VStack(alignment:.leading,spacing:5) {
                HStack {
                    Text(entry.event.label).font(.body.weight(.medium))
                    Spacer(minLength:4)
                    Text(entry.date,format:.dateTime.hour().minute().second())
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
                let summary=entry.summary
                if !summary.isEmpty {
                    Text(verbatim:summary).font(.system(.caption,design:.monospaced))
                        .lineLimit(3).fixedSize(horizontal:false,vertical:true)
                }
                let fields=details
                if !fields.isEmpty {Text(fields).font(.caption).monospacedDigit().foregroundStyle(.secondary)}
            }.frame(maxWidth:.infinity,alignment:.leading)
        }.padding(.vertical,4).accessibilityElement(children:.combine)
    }
}
