import Foundation

typealias JSON = [String:Any]
enum Invalid: Error { case badInput, unavailable }

func report(_ sample: Snapshot, args: JSON, now: Int) throws -> JSON {
    let iso = ISO8601DateFormatter()
    func stamp(_ seconds: Int) -> String { iso.string(from:Date(timeIntervalSince1970:Double(seconds))) }
    func parse(_ value: Any?) throws -> Int {
        guard let s = value as? String, let date = iso.date(from:s) else { throw Invalid.badInput }
        return seconds(date)
    }
    let t0 = try parse(args["start"]), t1 = try parse(args["end"])
    guard t1 > t0, t1-t0 <= 15*86400 else { throw Invalid.badInput }
    let a = max(t0,now-windowSeconds), b = min(t1,sample.generated)
    var data: JSON = ["status":sample.status,"checked":stamp(sample.generated),
        "stale":now-sample.generated > 2100,"skipped_records":sample.skipped,
        "phone_count":sample.phoneCount,"requested_start":stamp(t0),"requested_end":stamp(t1),
        "coverage_note":"Closed iPhone sessions only. Sync can lag. Missing activity is not proof of zero usage."]
    if let last = sample.spans.map({$0.end}).max() { data["latest_session_end"] = stamp(last) }
    guard b>a, ["Ready","Partial"].contains(sample.status) else { return data }
    let phone = clip(sample.spans,a,b)
    data["window_start"] = stamp(a)
    data["window_end"] = stamp(b)
    guard !phone.isEmpty else {
        data["coverage_note"] = "No synced iPhone sessions in this window. Usage is unknown."
        return data
    }
    data["phone_seconds"] = total(phone)
    data["sessions"] = phone.count
    let byApp = Dictionary(grouping:phone,by:{$0.app})
    data["seconds_by_app_id"] = byApp.mapValues { total($0) }
    if args["include_intervals"] as? Bool == true {
        data["active_windows"] = combined(phone).map { [stamp($0.start),stamp($0.end)] }
    }
    if let raw = args["mac_active"] {
        guard let intervals = raw as? [[String]], intervals.count <= 4096 else { throw Invalid.badInput }
        let mac = try intervals.map { pair -> Span in
            guard pair.count == 2 else { throw Invalid.badInput }
            let start = try parse(pair[0]), end = try parse(pair[1])
            guard start < end else { throw Invalid.badInput }
            return Span(start:start,end:end,app:"")
        }
        let active = clip(mac,a,b)
        let union = total(active+phone)
        data["mac_active_seconds"] = total(active)
        data["overlap_seconds"] = total(active)+total(phone)-union
        data["combined_active_seconds"] = union
        data["phone_only_seconds"] = union-total(active)
    }
    return data
}

func readSnapshot() throws -> Snapshot {
    guard let bytes = try? Data(contentsOf:fileURL), bytes.count < 64*1024*1024,
          let snap = try? JSONDecoder().decode(Snapshot.self,from:bytes) else { throw Invalid.unavailable }
    return snap
}

let tools: [JSON] = [
    ["name":"phone_status","description":"Check iPhone sync, without returning app names.",
     "inputSchema":["type":"object","properties":JSON(),"additionalProperties":false],
     "annotations":["readOnlyHint":true,"openWorldHint":false]],
    ["name":"phone_usage","description":"iPhone app duration and sessions in the past 14 days. Pass ISO 8601 timestamps with offsets. Optionally pass active Dayflow [start,end] timestamp pairs excluding Idle and setup cards to measure overlapping time once. Interpret coverage, freshness and status before reporting. Calendar blocks indicate plans only.",
     "inputSchema":["type":"object","required":["start","end"],"additionalProperties":false,
        "properties":["start":["type":"string"],"end":["type":"string"],
            "mac_active":["type":"array","items":["type":"array","items":["type":"string"],"minItems":2,"maxItems":2]],
            "include_intervals":["type":"boolean"] ] as JSON] as JSON,
     "annotations":["readOnlyHint":true,"openWorldHint":false]]
]
func call(_ name: String, _ args: JSON) throws -> JSON {
    let sample = try readSnapshot()
    if name == "phone_status" {
        let iso = ISO8601DateFormatter()
        var s: JSON = ["status":sample.status,"phone_count":sample.phoneCount,
            "closed_sessions":sample.spans.count, "stale":seconds()-sample.generated>2100,
            "checked":iso.string(from:Date(timeIntervalSince1970:Double(sample.generated))),
            "skipped_records":sample.skipped]
        if let last = sample.spans.map({$0.end}).max() { s["latest_session_end"] = iso.string(from:Date(timeIntervalSince1970:Double(last))) }
        return s
    }
    guard name == "phone_usage" else { throw Invalid.badInput }
    return try report(sample,args:args,now:seconds())
}

#if !TEST
func wire(_ data: JSON) -> String {
    guard let b = try? JSONSerialization.data(withJSONObject:data,options:[.sortedKeys]) else { return "{}" }
    return String(decoding:b,as:UTF8.self)
}
@main struct Reader {
    static func main() {
        let argv = CommandLine.arguments
        if argv.count > 1 {
            do {
                if argv.count == 2 && argv[1] == "status" { print(wire(try call("phone_status",[:]))) }
                else if argv.count == 4 && argv[1] == "usage" { print(wire(try call("phone_usage",["start":argv[2],"end":argv[3]]))) }
                else { throw Invalid.badInput }
            } catch { print("Check PhoneTime is running and the dates are ISO 8601 timestamps."); exit(1) }
            return
        }
        while let line = readLine() {
            guard line.utf8.count <= 1048576, let req = try? JSONSerialization.jsonObject(with:Data(line.utf8)) as? JSON,
                  let id = req["id"], let method = req["method"] as? String else { continue }
            let params = req["params"] as? JSON ?? [:]
            var reply: JSON = ["jsonrpc":"2.0","id":id]
            switch method {
            case "initialize":
                let version = params["protocolVersion"] as? String ?? ""
                reply["result"] = ["protocolVersion":["2024-11-05","2025-03-26","2025-06-18","2025-11-25"].contains(version) ? version : "2025-06-18",
                    "capabilities":["tools":["listChanged":false]],"serverInfo":["name":"phone-time","version":"1.0.0"]] as JSON
            case "ping": reply["result"] = JSON()
            case "tools/list": reply["result"] = ["tools":tools]
            case "tools/call":
                do {
                    let result = try call(params["name"] as? String ?? "",params["arguments"] as? JSON ?? [:])
                    reply["result"] = ["content":[["type":"text","text":wire(result)]]]
                } catch {
                    let message = error as? Invalid == .unavailable ? "No local snapshot. Open PhoneTime first." : "Unknown tool or invalid timestamps."
                    reply["result"] = ["isError":true,"content":[["type":"text","text":message]]] as JSON
                }
            default: reply["error"] = ["code":-32601,"message":"Unknown method"] as JSON
            }
            FileHandle.standardOutput.write(Data((wire(reply)+"\n").utf8))
        }
    }
}
#endif
