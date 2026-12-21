import AppKit
import Carbon.HIToolbox
import UniformTypeIdentifiers
import ServiceManagement

final class Monitor: NSObject, NSApplicationDelegate {
    private var monitorLock:FileHandle?
    private var store: Stats?
    private var item: NSStatusItem!
    private var child: Process?
    private var range = 0
    private var writer: OperationQueue?
    private var tap: CFMachPort?
    private var saveTimer: Timer?
    private var displayTimer: Timer?
    private var retryTimer: Timer?
    private var monitoring = false
    private var issue = ""
    private var today = 0
    private var total = 0
    private let modifiers: [Int:UInt64] = [59:1,56:2,60:4,55:8,54:16,58:32,61:64,62:8192,63:0x800000]

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength:NSStatusItem.variableLength)
        renderIcon(CGPreflightListenEventAccess())
        item.button?.imagePosition = .imageOnly
        item.button?.addTrackingArea(NSTrackingArea(rect:.zero,options:[.mouseEnteredAndExited,.activeAlways,.inVisibleRect],owner:self,userInfo:nil))
        item.button?.target = self
        item.button?.action = #selector(statusClick(_:))
        item.button?.sendAction(on:[.leftMouseUp,.rightMouseUp])
        do {
            let dir = try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true).appendingPathComponent("KeyboardMonitor")
            try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            try secureDirectory(dir)
            monitorLock = try Stats.acquireMonitorLock(in:dir)
            store = try Stats(dir.appendingPathComponent("counts.sqlite").path)
        } catch Stats.Failure.alreadyRunning {
            NSApp.terminate(nil)
            return
        } catch { issue = "无法打开本地数据库" }
        restoreDrive()
        scheduleBackup()
        refresh()
        autoStart()
    }
    private func secureDirectory(_ url:URL) throws {
        let fd = open(url.path,O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Stats.Failure.storage }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd,&info) == 0, info.st_uid == geteuid(), fchmod(fd,0o700) == 0 else {
            throw Stats.Failure.storage
        }
    }
    private var syncQueue: OperationQueue?
    private func serialQueue(_ name:String) -> OperationQueue {
        let queue = OperationQueue()
        queue.name = name
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        return queue
    }
    private func stopDrive() {
        NotificationCenter.default.removeObserver(self,name:.NSUbiquityIdentityDidChange,object:nil)
        hourly?.invalidate()
        hourly = nil
        drive?.cancel()
        syncQueue?.cancelAllOperations()
        syncQueue = nil
        drive = nil
        syncing = false
        preparingFolder = false
        localOnly = false
        syncStatus = ""
    }
    private var drive: Drive?
    private var hourly: Timer?
    private func disconnectAccount() {
        UserDefaults.standard.removeObject(forKey:folderKey)
        stopDrive()
        syncStatus = "请确认原账户"
        refresh()
    }
    @objc private func accountChanged(_ note:Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let account = self.drive?.account else { return }
            do { try account.verify() } catch { self.disconnectAccount() }
        }
    }
    private func scheduleDrive() {
        guard drive != nil else { return }
        NotificationCenter.default.addObserver(self,selector:#selector(accountChanged(_:)),name:.NSUbiquityIdentityDidChange,object:nil)
        if syncQueue == nil { syncQueue = serialQueue("keyboard.drive") }
        hourly?.invalidate()
        let timer = Timer(timeInterval:3600,repeats:true) { [weak self] _ in self?.synchronize(full:false) }
        timer.fireDate = Date().addingTimeInterval(3600)
        RunLoop.main.add(timer,forMode:.common)
        hourly = timer
        synchronize()
    }
    private var preparingFolder = false
    private var syncing = false
    private var syncStatus = ""
    private var hasPeer = false
    private var localOnly = false
    private let folderKey = "selectedDriveFolder"
    private var seriesID:UUID?
    private func localDrive(_ folder:URL,account:CloudAccount) -> Drive? {
        guard let seriesID, let hardware = Machine.hardware else { return nil }
        return Drive(folder,hardware,seriesID,account:account)
    }
    private func restoreDrive() {
        guard let store else { return }
        let cloud = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        let defaults = UserDefaults.standard
        let cache = URL(fileURLWithPath:store.path).deletingLastPathComponent().appendingPathComponent("peer-cache.json")
        do {
            if let id = defaults.string(forKey:"writer." + Machine.name).flatMap(UUID.init(uuidString:)) {
                let legacy = Drive(cloud.appendingPathComponent("KeyboardMonitor"),Machine.name,id)
                try legacy.migrate(cache,into:store)
            }
        } catch { issue = "历史同步数据读取失败" }
        if let hardware = Machine.hardware {
            do {
                let legacy = defaults.string(forKey:"writer." + Machine.name).flatMap(UUID.init(uuidString:))
                seriesID = try store.bind(hardware,legacy:legacy)
            } catch { issue = "设备身份保存失败"; return }
        } else { issue = "无法识别设备，同步不可用"; return }
        guard let path = defaults.string(forKey:folderKey) else { return }
        guard let account = try? CloudAccount(), (try? store.checkAccount(account,authorize:false)) != nil else {
            disconnectAccount()
            return
        }
        guard let folder = Drive.restoredFolder(path,in:cloud) else {
            UserDefaults.standard.removeObject(forKey:folderKey)
            return
        }
        drive = localDrive(folder,account:account)
        scheduleDrive()
    }
    private func configureDrive() {
        if drive != nil {
            UserDefaults.standard.removeObject(forKey:folderKey)
            stopDrive()
            refresh()
            return
        }
        guard !preparingFolder, seriesID != nil, let store else { refresh(); return }
        let account:CloudAccount
        do {
            account = try CloudAccount()
            try store.checkAccount(account,authorize:true)
        } catch {
            disconnectAccount()
            let alert = NSAlert()
            alert.messageText = "无法确认 iCloud 账户"
            alert.informativeText = "请确认已登录原 iCloud 账户并开启 iCloud Drive。为避免混合不同账户的数据，本机统计库仅与首次绑定的账户同步。"
            NSApp.activate(ignoringOtherApps:true)
            alert.runModal()
            return
        }
        preparingFolder = true
        syncStatus = "处理中"
        refresh()
        let cloud = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs",isDirectory:true)
        let queue = serialQueue("keyboard.drive")
        syncQueue = queue
        queue.addOperation {
            let result = Result {
                try account.verify()
                return try Drive.prepareFolder(in:cloud)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.syncQueue === queue else { return }
                do { try account.verify() } catch { self.disconnectAccount(); return }
                self.preparingFolder = false
                self.syncStatus = ""
                switch result {
                case .success(let folder):
                    guard let selected = self.localDrive(folder,account:account) else { self.stopDrive(); self.refresh(); return }
                    UserDefaults.standard.set(folder.path,forKey:self.folderKey)
                    self.drive = selected
                    self.scheduleDrive()
                case .failure(let error):
                    self.stopDrive()
                    self.refresh()
                    let alert = NSAlert()
                    alert.messageText = "无法启用 iCloud 同步"
                    if case Drive.Problem.shared = error {
                        alert.informativeText = "请使用未共享的 iCloud Drive/KeyboardMonitor 文件夹。"
                    } else if case Drive.Problem.conflict = error {
                        alert.informativeText = "iCloud Drive 中已有名为 KeyboardMonitor 的文件或链接。请先将它改名，原内容已保留。"
                    } else {
                        alert.informativeText = "请确认已开启 iCloud Drive，并允许本应用访问。无法创建或写入 KeyboardMonitor 文件夹。本机统计仍在继续。"
                    }
                    NSApp.activate(ignoringOtherApps:true)
                    alert.runModal()
                }
            }
        }
    }
    private func synchronize(full:Bool = true) {
        guard let drive, let store, let syncQueue, !syncing else { return }
        guard save() else { syncStatus = "写入失败"; refresh(); return }
        syncing = true
        let path = store.path
        syncStatus = "处理中"
        refresh()
        syncQueue.addOperation {
            let result = Result { () throws -> Void in
                try drive.checkCancellation()
                let db = try Stats(path)
                try drive.synchronize(db,full:full)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // A transaction already committing when sync was turned off may have finished.
                self.today = 0
                guard self.drive === drive else { self.refresh(); return }
                self.syncing = false
                switch result {
                case .success:
                    let time = stamp()
                    let minute = Calendar.current.component(.minute, from:Date())
                    switch drive.warning {
                    case .account: self.disconnectAccount(); return
                    case .ambiguous: self.syncStatus = "旧库归属待确认"
                    case .shared: self.syncStatus = "目录已共享"
                    case .conflict: self.syncStatus = "文件冲突"
                    case .missing: self.syncStatus = "来源缺失"
                    case .downloading: self.syncStatus = "下载中"
                    case .invalid: self.syncStatus = "文件异常"
                    case .unavailable: self.syncStatus = "等待重试"
                    case nil: self.syncStatus = String(format:"本地 %02d:%02d",time.hour,minute)
                    }
                case .failure(let error):
                    switch error {
                    case Drive.Problem.account: self.disconnectAccount(); return
                    case is Stats.Failure: self.syncStatus = "数据库异常"
                    case Drive.Problem.downloading: self.syncStatus = "下载中"
                    case Drive.Problem.shared: self.syncStatus = "目录已共享"
                    case Drive.Problem.conflict: self.syncStatus = "文件冲突"
                    case Drive.Problem.invalid, is DecodingError: self.syncStatus = "文件异常"
                    default: self.syncStatus = "等待重试"
                    }
                }
                self.refresh()
            }
        }
    }
    @objc func mouseEntered(_ event:NSEvent) {
        checkPermission()
        refresh()
    }
    @objc func mouseExited(_ event:NSEvent) {}
    private var iconPermission: Bool?
    private func renderIcon(_ allowed: Bool) {
        guard iconPermission != allowed,
              let symbol = NSImage(systemSymbolName:"keyboard",accessibilityDescription:"键盘统计")?
                .withSymbolConfiguration(.init(pointSize:16,weight:.medium)) else { return }
        if allowed {
            symbol.isTemplate = true
            item.button?.image = symbol
        } else {
            let image = NSImage(size:symbol.size,flipped:false) { rect in
                symbol.draw(in:rect)
                NSColor(srgbRed:1,green:0.48,blue:0.08,alpha:1).setFill()
                rect.fill(using:.sourceIn)
                return true
            }
            image.isTemplate = false
            item.button?.image = image
        }
        iconPermission = allowed
    }
    private func autoStart() {
        guard store != nil else { return }
        if let bytes = UserDefaults.standard.data(forKey:"presentation"),
           let saved = try? JSONDecoder().decode(Presentation.self,from:bytes),
           (0...2).contains(saved.size), (0...2).contains(saved.delay) {
            presentation = saved
            persist()
        }
        monitoring = true
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self,selector:#selector(woke),name:NSWorkspace.didWakeNotification,object:nil)
        workspace.addObserver(self,selector:#selector(sleeping),name:NSWorkspace.willSleepNotification,object:nil)
        workspace.addObserver(self,selector:#selector(settingsClosed(_:)),name:NSWorkspace.didDeactivateApplicationNotification,object:nil)
        NotificationCenter.default.addObserver(self,selector:#selector(dayChanged),name:.NSCalendarDayChanged,object:nil)
        requestAccessOnce()
        checkPermission()
    }
    private func requestAccessOnce(request: () -> Void = { _ = CGRequestListenEventAccess() }) {
        let defaults = UserDefaults.standard
        let key = "inputPermissionRequested"
        if !defaults.bool(forKey:key) {
            defaults.set(true,forKey:key)
            if iconPermission == false { request() }
        }
    }
    @objc private func settingsClosed(_ note:Notification) {
        if textPanel?.isVisible == true { textPanel?.hide() }
        if ringPanel?.isVisible == true { ringPanel?.hide() }
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if app?.bundleIdentifier == "com.apple.systempreferences" { checkPermission() }
    }
    @objc private func sleeping() { textPanel?.hide(); ringPanel?.hide(); save() }
    @objc private func woke() { checkPermission(); refresh() }
    @objc private func dayChanged() { save(); scheduleBackup(); refresh() }
    private func scheduleBackup() {
        guard let path = store?.path, path != ":memory:" else { return }
        DispatchQueue.global(qos:.background).async {
            do { try Stats(path,readOnly:true).backupIfNeeded() }
            catch { DispatchQueue.main.async { [weak self] in
                if self?.issue.isEmpty == true { self?.issue = "本地备份失败"; self?.refresh() }
            } }
        }
    }
    private func retryListener() {
        guard retryTimer == nil, monitoring else { return }
        retryTimer = Timer.scheduledTimer(withTimeInterval:30,repeats:false) { [weak self] _ in
            self?.retryTimer = nil
            self?.checkPermission()
        }
    }
    private func checkPermission() {
        guard monitoring else { return }
        retryTimer?.invalidate()
        retryTimer = nil
        let allowed = CGPreflightListenEventAccess()
        let changed = iconPermission != allowed
        renderIcon(allowed)
        if !allowed {
            if tap != nil { stop() }
            else if changed { refresh() }
            return
        }
        if let tap, !CGEvent.tapIsEnabled(tap:tap) { stop() }
        if tap == nil && store != nil { startListening() }
    }
    @objc func openPermissions() {
        if let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }
    @objc func login() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled: try service.unregister()
            case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
            default:
                try service.register()
                if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            }
        } catch {
            let alert = NSAlert(error:error)
            alert.messageText = "未能修改登录启动设置"
            alert.runModal()
        }
    }
    func applicationShouldHandleReopen(_ sender:NSApplication, hasVisibleWindows flag:Bool) -> Bool {
        show()
        return true
    }
    private func exitMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle:"退出",action:#selector(quit),keyEquivalent:"").target = self
        return menu
    }
    @objc private func statusClick(_ button:NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || (event?.type == .leftMouseUp && event?.modifierFlags.contains(.control) == true) {
            let origin = NSPoint(x:0,y:button.isFlipped ? button.bounds.maxY : 0)
            exitMenu().popUp(positioning:nil,at:origin,in:button)
        } else {
            toggleDashboard()
        }
    }
    private func toggleDashboard() {
        guard let child, child.isRunning, let pipe = child.standardInput as? Pipe else {
            show()
            return
        }
        // The dashboard knows whether its window is minimized or hidden.
        writer?.addOperation {
            try? pipe.fileHandleForWriting.write(contentsOf:Data("toggle\n".utf8))
        }
    }
    @objc func quit() { NSApp.terminate(nil) }
    func applicationShouldTerminate(_ sender:NSApplication) -> NSApplication.TerminateReply {
        stop()
        if !save() {
            let alert = NSAlert()
            alert.messageText = "统计写入失败，退出会丢失尚未保存的计数。"
            alert.addButton(withTitle:"取消退出")
            alert.addButton(withTitle:"仍然退出")
            if alert.runModal() == .alertFirstButtonReturn { checkPermission(); return .terminateCancel }
        }
        monitoring = false
        retryTimer?.invalidate()
        saveTimer?.invalidate()
        stopDrive()
        if let child { releaseDashboard(child) }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        return .terminateNow
    }
    @discardableResult private func save() -> Bool {
        do {
            try store?.flush()
            saveTimer?.invalidate()
            saveTimer = nil
            if issue == "写入失败，等待重试" { issue = "" }
            return true
        } catch {
            issue = "写入失败，等待重试"
            scheduleSave()
            return false
        }
    }
    private func stop() {
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        textPanel?.hide(); ringPanel?.hide()
        save()
        refresh()
    }
    private func startListening() {
        let types:[CGEventType] = [.keyDown,.flagsChanged,.leftMouseDown,.rightMouseDown,.otherMouseDown,
                                   .scrollWheel]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let port = CGEvent.tapCreate(tap:.cgSessionEventTap,place:.tailAppendEventTap,options:.listenOnly,
            eventsOfInterest:mask,callback:{ _,type,event,ptr in
                if let ptr { Unmanaged<Monitor>.fromOpaque(ptr).takeUnretainedValue().receive(type,event) }
                return Unmanaged.passUnretained(event)
            },userInfo:Unmanaged.passUnretained(self).toOpaque()) else {
            issue = "监听启动失败，请检查权限并重启应用"
            retryListener()
            refresh()
            return
        }
        tap = port
        CFRunLoopAddSource(CFRunLoopGetMain(),CFMachPortCreateRunLoopSource(nil,port,0),.commonModes)
        if issue == "监听启动失败，请检查权限并重启应用" || issue == "系统已停止监听" { issue = "" }
        refresh()
    }
    private func receive(_ type:CGEventType,_ event:CGEvent) {
        guard let tap else { return }
        if type == .tapDisabledByTimeout {
            CGEvent.tapEnable(tap:tap,enable:true)
            if !CGEvent.tapIsEnabled(tap:tap) { retryListener() }
            return
        }
        if type == .tapDisabledByUserInput {
            issue = "系统已停止监听"
            stop()
            retryListener()
            return
        }
        handleInput(type,event)
    }
    private var scroll = ScrollCounter()
    private var textPanel:Overlay?
    private var ringPanel:Overlay?
    private var presentation = Presentation()
    private func persist() {
        UserDefaults.standard.set(try? JSONEncoder().encode(presentation),forKey:"presentation")
    }
    private func changePresentation(_ command:UInt8) {
        switch command {
        case 12: presentation.keys.toggle()
        case 14,15: presentation.all = command == 15
        case 16...18: presentation.size = Int(command)-16
        case 19...21: presentation.delay = Int(command)-19
        case 22...25: presentation.corner = Corner(rawValue:Int(command)-22)
        case 27:
            let picker = NSOpenPanel()
            picker.allowedContentTypes = [.application]
            picker.allowsMultipleSelection = true
            picker.directoryURL = URL(fileURLWithPath:"/Applications")
            picker.prompt = "添加"
            NSApp.activate(ignoringOtherApps:true)
            if picker.runModal() == .OK {
                presentation.excludeApplications(picker.urls)
            }
        case 28: presentation.excluded = []
        case 29...33:
            presentation.effect = ClickEffect(rawValue:Int(command)-30)
            presentation.clicks = presentation.effect != nil
        default: return
        }
        textPanel?.hide()
        ringPanel?.hide()
        if !presentation.keys { textPanel = nil }
        if (22...25).contains(command) {
            let preview = textPanel ?? Overlay()
            textPanel = preview
            if !presentation.keys { preview.onHide = { [weak self] in self?.textPanel = nil } }
            preview.show("按键展示",presentation)
        }
        if !presentation.clicks { ringPanel = nil }
        if (30...33).contains(command) {
            let preview = ringPanel ?? Overlay(ring:true)
            ringPanel = preview
            preview.pulse(at:NSEvent.mouseLocation,style:presentation.clickStyle)
        }
        persist()
        refresh()
    }
    private func canPresent() -> Bool {
        let allowed = presentation.allows(NSWorkspace.shared.frontmostApplication?.bundleIdentifier,secure:IsSecureEventInputEnabled())
        if !allowed { textPanel?.hide(); ringPanel?.hide() }
        return allowed
    }
    private func handleInput(_ type:CGEventType,_ event:CGEvent) {
        func field(_ key:CGEventField) -> Int { Int(event.getIntegerValueField(key)) }
        switch type {
        case .leftMouseDown,.rightMouseDown,.otherMouseDown:
            let t = stamp()
            store?.click(field(.mouseEventButtonNumber),field(.mouseEventClickState),t.day,t.hour)
            changed()
            if presentation.clicks && canPresent() {
                if ringPanel == nil { ringPanel = Overlay(ring:true) }
                ringPanel?.pulse(at:event.unflippedLocation,style:presentation.clickStyle)
            }
            return
        case .scrollWheel:
            guard field(.scrollWheelEventScrollPhase) & 1 != 0 || field(.scrollWheelEventDeltaAxis1) != 0 || field(.scrollWheelEventDeltaAxis2) != 0 ||
                field(.scrollWheelEventPointDeltaAxis1) != 0 || field(.scrollWheelEventPointDeltaAxis2) != 0 else { return }
            if scroll.process(time:Double(event.timestamp)/1e9,phase:field(.scrollWheelEventScrollPhase),momentum:field(.scrollWheelEventMomentumPhase)) {
                store?.increment(Metric.scroll,stamp().day)
                changed()
            }
            return
        case .keyDown,.flagsChanged: break
        default: return
        }
        let key = Int(event.getIntegerValueField(.keyboardEventKeycode))
        guard (0..<256).contains(key) else { return }
        if type == .flagsChanged {
            if key != 57 {
                guard let mask = modifiers[key], event.flags.rawValue & mask != 0 else { return }
            }
        } else if type != .keyDown || event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return }
        let t = stamp()
        record(key,t.day,t.hour)
        let flags = event.flags
        var bits = flags.contains(.maskShift) ? 1 : 0
        if flags.contains(.maskControl) { bits |= 2 }
        if flags.contains(.maskAlternate) { bits |= 4 }
        if flags.contains(.maskCommand) { bits |= 8 }
        let combo = type == .keyDown && bits >= 2
        let slot = Metric.chord(key,bits)
        if combo { store?.increment(slot,t.day) }
        if presentation.keys && (combo || presentation.all) && canPresent() {
            if textPanel == nil { textPanel = Overlay() }
            let name = KeyLabels.keyName(key)
            if type == .keyDown && !combo && (key == 49 || (name.count == 1 && name.first?.isASCII == true)) {
                let upper = flags.contains(.maskShift) != flags.contains(.maskAlphaShift)
                let label = key == 49 ? "␣" : upper ? name : name.lowercased()
                textPanel?.show(label,presentation,typing:key != 49)
            } else {
                textPanel?.show(type == .keyDown ? KeyLabels.combo(slot) : name,presentation)
            }
        }
    }
    private func record(_ key:Int,_ day:Int,_ hour:Int) {
        store?.hit(key,day,hour)
        if today == day { total += 1 }
        changed()
    }
    private func changed() {
        scheduleSave()
        guard child != nil, displayTimer == nil else { return }
        displayTimer = Timer.scheduledTimer(withTimeInterval:3,repeats:false) { [weak self] _ in
            self?.refresh()
        }
    }
    private func scheduleSave() {
        guard saveTimer == nil else { return }
        saveTimer = Timer.scheduledTimer(withTimeInterval:10,repeats:false) { [weak self] _ in
            guard let self else { return }
            self.saveTimer = nil
            self.save()
            self.refresh()
        }
        saveTimer?.tolerance = 1
    }
    @objc func refresh() {
        displayTimer?.invalidate()
        displayTimer = nil
        var counts = Counts()
        let now = Date()
        let day = stamp(now).day
        do {
            if today != day, let store {
                hasPeer = try store.hasOtherHistory()
                total = try store.personal(day,day).total
                today = day
            }
            if child != nil, let store {
                let cal = Calendar.current
                var start = day, end = day
                switch range {
                case 1: start = stamp(cal.date(byAdding:.day,value:-1,to:now)!).day; end = start
                case 2: start = stamp(cal.date(byAdding:.day,value:-6,to:now)!).day
                case 3: start = day/100*100+1
                case 4: start = 0
                default: break
                }
                counts = try store.personal(start,end,localOnly:localOnly)
            }
            if issue == "读取失败" { issue = "" }
        } catch { issue = "读取失败" }
        let state = iconPermission == false ? "输入监控未授权" : issue.isEmpty ? (tap == nil ? "正在连接输入监控…" : "") : issue
        let summary = "今日合计 \(total) 次" + (state.isEmpty ? "" : " · " + state)
        item.button?.toolTip = summary
        item.button?.setAccessibilityLabel("键盘统计 · " + summary)
        if let pipe = child?.standardInput as? Pipe {
            let status = SMAppService.mainApp.status
            let snapshot = Snapshot(presentation:presentation,state:state,counts:counts,hasPeer:hasPeer,syncAvailable:seriesID != nil,syncEnabled:drive != nil,syncStatus:syncStatus,localOnly:localOnly,authorized:iconPermission == true,
                                    loginEnabled:status == .enabled,needsApproval:status == .requiresApproval)
            writer?.addOperation {
                if var bytes = try? JSONEncoder().encode(snapshot) {
                    bytes.append(10)
                    try? pipe.fileHandleForWriting.write(contentsOf:bytes)
                }
            }
        }
    }
    private func releaseDashboard(_ process:Process) {
        guard child === process else { return }
        displayTimer?.invalidate()
        displayTimer = nil
        writer?.cancelAllOperations()
        writer = nil
        (process.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        try? (process.standardInput as? Pipe)?.fileHandleForWriting.close()
        child = nil
    }
    @objc func show() {
        checkPermission()
        if let child, child.isRunning {
            NSRunningApplication(processIdentifier:child.processIdentifier)?.activate(options:.activateAllWindows)
            refresh()
            return
        }
        if let child { releaseDashboard(child) }
        range = 0
        localOnly = false
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--dashboard"]
        let output = Pipe()
        process.standardInput = Pipe()
        process.standardOutput = output
        output.fileHandleForReading.readabilityHandler = { [weak self,weak process] handle in
            let commands = handle.availableData
            if commands.isEmpty { handle.readabilityHandler = nil; return }
            DispatchQueue.main.async {
                guard let self, let process, self.child === process else { return }
                for byte in commands {
                    switch byte {
                    case 0...4: self.range = Int(byte); self.refresh()
                    case 5: self.openPermissions()
                    case 6: self.login(); self.refresh()
                    case 7: self.configureDrive()
                    case 8,9: self.localOnly = byte == 9; self.refresh()
                    case 10: self.quit(); return
                    case 11: self.synchronize()
                    case 12...33: self.changePresentation(byte)
                    default: break
                    }
                }
            }
        }
        process.terminationHandler = { [weak self] finished in
            DispatchQueue.main.async {
                self?.releaseDashboard(finished)
            }
        }
        do {
            try process.run()
            writer = serialQueue("dashboard.output")
            child = process
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            issue = "统计窗口启动失败"
        }
        refresh()
    }
}

