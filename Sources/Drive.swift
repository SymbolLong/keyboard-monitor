import Foundation

extension Counts {
    static func + (a: Counts,b: Counts) -> Counts {
        Counts(keys:zip(a.keys,b.keys).map(+), hours:zip(a.hours,b.hours).map(+))
    }
    func includes(_ prior:Counts) -> Bool {
        zip(prior.keys,keys).allSatisfy { $0 <= $1 } &&
        zip(prior.hours,hours).allSatisfy { $0 <= $1 }
    }
    var valid: Bool {
        keys.count == 256 && hours.count == 24 &&
        keys.allSatisfy { (0...100_000_000).contains($0) } &&
        hours.allSatisfy { (0...100_000_000).contains($0) } &&
        keys.reduce(0,+) == total
    }
}

// Only the serial sync queue touches this instance. Each file is a complete day.
final class Drive {
    private static func ensurePrivate(_ url: URL) throws {
        let values = try url.resourceValues(forKeys:[.ubiquitousItemIsSharedKey])
        if values.ubiquitousItemIsShared == true { throw Problem.shared }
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
        let counts: Counts
    }
    private struct Cache: Codable {
        let root: String
        let owner: UUID
        let records: [Int:Record]
    }
    enum Problem: Error { case unavailable, invalid, conflict, downloading, missing, shared }
    let root: URL
    let device: String
    private let writer: UUID
    private let cache: URL?
    // Stop at file boundaries. Never interrupt an atomic replacement in progress.
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.withLock { cancelled = true } }
    func checkCancellation() throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
    }
    private let fm = FileManager.default
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var peer: String { device == "M1" ? "M4" : "M1" }
    private var records = [Int:Record]()
    private var loaded = false
    private(set) var warning: Problem?
    var previous: [Int:Counts] { records.mapValues { $0.counts } }

    init(_ root: URL,_ device: String,_ writer:UUID = UUID(),_ cache:URL? = nil) {
        self.root = root
        self.device = device
        self.writer = writer
        self.cache = cache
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
        try Self.ensurePrivate(file)
        let meta = try file.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey,.ubiquitousItemHasUnresolvedConflictsKey,.ubiquitousItemDownloadingStatusKey])
        if meta.ubiquitousItemHasUnresolvedConflicts == true { throw Problem.conflict }
        if meta.ubiquitousItemDownloadingStatus == .notDownloaded {
            try fm.startDownloadingUbiquitousItem(at:file)
            throw Problem.downloading
        }
        guard meta.isRegularFile == true, meta.isSymbolicLink != true, (meta.fileSize ?? .max) <= 16384 else { throw Problem.invalid }
        let row = try decoder.decode(Record.self,from:Data(contentsOf:file))
        try check(row,source,day)
        return row
    }
    private func publish(_ row:Record,_ file:URL) throws {
        try check(row,device,row.day)
        if fm.fileExists(atPath:file.deletingLastPathComponent().appendingPathComponent("."+file.lastPathComponent+".icloud").path) {
            try fm.startDownloadingUbiquitousItem(at:file)
            throw Problem.downloading
        }
        if fm.fileExists(atPath:file.path) {
            let old = try read(file,device,row.day)
            guard old.writer == writer,row.counts.includes(old.counts) else { throw Problem.conflict }
            if old.counts.total == row.counts.total { return }
        }
        try checkCancellation()
        try encoder.encode(row).write(to:file,options:.atomic)
    }
    private func loadCache() throws {
        guard !loaded else { return }
        if let cache, fm.fileExists(atPath:cache.path) {
            let saved = try decoder.decode(Cache.self,from:Data(contentsOf:cache))
            if saved.root == root.path && saved.owner == writer {
                for (day,r) in saved.records { try check(r,peer,day) }
                records = saved.records
            }
        }
        loaded = true
    }
    func exchange(_ local:[Int:Counts]) throws -> [Int:Counts] {
        warning = nil
        try checkCancellation()
        try loadCache()
        let info = try root.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
        guard ["M1","M4"].contains(device),info.isDirectory == true,info.isSymbolicLink != true else { throw Problem.unavailable }
        try Self.ensurePrivate(root)
        let mine = root.appendingPathComponent(device)
        let other = root.appendingPathComponent(peer)
        try checkCancellation()
        if !fm.fileExists(atPath:mine.path) { try fm.createDirectory(at:mine,withIntermediateDirectories:false) }
        for dir in [mine,other] where fm.fileExists(atPath:dir.path) {
            try Self.ensurePrivate(dir)
            let meta = try dir.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
            guard meta.isDirectory == true, meta.isSymbolicLink != true else { throw Problem.invalid }
        }
        for (day,counts) in local {
            try checkCancellation()
            do {
                let row = Record(version:1,device:device,writer:writer,day:day,counts:counts)
                try publish(row,mine.appendingPathComponent(name(day)))
            } catch is CancellationError { throw CancellationError() }
            catch { warning = error as? Problem ?? .invalid }
        }
        guard fm.fileExists(atPath:other.path) else {
            if !records.isEmpty { warning = .missing }
            return previous
        }
        var missing = Set(records.keys)
        var modified = false
        var peerID = records.first?.value.writer
        try checkCancellation()
        let files = try fm.contentsOfDirectory(at:other,includingPropertiesForKeys:nil)
        for file in files {
            try checkCancellation()
            let stub = file.lastPathComponent.hasPrefix(".") && file.lastPathComponent.hasSuffix(".json.icloud")
            let filename = stub ? String(file.lastPathComponent.dropFirst().dropLast(7)) : file.lastPathComponent
            guard filename.count == 15, filename.hasSuffix(".json"),
                  let day = Int(filename.dropLast(5).replacingOccurrences(of:"-",with:"")),
                  (20000101...29991231).contains(day),filename == name(day) else { continue }
            missing.remove(day)
            do {
                if stub {
                    try fm.startDownloadingUbiquitousItem(at:other.appendingPathComponent(filename))
                    throw Problem.downloading
                }
                let row = try read(file,peer,day)
                guard row.writer != writer, peerID == nil || row.writer == peerID else { throw Problem.conflict }
                if let old = records[day] {
                    guard row.counts.includes(old.counts) else { throw Problem.conflict }
                    if row.counts.total == old.counts.total { continue }
                }
                peerID = row.writer
                records[day] = row
                modified = true
            } catch is CancellationError { throw CancellationError() }
            catch { warning = error as? Problem ?? .invalid }
        }
        if !missing.isEmpty && warning == nil { warning = .missing }
        try checkCancellation()
        if let cache, modified {
            let saved = Cache(root:root.path,owner:writer,records:records)
            do { try encoder.encode(saved).write(to:cache,options:.atomic) }
            catch { loaded = false; throw error }
        }
        return previous
    }
}

enum Machine {
    static let name: String = {
        var buffer = [CChar](repeating:0,count:128)
        var length = buffer.count
        guard sysctlbyname("machdep.cpu.brand_string",&buffer,&length,nil,0) == 0 else { return "" }
        return String(cString:buffer).split(separator:" ").dropFirst().first.map(String.init) ?? ""
    }()
}
