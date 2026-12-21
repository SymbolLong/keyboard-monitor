import Foundation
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
let m1 = Drive(root,"M1",id,cache), m4 = Drive(root,"M4")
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
let restarted = Drive(root,"M1",id,cache)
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
let stranger = Drive(root,"M1")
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
let cancelled = Drive(root,"M1",id,cache)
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
print("PASS")
