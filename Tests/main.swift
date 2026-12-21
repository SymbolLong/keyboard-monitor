import Foundation

// The two simulated Macs must never share a local database.
struct TestMac {
    let drive:Drive
    let db:Stats
    var warning:Drive.Problem? { drive.warning }
    init(_ root:URL,_ name:String,_ writer:UUID = UUID(),_ path:String = ":memory:") {
        drive = Drive(root,name,writer)
        db = try! Stats(path)
    }
    func exchange(_ local:[Int:Counts]) throws -> [Int:Counts] {
        try drive.exchange(Array(local.keys),into:db,audit:true,recent:[]) { local[$0]! }
        let peer = Machine.legacyPeer(drive.device)!
        var result = [Int:Counts]()
        for day in try db.days(peer:peer) { result[day] = try db.read(day,day,peer:peer) }
        return result
    }
    func cancel() { drive.cancel() }
}

let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }
let path = dir.appendingPathComponent("test.sqlite").path
let day = 20261221
do {
    let store = try Stats(path)
    for k in 0...11 {
        for _ in 0...k { store.hit(k, day, 9) }
    }
    store.hit(11, day, 9, repeated: true)
    store.hit(12, day+1, 0)
    let first = try store.read(day, day)
    assert(first.total == 78 && first.hours[9] == 78)
    assert(first.top == Array((0...11).reversed()))
    try store.flush()
    try store.flush()
}
let again = try Stats(path)
again.hit(11, day, 10)
try again.flush()
let both = try again.read(day,day+1)
assert(both.total == 80 && both.keys[11] == 13 && both.hours[0] == 1)
let empty = try again.read(0,0)
assert(empty.top.isEmpty && empty.total == 0)
let root = dir.appendingPathComponent("Drive")
let cache = dir.appendingPathComponent("previous.json")
let id = UUID()
let m1 = TestMac(root,"M1",id,path), m4 = TestMac(root,"M4")
let days = try again.days()
assert(days == [day,day+1])
var local = [day:try again.read(day,day),day+1:try again.read(day+1,day+1)]
do { _ = try m1.exchange(local); fatalError("offline folder recreated") } catch {}
try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
let firstSync = try m1.exchange(local)
assert(firstSync.isEmpty)
var home = Counts()
home.keys[12] = 7
home.hours[20] = 7
let remote = try m4.exchange([day:home])
assert(remote[day]?.total == 79 && remote[day+1]?.total == 1)
for _ in 0..<2 {
    let other = try m1.exchange(local)
    let sum = local[day]! + other[day]!
    assert(sum.total == 86 && sum.keys[12] == 7 && sum.hours[20] == 7)
}
let file = root.appendingPathComponent("M4/2026-12-21.json")
let old = try Data(contentsOf:file)
home.hours[20] = 9
home.keys[12] = 9
_ = try m4.exchange([day:home])
let updated = try m1.exchange(local)
assert(updated[day]?.total == 9)
let latest = try Data(contentsOf:file)
try latest.write(to:root.appendingPathComponent("M4/2026-12-21 (conflict).json"))
let restarted = TestMac(root,"M1",id,path)
try old.write(to:file,options:.atomic)
let stale = try restarted.exchange(local)
assert(stale[day]?.total == 9 && restarted.warning != nil)
try Data("bad".utf8).write(to:file)
let corrupt = try restarted.exchange(local)
assert(corrupt[day]?.total == 9 && restarted.warning != nil)
try FileManager.default.removeItem(at:file)
let missing = try restarted.exchange(local)
assert(missing[day]?.total == 9 && restarted.warning != nil)
try latest.write(to:file)
let restored = try restarted.exchange(local)
assert(restored.count == 1 && restored[day]?.total == 9 && restarted.warning == nil)
let stranger = TestMac(root,"M1")
_ = try stranger.exchange(local)
assert(stranger.warning != nil)
var invalid = home
invalid.hours[20] = 8
_ = try m4.exchange([day:invalid])
assert(m4.warning != nil)
let unchanged = try Data(contentsOf:file)
assert(latest == unchanged)
DispatchQueue.concurrentPerform(iterations:2) { i in
    if i == 0 { _ = try! m1.exchange(local) }
    else { _ = try! m4.exchange([day:home]) }
}
let final = try m1.exchange(local)
assert(final.count == 1 && final[day]?.total == 9)

