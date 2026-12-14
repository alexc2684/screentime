import Foundation

// Unix seconds. No account, device name, URL, screen content or device ID.
struct Span: Codable, Equatable {
    let start: Int
    let end: Int
    let app: String
}
struct Snapshot: Codable {
    let generated: Int
    let status: String
    let phoneCount: Int
    let skipped: Int
    let spans: [Span]
}
let phoneFolder = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/PhoneTime", isDirectory: true)
let fileURL = phoneFolder.appendingPathComponent("recent.json")
let windowSeconds = 14 * 86400
func seconds(_ date: Date = Date()) -> Int { Int(date.timeIntervalSince1970) }
func combined(_ spans: [Span]) -> [Span] {
    var result = [Span]()
    for s in spans.sorted(by: { $0.start < $1.start }) where s.end > s.start {
        if let last = result.last, last.end >= s.start {
            result[result.count - 1] = Span(start: last.start, end: max(last.end,s.end), app: "")
        } else { result.append(Span(start: s.start, end: s.end, app: "")) }
    }
    return result
}
func total(_ spans: [Span]) -> Int {
    combined(spans).reduce(0) { $0 + $1.end - $1.start }
}
func clip(_ spans: [Span], _ start: Int, _ end: Int) -> [Span] {
    spans.compactMap { s in
        let a = max(start,s.start), b = min(end,s.end)
        return a < b ? Span(start:a,end:b,app:s.app) : nil
    }
}
