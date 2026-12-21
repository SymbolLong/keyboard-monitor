    private let testDefaults = UserDefaults(suiteName:"km.ui."+UUID().uuidString)!
    private func clickSwitch(_ button:NSButton, x:CGFloat = 546) {
        let w = button.window!
        let point = NSPoint(x:x,y:15)
        let location = button.convert(point,to:nil)
        func event(_ type:NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with:type,location:location,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:w.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1)!
        }
        let down = event(.leftMouseDown)
        let hit = w.contentView!.hitTest(w.contentView!.superview!.convert(location,from:nil))
        let old = button.state
        NSApp.postEvent(event(.leftMouseUp),atStart:true)
        w.sendEvent(down)
        precondition(hit === button)
        FileHandle.standardError.write(Data("click \(button.title) x=\(x) hit=\(hit === button) changed=\(old != button.state)\n".utf8))
    }
    @objc private func mockLogin() {}
    private func verifyHours(_ v:Board) {
        let w = v.window!
        func send(_ type:NSEvent.EventType, _ hour:Int) {
            let loc = v.convert(NSPoint(x:50+23.6*CGFloat(hour),y:145),to:nil)
            let event = NSEvent.mouseEvent(with:type,location:loc,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:w.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1)!
            if type == .mouseMoved { v.mouseMoved(with:event) } else { w.sendEvent(event) }
        }
        let original = v.data
        var sample = Counts()
        sample.hours[9] = 25
        sample.hours[23] = 75
        v.data = sample
        for i in 0..<24 {
            send(.mouseMoved,i)
            precondition(v.selectedHour == i)
        }
        precondition(v.hourDetail.contains("23:00–24:00") && v.hourDetail.contains("75.0%"))
        send(.mouseMoved,9)
        precondition(v.hourDetail.contains("25.0%"))
        sample.hours[9] = 75
        v.data = sample
        precondition(v.hourDetail.contains("50.0%"))
        send(.leftMouseDown,9)
        send(.mouseMoved,13)
        precondition(v.selectedHour == 13 && v.hourDetail.contains("0.0%"))
        send(.mouseMoved,24)
        precondition(v.selectedHour == nil)
        v.data = Counts()
        send(.mouseMoved,0)
        precondition(v.hourDetail.contains("0.0%"))
        v.data = original
        send(.mouseMoved,9)
    }
    func verifyWindow() {
        DispatchQueue.main.asyncAfter(deadline:.now()+0.3) { [self] in
            precondition(syncBox.state == .off && devices.isHidden)
            precondition(syncBox.isHidden && loginBox.isHidden)
            let menu = board!.subviews.compactMap { $0 as? NSPopUpButton }.first!
            menu.selectItem(at:3)
            changeView(menu)
            precondition(!syncBox.isHidden && !loginBox.isHidden && ranges!.isHidden)
            loginBox.action = #selector(mockLogin)
            for control in [loginBox,keyboardLayout] {
                for x:CGFloat in [546,20,280,555] {
                    let before = control.state
                    clickSwitch(control,x:x)
                    precondition(control.state != before)
                }
            }
            clickSwitch(syncBox)
            precondition(syncBox.state == .on)
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+2.7) { [self] in
            let v = board!
            precondition(loginBox.isEnabled && loginBox.title.hasPrefix("登录时自动启动"))
            precondition(!permissionButton.isHidden)
            precondition(syncBox.isEnabled && syncBox.state == .on && devices.isHidden)
            precondition(v.data.top.count == 13 && v.data.keys[20] == 7)
            let menu = v.subviews.compactMap { $0 as? NSPopUpButton }.first!
            precondition(menu.itemTitles == ["热力图","排行榜","时段","设置"])
            precondition(v.mode == 3)
            for step in 0...100 {
                let style = v.heat(CGFloat(step)/100)
                let c = style.fill.usingColorSpace(.sRGB)!
                if step == 0 { precondition(c.greenComponent > 0.9 && c.blueComponent < 0.75) }
                if step == 100 { precondition(c.redComponent > 0.5 && c.greenComponent < 0.15) }
                let light = zip([c.redComponent,c.greenComponent,c.blueComponent],[0.2126,0.7152,0.0722]).reduce(0.0) {
                    $0 + Double($1.1) * pow((Double($1.0)+0.055)/1.055,2.4)
                }
                precondition((style.text == .black ? (light+0.05)/0.05 : 1.05/(light+0.05)) >= 4.5)
            }
            for i in [0,1,2,3] {
            menu.selectItem(at:i)
            changeView(menu)
            precondition(v.bounds.height == [358,342,252,322][i])
            if i == 2 { verifyHours(v) } else { precondition(v.selectedHour == nil) }
            if i == 1 {
                let scroll = v.subviews.compactMap { $0 as? NSScrollView }.first!
                let list = scroll.documentView!
                let live = v.data
                precondition(v.ranked == live.top && v.ranked.count == 13)
                precondition(scroll.contentSize.height == 200 && list.bounds.height == 520)
                list.scrollToVisible(NSRect(x:0,y:480,width:1,height:40))
                precondition(v.scrollPosition == 320)
                list.scrollToVisible(NSRect(x:0,y:0,width:1,height:40))
                precondition(v.scrollPosition == 0)
                list.scroll(NSPoint(x:0,y:175))
                var updated = live
                updated.keys[200] = 1
                updated.hours[1] += 1
                v.data = updated
                precondition(v.ranked.count == 14 && v.scrollPosition == 175)
                v.data = live
                precondition(v.scrollPosition == 175)
                selectRange()
                precondition(v.scrollPosition == 0)
                v.data = Counts()
                precondition(v.ranked.isEmpty && list.bounds.height == 200)
                v.data = live
            }
            precondition(syncBox.isHidden == (i != 3) && loginBox.isHidden == (i != 3))
            precondition(syncNow.isHidden == (i != 3) && devices.isHidden == (i == 3))
            for appearance in [NSAppearance.Name.aqua,.darkAqua] {
            v.window?.appearance = NSAppearance(named:appearance)
            v.display()
            let rep = v.bitmapImageRepForCachingDisplay(in:v.bounds)!
            v.cacheDisplay(in:v.bounds,to:rep)
            try! rep.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:"build/dashboard\(i)-\(appearance.rawValue).png"))
            }
            }
            precondition(!v.fullSize && !keyboardLayout.isHidden)
            precondition(loginBox.frame.minY < keyboardLayout.frame.minY && keyboardLayout.frame.minY < syncBox.frame.minY)
            precondition(syncBox.frame.maxY < syncNow.frame.minY)
            let original = v.data
            precondition(keyboardLayout.state == .off && keyboardLayout.frame.width == loginBox.frame.width)
            clickSwitch(keyboardLayout)
            precondition(keyboardLayout.state == .on)
            precondition(v.fullSize && testDefaults.bool(forKey:"fullKeyboard"))
            menu.selectItem(at:0)
            changeView(menu)
            precondition(v.bounds.width == 936 && keyboardLayout.isHidden)
            precondition(v.data.keys == original.keys && v.data.hours == original.hours)
            var demo = original
            for k in [18,83,76,115,117,69,126] {
                demo.keys[k] = k * 10
                demo.hours[9] += k * 10
            }
            v.data = demo
            precondition(v.data.keys[18] != v.data.keys[83] && v.keyName(83) == "小键盘 1")
            v.display()
            let layoutRep = v.bitmapImageRepForCachingDisplay(in:v.bounds)!
            v.cacheDisplay(in:v.bounds,to:layoutRep)
            try! layoutRep.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:"build/full.png"))
            v.data = original
            menu.selectItem(at:3)
            changeView(menu)
            precondition(v.bounds.width == 646)
            clickSwitch(keyboardLayout)
            precondition(keyboardLayout.state == .off)
            precondition(!v.fullSize && !testDefaults.bool(forKey:"fullKeyboard"))
            precondition(syncNow.title == "立即上传" && syncNow.isEnabled)
            syncNow.performClick(nil)
            menu.selectItem(at:0)
            changeView(menu)
            devices.selectItem(at:Machine.name == "M1" ? 2 : 1)
            selectDevice()
            DispatchQueue.main.asyncAfter(deadline:.now()+0.4) { [self] in
            precondition(board?.data.total == 7)
            devices.selectItem(at:Machine.name == "M1" ? 1 : 2)
            selectDevice()
            DispatchQueue.main.asyncAfter(deadline:.now()+0.4) { [self] in
            precondition(board!.data.total > 7 && board!.data.keys[20] == 0)
            ranges?.selectedSegment = 1
            refresh()
            DispatchQueue.main.asyncAfter(deadline:.now()+1) { [self] in
                precondition(board?.data.total == 0)
                panel?.close()
            }
            }
            }
        }
    }
