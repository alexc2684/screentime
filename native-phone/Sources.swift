import Foundation
import CryptoKit
import SQLite3
import Darwin

enum Issue: String, Error {
    case access = "Allow PhoneTime Full Disk Access, then reopen"
    case waiting = "Waiting for Screen Time sync"
    case schema = "Cannot read Apple device metadata"
    case unknown = "No verified iPhone yet"
    case incomplete = "No completed iPhone sessions in 14 days"
    case damaged = "Unable to decode iPhone records"
    case bounded = "Source exceeded safe size"
}

private func pairs(_ url: URL, _ sql: String) throws -> [(String,String)] {
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open_v2(url.absoluteString + "?mode=ro",&db,
        SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOFOLLOW,nil) == SQLITE_OK else {
        if access(url.path,R_OK) != 0 && errno == ENOENT { throw Issue.waiting }
        throw Issue.access
    }
    sqlite3_busy_timeout(db,750)
    sqlite3_exec(db,"PRAGMA query_only=ON; PRAGMA trusted_schema=OFF;",nil,nil,nil)
    var s: OpaquePointer?
    defer { sqlite3_finalize(s) }
    guard sqlite3_prepare_v2(db,sql,-1,&s,nil) == SQLITE_OK else { throw Issue.schema }
    var rows = [(String,String)]()
    while true {
        let rc = sqlite3_step(s)
        if rc == SQLITE_DONE { return rows }
        guard rc == SQLITE_ROW else { throw Issue.schema }
        if let a = sqlite3_column_text(s,0), let b = sqlite3_column_text(s,1) {
            rows.append((String(cString:a),String(cString:b)))
        }
    }
}

// On some systems synced phone intervals live in Knowledge rather than Biome.
// Fetch only /app/usage rows with a positive iPhone match. No local Mac rows.
private func remoteUsage(_ knowledge: URL, now: Int) throws -> [Span] {
    let cutoff = now-windowSeconds-Int(Date.timeIntervalBetween1970AndReferenceDate)
    let rows = try pairs(knowledge,"""
        SELECT o.ZVALUESTRING, printf('%lld,%lld',round(o.ZSTARTDATE),round(o.ZENDDATE))
        FROM ZOBJECT o JOIN ZSOURCE s ON s.Z_PK=o.ZSOURCE
        WHERE o.ZSTREAMNAME='/app/usage' AND s.ZDEVICEID IS NOT NULL
          AND s.ZDEVICEID != '' AND o.ZENDDATE > \(cutoff)
          AND s.ZDEVICEID IN (SELECT ZDEVICEID FROM ZSYNCPEER WHERE ZMODEL GLOB 'iPhone*')
        ORDER BY o.ZSTARTDATE DESC LIMIT 100000
        """)
    let epoch = Int(Date.timeIntervalBetween1970AndReferenceDate)
    return rows.compactMap { app,times in
        let pair = times.split(separator:",").compactMap { Int($0) }
        guard pair.count == 2, pair[0] > 0, pair[1] <= now-epoch,
              pair[0] < pair[1], pair[1]-pair[0] <= 21600,
              app.range(of:"^[A-Za-z0-9._-]{1,255}$",options:.regularExpression) != nil else { return nil }
        return Span(start:max(now-windowSeconds,pair[0]+epoch),end:pair[1]+epoch,app:app)
    }
}

