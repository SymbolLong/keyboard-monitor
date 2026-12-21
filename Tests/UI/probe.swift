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
func verifyCorners() {
    let legacy = Data(#"{"keys":true,"clicks":false,"all":true,"size":1,"delay":1,"hotkey":2,"excluded":["test"],"position":[1,2]}"#.utf8)
    let prior = try! JSONDecoder().decode(Presentation.self,from:legacy)
    precondition(prior.clickStyle == .ripple && prior.placement == .bottomRight && prior.keys && prior.all && prior.excluded == ["test"])
    for i in 0...3 {
        changePresentation(UInt8(22+i))
        let preview = textPanel!
        let area = NSScreen.main!.visibleFrame
        let f = preview.frame
        precondition(preview.ignoresMouseEvents && preview.isVisible && preview.visibleLabel == "按键展示")
        precondition(abs((i%2 == 0 ? f.minX-area.minX : area.maxX-f.maxX)-22)<1)
        precondition(abs((i<2 ? area.maxY-f.maxY : f.minY-area.minY)-16)<1)
        let saved = try! JSONDecoder().decode(Presentation.self,from:testDefaults.data(forKey:"presentation")!)
        precondition(saved.placement.rawValue == i)
    }
    textPanel?.hide()
}
func probe() {
    precondition(item.menu == nil && item.button?.action == #selector(statusClick(_:)))
    let context = exitMenu()
    precondition(context.items.map { $0.title } == ["退出"] && context.items[0].action == #selector(quit))
    if let mode = ProcessInfo.processInfo.environment["KM_MENU_CHECK"] {
        DispatchQueue.main.asyncAfter(deadline:.now()+5) { fatalError("menu test timed out") }
        if mode == "context" {
            print("Testing context menu quit")
            context.performActionForItem(at:0)
            return
        }
        item.button!.performClick(nil)
        DispatchQueue.main.asyncAfter(deadline:.now()+0.8) { [self] in
            let first = child!
            precondition(first.isRunning)
            toggleDashboard()
            DispatchQueue.main.asyncAfter(deadline:.now()+0.6) { [self] in
                precondition(child == nil && writer == nil && !first.isRunning)
                let t = stamp()
                record(55,t.day,t.hour)
                precondition((try! store!.read(t.day,t.day)).total == 1)
                print("PASS: open, close, still counting. Testing settings quit")
                setenv("KM_MENU_CHECK","quit",1)
                toggleDashboard()
            }
        }
        return
    }
    for enabled in [false,true,false] {
        renderIcon(enabled)
        let icon = item.button!.image!
        precondition(icon.isTemplate == enabled)
        let old = NSImage(systemSymbolName:"keyboard",accessibilityDescription:nil)!
        precondition(icon.size.width > old.size.width && icon.size.height > old.size.height)
        precondition(icon.size.height <= NSStatusBar.system.thickness)
        print("icon",icon.size,"button",item.button!.bounds.size)
        let bitmap = NSBitmapImageRep(data:icon.tiffRepresentation!)!
        var opaque = 0
        for x in 0..<bitmap.pixelsWide { for y in 0..<bitmap.pixelsHigh {
            guard let c = bitmap.colorAt(x:x,y:y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.6 else { continue }
            opaque += 1
            precondition(!enabled ? c.redComponent - c.blueComponent > 0.5 && c.redComponent > c.greenComponent : c.saturationComponent < 0.03)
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
    let peer = String(repeating:"d",count:64)
    let localID = try! store!.bind(Machine.hardware!)
    seriesID = localID
    let mine = Machine.hardware! + "_" + localID.uuidString
    let peerDB = try! Stats(":memory:")
    for _ in 0..<7 { peerDB.hit(20,t.day,9) }
    try! peerDB.flush()
    let cloud = tmp.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
    try! FileManager.default.createDirectory(at:cloud,withIntermediateDirectories:true)
    let target = cloud.appendingPathComponent("KeyboardMonitor")
    let otherID = try! peerDB.bind(peer)
    let otherMac = Drive(target,peer,otherID)
    precondition(!FileManager.default.fileExists(atPath:target.path))
    for k in [49,14,0,55,1,51,36,34,31,17,54,60] {
        for i in 0..<(36000/(k+15)) { store?.hit(k,t.day,(i%15)+8) }
    }
    let key = CGEvent(keyboardEventSource:nil,virtualKey:0,keyDown:true)!
    key.flags = [.maskCommand,.maskShift]
    handleInput(.keyDown,key)
    key.setIntegerValueField(.keyboardEventAutorepeat,value:1)
    handleInput(.keyDown,key)
    precondition(KeyLabels.combo(Metric.chord(0,9)) == "⇧⌘A")
    let click = CGEvent(mouseEventSource:nil,mouseType:.leftMouseDown,mouseCursorPosition:.zero,mouseButton:.left)!
    for i:Int64 in [1,2] {
        click.setIntegerValueField(.mouseEventClickState,value:i)
        handleInput(.leftMouseDown,click)
    }
    let wheel = CGEvent(scrollWheelEvent2Source:nil,units:.line,wheelCount:1,wheel1:1,wheel2:0,wheel3:0)!
    handleInput(.scrollWheel,wheel)
    let stats = try! store!.read(t.day,t.day)
    precondition(stats[Metric.scroll] == 1)
    precondition(stats.clicks == 2 && stats[Metric.double] == 1)
    precondition(stats[Metric.chord(0,9)] == 1 && textPanel == nil && ringPanel == nil)
    var privacy = Presentation()
    privacy.excluded = ["excluded"]
    precondition(!privacy.allows("excluded",secure:false) && !privacy.allows("other",secure:true))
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
    verifyCorners()
    precondition(!presentation.keys && textPanel == nil)
    toggleDashboard()
    DispatchQueue.main.asyncAfter(deadline:.now()+2.5) { [self] in
        precondition(presentation.keys && presentation.clicks && presentation.size == 2)
        precondition(presentation.corner == .topLeft)
        let overlay = textPanel!
        overlay.hide()
        textPanel = overlay
        overlay.show("w",presentation,typing:true,now:1)
        overlay.show("o",presentation,typing:true,now:1.2)
        precondition(overlay.visibleLabel == "wo")
        let screen = NSScreen.main!.visibleFrame
        precondition(abs(overlay.frame.minX-screen.minX-22)<1 && abs(overlay.frame.maxY-screen.maxY+16)<1)
        overlay.show("o",presentation,typing:true,now:1.4)
        precondition(overlay.visibleLabel == "woo")
        overlay.show("w",presentation,typing:true,now:2.1)
        precondition(overlay.visibleLabel == "w")
        overlay.show("w",presentation,typing:true,now:2.2)
        precondition(overlay.visibleLabel == "w ×2")
        overlay.show("w",presentation,typing:true,now:2.3)
        precondition(overlay.visibleLabel == "w ×3")
        overlay.show("o",presentation,typing:true,now:2.4)
        precondition(overlay.visibleLabel == "wwwo")
        overlay.show("o",presentation,typing:true,now:3)
        precondition(overlay.visibleLabel == "o")
        var typed = ""
        for (i,key) in "wozaishuruzhongwen".enumerated() {
            typed.append(key)
            overlay.show(String(key),presentation,typing:true,now:4+Double(i)*0.05)
            precondition(overlay.visibleLabel == String(typed.suffix(8)))
        }
        precondition(overlay.visibleLabel == "zhongwen")
        overlay.show("a",presentation,typing:true,now:5.2)
        precondition(overlay.visibleLabel == "a")
        overlay.show("b",presentation,typing:true,now:5.49)
        precondition(overlay.visibleLabel == "ab")
        overlay.show("c",presentation,typing:true,now:5.49+0.3)
        precondition(overlay.visibleLabel == "c")
        for separator in ["␣","↩"] {
            overlay.show(separator,presentation)
            overlay.show("x",presentation,typing:true,now:5.8)
            precondition(overlay.visibleLabel == "x")
        }
        for i in 1...12 {
            overlay.show("a",presentation,typing:true,now:6.5+Double(i)*0.05)
        }
        precondition(overlay.visibleLabel == "a ×12")
        overlay.show("b",presentation,typing:true,now:7.2)
        precondition(overlay.visibleLabel == "aaaaaaab")
        overlay.show("⌫",presentation)
        overlay.show("⌫",presentation)
        precondition(overlay.visibleLabel == "⌫ ×2")
        overlay.show("⇧⌘A",presentation)
        overlay.show("⇧⌘A",presentation)
        precondition(overlay.visibleLabel == "⇧⌘A ×2")
        let ring = Overlay(ring:true)
        ringPanel = ring
        precondition(presentation.clickStyle == .burst && (try! JSONDecoder().decode(Presentation.self,from:testDefaults.data(forKey:"presentation")!)).clickStyle == .burst)
        let canvas = CGContext(data:nil,width:480,height:240,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        for style in ClickEffect.allCases {
            ring.pulse(at:CGPoint(x:128,y:128),style:style)
            precondition(ring.frame.midX == 128 && ring.frame.midY == 128)
            precondition(ring.contentView?.layer?.sublayers?.count == 1)
            let indicator = ring.contentView!.layer!.sublayers!.first!
            for row in 0...1 {
                canvas.saveGState()
                canvas.translateBy(x:CGFloat(120*style.rawValue),y:CGFloat(120*row))
                canvas.setFillColor(row == 0 ? NSColor.white.cgColor : NSColor.darkGray.cgColor)
                canvas.fill(CGRect(x:0,y:0,width:120,height:120))
                indicator.render(in:canvas)
                canvas.restoreGState()
            }
        }
        let effectsRep = NSBitmapImageRep(cgImage:canvas.makeImage()!)
        try! effectsRep.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:"build/effects.png"))
        precondition(overlay.ignoresMouseEvents && ring.ignoresMouseEvents && overlay.isVisible && ring.isVisible)
        let caption = overlay.contentView!
        precondition(caption.bounds.width > 200)
        let rep = caption.bitmapImageRepForCachingDisplay(in:caption.bounds)!
        caption.cacheDisplay(in:caption.bounds,to:rep)
        try! rep.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:"build/caption.png"))
        measure("overlay")
        precondition(writer != nil && syncQueue != nil)
        precondition(hourly?.timeInterval == 3600 && hourly?.isValid == true)
        precondition(FileManager.default.fileExists(atPath:target.appendingPathComponent(mine).path))
        try! otherMac.synchronize(peerDB)
        store?.hit(55,t.day,t.hour)
        hourly?.fire()
    }
    DispatchQueue.main.asyncAfter(deadline:.now()+3.7) { [self] in
        precondition(textPanel?.isVisible == true && ringPanel?.isVisible == false)
        try! otherMac.synchronize(peerDB)
        let afterClick = try! peerDB.read(t.day,t.day,peer:localID.uuidString)
        let local = try! store!.read(t.day,t.day)
        precondition(afterClick.total == local.total)
        store?.hit(1,t.day,10)
        hourly?.fire()
    }
    DispatchQueue.main.asyncAfter(deadline:.now()+4.4) { [self] in
        let oldQueue = syncQueue!
        oldQueue.isSuspended = true
        synchronize()
        precondition(syncing)
        configureDrive()
        oldQueue.isSuspended = false
    }
    DispatchQueue.main.asyncAfter(deadline:.now()+6.5) { [self] in
        precondition(child == nil && range == 1)
        precondition(writer == nil && displayTimer == nil)
        try! otherMac.synchronize(peerDB)
        let other = try! peerDB.read(t.day,t.day,peer:localID.uuidString)
        let actual = try! store!.read(t.day,t.day)
        precondition(other.total == actual.total)
        precondition((try! store!.read(t.day,t.day,peer:otherID.uuidString)).total == 7)
        precondition(FileManager.default.fileExists(atPath:target.appendingPathComponent(mine).path))
        precondition(syncQueue == nil && !syncing && hasPeer)
        precondition((try! store!.personal(t.day,t.day)).total == actual.total+7)
        precondition(hourly == nil && drive == nil && testDefaults.string(forKey:folderKey) == nil)
        precondition(FileManager.default.fileExists(atPath:target.path))
        // Verify a system account change cancels even a queued (not yet started) upload.
        var token:NSObject? = "test" as NSString
        let testAccount = try! CloudAccount { token }
        drive = localDrive(target,account:testAccount)
        testDefaults.set(target.path,forKey:folderKey)
        let waiting = serialQueue("test.account")
        waiting.isSuspended = true
        syncQueue = waiting
        scheduleDrive()
        precondition(syncing && hourly?.isValid == true)
        token = nil
        NotificationCenter.default.post(name:.NSUbiquityIdentityDidChange,object:nil)
        DispatchQueue.main.async { [self] in
            precondition(syncQueue == nil && hourly == nil && drive == nil && !syncing)
            precondition(testDefaults.string(forKey:folderKey) == nil && syncStatus == "请确认原账户")
            waiting.isSuspended = false
            print("PASS: account change cancelled timer and queued upload")
            try! FileManager.default.removeItem(at:tmp)
            NSApp.terminate(nil)
        }
        precondition(textPanel?.isVisible == false)
        changePresentation(12)
        for style in ClickEffect.allCases {
            changePresentation(UInt8(30 + style.rawValue))
            precondition(presentation.clicks && presentation.clickStyle == style && ringPanel?.isVisible == true)
            changePresentation(29)
            let saved = try! JSONDecoder().decode(Presentation.self,from:testDefaults.data(forKey:"presentation")!)
            precondition(!saved.clicks && saved.effect == nil && textPanel == nil && ringPanel == nil)
        }
        measure("closed")
    }
}
