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
            let loc = v.convert(NSPoint(x:38.2+(v.bounds.width-76.4)/24*(CGFloat(hour)+0.5),y:145),to:nil)
            let event = NSEvent.mouseEvent(with:type,location:loc,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:w.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1)!
            if type == .mouseMoved { v.mouseMoved(with:event) } else { w.sendEvent(event) }
        }
        let original = v.data
        var sample = Counts()
        precondition(hourPicker.segmentCount == 2 && hourPicker.selectedSegment == 0)
        sample.extra = [Metric.left:5,Metric.hour+9:3,Metric.hour+23:2]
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
        precondition(v.hourlyValues.max() == 75)
        hourPicker.selectedSegment = 1
        showSeries()
        precondition(v.hourlyValues.max() == 3 && v.hourDetail.contains("3 次") && v.hourDetail.contains("60.0%"))
        hourPicker.selectedSegment = 0
        showSeries()
        precondition(v.hourlyValues.max() == 75 && v.hourDetail.contains("25.0%"))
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
        if let mode = ProcessInfo.processInfo.environment["KM_MENU_CHECK"] {
            DispatchQueue.main.asyncAfter(deadline:.now()+0.2) { [self] in
                if mode == "quit" {
                    changeView(navigation[5])
                    precondition(!quitButton.isHidden)
                    quitButton.performClick(nil)
                } else {
                    panel!.orderOut(nil)
                    precondition(!panel!.isVisible)
                    toggleWindow()
                    precondition(panel!.isVisible)
                    fputs("PASS: hidden window restored\n",stderr)
                }
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.3) { [self] in
            precondition(syncBox.state == .off && devices.isHidden)
            precondition(syncBox.isHidden && loginBox.isHidden)
            let titles = ["热力图","排行榜","快捷键","鼠标","时段","设置"]
            precondition(navigation.map { $0.toolTip ?? "" } == titles)
            precondition(navigation.allSatisfy { $0.image != nil && !$0.isHidden })
            precondition(navigation.last!.frame.maxX <= ranges!.frame.minX)
            navigation[5].performClick(nil)
            precondition(!syncBox.isHidden && !loginBox.isHidden && ranges!.isHidden)
            loginBox.action = #selector(mockLogin)
            for control in [loginBox,keyboardLayout] {
                for x:CGFloat in [546,20,280,555] {
                    let before = control.state
                    clickSwitch(control,x:x)
                    precondition(control.state != before)
                }
            }
            precondition(cast.state == .off && effects.selectedSegment == 0)
            clickSwitch(cast)
            precondition((0..<effects.segmentCount).map { effects.label(forSegment:$0) } == ["无","涟漪","聚焦","星芒","准星"])
            precondition(keyboardLayout.frame.maxY < effects.frame.minY && effects.frame.maxY < cast.frame.minY)
            effects.selectedSegment = 3
            precondition(effects.sendAction(effects.action,to:effects.target))
            options[1].selectItem(at:2)
            changeOption(options[1])
            precondition(options[3].itemTitles == ["左上角","右上角","左下角","右下角"])
            precondition(options[3].indexOfSelectedItem == 3)
            options[3].selectItem(at:0)
            changeOption(options[3])
            precondition(syncNow.isHidden && driveLabel.isHidden)
            clickSwitch(syncBox)
            precondition(syncBox.state == .on)
            precondition(!exclude.isHidden && !clear.isEnabled && exclude.title == "添加应用")
            precondition(exclude.sendAction(exclude.action,to:exclude.target))
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+1.8) { [self] in
            changeView(navigation[0])
            precondition(syncEnabled && !hasPeer && devices.isHidden)
            precondition(clear.isEnabled && exclude.title.contains("已有 1 个") && exclude.toolTip == "com.apple.finder")
            changeView(navigation[5])
            precondition(clear.sendAction(clear.action,to:clear.target))
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+2.7) { [self] in
            let v = board!
            precondition(cast.state == .on && effects.selectedSegment == 3 && options[3].indexOfSelectedItem == 0 && options[1].indexOfSelectedItem == 2)
            precondition(!clear.isEnabled && exclude.title == "添加应用")
            precondition(loginBox.isEnabled && loginBox.title.hasPrefix("登录时自动启动"))
            precondition(!permissionButton.isHidden)
            precondition(syncBox.isEnabled && syncBox.state == .on && devices.isHidden)
            precondition(v.data.top.count == 13 && v.data.keys[20] == 7)
            precondition(v.mode == 5)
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
            for i in 0...5 {
            let button = navigation[i]
            precondition(button.sendAction(button.action,to:button.target))
            precondition(v.mode == i && navigation.allSatisfy { !$0.isHidden })
            if i != 5 { precondition(devices.frame == v.scopeFrame && devices.frame.minY > ranges!.frame.maxY) }
            precondition(v.bounds.width == 646)
            precondition(v.bounds.height == [358,342,342,334,284,528][i])
            if i == 2 { precondition(v.ranked == v.data.chords && v.ranked.count == 1) }
            if i == 3 { precondition(v.data.clicks == 2 && v.data[Metric.double] == 1) }
            precondition(hourPicker.isHidden == (i != 4))
            precondition(quitButton.isHidden == (i != 5))
            precondition(quitButton.tag == 10 && !quitButton.frame.intersects(permissionButton.frame))
            if i == 4 {
                // AppKit insets the two- and five-segment controls by 3 and 6 points.
                precondition(hourPicker.frame.maxX - 3 == ranges!.frame.maxX - 6)
                verifyHours(v)
            } else { precondition(v.selectedHour == nil) }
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
            precondition(syncBox.isHidden == (i != 5) && loginBox.isHidden == (i != 5))
            precondition(syncNow.isHidden == (i != 5) && devices.isHidden == (i == 5))
            for appearance in [NSAppearance.Name.aqua,.darkAqua] {
            v.window?.appearance = NSAppearance(named:appearance)
            v.display()
            let rep = v.bitmapImageRepForCachingDisplay(in:v.bounds)!
            v.cacheDisplay(in:v.bounds,to:rep)
            try! rep.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:"build/dashboard\(i)-\(appearance.rawValue).png"))
            }
            }
            changeView(navigation[4])
            precondition(v.mode == 4 && !hourPicker.isHidden && !devices.isHidden)
            changeView(navigation[5])
            precondition(!v.fullSize && !keyboardLayout.isHidden)
            precondition(loginBox.frame.maxY < syncBox.frame.minY && syncBox.frame.maxY < keyboardLayout.frame.minY)
            precondition(syncBox.frame.midY == syncNow.frame.midY && syncBox.frame.midY == driveLabel.frame.midY)
            precondition(driveLabel.frame.maxX < syncNow.frame.minX && syncNow.frame.maxX < syncBox.frame.maxX-40)
            precondition(v.hitTest(v.convert(NSPoint(x:syncNow.frame.midX,y:syncNow.frame.midY), to:v.superview)) === syncNow)
            let original = v.data
            precondition(keyboardLayout.state == .off && keyboardLayout.frame.width == loginBox.frame.width)
            clickSwitch(keyboardLayout)
            precondition(keyboardLayout.state == .on)
            precondition(v.fullSize && testDefaults.bool(forKey:"fullKeyboard"))
            changeView(navigation[0])
            precondition(v.bounds.size == NSSize(width:646,height:289) && keyboardLayout.isHidden)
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
            let left = panel!.frame.minX
            for i in 1...5 {
                changeView(navigation[i])
                precondition(v.bounds.width == 646 && panel!.frame.minX == left)
                precondition(navigation.first!.frame.minX == 22 && ranges!.frame.maxX == 630)
                if i == 1 || i == 2 {
                    let scroll = v.subviews.compactMap { $0 as? NSScrollView }.first!
                    precondition(scroll.frame.width == 602 && scroll.documentView!.frame.width == scroll.contentSize.width)
                }
                if i == 4 {
                    precondition(hourPicker.frame.maxX == 627)
                    verifyHours(v)
                }
                v.display()
                let rep = v.bitmapImageRepForCachingDisplay(in:v.bounds)!
                v.cacheDisplay(in:v.bounds,to:rep)
                try! rep.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:"build/full-layout-\(i).png"))
            }
            precondition(keyboardLayout.frame.midX == v.bounds.midX)
            clickSwitch(keyboardLayout)
            precondition(v.bounds.width == 646 && keyboardLayout.frame.midX == v.bounds.midX)
            precondition(keyboardLayout.state == .off)
            precondition(!v.fullSize && !testDefaults.bool(forKey:"fullKeyboard"))
            changeView(navigation[0])
            precondition(v.bounds.size == NSSize(width:646,height:358))
            changeView(navigation[5])
            precondition(syncNow.title == "立即同步" && syncNow.isEnabled)
            syncNow.performClick(nil)
            changeView(navigation[0])
            precondition(devices.segmentCount == 2 && devices.label(forSegment:0) == "全部" && devices.label(forSegment:1) == "本机" && devices.selectedSegment == 0)
            devices.selectedSegment = 1
            selectDevice()
            DispatchQueue.main.asyncAfter(deadline:.now()+0.4) { [self] in
            precondition(board!.data.total > 7 && board!.data.keys[20] == 0)
            changeView(navigation[3])
            precondition(devices.selectedSegment == 1 && !devices.isHidden)
            devices.selectedSegment = 0
            selectDevice()
            DispatchQueue.main.asyncAfter(deadline:.now()+0.4) { [self] in
            precondition(board!.data.total > 7 && board!.data.keys[20] == 7)
            DispatchQueue.main.asyncAfter(deadline:.now()+0.95) { [self] in
            precondition(!syncEnabled && !devices.isHidden && devices.selectedSegment == 0)
            precondition(board!.data.keys[20] == 7 && board!.data.total > 7)
            ranges?.selectedSegment = 1
            refresh()
            DispatchQueue.main.asyncAfter(deadline:.now()+0.4) { [self] in
                precondition(board?.data.total == 0)
                panel?.close()
            }
            }
            }
            }
        }
    }