let cloud = dir.appendingPathComponent("CloudDocs")
let target = cloud.appendingPathComponent("KeyboardMonitor")
do { _ = try Drive.prepareFolder(in:cloud); fatalError("created absent cloud root") } catch {}
assert(!FileManager.default.fileExists(atPath:cloud.path))
try FileManager.default.createDirectory(at:cloud,withIntermediateDirectories:false)
let created = try Drive.prepareFolder(in:cloud)
assert(created.path == target.path)
let marker = created.appendingPathComponent("existing.json")
try Data("existing".utf8).write(to:marker)
let reused = try Drive.prepareFolder(in:cloud)
let original = try Data(contentsOf:marker)
assert(reused == created && original == Data("existing".utf8))
try FileManager.default.moveItem(at:created,to:cloud.appendingPathComponent("saved"))
try Data("keep".utf8).write(to:target)
do { _ = try Drive.prepareFolder(in:cloud); fatalError("accepted colliding file") } catch {}
let kept = try Data(contentsOf:target)
assert(kept == Data("keep".utf8))
try FileManager.default.removeItem(at:target)
try FileManager.default.createSymbolicLink(at:target,withDestinationURL:root)
do { _ = try Drive.prepareFolder(in:cloud); fatalError("followed symlink") } catch {}
let cancelled = TestMac(root,"M1",id,path)
cancelled.cancel()
do {
    _ = try cancelled.exchange([day+2:home])
    fatalError("cancelled sync wrote data")
} catch is CancellationError {}
assert(!FileManager.default.fileExists(atPath:root.appendingPathComponent("M1/2026-12-23.json").path))
let permissions = try FileManager.default.attributesOfItem(atPath:path)[.posixPermissions] as! NSNumber
assert(permissions.intValue == 0o600)
let alias = dir.appendingPathComponent("alias.sqlite")
try FileManager.default.createSymbolicLink(atPath:alias.path,withDestinationPath:path)
do { _ = try Stats(alias.path); fatalError("expected database link rejection") } catch Stats.Failure.storage {}