struct Snapshot: Codable {
    let presentation: Presentation
    let state: String
    let counts: Counts
    let hasPeer: Bool
    let syncAvailable: Bool
    let syncEnabled: Bool
    let syncStatus: String
    let localOnly: Bool
    let authorized: Bool
    let loginEnabled: Bool
    let needsApproval: Bool
}

final class Dashboard: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var panel: NSWindow?
    private weak var board: Board?
    private let pages = [("热力图","keyboard"),("排行榜","list.number"),("快捷键","command"),
                         ("鼠标","computermouse"),("时段","chart.bar"),("设置","gearshape")]
    private var navigation = [NSButton]()
    private let devices = NSSegmentedControl(labels:["全部","本机"],trackingMode:.selectOne,target:nil,action:nil)
    private let syncBox = SettingToggle("iCloud 同步")
    private let driveLabel = NSTextField(labelWithString:"")
    private let syncNow = NSButton(title:"立即同步",target:nil,action:nil)
    private let keyboardLayout = SettingToggle("全键盘")
    @objc func changeKeyboard() {
        let full = keyboardLayout.state == .on
        UserDefaults.standard.set(full,forKey:"fullKeyboard")
        board?.fullSize = full
    }
    private let loginBox = SettingToggle("登录时自动启动")
    private let quitButton = NSButton(title:"退出",target:nil,action:nil)
    private let permissionButton = NSButton(title:"前往授权",target:nil,action:nil)
    private weak var ranges: NSSegmentedControl?
    private var hasPeer = false
    private var syncEnabled = false
    private var authorized = true
    private let hourPicker = NSSegmentedControl(labels:["键盘","鼠标"],trackingMode:.selectOne,target:nil,action:nil)
    private let cast = SettingToggle("按键展示")
    private let effects = NSSegmentedControl(labels:["无"] + ClickEffect.allCases.map(\.title),trackingMode:.selectOne,target:nil,action:nil)
    private let exclude = NSButton(title:"添加应用",target:nil,action:nil)
    private let clear = NSButton(title:"清空",target:nil,action:nil)
    private var options = [NSPopUpButton]()
    private var controls:[NSControl] { [cast,effects,exclude,clear]+options }
    @objc private func showSeries() { board?.showMouseHours = hourPicker.selectedSegment == 1 }
    @objc private func changeOption(_ sender:NSControl) {
        let index = (sender as? NSPopUpButton)?.indexOfSelectedItem ?? (sender as? NSSegmentedControl)?.selectedSegment ?? 0
        FileHandle.standardOutput.write(Data([UInt8(sender.tag+index)]))
    }
    private func addControls(_ view:Board) {
        hourPicker.frame = NSRect(x:471,y:236,width:156,height:30)
        hourPicker.selectedSegment = 0
        hourPicker.target = self
        hourPicker.action = #selector(showSeries)
        view.addSubview(hourPicker)
        func control(_ item:NSControl,_ tag:Int,_ x:CGFloat,_ y:CGFloat,_ width:CGFloat) {
            item.frame = NSRect(x:x,y:y,width:width,height:30)
            item.tag = tag
            item.target = self
            item.action = #selector(changeOption(_:))
            view.addSubview(item)
        }
        func popup(_ titles:[String],_ tag:Int,_ x:CGFloat,_ y:CGFloat,_ width:CGFloat) {
            let item = NSPopUpButton(frame:.zero,pullsDown:false)
            item.addItems(withTitles:titles)
            options.append(item)
            control(item,tag,x,y,width)
        }
        control(quitButton,10,550,17,80)
        quitButton.toolTip = "退出 Keyboard Monitor 并停止统计"
        control(effects,29,150,262,462)
        effects.selectedSegment = 0
        effects.font = .systemFont(ofSize:13)
        effects.setAccessibilityLabel("点击效果")
        effects.setToolTip("关闭点击效果",forSegment:0)
        for style in ClickEffect.allCases {
            effects.setImage(style.icon,forSegment:style.rawValue+1)
            effects.setToolTip(style.hint,forSegment:style.rawValue+1)
        }
        control(cast,12,40,324,566)
        popup(["仅快捷键","全部按键"],14,36,365,158)
        popup(["小字号","中字号","大字号"],16,204,365,126)
        popup(["1 秒","1.5 秒","3 秒"],19,340,365,126)
        popup(Corner.allCases.map(\.title),22,476,365,134)
        options[3].toolTip = "按键展示位置"
        options[3].setAccessibilityLabel("按键展示位置")
        control(exclude,27,352,437,172)
        control(clear,28,528,437,86)
    }
    private func updateVisibility() {
        let settings = board?.mode == 5
        for button in navigation {
            let selected = button.tag == board?.mode
            button.contentTintColor = selected ? .controlAccentColor : .secondaryLabelColor
            button.layer?.backgroundColor = selected ? NSColor.controlAccentColor.withAlphaComponent(0.15).cgColor : nil
            button.setAccessibilitySelected(selected)
        }
        hourPicker.isHidden = board?.mode != 4
        for control in controls { control.isHidden = !settings }
        ranges?.isHidden = settings
        devices.isHidden = settings || !hasPeer
        if let board {
            board.showsScope = !devices.isHidden
            devices.frame = board.scopeFrame
        }
        loginBox.isHidden = !settings
        keyboardLayout.isHidden = !settings
        syncBox.isHidden = !settings
        driveLabel.isHidden = !settings || driveLabel.stringValue.isEmpty
        syncNow.isHidden = !settings || !syncEnabled
        quitButton.isHidden = !settings
        permissionButton.isHidden = !settings || authorized
        let status = board?.state ?? ""
        panel?.title = status.isEmpty || settings ? "Keyboard Monitor" : "Keyboard Monitor · " + status
    }
    private var input: DispatchSourceRead?
    private var buffer = Data()
    func applicationDidFinishLaunching(_ notification: Notification) {
        show()
        // A dispatch source waits for pipe readiness without blocking a worker in readLine().
        let source = DispatchSource.makeReadSource(fileDescriptor:STDIN_FILENO,queue:.main)
        source.setEventHandler { [weak self] in self?.readSnapshots() }
        input = source
        source.resume()
    }
    private func toggleWindow() {
        if let panel, panel.isVisible && !panel.isMiniaturized && !NSApp.isHidden {
            panel.close()
        } else {
            show()
        }
    }
    private func readSnapshots() {
        let bytes = FileHandle.standardInput.availableData
        guard !bytes.isEmpty else {
            input?.cancel()
            NSApp.terminate(nil)
            return
        }
        guard buffer.count + bytes.count <= 1_048_576 else { NSApp.terminate(nil); return }
        buffer.append(bytes)
        while let end = buffer.firstIndex(of:10) {
            let line = buffer[..<end]
            buffer.removeSubrange(...end)
            if line.elementsEqual("toggle".utf8) {
                toggleWindow()
                continue
            }
            guard let snapshot = try? JSONDecoder().decode(Snapshot.self,from:line),
                  snapshot.counts.keys.count == 256, snapshot.counts.hours.count == 24 else { continue }
            let config = snapshot.presentation
            cast.state = config.keys ? .on : .off
            effects.selectedSegment = config.clicks ? config.clickStyle.rawValue+1 : 0
            clear.isEnabled = !config.excluded.isEmpty
            exclude.title = config.excluded.isEmpty ? "添加应用" : "添加应用（已有 \(config.excluded.count) 个）"
            exclude.toolTip = config.excluded.joined(separator:"\n")
            for (control,index) in zip(options,[config.all ? 1 : 0,config.size,config.delay,config.placement.rawValue]) {
                control.selectItem(at:index)
            }
            self.board?.data = snapshot.counts
            self.board?.state = snapshot.state
            self.hasPeer = snapshot.hasPeer
            self.syncEnabled = snapshot.syncEnabled
            self.devices.selectedSegment = snapshot.localOnly ? 1 : 0
            self.syncBox.state = snapshot.syncEnabled ? .on : .off
            self.syncBox.isEnabled = snapshot.syncAvailable && (snapshot.syncEnabled || snapshot.syncStatus != "处理中")
            self.syncNow.isEnabled = snapshot.syncStatus != "处理中"
            self.driveLabel.stringValue = snapshot.syncStatus
            switch snapshot.syncStatus {
            case "旧库归属待确认": driveLabel.toolTip = "已停止交换。请恢复旧版偏好设置并重启，或核实旧目录归属后再同步。"
            case "请确认原账户": driveLabel.toolTip = "无法确认原同步授权。请登录原账户后手动开启同步。"
            case "来源缺失": driveLabel.toolTip = "同步来源缺失，已保留本地历史。请检查其他设备及 iCloud 文件。"
            default: driveLabel.toolTip = "时间仅表示本机处理完成，跨设备传输由 iCloud 负责。"
            }
            self.authorized = snapshot.authorized
            self.loginBox.state = snapshot.loginEnabled ? .on : .off
            self.loginBox.title = snapshot.needsApproval ? "登录时自动启动（需批准）" : "登录时自动启动"
            self.loginBox.isEnabled = true
            self.updateVisibility()
        }
    }
    @objc func configureDrive() {
        syncBox.isEnabled = false
        FileHandle.standardOutput.write(Data([7]))
    }
    @objc func syncDrive() { FileHandle.standardOutput.write(Data([11])) }
    @objc func selectDevice() {
        board?.clearHour(); board?.resetRanking()
        FileHandle.standardOutput.write(Data([devices.selectedSegment == 1 ? 9 : 8]))
    }
    @objc func requestPermission() { FileHandle.standardOutput.write(Data([5])) }
    @objc func changeLogin() {
        loginBox.isEnabled = false
        FileHandle.standardOutput.write(Data([6]))
    }
    @objc func selectRange() { board?.clearHour(); board?.resetRanking(); refresh() }
    @objc func refresh() {
        FileHandle.standardOutput.write(Data([UInt8(ranges?.selectedSegment ?? 0)]))
    }
    @objc func show() {
        if panel == nil {
            let full = UserDefaults.standard.bool(forKey:"fullKeyboard")
            let rect = NSRect(x:0,y:0,width:Board.windowWidth,height:Board.heatmapHeight(full:full))
            let w = NSWindow(contentRect:rect,styleMask:[.titled,.closable,.miniaturizable],backing:.buffered,defer:false)
            w.title = "Keyboard Monitor"
            w.isReleasedWhenClosed = false
            w.delegate = self
            let view = Board(frame:rect)
            view.fullSize = full
            w.contentView = view
            for (i,page) in pages.enumerated() {
                let button = NSButton(title:"",target:self,action:#selector(changeView(_:)))
                button.frame = NSRect(x:22+i*33,y:16,width:30,height:30)
                button.tag = i
                button.isBordered = false
                button.imagePosition = .imageOnly
                button.image = NSImage(systemSymbolName:page.1,accessibilityDescription:page.0)
                button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize:15,weight:.medium)
                button.toolTip = page.0
                button.setAccessibilityLabel(page.0)
                button.wantsLayer = true
                button.layer?.cornerRadius = 7
                view.addSubview(button)
                navigation.append(button)
            }
            devices.controlSize = .small
            devices.selectedSegment = 0
            devices.toolTip = "全部包含本机和已同步的其他设备数据"
            devices.setAccessibilityLabel("统计设备")
            devices.target = self
            devices.action = #selector(selectDevice)
            devices.isHidden = true
            view.addSubview(devices)
            syncBox.target = self
            syncBox.action = #selector(configureDrive)
            syncBox.controlSize = .small
            syncBox.frame = NSRect(x:40,y:138,width:566,height:30)
            syncBox.isEnabled = false
            syncBox.toolTip = "开启后自动创建或复用 iCloud Drive/KeyboardMonitor，导出历史汇总，每小时同步。关闭后保留已导出的文件和已导入的历史统计。"
            view.addSubview(syncBox)
            syncNow.target = self
            syncNow.action = #selector(syncDrive)
            syncNow.controlSize = .small
            syncNow.frame = NSRect(x:455,y:138,width:101,height:30)
            syncNow.toolTip = "立即写入本机汇总并读取其他设备的更新。传输进度由 iCloud Drive 管理。"
            syncNow.isHidden = true
            view.addSubview(syncNow)
            driveLabel.frame = NSRect(x:333,y:144,width:112,height:18)
            driveLabel.alignment = .right
            driveLabel.font = .systemFont(ofSize:12)
            driveLabel.textColor = .secondaryLabelColor
            driveLabel.toolTip = "时间表示本机上次同步完成，跨设备传输由 iCloud 负责。异常时保留上次有效汇总。"
            view.addSubview(driveLabel)
            let picker = NSSegmentedControl(labels:["今天","昨天","近 7 天","本月","全部"],trackingMode:.selectOne,target:self,action:#selector(selectRange))
            picker.frame = NSRect(x:rect.width-368,y:16,width:352,height:30)
            picker.selectedSegment = 0
            view.addSubview(picker)
            permissionButton.target = self
            permissionButton.action = #selector(requestPermission)
            permissionButton.controlSize = .small
            permissionButton.frame = NSRect(x:456,y:17,width:94,height:30)
            permissionButton.isHidden = true
            view.addSubview(permissionButton)
            loginBox.target = self
            loginBox.action = #selector(changeLogin)
            loginBox.controlSize = .small
            loginBox.isEnabled = false
            loginBox.frame = NSRect(x:40,y:76,width:566,height:30)
            view.addSubview(loginBox)
            keyboardLayout.frame = NSRect(x:40,y:200,width:566,height:30)
            keyboardLayout.state = full ? .on : .off
            keyboardLayout.toolTip = "关闭时显示电脑键盘，开启后显示独立数字区、导航区和方向键。"
            keyboardLayout.target = self
            keyboardLayout.action = #selector(changeKeyboard)
            view.addSubview(keyboardLayout)
            addControls(view)
            ranges = picker
            board = view
            panel = w
            updateVisibility()
            w.center()
        }
        panel?.deminiaturize(nil)
        panel?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps:true)
    }
    @objc private func changeView(_ button:NSButton) {
        guard let board, button.tag != board.mode else { return }
        board.mode = button.tag
        updateVisibility()
        resizePage()
    }
    private func resizePage() {
        guard let panel, let board else { return }
        let height:CGFloat = [Board.heatmapHeight(full:board.fullSize),342,342,334,284,528][board.mode]
        var frame = panel.frame
        frame.origin.y += board.bounds.height - height
        frame.size.height += height - board.bounds.height
        panel.setFrame(panel.constrainFrameRect(frame,to:panel.screen),display:false)
        board.needsDisplay = true
    }
    func windowWillClose(_ notification:Notification) { input?.cancel(); NSApp.terminate(nil) }
    func applicationDidBecomeActive(_ notification:Notification) { panel?.deminiaturize(nil); refresh() }
}
umask(0o077)
signal(SIGPIPE,SIG_IGN)
let app = NSApplication.shared
let delegate: NSApplicationDelegate = CommandLine.arguments.contains("--dashboard") ? Dashboard() : Monitor()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
