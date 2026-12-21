import Foundation
import SQLite3

enum Metric {
    static let left = 280, right = 281, middle = 282, side = 283
    static let double = 284, scroll = 285, hour = 300
    static let retired = 286...287 // Read-only compatibility with earlier snapshots.
    // Command=8, Option=4, Control=2, Shift=1. Shift alone is not a shortcut.
    static func chord(_ code:Int,_ flags:Int) -> Int { 1024 + 256 * flags + code }
    static func accepts(_ slot:Int) -> Bool {
        (left...scroll).contains(slot) || (hour..<hour+24).contains(slot) ||
        (chord(0,2)...chord(255,15)).contains(slot)
    }
}

struct ScrollCounter {
    private var last: Double = -.infinity
    mutating func process(time: Double, phase: Int, momentum: Int) -> Bool {
        guard momentum == 0 else { return false }
        if phase & 1 != 0 { last = time; return true }
        if phase != 0 { return false }
        defer { last = time }
        return time - last >= 0.25
    }
}

struct Counts: Codable, Equatable {
    // Optional to preserve the v1 JSON envelope, including existing peer caches.
    var extra: [Int:Int]?
    subscript(_ slot:Int) -> Int { extra?[slot] ?? 0 }
    var clicks: Int { (Metric.left...Metric.side).reduce(0) { $0 + self[$1] } }
    var mouseHours: [Int] { (0..<24).map { self[Metric.hour+$0] } }
    var chords: [Int] {
        (extra ?? [:]).keys.filter { $0 >= 1024 && self[$0] > 0 }.sorted {
            self[$0] == self[$1] ? $0 < $1 : self[$0] > self[$1]
        }
    }
    var extraValid: Bool {
        (extra ?? [:]).allSatisfy { slot,value in
            if Metric.retired.contains(slot) { return (0...1_000_000_000_000).contains(value) }
            return Metric.accepts(slot) && (0...100_000_000).contains(value)
        } && clicks == mouseHours.reduce(0,+) && self[Metric.double] <= clicks &&
        (extra ?? [:]).reduce(0) { $0 + ($1.key >= 1024 ? $1.value : 0) } <= total
    }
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
    enum Failure: Error { case storage, alreadyRunning }
    // Held only by the monitor. Dashboard and sync connections share its SQLite database.
    static func acquireMonitorLock(in directory:URL) throws -> FileHandle {
        let path = directory.appendingPathComponent(".monitor.lock").path
        let fd = open(path,O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK,0o600)
        guard fd >= 0 else { throw Failure.storage }
        let handle = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        var info = stat()
        guard fstat(fd,&info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1 else { throw Failure.storage }
        guard flock(fd,LOCK_EX | LOCK_NB) == 0 else {
            throw errno == EWOULDBLOCK ? Failure.alreadyRunning : Failure.storage
        }
        return handle
    }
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
        sqlite3_busy_timeout(db,300)
        if readOnly {
            try exec("PRAGMA cache_size=-128")
            return
        }
        try exec("PRAGMA cache_size=-128; CREATE TABLE IF NOT EXISTS counts(day INTEGER, slot INTEGER, n INTEGER, PRIMARY KEY(day,slot)) WITHOUT ROWID")
        let oldFormat = try string("SELECT 1 FROM sqlite_master WHERE name='sync_state'") == nil
        // Old 2.0 snapshots have no marker. Recognize an unchanged copy before schema upgrades.
        var restoredCopy = false
        if oldFormat && path != ":memory:" {
            let source = URL(fileURLWithPath:location)
            let backup = source.deletingLastPathComponent().appendingPathComponent("counts-backup.sqlite")
            if source.lastPathComponent == "counts.sqlite",
               let info = try? backup.resourceValues(forKeys:[.isSymbolicLinkKey,.isRegularFileKey]),
               info.isSymbolicLink == false, info.isRegularFile == true {
                restoredCopy = FileManager.default.contentsEqual(atPath:location,andPath:backup.path)
            }
        }
        try exec("""
            CREATE TABLE IF NOT EXISTS sync_state(key TEXT PRIMARY KEY,value TEXT NOT NULL) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS installation(singleton INTEGER PRIMARY KEY CHECK(singleton=1), writer TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS origin(writer TEXT PRIMARY KEY, hardware TEXT NOT NULL) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS peer_source(device TEXT PRIMARY KEY, writer TEXT NOT NULL) WITHOUT ROWID;
            CREATE UNIQUE INDEX IF NOT EXISTS source_writer ON peer_source(writer);
            CREATE TABLE IF NOT EXISTS peer_counts(
                device TEXT NOT NULL, day INTEGER NOT NULL, slot INTEGER NOT NULL, n INTEGER NOT NULL,
                PRIMARY KEY(device,day,slot)
            ) WITHOUT ROWID;
            """)
        if oldFormat && (restoredCopy || URL(fileURLWithPath:path).lastPathComponent == "counts-backup.sqlite") {
            try exec("INSERT OR IGNORE INTO sync_state VALUES ('snapshot','1')")
        }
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
    func increment(_ slot:Int,_ day:Int,_ amount:Int = 1) {
        guard Metric.accepts(slot),amount > 0 else { return }
        pending[day,default:[:]][slot,default:0] += amount
    }
    func click(_ button:Int,_ sequence:Int,_ day:Int,_ hour:Int) {
        guard (0..<24).contains(hour),button >= 0 else { return }
        increment(Metric.left + min(button,3),day)
        increment(Metric.hour + hour,day)
        if sequence == 2 { increment(Metric.double,day) }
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
    private func source(_ peer:String?) throws -> String {
        guard let peer else { return "counts WHERE 1" }
        guard peer == "M1" || peer == "M4" || UUID(uuidString:peer)?.uuidString == peer else { throw Failure.storage }
        return "peer_counts WHERE device='\(peer)'"
    }
    func days(peer:String? = nil) throws -> [Int] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,"SELECT DISTINCT day FROM \(try source(peer)) ORDER BY day",-1,&stmt,nil) == SQLITE_OK else { throw Failure.storage }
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
    func read(_ start: Int, _ end: Int, peer:String? = nil, aggregate:Bool = false, localOnly:Bool = false) throws -> Counts {
        var result = Counts()
        func add(_ slot: Int, _ n: Int) {
            if result.keys.indices.contains(slot) { result.keys[slot] += n }
            else if (256..<280).contains(slot) { result.hours[slot-256] += n }
            else if Metric.accepts(slot) || (peer != nil && Metric.retired.contains(slot)) {
                if result.extra == nil { result.extra = [:] }
                result.extra?[slot,default:0] += n
            }
        }
        var stmt: OpaquePointer?
        let table = aggregate ? "peer_counts WHERE " + (localOnly ? "device NOT IN (\(foreignSeries))" : "1") : try source(peer)
        let sql = "SELECT slot,n FROM \(table) AND day BETWEEN \(start) AND \(end)"
        guard sqlite3_prepare_v2(db,sql,-1,&stmt,nil) == SQLITE_OK else { throw Failure.storage }
        defer { sqlite3_finalize(stmt) }
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: add(Int(sqlite3_column_int(stmt,0)),Int(sqlite3_column_int64(stmt,1)))
            case SQLITE_DONE:
                if aggregate || peer != nil { return result }
                for (day,slots) in pending where (start...end).contains(day) {
                    for (slot,n) in slots { add(slot,n) }
                }
                return result
            default: throw Failure.storage
            }
        }
    }

    // Called on a separate read-only connection. Keep one verified, private snapshot.
    func backupIfNeeded(now:Date = Date()) throws {
        guard path != ":memory:" else { return }
        let fm = FileManager.default
        let parent = URL(fileURLWithPath:path).deletingLastPathComponent()
        let backup = parent.appendingPathComponent("counts-backup.sqlite")
        if let date = try? backup.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate,
           stamp(date).day == stamp(now).day { return }
        guard try string("SELECT 1 FROM counts LIMIT 1") != nil else { return }
        let temp = parent.appendingPathComponent(".backup-" + UUID().uuidString + ".sqlite")
        defer { try? fm.removeItem(at:temp) }
        do {
            let copy = try Stats(temp.path)
            guard let job = sqlite3_backup_init(copy.db,"main",db,"main") else { throw Failure.storage }
            let status = sqlite3_backup_step(job,-1)
            guard sqlite3_backup_finish(job) == SQLITE_OK, status == SQLITE_DONE,
                  try copy.string("PRAGMA quick_check") == "ok" else { throw Failure.storage }
            try copy.exec("INSERT OR REPLACE INTO sync_state VALUES ('snapshot','1')")
        }
        guard rename(temp.path,backup.path) == 0 else { throw Failure.storage }
    }

    private func string(_ query:String) throws -> String? {
        var stmt:OpaquePointer?
        guard sqlite3_prepare_v2(db,query,-1,&stmt,nil) == SQLITE_OK else { throw Failure.storage }
        defer { sqlite3_finalize(stmt) }
        switch sqlite3_step(stmt) {
        case SQLITE_DONE: return nil
        case SQLITE_ROW:
            guard let value = sqlite3_column_text(stmt,0) else { throw Failure.storage }
            return String(cString:value)
        default: throw Failure.storage
        }
    }

    // A writer identifies a cumulative series, hardware identifies the Mac.
    // Old databases may still use M1 / M4 as the primary key for one series.
    func series(_ writer:UUID) throws -> String {
        try string("SELECT device FROM peer_source WHERE writer='\(writer.uuidString)'") ?? writer.uuidString
    }
    func owner(_ writer:UUID) throws -> String? {
        try string("SELECT hardware FROM origin WHERE writer='\(writer.uuidString)'")
    }
    private func remember(_ writer:UUID,_ hardware:String) throws {
        guard Machine.valid(hardware) else { throw Failure.storage }
        if let existing = try owner(writer) {
            guard existing == hardware else { throw Drive.Problem.conflict }
        } else {
            try exec("INSERT INTO origin VALUES ('\(writer.uuidString)','\(hardware)')")
        }
    }
    func bind(_ hardware:String, legacy:UUID? = nil) throws -> UUID {
        guard Machine.valid(hardware), pending.isEmpty else { throw Failure.storage }
        try exec("BEGIN IMMEDIATE")
        do {
            let id:UUID
            if let saved = try string("SELECT writer FROM installation") {
                guard let old = UUID(uuidString:saved), let prior = try owner(old) else { throw Failure.storage }
                let restoring = try string("SELECT value FROM sync_state WHERE key='snapshot'") != nil
                if prior == hardware && !restoring {
                    // Only reattach restored v1 preferences before the provisional ID
                    // has ever been used to publish a snapshot.
                    if let legacy, try string("SELECT value FROM sync_state WHERE key='unknownLegacy'") == "1",
                       try string("SELECT 1 FROM peer_source WHERE writer='\(legacy.uuidString)'") == nil {
                        try remember(legacy,hardware)
                        try exec("UPDATE installation SET writer='\(legacy.uuidString)'; DELETE FROM sync_state WHERE key='unknownLegacy'")
                        try exec("COMMIT")
                        return legacy
                    }
                    try exec("COMMIT")
                    return old
                }
                // Freeze the baseline before accepting any input. A later cloud snapshot
                // updates that same series, while new input has its own writer.
                try exec("""
                    INSERT INTO peer_source VALUES ('\(old.uuidString)','\(old.uuidString)');
                    INSERT INTO peer_counts SELECT '\(old.uuidString)',day,slot,n FROM counts;
                    DELETE FROM counts;
                    DELETE FROM installation;
                    """)
                id = UUID()
            } else {
                let hasCounts = try string("SELECT 1 FROM counts LIMIT 1") != nil
                if hasCounts && legacy == nil {
                    try exec("INSERT OR IGNORE INTO sync_state VALUES ('unknownLegacy','1')")
                }
                id = hasCounts ? legacy ?? UUID() : UUID()
            }
            guard try string("SELECT 1 FROM peer_source WHERE writer='\(id.uuidString)'") == nil else { throw Failure.storage }
            try exec("DELETE FROM sync_state WHERE key='snapshot'")
            try remember(id,hardware)
            try exec("INSERT INTO installation VALUES (1,'\(id.uuidString)')")
            try exec("COMMIT")
            return id
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }
    func checkAccount(_ account:CloudAccount,authorize:Bool) throws {
        try account.verify()
        if let saved = try string("SELECT value FROM sync_state WHERE key='account'") {
            guard account.matches(saved) else { throw Drive.Problem.account }
        } else {
            guard authorize else { throw Drive.Problem.account }
            let encoded = try account.archive()
            guard account.matches(encoded) else { throw Drive.Problem.account }
            try exec("INSERT INTO sync_state VALUES ('account','\(encoded)')")
        }
    }
    func markLegacyPublished() throws {
        try exec("UPDATE sync_state SET value='published' WHERE key='unknownLegacy' AND value='1'")
    }
    func hasUnknownLegacy() throws -> Bool {
        try string("SELECT value FROM sync_state WHERE key='unknownLegacy'") != nil
    }
    func sourceDirectories() throws -> Set<String> {
        var stmt:OpaquePointer?
        let sql = """
            SELECT COALESCE(o.hardware || '_' || p.writer,p.device)
            FROM peer_source p LEFT JOIN origin o ON o.writer=p.writer
            WHERE EXISTS(SELECT 1 FROM peer_counts c WHERE c.device=p.device)
            """
        guard sqlite3_prepare_v2(db,sql,-1,&stmt,nil) == SQLITE_OK else { throw Failure.storage }
        defer { sqlite3_finalize(stmt) }
        var names = Set<String>()
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW:
                guard let text = sqlite3_column_text(stmt,0) else { throw Failure.storage }
                let key = String(cString:text)
                if UUID(uuidString:key) == nil { names.insert(key) }
            case SQLITE_DONE: return names
            default: throw Failure.storage
            }
        }
    }
    private var foreignSeries:String {
        "SELECT p.device FROM peer_source p LEFT JOIN origin o ON p.writer=o.writer WHERE o.hardware IS NULL OR o.hardware != COALESCE((SELECT hardware FROM installation JOIN origin USING(writer)),'')"
    }
    func hasOtherHistory() throws -> Bool {
        try string("SELECT 1 FROM peer_counts WHERE device IN (\(foreignSeries)) AND n>0 AND slot NOT IN (286,287) LIMIT 1") != nil
    }
    func peerWriter(_ peer:String) throws -> UUID? {
        guard peer == "M1" || peer == "M4" || UUID(uuidString:peer)?.uuidString == peer else { throw Failure.storage }
        var stmt:OpaquePointer?
        let sql = "SELECT writer FROM peer_source WHERE device='\(peer)'"
        guard sqlite3_prepare_v2(db,sql,-1,&stmt,nil) == SQLITE_OK else { throw Failure.storage }
        defer { sqlite3_finalize(stmt) }
        switch sqlite3_step(stmt) {
        case SQLITE_DONE: return nil
        case SQLITE_ROW:
            guard let text = sqlite3_column_text(stmt,0), let id = UUID(uuidString:String(cString:text)) else { throw Failure.storage }
            return id
        default: throw Failure.storage
        }
    }

    // Replace cumulative values, never add them. Validate again inside the write transaction
    // in case another sync completed after the caller read its baseline.
    func importDays(_ rows:[Int:Counts],peer:String,writer:UUID,hardware:String? = nil,checkCancellation:() throws -> Void = {}) throws {
        guard !rows.isEmpty || hardware != nil else { return }
        try exec("BEGIN IMMEDIATE")
        do {
            if let hardware { try remember(writer,hardware) }
            if let old = try peerWriter(peer) {
                guard old == writer else { throw Drive.Problem.conflict }
            } else {
                guard try series(writer) == writer.uuidString, try string("SELECT 1 FROM installation WHERE writer='\(writer.uuidString)'") == nil else { throw Drive.Problem.conflict }
                try exec("INSERT INTO peer_source VALUES ('\(peer)','\(writer.uuidString)')")
            }
            var stmt:OpaquePointer?
            let sql = """
                INSERT INTO peer_counts(device,day,slot,n) VALUES ('\(peer)',?,?,?)
                ON CONFLICT(device,day,slot) DO UPDATE SET n=excluded.n WHERE excluded.n > n
                """
            guard sqlite3_prepare_v2(db,sql,-1,&stmt,nil) == SQLITE_OK else { throw Failure.storage }
            defer { sqlite3_finalize(stmt) }
            for (day,counts) in rows {
                try checkCancellation()
                guard counts.valid else { throw Drive.Problem.invalid }
                let old = try read(day,day,peer:peer)
                guard counts.includes(old) else { throw Drive.Problem.conflict }
                func put(_ slot:Int,_ n:Int) throws {
                    guard n > 0 else { return }
                    sqlite3_reset(stmt)
                    sqlite3_bind_int64(stmt,1,Int64(day))
                    sqlite3_bind_int64(stmt,2,Int64(slot))
                    sqlite3_bind_int64(stmt,3,Int64(n))
                    guard sqlite3_step(stmt) == SQLITE_DONE else { throw Failure.storage }
                }
                for (i,n) in counts.keys.enumerated() { try put(i,n) }
                for (i,n) in counts.hours.enumerated() { try put(256+i,n) }
                for (slot,n) in counts.extra ?? [:] { try put(slot,n) }
            }
            try checkCancellation()
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }
    func personal(_ start:Int,_ end:Int,localOnly:Bool = false) throws -> Counts {
        let own = try read(start,end)
        return try own + read(start,end,aggregate:true,localOnly:localOnly)
    }
}