// Extra counters must survive old JSON, SQLite restarts and mouse-only syncs.
let legacy = try JSONEncoder().encode(Counts())
let decoded = try JSONDecoder().decode(Counts.self,from:legacy)
assert(decoded.clicks == 0 && decoded.chords.isEmpty)
let v2 = try Stats(dir.appendingPathComponent("v2.sqlite").path)
for (button,sequence) in [(0,1),(0,2),(1,1),(2,1),(3,1),(4,1)] {
    v2.click(button,sequence,day,10)
}
v2.increment(Metric.scroll,day)
for slot in 286...287 { v2.increment(slot,day,5000) }
v2.hit(8,day,9)
v2.increment(Metric.chord(8,8),day)
try v2.flush()
let reread = try Stats(v2.path,readOnly:true).read(day,day)
assert(reread.total == 1 && reread.clicks == 6 && reread.mouseHours[10] == 6)
assert(reread[Metric.double] == 1 && reread[Metric.side] == 2 && reread[286] == 0 && reread[287] == 0)
assert(reread.valid && reread.chords == [Metric.chord(8,8)])
let pair = reread + reread
assert(pair.clicks == 12 && pair.total == 2 && pair[Metric.chord(8,8)] == 2)
var scroll = ScrollCounter()
assert(scroll.process(time:1, phase:1, momentum:0))
assert(!scroll.process(time:1.1, phase:2, momentum:0))
assert(!scroll.process(time:2, phase:0, momentum:2))
assert(scroll.process(time:3, phase:0, momentum:0))
assert(!scroll.process(time:3.05, phase:0, momentum:0))
let v2Root = try Drive.prepareFolder(in:dir)
let office = TestMac(v2Root,"M1"), house = TestMac(v2Root,"M4")
var historical = reread
historical.extra?[286] = 5000
historical.extra?[287] = 200
_ = try office.exchange([day:historical])
let imported = try house.exchange([:])
assert(imported[day]?.clicks == 6)
v2.click(0,1,day,10)
let mouseOnly = try v2.read(day,day)
_ = try office.exchange([day:mouseOnly])
let updatedPeer = try house.exchange([:])
assert(updatedPeer[day]?.clicks == 7 && updatedPeer[day]?.total == 1)
_ = try office.exchange([day:reread])
assert(office.warning != nil)
assert(updatedPeer[day]?[286] == 5000 && updatedPeer[day]?[287] == 200)
// Upgrade the old cache without touching iCloud. The local writer and path must match.
let migrationPath = dir.appendingPathComponent("upgrade.sqlite").path
let upgrade = try Stats(migrationPath)
let peerRow = try JSONSerialization.jsonObject(with:latest)
let legacyCache:[String:Any] = ["root":root.path,"owner":id.uuidString,"records":[String(day):peerRow]]
try JSONSerialization.data(withJSONObject:legacyCache).write(to:cache)
try Drive(root,"M1").migrate(cache,into:upgrade)
let untrusted = try upgrade.days(peer:"M4")
assert(untrusted.isEmpty)
let originalDrive = Drive(root,"M1",id)
try originalDrive.migrate(cache,into:upgrade)
try originalDrive.migrate(cache,into:upgrade)
let migrated = try Stats(migrationPath).personal(day,day)
assert(migrated.total == 9)
upgrade.hit(7,day,11)
let withPending = try upgrade.personal(day,day)
assert(withPending.total == 10 && withPending.hours[11] == 1)
let onlyLocal = try upgrade.personal(day,day,localOnly:true)
assert(onlyLocal.total == 1)
let oldID = try upgrade.peerWriter("M4")!
do {
    try upgrade.importDays([day:home],peer:"M4",writer:UUID())
    fatalError("accepted new peer identity")
} catch Drive.Problem.conflict {}
do {
    try upgrade.importDays([day:Counts(),day+1:home],peer:"M4",writer:oldID)
    fatalError("accepted regression")
} catch Drive.Problem.conflict {}
let afterRollback = try upgrade.days(peer:"M4")
assert(afterRollback == [day])

