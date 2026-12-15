import Foundation
import SQLite3
import zlib

func little<T:FixedWidthInteger>(_ value:T) -> [UInt8] { withUnsafeBytes(of:value.littleEndian) { Array($0) } }
func fixture(_ time: Int, _ gain: Bool, _ app:String, v2:Bool = true, state:UInt32 = 1) -> [UInt8] {
    let stamp = Double(time) - Date.timeIntervalBetween1970AndReferenceDate
    var payload: [UInt8] = [24,gain ? 1:0,33]
    payload += little(stamp.bitPattern)
    payload += [50,UInt8(app.utf8.count)] + Array(app.utf8)
    let crc = payload.withUnsafeBytes { crc32(0,$0.bindMemory(to:UInt8.self).baseAddress,UInt32(payload.count)) }
    let magic = Array("SEGB".utf8)
    if v2 {
        var block = magic + little(UInt32(1)) + [UInt8](repeating:0,count:24)
        block += little(UInt32(crc)) + little(UInt32(0)) + payload
        block += little(UInt32(8+payload.count)) + little(state) + little(UInt64(0))
        return block
    }
    var block = little(UInt32(payload.count+88)) + [UInt8](repeating:0,count:48) + magic
    block += little(UInt32(payload.count)) + little(state) + [UInt8](repeating:0,count:16)
    block += little(UInt32(crc)) + little(UInt32(0)) + payload
    return block
}
func makeDB(_ url:URL, _ sql:String) {
    var db:OpaquePointer?
    precondition(sqlite3_open(url.path,&db) == SQLITE_OK)
    precondition(sqlite3_exec(db,sql,nil,nil,nil) == SQLITE_OK)
    sqlite3_close(db)
}
@main struct Tests {
    static func main() throws {
        let fm = FileManager.default, root = URL(fileURLWithPath:fm.currentDirectoryPath).appendingPathComponent("build").appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at:root) }
        let stream = "Biome/streams/restricted/App.InFocus/remote/"
        for p in ["Biome/sync","Application Support/Knowledge",stream+"good",stream+"tablet",stream+"other",stream+"mac"] {
            try fm.createDirectory(at:root.appendingPathComponent(p),withIntermediateDirectories:true)
        }
        makeDB(root.appendingPathComponent("Biome/sync/sync.db"),"""
        CREATE TABLE DevicePeer(device_identifier TEXT,ids_device_identifier TEXT);
        INSERT INTO DevicePeer VALUES ('good','g'),('other','o'),('tablet','t'),('mac','m');
        """)
        makeDB(root.appendingPathComponent("Application Support/Knowledge/knowledgeC.db"),"""
        CREATE TABLE ZSYNCPEER(ZRAPPORTID TEXT,ZMODEL TEXT);
        INSERT INTO ZSYNCPEER VALUES ('g','iPhone17,1'),('t','iPad16,1'),('m','Mac16,1');
        """)
        let t = 1767225600
        for device in ["good","other","tablet","mac"] {
            let prefix = stream+device+"/"
            for (i,offset) in [-1600000,-1599900,0,60,120].enumerated() {
                let f = fixture(t+offset,i%2==0,"org.demo."+device,v2:i%2==0)
                try Data(f).write(to:root.appendingPathComponent(prefix+String(i)))
            }
        }
        let s: Snapshot
        do { s = try scan(root,now:t+300) } catch { print(error); exit(1) }
        precondition(s.spans == [Span(start:t,end:t+60,app:"org.demo.good")] && s.phoneCount == 1 && s.skipped == 0)
        makeDB(root.appendingPathComponent("Biome/sync/sync.db"),"""
        ALTER TABLE DevicePeer ADD COLUMN platform INTEGER;
        ALTER TABLE DevicePeer ADD COLUMN name TEXT;
        ALTER TABLE DevicePeer ADD COLUMN model TEXT;
        UPDATE DevicePeer SET model='23A123';
        UPDATE DevicePeer SET platform=2,name='Demo’s iPhone (2)' WHERE device_identifier IN ('other','tablet');
        UPDATE DevicePeer SET platform=4,name='Demo’s iPhone (2)' WHERE device_identifier='mac';
        """)
        let fromPin = try scan(root,now:t+300,pin:deviceDigest("other")) { list in
            precondition(list.count == 2 && list.filter{$0.selectable}.count == 1)
        }
        let tablet = try scan(root,now:t+300,pin:deviceDigest("tablet"))
        precondition(tablet.spans == s.spans)
        precondition(Set(fromPin.spans.map{$0.app}) == ["org.demo.other"])
        print("PASS: selected iOS peer and tablet veto")
        let dest = root.appendingPathComponent("export")
        try save(s,in:dest)
        try save(s,in:dest)
        let f = dest.appendingPathComponent("recent.json")
        let perm = try fm.attributesOfItem(atPath:f.path)[.posixPermissions] as? Int
        precondition(perm == 0o600)
        let bytes = try Data(contentsOf:f)
        let saved = try JSONDecoder().decode(Snapshot.self,from:bytes)
        precondition(saved.spans == s.spans)
        let rows = try report(s,args:["start":"2026-01-01T00:00:00Z","end":"2026-01-01T00:05:00Z",
            "mac_active":[["2026-01-01T00:00:30Z","2026-01-01T00:01:30Z"],["2026-01-01T00:00:50Z","2026-01-01T00:01:20Z"]]],now:t+300)
        precondition(rows["combined_active_seconds"] as? Int == 90 && rows["overlap_seconds"] as? Int == 30)
        let uncovered = try report(s,args:["start":"2026-01-01T00:03:00Z","end":"2026-01-01T00:05:00Z"],now:t+300)
        precondition(uncovered["phone_seconds"] == nil)
        var skipped = 0
        for v in [true,false] {
            var corrupt = fixture(t,true,"org.test",v2:v)
            for n in 0..<corrupt.count { _ = parseSegment(Array(corrupt.prefix(n)),skipped:&skipped) }
            corrupt[v ? 40 : 88] ^= 1
            precondition(parseSegment(corrupt,skipped:&skipped).isEmpty)
            precondition(parseSegment(fixture(t,true,"org.test",v2:v,state:3),skipped:&skipped).isEmpty)
        }
        try fm.removeItem(at:root.appendingPathComponent(stream+"good"))
        makeDB(root.appendingPathComponent("Application Support/Knowledge/knowledgeC.db"),"""
        ALTER TABLE ZSYNCPEER ADD COLUMN ZDEVICEID TEXT;
        UPDATE ZSYNCPEER SET ZDEVICEID=ZRAPPORTID;
        CREATE TABLE ZOBJECT(ZVALUESTRING TEXT,ZSTREAMNAME TEXT,ZSOURCE INTEGER,ZSTARTDATE REAL,ZENDDATE REAL);
        CREATE TABLE ZSOURCE(Z_PK INTEGER,ZDEVICEID TEXT);
        INSERT INTO ZSOURCE VALUES (1,'g'),(2,'m'),(3,'t'),(4,NULL);
        INSERT INTO ZOBJECT SELECT 'app.test','/app/usage',Z_PK,788918400,788918430 FROM ZSOURCE;
        """)
        let legacy = try scan(root,now:t+300)
        precondition(legacy.spans == [Span(start:t,end:t+30,app:"app.test")])
        print("PASS: Apple legacy database filters Mac and iPad")
        print("PASS: SEGB 1/2, iPhone only, damaged/deleted rows, 14 days, open sessions, private snapshot, Mac overlap")
    }
}
