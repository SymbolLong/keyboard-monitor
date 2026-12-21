set -eu
mkdir -p build/probe
sed -e '/try secureDirectory(dir)/d' -e 's@FileManager.default.homeDirectoryForCurrentUser@URL(fileURLWithPath:store!.path).deletingLastPathComponent()@' -e 's/UserDefaults.standard/testDefaults/g' -e '/^        restoreDrive()$/d' -e 's/renderIcon(CGPreflightListenEventAccess())/renderIcon(false)/' -e '/private var panel:/r Tests/UI/window.swift' -e '/panel = w/a\
        verifyWindow()
' -e '/let dir = try FileManager/d' -e '/try FileManager.default.createDirectory/d' -e 's/try Stats(dir.*path)/try Stats(":memory:")/' -e '/^        autoStart()$/c\
        DispatchQueue.main.asyncAfter(deadline:.now()+1) { self.probe() }
' -e '/private var store:/r Tests/UI/probe.swift' Sources/main.swift > build/probe/main.swift
# Fail closed if the test substitutions no longer isolate real data or monitoring.
if grep -Eq '^[[:space:]]*(autoStart|restoreDrive)\(\)|UserDefaults.standard|applicationSupportDirectory|homeDirectoryForCurrentUser' build/probe/main.swift; then
    echo "UI test isolation check failed" >&2
    exit 1
fi
xcrun swiftc -module-cache-path build/swift-cache -Osize -whole-module-optimization Sources/Stats.swift Sources/Drive.swift Sources/Board.swift build/probe/main.swift -o build/probe/test
