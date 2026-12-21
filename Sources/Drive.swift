import Foundation
import IOKit
import CryptoKit

extension Counts {
    static func + (a: Counts,b: Counts) -> Counts {
        Counts(extra:(a.extra ?? [:]).merging(b.extra ?? [:],uniquingKeysWith:+),keys:zip(a.keys,b.keys).map(+), hours:zip(a.hours,b.hours).map(+))
    }
    func includes(_ prior:Counts) -> Bool {
        zip(prior.keys,keys).allSatisfy { $0 <= $1 } &&
        zip(prior.hours,hours).allSatisfy { $0 <= $1 } &&
        (prior.extra ?? [:]).allSatisfy { self[$0.key] >= $0.value }
    }
    var valid: Bool {
        keys.count == 256 && hours.count == 24 &&
        keys.allSatisfy { (0...100_000_000).contains($0) } &&
        hours.allSatisfy { (0...100_000_000).contains($0) } &&
        keys.reduce(0,+) == total && extraValid
    }
}

// Compare the opaque system token by equality. Its archive stays in the local database.
struct CloudAccount {
    private let token:NSObject
    private let current:() -> NSObject?
    init(_ current:@escaping () -> NSObject? = { FileManager.default.ubiquityIdentityToken as? NSObject }) throws {
        guard let token = current() else { throw Drive.Problem.account }
        self.token = token
        self.current = current
    }
    func verify() throws {
        guard let live = current(), token.isEqual(live) else { throw Drive.Problem.account }
    }
    func archive() throws -> String {
        try NSKeyedArchiver.archivedData(withRootObject:token,requiringSecureCoding:true).base64EncodedString()
    }
    func matches(_ saved:String) -> Bool {
        guard let data = Data(base64Encoded:saved),
              let prior = try? NSKeyedUnarchiver.unarchivedObject(ofClasses:[type(of:token)],from:data) as? NSObject else { return false }
        return token.isEqual(prior)
    }
}

// Only the serial sync queue touches this instance. Each file is a complete day.
final class Drive {
    private static func ensurePrivate(_ url: URL) throws {
        let values = try url.resourceValues(forKeys:[.ubiquitousItemIsSharedKey])
        if values.ubiquitousItemIsShared == true { throw Problem.shared }
    }
    static func restoredFolder(_ path:String,in cloud:URL) -> URL? {
        let folder = cloud.appendingPathComponent("KeyboardMonitor",isDirectory:true)
        guard path == folder.path,
              folder.resolvingSymlinksInPath().path == cloud.resolvingSymlinksInPath().appendingPathComponent("KeyboardMonitor").path
        else { return nil }
        return folder
    }
    // Check the opened file itself, and bound the read even if it grows during sync.
    private func contents(_ file:URL,limit:Int) throws -> Data {
        let fd = open(file.path,O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw Problem.invalid }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd,&info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= limit else { throw Problem.invalid }
        let handle = FileHandle(fileDescriptor:fd,closeOnDealloc:false)
        guard let data = try handle.read(upToCount:Int(info.st_size)+1),
              data.count == info.st_size else { throw Problem.invalid }
        return data
    }
    static func prepareFolder(in cloud: URL) throws -> URL {
        let fm = FileManager.default
        let folder = cloud.appendingPathComponent("KeyboardMonitor",isDirectory:true)
        // Never create the iCloud root. A missing provider must not look like a successful sync.
        guard (try cloud.resourceValues(forKeys:[.isDirectoryKey])).isDirectory == true else {
            throw Problem.unavailable
        }
        do {
            try fm.createDirectory(at:folder,withIntermediateDirectories:false)
        } catch CocoaError.fileWriteFileExists {
            // The other Mac may already have created it.
        }
        let attributes = try fm.attributesOfItem(atPath:folder.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw Problem.conflict }
        try ensurePrivate(folder)
        guard fm.isWritableFile(atPath:folder.path) else { throw Problem.unavailable }
        return folder
    }

