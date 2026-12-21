    func verifyPrivacy() {
        let workspace = NSWorkspace.shared
        guard let original = workspace.frontmostApplication, let originalID = original.bundleIdentifier,
              let ownID = Bundle.main.bundleIdentifier, originalID != ownID else {
            fatalError("Run the bundled probe from another foreground app")
        }
        func whenFrontmost(_ id:String, attempt:Int = 0, then:@escaping () -> Void) {
            guard attempt < 40 else { fatalError("Foreground switch timed out") }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.05) {
                if workspace.frontmostApplication?.bundleIdentifier == id {
                    then()
                } else {
                    whenFrontmost(id,attempt:attempt+1,then:then)
                }
            }
        }
        let panel = NSWindow(contentRect:NSRect(x:0,y:0,width:260,height:60),styleMask:[.titled],backing:.buffered,defer:false)
        panel.title = "Keyboard Monitor · 黑名单测试"
        panel.center()
        let db = try! Stats(":memory:")
        store = db
        let day = stamp().day
        let key = CGEvent(keyboardEventSource:nil,virtualKey:0,keyDown:true)!
        key.flags = []
        let click = CGEvent(mouseEventSource:nil,mouseType:.leftMouseDown,mouseCursorPosition:NSEvent.mouseLocation,mouseButton:.left)!
        func check(_ visible:Bool,_ count:Int) {
            handleInput(.keyDown,key)
            handleInput(.leftMouseDown,click)
            precondition((textPanel?.isVisible == true) == visible)
            precondition((ringPanel?.isVisible == true) == visible)
            if !visible { precondition(textPanel?.visibleLabel.isEmpty != false) }
            precondition(save())
            let totals = try! db.read(day,day)
            precondition(totals.total == count && totals.clicks == count)
        }
        presentation.keys = true
        presentation.all = true
        presentation.clicks = true
        presentation.excludeApplications([Bundle.main.bundleURL,Bundle.main.bundleURL])
        persist()
        presentation = try! JSONDecoder().decode(Presentation.self,from:testDefaults.data(forKey:"presentation")!)
        precondition(presentation.excluded == [ownID])
        workspace.notificationCenter.addObserver(self,selector:#selector(settingsClosed(_:)),name:NSWorkspace.didDeactivateApplicationNotification,object:nil)
        check(true,1)
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps:true)
        whenFrontmost(ownID) { [self] in
            precondition(textPanel?.isVisible != true && ringPanel?.isVisible != true)
            check(false,2)
            key.flags = .maskCommand
            check(false,3)
            precondition((try! db.read(day,day))[Metric.chord(0,8)] == 1)
            key.flags = []
            changePresentation(28)
            precondition((try! JSONDecoder().decode(Presentation.self,from:testDefaults.data(forKey:"presentation")!)).excluded.isEmpty)
            check(true,4)
            presentation.excludeApplications([Bundle.main.bundleURL])
            check(false,5)
            panel.orderOut(nil)
            original.activate(options:[])
            whenFrontmost(originalID) {
                check(true,6)
                print("PASS: foreground change, blocked keys/chords/clicks, deduplication, persisted list, clear, resume, 6 keys + 6 clicks")
                NSApp.terminate(nil)
            }
        }
    }
