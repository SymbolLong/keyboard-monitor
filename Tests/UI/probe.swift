let testDefaults = UserDefaults(suiteName:"km.test."+UUID().uuidString)!
func measure(_ name:String) {
    var info = task_vm_info_data_t()
    var size = mach_msg_type_number_t(MemoryLayout.size(ofValue:info)/4)
    let status = withUnsafeMutablePointer(to:&info) {
        $0.withMemoryRebound(to:integer_t.self,capacity:Int(size)) {
            task_info(mach_task_self_,task_flavor_t(TASK_VM_INFO),$0,&size)
        }
    }
    precondition(status == KERN_SUCCESS)
    print(name, "footprint",info.phys_footprint,"RSS",info.resident_size)
}
func probe() {
    precondition(item.menu!.items.map { $0.title } == ["主界面","退出"])
    for enabled in [false,true,false] {
        renderIcon(enabled)
        let icon = item.button!.image!
        precondition(!icon.isTemplate)
        let bitmap = NSBitmapImageRep(data:icon.tiffRepresentation!)!
        var opaque = 0
        for x in 0..<bitmap.pixelsWide { for y in 0..<bitmap.pixelsHigh {
            guard let c = bitmap.colorAt(x:x,y:y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.6 else { continue }
            opaque += 1
            precondition(enabled ? c.redComponent - c.blueComponent > 0.5 && c.redComponent > c.greenComponent : c.saturationComponent < 0.03)
        }}
        precondition(opaque > 0)
    }
    precondition(item.button?.image != nil && item.button?.title == "")
    precondition(item.button?.toolTip?.contains("今日") == true)
    var requests = 0
    requestAccessOnce { requests += 1 }
    requestAccessOnce { requests += 1 }
    precondition(requests == 1)
    testDefaults.removeObject(forKey:"inputPermissionRequested")
    renderIcon(true)
    requestAccessOnce { requests += 1 }
    renderIcon(false)
    requestAccessOnce { requests += 1 }
    precondition(requests == 1)
    let t = stamp()
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try! FileManager.default.createDirectory(at:tmp,withIntermediateDirectories:false)
    store = try! Stats(tmp.appendingPathComponent("probe.sqlite").path)
    let peer = Machine.name == "M1" ? "M4" : "M1"
    var home = Counts()
    home.keys[20] = 7
    home.hours[9] = 7
    let cloud = tmp.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
    try! FileManager.default.createDirectory(at:cloud,withIntermediateDirectories:true)
    let target = cloud.appendingPathComponent("KeyboardMonitor")
    precondition(!FileManager.default.fileExists(atPath:target.path))
    for k in [49,14,0,55,1,51,36,34,31,17,54,60] {
        for i in 0..<(36000/(k+15)) { store?.hit(k,t.day,(i%15)+8) }
    }
    precondition(save())
    precondition(writer == nil && syncQueue == nil && hourly == nil)
    precondition(saveTimer == nil && displayTimer == nil && retryTimer == nil)
    record(55,t.day,t.hour)
    let pendingSave = saveTimer
    record(55,t.day,t.hour)
    precondition(saveTimer != nil && saveTimer === pendingSave && displayTimer == nil)
    saveTimer?.fire()
    precondition(saveTimer == nil && displayTimer == nil)
    measure("menu")
    show()
    DispatchQueue.main.asyncAfter(deadline:.now()+2.5) { [self] in
        precondition(writer != nil && syncQueue != nil)
        precondition(hourly?.timeInterval == 3600 && hourly?.isValid == true)
        precondition(FileManager.default.fileExists(atPath:target.appendingPathComponent(Machine.name).path))
        _ = try! Drive(target,peer).exchange([t.day:home])
        store?.hit(55,t.day,t.hour)
        hourly?.fire()
    }
    DispatchQueue.main.asyncAfter(deadline:.now()+4) { [self] in
        let afterClick = try! Drive(target,peer).exchange([:])
        let local = try! store!.read(t.day,t.day)
        precondition(afterClick[t.day]?.total == local.total)
        store?.hit(1,t.day,10)
        hourly?.fire()
    }
    DispatchQueue.main.asyncAfter(deadline:.now()+6) { [self] in
        precondition(child == nil && range == 1)
        precondition(writer == nil && displayTimer == nil)
        let other = try! Drive(target,peer).exchange([:])
        let actual = try! store!.read(t.day,t.day)
        precondition(other[t.day]?.total == actual.total)
        precondition(peerDays[t.day]?.total == 7)
        precondition(FileManager.default.fileExists(atPath:target.appendingPathComponent(Machine.name).path))
        let oldQueue = syncQueue!
        oldQueue.isSuspended = true
        synchronize()
        precondition(syncing)
        configureDrive()
        oldQueue.isSuspended = false
        precondition(syncQueue == nil && !syncing && peerDays.isEmpty)
        precondition(hourly == nil && drive == nil && testDefaults.string(forKey:folderKey) == nil)
        precondition(FileManager.default.fileExists(atPath:target.path))
        try! FileManager.default.removeItem(at:tmp)
        measure("closed")
        NSApp.terminate(nil)
    }
}