// Device names stay in the local chooser. Remember only a digest of the chosen peer.
struct Candidate {
    let name: String
    let model: String
    let digest: String
    let modified: Date?
    let selectable: Bool
}
func deviceDigest(_ id: String) -> String {
    SHA256.hash(data:Data(id.lowercased().utf8)).map { String(format:"%02x",$0) }.joined()
}
func scan(_ library: URL, now: Int, pin: String? = nil, choices: (([Candidate])->Void)? = nil) throws -> Snapshot {
    let sync = library.appendingPathComponent("Biome/sync/sync.db")
    let knowledge = library.appendingPathComponent("Application Support/Knowledge/knowledgeC.db")
    let peers = try pairs(sync,
                          "SELECT device_identifier,ids_device_identifier FROM DevicePeer")
    let models = try pairs(knowledge,
                          "SELECT ZRAPPORTID,ZMODEL FROM ZSYNCPEER WHERE ZMODEL IS NOT NULL")
    let direct = (try? pairs(sync,"SELECT device_identifier,model FROM DevicePeer WHERE model IS NOT NULL")) ?? []
    let ios = (try? pairs(sync,"SELECT device_identifier,coalesce(name,'') FROM DevicePeer WHERE platform=2")) ?? []
    var known = [String:String]()
    for (id,ids) in peers where !ids.isEmpty {
        for (link,model) in models where !model.isEmpty && link.lowercased()==ids.lowercased() {
            known[id.lowercased()] = model
        }
    }
    // Some macOS releases put OS builds (e.g. 23A123) in DevicePeer.model.
    for (id,model) in direct where model.hasPrefix("iPhone") || model.hasPrefix("iPad") {
        if known[id.lowercased()] == nil || model.hasPrefix("iPad") { known[id.lowercased()] = model }
    }
    var approved = Set(known.filter{$0.value.hasPrefix("iPhone")}.keys)
    var pinned = Set<String>()
    let iosPeers = Set(ios.map { $0.0.lowercased() })
    let remote = library.appendingPathComponent("Biome/streams/restricted/App.InFocus/remote")
    let fm = FileManager.default
    let dirs = (try? fm.contentsOfDirectory(at:remote,includingPropertiesForKeys:nil)) ?? []
    var candidates = [Candidate]()
    for dir in dirs {
        let id = dir.lastPathComponent.lowercased()
        guard let peer = ios.first(where:{$0.0.lowercased()==id}) else { continue }
        let model = known[id] ?? ""
        let allow = model.isEmpty || model.hasPrefix("iPhone")
        let digest = deviceDigest(id)
        if allow && pin == digest { pinned.insert(id) }
        let attrs = try? dir.resourceValues(forKeys:[.isSymbolicLinkKey,.isDirectoryKey])
        guard attrs?.isDirectory == true, attrs?.isSymbolicLink == false else { continue }
        let files = (try? fm.contentsOfDirectory(at:dir,includingPropertiesForKeys:nil)) ?? []
        let modified = files.filter { UInt64($0.lastPathComponent) != nil }
            .compactMap { try? $0.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate }.max()
        candidates.append(Candidate(name:String(peer.1.prefix(80)),model:model,digest:digest,modified:modified,selectable:allow))
    }
    choices?(candidates)
    if !pinned.isEmpty { approved = pinned }
    let mobileCount = dirs.filter{iosPeers.contains($0.lastPathComponent.lowercased())}.count
    let pinnedCount = dirs.filter{pinned.contains($0.lastPathComponent.lowercased())}.count
    var eventCount = 0, segmentCount = 0, latest = 0, recent = 0
    var spans = [Span](), skipped = 0, count = 0, bytesRead = 0
    for dir in dirs where approved.contains(dir.lastPathComponent.lowercased()) {
        let attrs = try dir.resourceValues(forKeys:[.isSymbolicLinkKey,.isDirectoryKey])
        guard attrs.isDirectory == true, attrs.isSymbolicLink == false else { continue }
        count += 1
        var events = [Event]()
        let segments = try fm.contentsOfDirectory(at:dir,includingPropertiesForKeys:nil)
            .filter { UInt64($0.lastPathComponent) != nil }
            .sorted { (UInt64($0.lastPathComponent) ?? 0) < (UInt64($1.lastPathComponent) ?? 0) }
        segmentCount += segments.count
        for f in segments {
            let meta = try f.resourceValues(forKeys:[.isSymbolicLinkKey,.isRegularFileKey,.fileSizeKey])
            guard meta.isSymbolicLink == false, meta.isRegularFile == true,
                  let size = meta.fileSize, size > 0 else { continue }
            bytesRead += size
            guard size <= 64*1024*1024, bytesRead <= 512*1024*1024 else { throw Issue.bounded }
            let fd = open(f.path,O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { throw Issue.access }
            let handle = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
            defer { try? handle.close() }
            guard let data = try handle.read(upToCount:size), data.count == size else { skipped += 1; continue }
            events += parseSegment(Array(data),skipped:&skipped)
            guard events.count <= 1_000_000 else { throw Issue.bounded }
        }
        eventCount += events.count
        latest = max(latest,events.map { $0.time }.max() ?? 0)
        recent += events.filter { $0.time >= now-windowSeconds && $0.time <= now }.count
        spans += stitch(events,now:now,skipped:&skipped)
    }
    let backup = spans.isEmpty && pin == nil ? try? remoteUsage(knowledge,now:now) : nil
    if let fallback = backup, !fallback.isEmpty {
        spans = fallback
        count = max(1,count)
    }
    guard count > 0 else { throw approved.isEmpty ? Issue.unknown : Issue.waiting }
    let details = " [segments=\(segmentCount), events=\(eventCount), recent=\(recent), last=\(latest), peers=\(dirs.count), mobile=\(mobileCount), matched=\(pinnedCount), bytes=\(bytesRead), fallback=\(backup?.count ?? -1)]"
    let state = spans.isEmpty ? (skipped > 0 ? Issue.damaged.rawValue : Issue.incomplete.rawValue)
                              : (skipped > 0 ? "Partial" : "Ready")
    return Snapshot(generated:now,status:spans.isEmpty ? state+details : state,phoneCount:count,skipped:skipped,spans:spans.sorted{$0.start<$1.start})
}

func save(_ snapshot: Snapshot, in folder: URL) throws {
    let fm = FileManager.default
    try fm.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
    var st = stat()
    guard lstat(folder.path,&st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid(),
          (st.st_mode & 0o077) == 0 else { throw CocoaError(.fileWriteNoPermission) }
    let path = folder.appendingPathComponent("recent.json")
    let tmp = folder.appendingPathComponent(UUID().uuidString)
    let fd = open(tmp.path,O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
    let file = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
    defer { try? file.close(); try? fm.removeItem(at:tmp) }
    try file.write(contentsOf:JSONEncoder().encode(snapshot))
    try file.close()
    guard rename(tmp.path,path.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    var excluded = URLResourceValues()
    excluded.isExcludedFromBackup = true
    var url = folder
    try? url.setResourceValues(excluded)
}
