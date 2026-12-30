import Foundation

enum IntegratedSmokeTest {
    @MainActor static func runAndExit() -> Never {
        let pages: [NotchModule] = [.radioAfter, .devServers, .buildWatch]
        let modules = NotchSupport.modules()
        let registered = pages.allSatisfy { modules.contains($0) }
        let uniqueKeys = Set(NotchModule.allCases.map(\.shortcutKey)).count == NotchModule.allCases.count
        guard AppInfo.usesForkUpdateFeed,
              Bundle.main.bundleIdentifier == "local.notchdesk.app",
              registered, uniqueKeys,
              let script = Bundle.main.url(forResource: "servers", withExtension: "py")
        else {
            print("FAIL: fork identity, update channel, island sections or server backend")
            exit(1)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-m", "py_compile", script.path]
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONPYCACHEPREFIX"] = FileManager.default.temporaryDirectory
            .appending(path: "notch-desk-smoke").path
        process.environment = environment
        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { exit(1) }
        } catch {
            print("FAIL: \(error.localizedDescription)")
            exit(1)
        }

        print("PASS: fork update channel, native Radio After, Dev Servers and Build Watch sections, bundled Python backend")
        exit(0)
    }
}