    private struct Record: Codable {
        let version: Int
        let device: String
        let writer: UUID
        let day: Int
        var counts: Counts
    }
    private struct Cache: Codable {
        let root: String
        let owner: UUID
        let records: [Int:Record]
    }
    enum Problem: Error { case unavailable, invalid, conflict, downloading, missing, shared, ambiguous, account }
    let root: URL
    let device: String
    private let writer: UUID
    let account:CloudAccount?
    // Stop at file boundaries. Never interrupt an atomic replacement in progress.
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.withLock { cancelled = true } }
    func checkCancellation() throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
        try account?.verify()
    }
    private let fm = FileManager.default
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private(set) var warning: Problem?

    init(_ root: URL,_ device: String,_ writer:UUID = UUID(),account:CloudAccount? = nil) {
        self.account = account
        self.root = root
        self.device = device
        self.writer = writer
    }
    private func name(_ day:Int) -> String {
        String(format:"%04d-%02d-%02d.json",day/10000,day/100%100,day%100)
    }
    private func check(_ row:Record,_ source:String,_ day:Int) throws {
        let date = DateComponents(year:day/10000,month:day/100%100,day:day%100)
        guard row.version == 1, row.device == source, row.day == day,
              (20000101...29991231).contains(day),date.isValidDate(in:Calendar(identifier:.gregorian)),
              row.counts.valid else { throw Problem.invalid }
    }
    private func read(_ file:URL,_ source:String,_ day:Int) throws -> Record {
        #if TESTING
        filesRead += 1
        #endif
        try Self.ensurePrivate(file)
        let meta = try file.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey,.ubiquitousItemHasUnresolvedConflictsKey,.ubiquitousItemDownloadingStatusKey])
        if meta.ubiquitousItemHasUnresolvedConflicts == true { throw Problem.conflict }
        if meta.ubiquitousItemDownloadingStatus == .notDownloaded {
            try fm.startDownloadingUbiquitousItem(at:file)
            throw Problem.downloading
        }
        guard meta.isRegularFile == true, meta.isSymbolicLink != true, (meta.fileSize ?? .max) <= 98304 else { throw Problem.invalid }
        let row = try decoder.decode(Record.self,from:contents(file,limit:98304))
        try check(row,source,day)
        return row
    }
    private func publish(_ snapshot:Record,_ file:URL) throws {
        var row = snapshot
        try check(row,device,row.day)
        if fm.fileExists(atPath:file.deletingLastPathComponent().appendingPathComponent("."+file.lastPathComponent+".icloud").path) {
            try fm.startDownloadingUbiquitousItem(at:file)
            throw Problem.downloading
        }
        if fm.fileExists(atPath:file.path) {
            let old = try read(file,device,row.day)
            // Keep already published legacy values without exporting local retired slots.
            for slot in Metric.retired {
                if let value = old.counts.extra?[slot] {
                    if row.counts.extra == nil { row.counts.extra = [:] }
                    row.counts.extra?[slot] = value
                }
            }
            guard old.writer == writer,row.counts.includes(old.counts) else { throw Problem.conflict }
            if old.counts == row.counts { return }
        }
        try checkCancellation()
        try encoder.encode(row).write(to:file,options:.atomic)
    }
    // Read the former local cache once, even when cloud sync is disabled.
    func migrate(_ cache:URL, into db:Stats) throws {
        guard let peer = Machine.legacyPeer(device), fm.fileExists(atPath:cache.path), try db.peerWriter(peer) == nil else { return }
        let meta = try cache.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
        guard meta.isRegularFile == true, meta.isSymbolicLink != true else { throw Problem.invalid }
        let saved = try decoder.decode(Cache.self,from:contents(cache,limit:64*1024*1024))
        guard saved.root == root.path, saved.owner == writer,
              let id = saved.records.first?.value.writer else { return }
        for (day,row) in saved.records {
            try check(row,peer,day)
            guard row.writer == id, id != writer else { throw Problem.conflict }
        }
        try db.importDays(saved.records.mapValues { $0.counts },peer:peer,writer:id)
    }
    var directory:String { Machine.valid(device) ? device + "_" + writer.uuidString : device }
    private var checkedDay:Int?
    private var known = Set<String>()
    #if TESTING
    private(set) var filesRead = 0
    #endif

    func synchronize(_ db:Stats,full:Bool = true,now:Date = Date()) throws {
        try checkCancellation()
        if let account { try db.checkAccount(account,authorize:false) }
        let today = stamp(now).day
        let audit = full || checkedDay != today
        checkedDay = nil
        let days = audit ? try db.days() : [today]
        let yesterday = Calendar(identifier:.gregorian).date(byAdding:.day,value:-1,to:now) ?? now
        try exchange(days,into:db,audit:audit,recent:[today,stamp(yesterday).day]) { try db.read($0,$0) }
        if warning == nil { checkedDay = today }
    }

    private func verifyDirectory(_ url:URL) throws {
        let info = try url.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
        guard info.isDirectory == true,info.isSymbolicLink != true else { throw Problem.unavailable }
        try Self.ensurePrivate(url)
    }
    private func attempt(_ work:() throws -> Void) throws {
        try checkCancellation()
        do { try work() }
        catch is CancellationError { throw CancellationError() }
        catch Problem.account { throw Problem.account }
        catch let error as Stats.Failure { throw error }
        catch { if warning == nil { warning = error as? Problem ?? .invalid } }
    }
    func exchange(_ days:[Int],into db:Stats,audit:Bool,recent:[Int],load:(Int)throws->Counts) throws {
        warning = nil
        #if TESTING
        filesRead = 0
        #endif
        try checkCancellation()
        guard Machine.valid(device) || Machine.legacyPeer(device) != nil else { throw Problem.unavailable }
        try verifyDirectory(root)
        let entries = try fm.contentsOfDirectory(at:root,includingPropertiesForKeys:nil)
        let unverified = try db.hasUnknownLegacy()
        if unverified, entries.contains(where:{
            Machine.legacyPeer($0.lastPathComponent) != nil
        }) {
            warning = .ambiguous
            return
        }
        if unverified { try db.markLegacyPublished() }
        let mine = root.appendingPathComponent(directory)
        try checkCancellation()
        if !fm.fileExists(atPath:mine.path) { try fm.createDirectory(at:mine,withIntermediateDirectories:false) }
        try verifyDirectory(mine)
        for day in days {
            try attempt {
                let counts = try load(day)
                if counts == Counts() { return }
                let row = Record(version:1,device:device,writer:writer,day:day,counts:counts)
                try publish(row,mine.appendingPathComponent(name(day)))
            }
        }
        var seen = Set<String>()
        for dir in entries where dir.lastPathComponent != directory {
            let key = dir.lastPathComponent
            let parts = key.components(separatedBy:"_")
            let source = parts[0]
            let expected:UUID?
            if parts.count == 2, Machine.valid(source),let id = UUID(uuidString:parts[1]),id.uuidString == parts[1] {
                expected = id
            } else if Machine.legacyPeer(key) != nil {
                expected = nil
            } else { continue }
            seen.insert(key)
            try attempt {
                try verifyDirectory(dir)
                let scan = audit || !known.contains(key)
                let files: [URL]
                if scan {
                    files = try fm.contentsOfDirectory(at:dir,includingPropertiesForKeys:nil)
                } else {
                    // Yesterday's final snapshot can arrive after the first sync past midnight.
                    files = recent.flatMap { day in [name(day),"."+name(day)+".icloud"] }
                        .map { dir.appendingPathComponent($0) }.filter { fm.fileExists(atPath:$0.path) }
                }
                var missing = Set<Int>()
                if scan,let expected {
                    missing = Set(try db.days(peer:db.series(expected)))
                } else if scan, let id = try db.peerWriter(source), try db.owner(id) == nil {
                    missing = Set(try db.days(peer:source))
                }
                for file in files {
                    try attempt {
                        try importFile(file,source:source,expected:expected,db:db,missing:&missing)
                    }
                }
                if !missing.isEmpty && warning == nil { warning = .missing }
            }
        }
        if warning == nil, try !db.sourceDirectories().isSubset(of:seen) { warning = .missing }
        known = seen
    }
    private func importFile(_ file:URL,source:String,expected:UUID?,db:Stats,missing:inout Set<Int>) throws {
        let raw = file.lastPathComponent
        let stub = raw.hasPrefix(".") && raw.hasSuffix(".json.icloud")
        let filename = stub ? String(raw.dropFirst().dropLast(7)) : raw
        guard filename.count == 15, filename.hasSuffix(".json"),
              let day = Int(filename.dropLast(5).replacingOccurrences(of:"-",with:"")),
              (20000101...29991231).contains(day), filename == name(day) else { return }
        if stub {
            try fm.startDownloadingUbiquitousItem(at:file.deletingLastPathComponent().appendingPathComponent(filename))
            throw Problem.downloading
        }
        let row = try read(file,source,day)
        if let expected, row.writer != expected { throw Problem.conflict }
        if row.writer == writer {
            guard expected == nil else { throw Problem.conflict }
            return
        }
        var series = try db.series(row.writer)
        if expected == nil, try db.peerWriter(series) == nil, try db.peerWriter(source) == nil {
            series = source
        }
        let owner = try db.owner(row.writer)
        if let owner, expected != nil && owner != source { throw Problem.conflict }
        let old = try db.read(day,day,peer:series)
        missing.remove(day)
        // A legacy copy can be behind its migrated snapshot.
        if expected == nil && owner != nil && old.includes(row.counts) { return }
        guard row.counts.includes(old) else { throw Problem.conflict }
        if row.counts == old && (expected == nil || owner != nil) { return }
        try db.importDays([day:row.counts],peer:series,writer:row.writer,
                          hardware:expected == nil ? nil : source,checkCancellation:checkCancellation)
    }
}

enum Machine {
    static func legacyPeer(_ name:String) -> String? {
        switch name {
        case "M1": return "M4"
        case "M4": return "M1"
        default: return nil
        }
    }
    static let name: String = {
        var buffer = [CChar](repeating:0,count:128)
        var length = buffer.count
        guard sysctlbyname("machdep.cpu.brand_string",&buffer,&length,nil,0) == 0 else { return "" }
        return String(cString:buffer).split(separator:" ").dropFirst().first.map(String.init) ?? ""
    }()
}

extension Machine {
    static func valid(_ value:String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    static let hardware:String? = {
        let service = IOServiceGetMatchingService(kIOMainPortDefault,IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let serial = IORegistryEntryCreateCFProperty(service,kIOPlatformSerialNumberKey as CFString,kCFAllocatorDefault,0)?.takeRetainedValue() as? String else { return nil }
        let value = serial.trimmingCharacters(in:.whitespacesAndNewlines).uppercased()
        guard value.count >= 8, value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
              Set(value).count > 1, value != "SYSTEMSERIALNUMBER" else { return nil }
        return SHA256.hash(data:Data(("KeyboardMonitor/device/v1/" + value).utf8)).map { String(format:"%02x",$0) }.joined()
    }()
}