let loop = dir.appendingPathComponent("roundtrip")
try FileManager.default.createDirectory(at:loop,withIntermediateDirectories:false)
let left = Drive(loop,String(repeating:"a",count:64)), right = Drive(loop,String(repeating:"b",count:64))
let officePath = dir.appendingPathComponent("left.sqlite").path
let a = try Stats(officePath), b = try Stats(dir.appendingPathComponent("right.sqlite").path)
for _ in 0..<1000 { a.hit(1,day,10) }
for _ in 0..<500 { b.hit(2,day,20) }
b.hit(3,day+1,1)
b.click(0,1,day,20)
b.increment(Metric.chord(2,8),day)
try a.flush()
try b.flush()
for _ in 0..<10 {
    try left.synchronize(a)
    try right.synchronize(b)
    try left.synchronize(a)
    let first = try a.personal(day,day)
    let second = try b.personal(day,day)
    assert(first == second && first.total == 1500 && first.clicks == 1 && first[Metric.chord(2,8)] == 1)
    assert(left.warning == nil && right.warning == nil)
}
assert(!FileManager.default.fileExists(atPath:loop.appendingPathComponent(left.directory+"/2026-12-22.json").path))
for _ in 0..<200 { a.hit(1,day,10) }
try a.flush()
try left.synchronize(a)
try right.synchronize(b)
let offline = try Stats(officePath,readOnly:true)
let combined = try offline.personal(day,day)
let fromHome = try b.personal(day,day)
let allTime = try offline.personal(0,day+1)
let exports = try offline.personal(day,day,localOnly:true)
let homeOnly = try b.personal(day,day,localOnly:true)
assert(homeOnly.total == 500 && homeOnly.keys[1] == 0 && exports.clicks == 0 && exports.chords.isEmpty)
assert(combined == fromHome && combined.total == 1700 && allTime.total == 1701 && exports.total == 1200)
let emptyHistory = try Stats(":memory:")
let legacyWriter = UUID()
var retiredOnly = Counts()
retiredOnly.extra = [286:123]
try emptyHistory.importDays([day:retiredOnly],peer:"M4",writer:legacyWriter)
let retiredVisible = try emptyHistory.hasOtherHistory()
assert(!retiredVisible)
try emptyHistory.importDays([day+1:reread],peer:"M4",writer:legacyWriter)
let hasOtherDay = try emptyHistory.hasOtherHistory()
assert(hasOtherDay)
print("PASS: 1000 + 500 = 1500 after 10 rounds; after +200 = 1700; offline, migration, rollback, device filters OK")
// Two different Macs of the same model and a third Mac with a different chip.
let multi = dir.appendingPathComponent("multi")
try FileManager.default.createDirectory(at:multi,withIntermediateDirectories:false)
let hardware = ["a","b","c"].map { String(repeating:$0,count:64) }
let machines = try hardware.map { _ in try Stats(":memory:") }
let ids = try machines.indices.map { try machines[$0].bind(hardware[$0]) }
let drives = machines.indices.map { Drive(multi,hardware[$0],ids[$0]) }
let now = Date()
let current = stamp(now).day
for i in machines.indices {
    let db = machines[i]
    for _ in 0...i { db.hit(i,current,10) }
    db.hit(i,20250101,9)
    db.click(i,1,current,10)
    try db.flush()
    try drives[i].synchronize(db,full:false,now:now)
}
for _ in 0..<3 {
    for i in machines.indices {
        try drives[i].synchronize(machines[i],full:false,now:now)
        let sum = try machines[i].personal(0,current)
        let mine = try machines[i].personal(0,current,localOnly:true)
        assert(sum.total == 9 && sum.clicks == 3 && mine.total == i+2 && mine.clicks == 1)
        assert(drives[i].warning == nil)
    }
}
assert(drives[0].filesRead == 3)
try drives[0].synchronize(machines[0],now:now)
assert(drives[0].filesRead == 6)
let fresh = try Stats(":memory:")
let replacement = try fresh.bind(hardware[0],legacy:ids[0])
assert(replacement != ids[0])
fresh.hit(4,current,10)
try fresh.flush()
let renewed = Drive(multi,hardware[0],replacement)
try renewed.synchronize(fresh)
let mineAgain = try fresh.personal(0,current,localOnly:true)
assert(mineAgain.total == 3)
for i in 1...2 {
    try drives[i].synchronize(machines[i],full:false,now:now)
    let sum = try machines[i].personal(0,current)
    assert(sum.total == 10)
}
// Moving an existing database to different hardware must not republish the source.
let newMac = String(repeating:"e",count:64)
let movedID = try fresh.bind(newMac)
let sameID = try fresh.bind(newMac)
assert(movedID != replacement && movedID == sameID)
let moved = Drive(multi,newMac,movedID)
try moved.synchronize(fresh)
let movedLocal = try fresh.personal(0,current,localOnly:true)
let movedAll = try fresh.personal(0,current)
assert(movedLocal.total == 0 && movedAll.total == 10)
fresh.hit(1,current,1)
try fresh.flush()
try moved.synchronize(fresh)
try drives[2].synchronize(machines[2])
let afterMove = try machines[2].personal(0,current)
assert(afterMove.total == 11)
// New and old paths for the same writer count once, even if the old copy is stale.
let mixed = dir.appendingPathComponent("mixed")
try FileManager.default.createDirectory(at:mixed,withIntermediateDirectories:false)
let prior = TestMac(mixed,"M1",id)
_ = try prior.exchange([day:home])
let reader = try Stats(":memory:")
let monitor = Drive(mixed,hardware[2],try reader.bind(hardware[2]))
try monitor.synchronize(reader)
let migratedDB = try Stats(":memory:")
for _ in 0..<10 { migratedDB.hit(12,day,20) }
try migratedDB.flush()
let retained = try migratedDB.bind(hardware[0],legacy:id)
assert(retained == id)
try Drive(mixed,hardware[0],retained).synchronize(migratedDB)
try monitor.synchronize(reader)
try monitor.synchronize(reader)
let once = try reader.personal(day,day)
assert(once.total == 10 && monitor.warning == nil)
let reinstalled = try Stats(":memory:")
try Drive(mixed,hardware[0],try reinstalled.bind(hardware[0])).synchronize(reinstalled)
let ownHistory = try reinstalled.personal(day,day,localOnly:true)
let otherHistory = try reinstalled.hasOtherHistory()
assert(!otherHistory && ownHistory.total == 10)
print("PASS: three Macs, incremental 3 vs full 6, reinstall, database transfer, old/new paths")
// The rolling backup is a snapshot, and cannot change under later writes.
try Stats(officePath,readOnly:true).backupIfNeeded()
let snapshotPath = URL(fileURLWithPath:officePath).deletingLastPathComponent().appendingPathComponent("counts-backup.sqlite").path
a.hit(1,day,10)
try a.flush()
try Stats(officePath,readOnly:true).backupIfNeeded()
let savedTotal = try Stats(snapshotPath,readOnly:true).personal(day,day)
assert(savedTotal.total == 1700)
print("PASS: daily SQLite backup")

