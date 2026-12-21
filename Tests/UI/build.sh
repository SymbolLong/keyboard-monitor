set -eu
mkdir -p build/probe
sed -e 's/try CloudAccount()/try CloudAccount { "test" as NSString }/g' -e 's/try? CloudAccount()/try? CloudAccount({ "test" as NSString })/g' -e '/let picker = NSOpenPanel()/,/if picker.runModal()/c\
            let picker = (urls:[URL(fileURLWithPath:"/System/Library/CoreServices/Finder.app")], accepted:true)\
            if picker.accepted {
' -e '/try secureDirectory(dir)/d' -e '/monitorLock = try Stats.acquireMonitorLock/d' -e 's@FileManager.default.homeDirectoryForCurrentUser@URL(fileURLWithPath:self.store!.path).deletingLastPathComponent()@' -e 's/UserDefaults.standard/testDefaults/g' -e '/^        restoreDrive()$/d' -e 's/renderIcon(CGPreflightListenEventAccess())/renderIcon(false)/' -e '/private var panel:/r Tests/UI/window.swift' -e '/panel = w/a\
        verifyWindow()
' -e '/let dir = try FileManager/d' -e '/try FileManager.default.createDirectory/d' -e 's/try Stats(dir.*path)/try Stats(":memory:")/' -e '/^        autoStart()$/c\
        DispatchQueue.main.asyncAfter(deadline:.now()+1) { CommandLine.arguments.contains("--privacy-check") ? self.verifyPrivacy() : self.probe() }
' -e '/private var store:/r Tests/UI/privacy.swift' -e '/private var store:/r Tests/UI/probe.swift' Sources/main.swift > build/probe/main.swift
# Fail closed if the test substitutions no longer isolate real data or monitoring.
if grep -Eq '^[[:space:]]*(autoStart|restoreDrive)\(\)|UserDefaults.standard|applicationSupportDirectory|homeDirectoryForCurrentUser|acquireMonitorLock' build/probe/main.swift; then
    echo "UI test isolation check failed" >&2
    exit 1
fi
xcrun swiftc -module-cache-path build/swift-cache -Osize -whole-module-optimization Sources/Stats.swift Sources/Drive.swift Sources/Board.swift Sources/Presentation.swift build/probe/main.swift -o build/probe/test
bundle=build/probe/Privacy.app/Contents
mkdir -p "$bundle/MacOS"
cp build/probe/test "$bundle/MacOS/Privacy"
cat > "$bundle/Info.plist" <<'PLIST'
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Privacy</string>
<key>CFBundleIdentifier</key><string>local.keyboardmonitor.privacy-probe</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
