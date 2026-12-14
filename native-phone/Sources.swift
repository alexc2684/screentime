import Foundation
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
    guard sqlite3_open_v2(url.absoluteString + "?mode=ro&immutable=1",&db,
        SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOFOLLOW,nil) == SQLITE_OK else {
        if access(url.path,R_OK) != 0 && errno == ENOENT { throw Issue.waiting }
        throw Issue.access
    }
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

// Require model evidence. A platform code or a display name alone can also mean iPad.
func phones(_ peers: [(String,String)], _ models: [(String,String)]) -> Set<String> {
    let accepted = Set(models.compactMap { (id,model) in
        model.hasPrefix("iPhone") && !id.isEmpty ? id.lowercased() : nil
    })
    return Set(peers.compactMap { (id,ids) in accepted.contains(ids.lowercased()) ? id.lowercased() : nil })
}

func scan(_ library: URL, now: Int) throws -> Snapshot {
    let peers = try pairs(library.appendingPathComponent("Biome/sync/sync.db"),
                          "SELECT device_identifier,ids_device_identifier FROM DevicePeer")
    let models = try pairs(library.appendingPathComponent("Application Support/Knowledge/knowledgeC.db"),
                          "SELECT ZRAPPORTID,ZMODEL FROM ZSYNCPEER WHERE ZMODEL IS NOT NULL")
    let approved = phones(peers,models)
    guard !approved.isEmpty else { throw Issue.unknown }
    let remote = library.appendingPathComponent("Biome/streams/restricted/App.InFocus/remote")
    let fm = FileManager.default
    let dirs = try fm.contentsOfDirectory(at:remote,includingPropertiesForKeys:nil)
    var spans = [Span](), skipped = 0, count = 0, bytesRead = 0
    for dir in dirs where approved.contains(dir.lastPathComponent.lowercased()) {
        let attrs = try dir.resourceValues(forKeys:[.isSymbolicLinkKey,.isDirectoryKey])
        guard attrs.isDirectory == true, attrs.isSymbolicLink == false else { continue }
        count += 1
        var events = [Event]()
        let segments = try fm.contentsOfDirectory(at:dir,includingPropertiesForKeys:nil)
            .filter { UInt64($0.lastPathComponent) != nil }
            .sorted { (UInt64($0.lastPathComponent) ?? 0) < (UInt64($1.lastPathComponent) ?? 0) }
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
        spans += stitch(events,now:now,skipped:&skipped)
    }
    guard count > 0 else { throw Issue.waiting }
    let state = spans.isEmpty ? (skipped > 0 ? Issue.damaged.rawValue : Issue.incomplete.rawValue)
                              : (skipped > 0 ? "Partial" : "Ready")
    return Snapshot(generated:now,status:state,phoneCount:count,skipped:skipped,spans:spans.sorted{$0.start<$1.start})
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
