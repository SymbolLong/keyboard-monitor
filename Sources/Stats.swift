import Foundation
import SQLite3

struct Counts: Codable {
    var keys = [Int](repeating: 0, count: 256)
    var hours = [Int](repeating: 0, count: 24)
    var total: Int { hours.reduce(0,+) }
    var top: [Int] {
        keys.indices.filter { keys[$0] > 0 }.sorted {
            keys[$0] == keys[$1] ? $0 < $1 : keys[$0] > keys[$1]
        }
    }
}

func stamp(_ date: Date = Date()) -> (day: Int, hour: Int) {
    var time = time_t(date.timeIntervalSince1970)
    var local = tm()
    localtime_r(&time, &local)
    return (Int(local.tm_year+1900)*10000 + Int(local.tm_mon+1)*100 + Int(local.tm_mday), Int(local.tm_hour))
}

final class Stats {
    private var db: OpaquePointer?
    // Slots 0...255 are daily key counts. 256...279 are independent hourly totals.
    private var pending = [Int: [Int:Int]]()
    enum Failure: Error { case storage }
    let path: String
    init(_ path: String, readOnly: Bool = false) throws {
        self.path = path
        var location = path
        if path != ":memory:" {
            let file = URL(fileURLWithPath:path)
            // Resolve only the parent (macOS /var is a symlink). Never follow the database itself.
            guard let parent = realpath(file.deletingLastPathComponent().path,nil) else { throw Failure.storage }
            defer { free(parent) }
            location = String(cString:parent) + "/" + file.lastPathComponent
            if !readOnly {
                let fd = open(location,O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK,0o600)
                guard fd >= 0 else { throw Failure.storage }
                defer { close(fd) }
                var info = stat()
                guard fstat(fd,&info) == 0, info.st_mode & S_IFMT == S_IFREG,
                      info.st_uid == geteuid(), info.st_nlink == 1,
                      fchmod(fd,0o600) == 0 else { throw Failure.storage }
            }
        }
        let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(location,&db,flags,nil) == SQLITE_OK else { throw Failure.storage }
        try exec("PRAGMA trusted_schema=OFF")
        if readOnly {
            sqlite3_busy_timeout(db,300)
            try exec("PRAGMA cache_size=-128")
            return
        }
        try exec("PRAGMA cache_size=-128; CREATE TABLE IF NOT EXISTS counts(day INTEGER, slot INTEGER, n INTEGER, PRIMARY KEY(day,slot)) WITHOUT ROWID")
    }
    deinit { sqlite3_close(db) }
    private func exec(_ sql: String) throws {
        guard sqlite3_exec(db,sql,nil,nil,nil) == SQLITE_OK else { throw Failure.storage }
    }
    func hit(_ key: Int, _ day: Int, _ hour: Int, repeated: Bool = false) {
        guard !repeated, (0..<256).contains(key), (0..<24).contains(hour) else { return }
        pending[day,default:[:]][key,default:0] += 1
        pending[day,default:[:]][256+hour,default:0] += 1
    }
    func flush() throws {
        guard !pending.isEmpty else { return }
        try exec("BEGIN IMMEDIATE")
        do {
            for (day, slots) in pending {
                for (slot,n) in slots {
                    try exec("INSERT INTO counts VALUES (\(day),\(slot),\(n)) ON CONFLICT(day,slot) DO UPDATE SET n=n+excluded.n")
                }
            }
            try exec("COMMIT")
            pending.removeAll()
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }
    func days() throws -> [Int] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,"SELECT DISTINCT day FROM counts ORDER BY day",-1,&stmt,nil) == SQLITE_OK else { throw Failure.storage }
        defer { sqlite3_finalize(stmt) }
        var days = [Int]()
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: days.append(Int(sqlite3_column_int(stmt,0)))
            case SQLITE_DONE: return days
            default: throw Failure.storage
            }
        }
    }
    func read(_ start: Int, _ end: Int) throws -> Counts {
        var result = Counts()
        func add(_ slot: Int, _ n: Int) {
            if result.keys.indices.contains(slot) { result.keys[slot] += n }
            else if (256..<280).contains(slot) { result.hours[slot-256] += n }
        }
        var stmt: OpaquePointer?
        let sql = "SELECT slot,n FROM counts WHERE day BETWEEN \(start) AND \(end)"
        guard sqlite3_prepare_v2(db,sql,-1,&stmt,nil) == SQLITE_OK else { throw Failure.storage }
        defer { sqlite3_finalize(stmt) }
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: add(Int(sqlite3_column_int(stmt,0)),Int(sqlite3_column_int64(stmt,1)))
            case SQLITE_DONE:
                for (day,slots) in pending where (start...end).contains(day) {
                    for (slot,n) in slots { add(slot,n) }
                }
                return result
            default: throw Failure.storage
            }
        }
    }
}
