import AppKit
import ServiceManagement

final class Monitor: NSObject, NSApplicationDelegate {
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
        item = NSStatusBar.system.statusItem(withLength:NSStatusItem.squareLength)
        renderIcon(CGPreflightListenEventAccess())
        item.button?.imagePosition = .imageOnly
        item.button?.addTrackingArea(NSTrackingArea(rect:.zero,options:[.mouseEnteredAndExited,.activeAlways,.inVisibleRect],owner:self,userInfo:nil))
        let menu = NSMenu()
        for (title,selector) in [("主界面",#selector(show)),("退出",#selector(quit))] {
            menu.addItem(withTitle:title,action:selector,keyEquivalent:"").target = self
        }
        item.menu = menu
        do {
            let dir = try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true).appendingPathComponent("KeyboardMonitor")
            try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            try secureDirectory(dir)
            store = try Stats(dir.appendingPathComponent("counts.sqlite").path)
        } catch { issue = "无法打开本地数据库" }
        refresh()
        restoreDrive()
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
        hourly?.invalidate()
        hourly = nil
        drive?.cancel()
        syncQueue?.cancelAllOperations()
        syncQueue = nil
        drive = nil
        syncing = false
        preparingFolder = false
        deviceIndex = 0
        peerDays.removeAll()
        syncStatus = ""
    }
    private var drive: Drive?
    private var hourly: Timer?
    private func scheduleDrive() {
        guard drive != nil else { return }
        if syncQueue == nil { syncQueue = serialQueue("keyboard.drive") }
        hourly?.invalidate()
        let timer = Timer(timeInterval:3600,repeats:true) { [weak self] _ in self?.synchronize() }
        timer.fireDate = Date().addingTimeInterval(3600)
        RunLoop.main.add(timer,forMode:.common)
        hourly = timer
        synchronize()
    }
    private var preparingFolder = false
    private var syncing = false
    private var syncStatus = ""
    private var peerDays = [Int:Counts]()
    private var deviceIndex = 0
    private let folderKey = "selectedDriveFolder"
    private func localDrive(_ folder: URL) -> Drive? {
        guard let store, ["M1","M4"].contains(Machine.name) else { return nil }
        let defaults = UserDefaults.standard
        let key = "writer." + Machine.name
        let writer = defaults.string(forKey:key).flatMap(UUID.init(uuidString:)) ?? UUID()
        defaults.set(writer.uuidString,forKey:key)
        let cache = URL(fileURLWithPath:store.path).deletingLastPathComponent().appendingPathComponent("peer-cache.json")
        return Drive(folder,Machine.name,writer,cache)
    }
    private func restoreDrive() {
        guard let path = UserDefaults.standard.string(forKey:folderKey) else { return }
        let cloud = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        let folder = URL(fileURLWithPath:path,isDirectory:true)
        guard folder.resolvingSymlinksInPath().path.hasPrefix(cloud.resolvingSymlinksInPath().path + "/") else {
            UserDefaults.standard.removeObject(forKey:folderKey)
            return
        }
        drive = localDrive(folder)
        scheduleDrive()
    }
    private func configureDrive() {
        if drive != nil {
            UserDefaults.standard.removeObject(forKey:folderKey)
            stopDrive()
            refresh()
            return
        }
        guard !preparingFolder, store != nil else { refresh(); return }
        preparingFolder = true
        syncStatus = "处理中"
        refresh()
        let cloud = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs",isDirectory:true)
        let queue = serialQueue("keyboard.drive")
        syncQueue = queue
        queue.addOperation {
            let result = Result { try Drive.prepareFolder(in:cloud) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.syncQueue === queue else { return }
                self.preparingFolder = false
                self.syncStatus = ""
                switch result {
                case .success(let folder):
                    guard let selected = self.localDrive(folder) else { self.stopDrive(); self.refresh(); return }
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
    private func synchronize() {
        guard let drive, let store, let syncQueue, !syncing else { return }
        guard save() else { syncStatus = "写入失败"; refresh(); return }
        syncing = true
        let path = store.path
        syncStatus = "处理中"
        refresh()
        syncQueue.addOperation {
            let result = Result { () throws -> [Int:Counts] in
                try drive.checkCancellation()
                let db = try Stats(path,readOnly:true)
                var local = [Int:Counts]()
                for day in try db.days() {
                    try drive.checkCancellation()
                    local[day] = try db.read(day,day)
                }
                return try drive.exchange(local)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.drive === drive else { return }
                self.syncing = false
                switch result {
                case .success(let data):
                    self.peerDays = data
                    let time = stamp()
                    let minute = Calendar.current.component(.minute, from:Date())
                    switch drive.warning {
                    case .shared: self.syncStatus = "目录已共享"
                    case .conflict: self.syncStatus = "文件冲突"
                    case .missing: self.syncStatus = "使用缓存"
                    case .downloading: self.syncStatus = "下载中"
                    case .invalid: self.syncStatus = "文件异常"
                    case .unavailable: self.syncStatus = "等待重试"
                    case nil: self.syncStatus = String(format:"已写 %02d:%02d",time.hour,minute)
                    }
                case .failure(let error):
                    self.peerDays = drive.previous
                    switch error {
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
              let symbol = NSImage(systemSymbolName:"keyboard",accessibilityDescription:"键盘统计") else { return }
        let color = allowed ? NSColor(srgbRed:1,green:0.48,blue:0.08,alpha:1)
                            : NSColor(srgbRed:0.60,green:0.60,blue:0.60,alpha:1)
        let image = NSImage(size:symbol.size,flipped:false) { rect in
            symbol.draw(in:rect)
            color.setFill()
            rect.fill(using:.sourceIn)
            return true
        }
        image.isTemplate = false
        item.button?.image = image
        iconPermission = allowed
    }
    private func autoStart() {
        guard store != nil else { return }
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
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if app?.bundleIdentifier == "com.apple.systempreferences" { checkPermission() }
    }
    @objc private func sleeping() { save() }
    @objc private func woke() { checkPermission(); refresh() }
    @objc private func dayChanged() { refresh() }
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
        save()
        refresh()
    }
    private func startListening() {
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.flagsChanged.rawValue)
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
        issue = ""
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
        let key = Int(event.getIntegerValueField(.keyboardEventKeycode))
        guard (0..<256).contains(key) else { return }
        if type == .flagsChanged {
            if key != 57 {
                guard let mask = modifiers[key], event.flags.rawValue & mask != 0 else { return }
            }
        } else if type != .keyDown || event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return }
        let t = stamp()
        record(key,t.day,t.hour)
    }
    private func record(_ key:Int,_ day:Int,_ hour:Int) {
        store?.hit(key,day,hour)
        if today == day { total += 1 }
        scheduleSave()
        guard child != nil, displayTimer == nil else { return }
        displayTimer = Timer.scheduledTimer(withTimeInterval:3,repeats:false) { [weak self] _ in
            self?.refresh()
        }
    }
    private func scheduleSave() {
        guard saveTimer == nil else { return }
        saveTimer = Timer.scheduledTimer(withTimeInterval:30,repeats:false) { [weak self] _ in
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
                total = try store.read(day,day).total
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
                counts = try store.read(start,end)
                if drive != nil {
                    let localIndex = Machine.name == "M1" ? 1 : 2
                    if deviceIndex != localIndex {
                        if deviceIndex != 0 { counts = Counts() }
                        for (day,peer) in peerDays where (start...end).contains(day) { counts = counts + peer }
                    }
                }
            }
            if issue == "读取失败" { issue = "" }
        } catch { issue = "读取失败" }
        let state = iconPermission == false ? "输入监控未授权" : issue.isEmpty ? (tap == nil ? "正在连接输入监控…" : "") : issue
        let summary = "本机今日 \(total) 次" + (state.isEmpty ? "" : " · " + state)
        item.button?.toolTip = summary
        item.button?.setAccessibilityLabel("键盘统计 · " + summary)
        if let pipe = child?.standardInput as? Pipe {
            let status = SMAppService.mainApp.status
            let snapshot = Snapshot(state:state,counts:counts,syncEnabled:drive != nil,syncStatus:syncStatus,deviceIndex:deviceIndex,authorized:iconPermission == true,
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
                    case 8...10: self.deviceIndex = Int(byte)-8; self.refresh()
                    case 11: self.synchronize()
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
    let state: String
    let counts: Counts
    let syncEnabled: Bool
    let syncStatus: String
    let deviceIndex: Int
    let authorized: Bool
    let loginEnabled: Bool
    let needsApproval: Bool
}

final class Dashboard: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var panel: NSWindow?
    private weak var board: Board?
    private let devices = WarmPopup(frame:NSRect(x:138,y:14,width:124,height:34),pullsDown:false)
    private let syncBox = SettingToggle("iCloud 同步")
    private let driveLabel = NSTextField(labelWithString:"")
    private let syncNow = NSButton(title:"立即上传",target:nil,action:nil)
    private let keyboardLayout = SettingToggle("全键盘")
    @objc func changeKeyboard() {
        let full = keyboardLayout.state == .on
        UserDefaults.standard.set(full,forKey:"fullKeyboard")
        board?.fullSize = full
    }
    private let loginBox = SettingToggle("登录时自动启动")
    private let permissionButton = NSButton(title:"前往授权",target:nil,action:nil)
    private weak var ranges: NSSegmentedControl?
    private var syncEnabled = false
    private var authorized = true
    private func updateVisibility() {
        let settings = board?.mode == 3
        ranges?.isHidden = settings
        devices.isHidden = settings || !syncEnabled
        loginBox.isHidden = !settings
        keyboardLayout.isHidden = !settings
        syncBox.isHidden = !settings
        driveLabel.isHidden = !settings || !syncEnabled
        syncNow.isHidden = !settings || !syncEnabled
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
            guard let snapshot = try? JSONDecoder().decode(Snapshot.self,from:line),
                  snapshot.counts.keys.count == 256, snapshot.counts.hours.count == 24,
                  (0...2).contains(snapshot.deviceIndex) else { continue }
            self.board?.data = snapshot.counts
            self.board?.state = snapshot.state
            self.syncEnabled = snapshot.syncEnabled
            self.devices.selectItem(at:snapshot.deviceIndex)
            self.syncBox.state = snapshot.syncEnabled ? .on : .off
            self.syncBox.isEnabled = ["M1","M4"].contains(Machine.name) && (snapshot.syncEnabled || snapshot.syncStatus != "处理中")
            self.syncNow.isEnabled = snapshot.syncStatus != "处理中"
            self.driveLabel.stringValue = snapshot.syncStatus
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
        FileHandle.standardOutput.write(Data([UInt8(8+devices.indexOfSelectedItem)]))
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
            let rect = NSRect(x:0,y:0,width:full ? 936:646,height:358)
            let w = NSWindow(contentRect:rect,styleMask:[.titled,.closable,.miniaturizable],backing:.buffered,defer:false)
            w.title = "Keyboard Monitor"
            w.isReleasedWhenClosed = false
            w.delegate = self
            let view = Board(frame:rect)
            view.fullSize = full
            w.contentView = view
            let mode = WarmPopup(frame:NSRect(x:18,y:14,width:114,height:34),pullsDown:false)
            mode.addItems(withTitles:["热力图","排行榜","时段","设置"])
            mode.target = self
            mode.action = #selector(changeView(_:))
            view.addSubview(mode)
            devices.addItems(withTitles:["全部设备","M1","M4"])
            devices.target = self
            devices.action = #selector(selectDevice)
            devices.isHidden = true
            view.addSubview(devices)
            syncBox.target = self
            syncBox.action = #selector(configureDrive)
            syncBox.controlSize = .small
            syncBox.frame = NSRect(x:40,y:200,width:566,height:30)
            syncBox.isEnabled = false
            syncBox.toolTip = "开启后自动创建或复用 iCloud Drive/KeyboardMonitor，导出历史汇总，每小时同步。关闭后保留已导出的文件。"
            view.addSubview(syncBox)
            syncNow.target = self
            syncNow.action = #selector(syncDrive)
            syncNow.controlSize = .small
            syncNow.frame = NSRect(x:513,y:241,width:97,height:30)
            syncNow.toolTip = "立即写入本机汇总并读取另一台设备的更新。传输进度由 iCloud Drive 管理。"
            syncNow.isHidden = true
            view.addSubview(syncNow)
            driveLabel.frame = NSRect(x:407,y:249,width:100,height:18)
            driveLabel.font = .systemFont(ofSize:11)
            driveLabel.textColor = .secondaryLabelColor
            driveLabel.toolTip = "已写表示本机文件就绪，传输由 iCloud 负责。若有异常或冲突，保留上次有效汇总，跳过无法验证的数据。"
            view.addSubview(driveLabel)
            let picker = NSSegmentedControl(labels:["今天","昨天","近 7 天","本月","全部"],trackingMode:.selectOne,target:self,action:#selector(selectRange))
            picker.selectedSegment = 0
            picker.frame = NSRect(x:rect.width-372,y:16,width:352,height:30)
            view.addSubview(picker)
            permissionButton.target = self
            permissionButton.action = #selector(requestPermission)
            permissionButton.controlSize = .small
            permissionButton.frame = NSRect(x:268,y:17,width:85,height:27)
            permissionButton.isHidden = true
            view.addSubview(permissionButton)
            loginBox.target = self
            loginBox.action = #selector(changeLogin)
            loginBox.controlSize = .small
            loginBox.isEnabled = false
            loginBox.frame = NSRect(x:40,y:76,width:566,height:30)
            view.addSubview(loginBox)
            keyboardLayout.frame = NSRect(x:40,y:138,width:566,height:30)
            keyboardLayout.state = full ? .on : .off
            keyboardLayout.toolTip = "关闭时显示电脑键盘，开启后显示独立数字区、导航区和方向键。"
            keyboardLayout.target = self
            keyboardLayout.action = #selector(changeKeyboard)
            view.addSubview(keyboardLayout)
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
    @objc func changeView(_ menu:NSPopUpButton) {
        guard let panel, let board else { return }
        board.mode = menu.indexOfSelectedItem
        updateVisibility()
        let height:CGFloat = [358,342,252,322][board.mode]
        let width: CGFloat = board.mode == 0 && board.fullSize ? 936 : 646
        var frame = panel.frame
        frame.origin.x += (board.bounds.width-width)/2
        frame.size.width += width-board.bounds.width
        ranges?.frame.origin.x = width-372
        frame.origin.y += board.bounds.height - height
        frame.size.height += height - board.bounds.height
        panel.setFrame(panel.constrainFrameRect(frame,to:panel.screen),display:true)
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
