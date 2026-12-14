// Swift adaptation of screentime/sources/biome.py and ccl-segb. See NOTICE.
import Foundation
import zlib

struct Event {
    let time: Int
    let app: String
    let gain: Bool
}
private func u32(_ data: [UInt8], _ i: Int) -> Int {
    Int(data[i]) | (Int(data[i+1]) << 8) | (Int(data[i+2]) << 16) | (Int(data[i+3]) << 24)
}
private func transition(_ bytes: ArraySlice<UInt8>) -> Event? {
    var i = bytes.startIndex
    let end = bytes.endIndex
    func number() -> Int? {
        var n = 0
        for shift in stride(from:0,through:56,by:7) {
            guard i < end else { return nil }
            let b = bytes[i]
            i += 1
            n |= Int(b & 127) << shift
            if b < 128 { return n }
        }
        return nil
    }
    var gain = false
    var time: Int?
    var app: String?
    while i < end {
        guard let k = number(), k >= 8 else { return nil }
        switch k & 7 {
        case 0:
            guard let v = number() else { return nil }
            if k == 24 { gain = v == 1 }
        case 1:
            guard end-i >= 8 else { return nil }
            if k == 33 {
                var bits: UInt64 = 0
                for t in 0..<8 { bits |= UInt64(bytes[i+t]) << (t*8) }
                let cf = Double(bitPattern: bits)
                guard cf.isFinite, cf > 0, cf < 4e9 else { return nil }
                time = Int((cf + Date.timeIntervalBetween1970AndReferenceDate).rounded())
            }
            i += 8
        case 2:
            guard let n = number(), n <= end-i else { return nil }
            if k == 50 {
                guard (1...255).contains(n), bytes[i..<(i+n)].allSatisfy({
                    (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45,46,95].contains($0)
                }) else { return nil }
                app = String(decoding:bytes[i..<(i+n)],as:UTF8.self)
            }
            i += n
        case 5:
            guard end-i >= 4 else { return nil }
            i += 4
        default: return nil
        }
    }
    guard let t = time, let id = app else { return nil }
    return Event(time:t,app:id,gain:gain)
}

func parseSegment(_ bytes: [UInt8], skipped: inout Int) -> [Event] {
    let n = bytes.count, magic = Array("SEGB".utf8)
    var out = [Event]()
    func record(_ start: Int, _ end: Int, _ crc: Int) {
        guard end > start, end-start <= 1048576 else { skipped += 1; return }
        let raw = bytes[start..<end]
        let checksum = raw.withUnsafeBytes { crc32(0,$0.bindMemory(to:UInt8.self).baseAddress,UInt32(raw.count)) }
        guard checksum == crc, let e = transition(raw) else { skipped += 1; return }
        out.append(e)
    }
    if n >= 32 && bytes.prefix(4).elementsEqual(magic) {
        let count = u32(bytes,4)
        guard count <= (n-32)/16, count < 1_000_000 else { skipped += 1; return [] }
        let stop = n-16*count
        var entries: [(Int,Int)] = []
        for a in stride(from:stop,to:n,by:16) {
            let state = u32(bytes,a+4)
            if (1...3).contains(state) { entries.append((32+u32(bytes,a),state)) }
        }
        var begin = 32
        for (end,state) in entries.sorted(by: { $0.0 < $1.0 }) {
            guard end >= begin+8, end <= stop else { skipped += 1; continue }
            if state == 1 { record(begin+8,end,u32(bytes,begin)) }
            begin = (end+3) & ~3
        }
    } else if n >= 56 && bytes[52..<56].elementsEqual(magic) {
        let stop = u32(bytes,0)
        guard stop >= 56 && stop <= n else { skipped += 1; return [] }
        var i = 56
        while i+32 <= stop {
            let end = i+32+u32(bytes,i)
            guard end <= stop else { skipped += 1; break }
            if u32(bytes,i+4) == 1 { record(i+32,end,u32(bytes,i+24)) }
            i = (end+7) & ~7
        }
    } else { skipped += 1 }
    return out
}

func stitch(_ events: [Event], now: Int, skipped: inout Int) -> [Span] {
    var current: Event?
    var result = [Span]()
    for e in events.sorted(by: { $0.time < $1.time }) where e.time <= now {
        if let c = current {
            if c.app == e.app && e.gain { continue }
            if c.app == e.app || e.gain {
                if e.time-c.time > 6*3600 { skipped += 1 }
                else if e.time > c.time { result.append(Span(start:c.time,end:e.time,app:c.app)) }
                current = nil
            }
        }
        if e.gain { current = e }
    }
    return clip(result,now-windowSeconds,now)
}
