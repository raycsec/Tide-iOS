import Foundation
import MetricKit
import UIKit

/// MetricKit belongs to the application, never a network service. Do not
/// install signal handlers or do allocations on a crashing thread. The
/// original report interval is separate from its delivery time.
enum SystemDiagnostics {
    private static let observer:Task<Void,Never> = Task.detached(priority:.utility) {
        let manager=MetricManager()
        for await report in manager.diagnosticReports {
            guard !Task.isCancelled else{break}
            guard DiagnosticLog.isEnabled else{continue}
            ingest(report)
        }
    }
    static func start(){_ = observer}
    private static func ingest(_ report:DiagnosticReport) {
        let env=report.environment
        let iso=ISO8601DateFormatter()
        iso.formatOptions=[.withInternetDateTime,.withFractionalSeconds]
        var info=["producer":"MetricKit","report_start":iso.string(from:report.timeRange.start),
                  "report_end":iso.string(from:report.timeRange.end),
                  "version":env.applicationVersion,"build":env.applicationBuildVersion,
                  "device":env.deviceType,"architecture":env.platformArchitecture]
        if let pid=env.pid {info["process_id"]=String(pid)}
        let event:DiagnosticEvent
        switch report.result {
        case .crash(let crash):
            event = .crash
            if let n=crash.signal {info["signal"]=String(n)}
            if let n=crash.exceptionType {info["exception_type"]=String(n)}
            if let n=crash.exceptionCode {info["exception_code"]="0x"+String(n,radix:16)}
            if let category=crash.terminationCategory {info["termination_category"]=String(describing:category)}
        case .hang(let hang):
            event = .hang
            info["hang_ms"]=String(Int(hang.hangDuration.converted(to:.milliseconds).value))
        case .cpuException:event = .cpuException
        case .diskWriteException:event = .diskException
        case .appLaunch:event = .launchDiagnostic
        case .memoryException:
            event = .memoryException
            info["reason"]="memory_limit"
        @unknown default:
            // Keep the encoded stack of a future OS report without
            // guessing its severity or discarding the entire delivery.
            event = .systemDiagnostic
            info["unclassified"]="true"
        }
        let encoder=JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            let data=try encoder.encode(report)
            info["original_bytes"]=String(data.count)
            let safe=try DiagnosticPayload.sanitize(data)
            info["export_bytes"]=String(safe.count)
            if safe.count<=4_000_000 {
                DiagnosticLog.record(event,fields:info,systemReport:safe)
            } else {
                info["report_note"]="report exceeds 4 MB"
                DiagnosticLog.record(event,fields:info)
            }
        } catch {
            info["report_note"]="MetricKit encoding failed"
            DiagnosticLog.record(event,fields:info.merging(RequestTrace.error(error)){$1})
        }
    }
}

/// Keep numeric frames, load addresses, offsets and image UUIDs intact for
/// symbolication. Drop domain state, signposts and any credential-bearing
/// key. Redact user content that might occur in exception messages.
enum DiagnosticPayload {
    static func sanitize(_ data:Data)throws->Data {
        let object=try JSONSerialization.jsonObject(with:data)
        func redact(_ value:Any,field:String,depth:Int)->Any {
            if depth>256 {return NSNull()}
            if let rows=value as? [Any] {return rows.map{redact($0,field:field,depth:depth+1)}}
            if let dict=value as? [String:Any] {
                var result=[String:Any]()
                for (key,item) in dict {
                    let name=key.lowercased()
                    if ["states","signpostdata","signposts","regionformat","headers","request","url","userinfo","account","clipboard"].contains(name) {continue}
                    if ["token","credential","authorization","password","cookie","secret"].contains(where:{name.contains($0)}) {continue}
                    result[key]=redact(item,field:name,depth:depth+1)
                }
                return result
            }
            if let s=value as? String {
                if (field.contains("uuid") || field.contains("address") || field.contains("offset") || field.contains("exceptioncode")),
                   s.range(of:#"^(?:0x)?[A-Fa-f0-9-]{1,64}$"#,options:.regularExpression) != nil {return s}
                if field=="binaryname" || field=="imagename" {return String((s as NSString).lastPathComponent.prefix(120))}
                return TracePrivacy.text(s,limit:1024)
            }
            return value
        }
        return try JSONSerialization.data(withJSONObject:redact(object,field:"",depth:0),options:[.sortedKeys,.withoutEscapingSlashes])
    }
}