// A second monitor must not count the same events. Reopening after exit must work.
do {
    let lease = try Stats.acquireMonitorLock(in:dir)
    do { _ = try Stats.acquireMonitorLock(in:dir); fatalError("accepted second monitor") }
    catch Stats.Failure.alreadyRunning {}
    try lease.close()
    try Stats.acquireMonitorLock(in:dir).close()
}
let privateRoot = dir.appendingPathComponent("Private")
try FileManager.default.createDirectory(at:privateRoot,withIntermediateDirectories:false)
let approved = try Drive.prepareFolder(in:privateRoot)
assert(Drive.restoredFolder(approved.path,in:privateRoot)?.path == approved.path)
assert(Drive.restoredFolder(privateRoot.appendingPathComponent("Other").path,in:privateRoot) == nil)
assert(Drive.restoredFolder(target.path,in:cloud) == nil)
let largeCache = dir.appendingPathComponent("large-cache.json")
try Data().write(to:largeCache)
let oversized = try FileHandle(forWritingTo:largeCache)
try oversized.truncate(atOffset:64*1024*1024+1)
try oversized.close()
do {
    try originalDrive.migrate(largeCache,into:Stats(":memory:"))
    fatalError("accepted oversized cache")
} catch Drive.Problem.invalid {}
print("PASS: single monitor, restricted restore path, bounded cache")

// A legacy database without preferences cannot safely claim a cloud writer.
let uncertain = try Stats(":memory:")
for _ in 0..<10 { uncertain.hit(12,day,20) }
try uncertain.flush()
let uncertainDrive = Drive(mixed,hardware[0],try uncertain.bind(hardware[0]))
try uncertainDrive.synchronize(uncertain)
let uncertainTotal = try uncertain.personal(day,day)
assert(uncertainTotal.total == 10 && uncertainDrive.warning != nil)
assert(!FileManager.default.fileExists(atPath:mixed.appendingPathComponent(uncertainDrive.directory).path))

let recoveredLegacy = try uncertain.bind(hardware[0],legacy:id)
assert(recoveredLegacy == id)
let reattached = Drive(mixed,hardware[0],recoveredLegacy)
try reattached.synchronize(uncertain)
let repairedTotal = try uncertain.personal(day,day)
assert(repairedTotal.total == 10 && reattached.warning == nil)
let recoveryDir = dir.appendingPathComponent("restore")
try FileManager.default.createDirectory(at:recoveryDir,withIntermediateDirectories:false)
let recoveryCloud = try Drive.prepareFolder(in:recoveryDir)
let primary = try Stats(recoveryDir.appendingPathComponent("counts.sqlite").path)
let primaryDrive = Drive(recoveryCloud,hardware[0],try primary.bind(hardware[0]))
for _ in 0..<10 { primary.hit(1,day,9) }
try primary.flush()
try primary.backupIfNeeded()
for _ in 0..<3 { primary.hit(1,day+1,9) }
try primary.flush()
try primaryDrive.synchronize(primary)
let recoveryDB = try Stats(recoveryDir.appendingPathComponent("counts-backup.sqlite").path)
let recovery = Drive(recoveryCloud,hardware[0],try recoveryDB.bind(hardware[0]))
assert(primaryDrive.directory != recovery.directory)
for _ in 0..<4 { recoveryDB.hit(1,day+1,9) }
try recoveryDB.flush()
for _ in 0..<2 { try recovery.synchronize(recoveryDB) }
let allRestored = try recoveryDB.personal(day,day+1,localOnly:true)
assert(allRestored.total == 17 && recovery.warning == nil)
let separate = try Stats(":memory:")
let watcher = try separate.bind(hardware[1])
let observing = Drive(recoveryCloud,hardware[1],watcher)
try observing.synchronize(separate)
let across = try separate.personal(day,day+1)
assert(across.total == 17)
let src = recoveryCloud.appendingPathComponent(primaryDrive.directory)
let away = recoveryDir.appendingPathComponent("offline")
try FileManager.default.moveItem(at:src,to:away)
for _ in 0..<2 {
    let restartedDrive = Drive(recoveryCloud,hardware[1],watcher)
    try restartedDrive.synchronize(separate)
    guard case .missing = restartedDrive.warning else { fatalError("missing source forgotten") }
}
try FileManager.default.moveItem(at:away,to:src)
try observing.synchronize(separate)
assert(observing.warning == nil)
print("PASS: ambiguous upgrade, recovery before first sync, persistent missing sources")
// Neither an account switch nor an unavailable token may enter a different cloud root.
var simulatedToken:NSObject? = "first" as NSString
let accountDB = try Stats(":memory:")
let accountID = try accountDB.bind(hardware[0])
let accountRoot = try Drive.prepareFolder(in:privateRoot)
let firstAccount = try CloudAccount { simulatedToken }
do {
    try accountDB.checkAccount(firstAccount,authorize:false)
    fatalError("resumed unbound account")
} catch Drive.Problem.account {}
try accountDB.checkAccount(firstAccount,authorize:true)
try accountDB.checkAccount(CloudAccount { "first" as NSString },authorize:false)
let boundDrive = Drive(accountRoot,hardware[0],accountID,account:firstAccount)
simulatedToken = "second" as NSString
do {
    try accountDB.checkAccount(CloudAccount { simulatedToken },authorize:true)
    fatalError("switched account")
} catch Drive.Problem.account {}
for token:NSObject? in ["second" as NSString,nil] {
    simulatedToken = token
    do { try boundDrive.synchronize(accountDB); fatalError("unexpected account") }
    catch Drive.Problem.account {}
}
assert(!FileManager.default.fileExists(atPath:accountRoot.appendingPathComponent(boundDrive.directory).path))
simulatedToken = "first" as NSString
try boundDrive.synchronize(accountDB)
print("PASS: unbound, changed, missing and restored cloud identity")
