import AppKit

/// Shared copies of Encore belong in the Applications folder: anywhere else (usually
/// Downloads) macOS may run them from a hidden read-only copy that can't update itself.
/// Opened elsewhere, Encore offers to move itself there the first few times; it also runs
/// fine if you'd rather not.
///
/// Only copies made by scripts/package.sh ask (they carry `suggestKey` in Info.plist); a
/// build from the source folder doesn't.
enum ApplicationsFolder {
    static let suggestKey = "EncoreSuggestsApplicationsFolder"
    /// How many times it has asked, and how many it asks before taking the hint.
    private static let timesAskedKey = "timesAskedToMoveToApplications"
    static let timesToAsk = 3

    enum Decision: Equatable {
        /// Already in an Applications folder.
        case run
        /// This version or a newer one is installed already: open that one.
        case openInstalled(URL)
        case offerMove
    }

    static func decide(app: URL, folders: [URL], installed: [(url: URL, version: String)], version: String) -> Decision {
        if folders.contains(where: { isInside(app, $0) }) { return .run }
        if let copy = installed.first(where: { !Updater.isNewer(version, than: $0.version) }) { return .openInstalled(copy.url) }
        return .offerMove
    }

    static func isInside(_ app: URL, _ folder: URL) -> Bool {
        let a = app.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let f = folder.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        return a.count > f.count && Array(a.prefix(f.count)) == f
    }

    /// The Mac's Applications folder, then the user's own. Test runs use another one.
    private static var folders: [URL] {
        if let test = ProcessInfo.processInfo.environment["ENCORE_APPLICATIONS_DIR"] { return [URL(fileURLWithPath: test)] }
        return [URL(fileURLWithPath: "/Applications"),
                FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
    }

    private static func decideNow() -> Decision {
        let main = Bundle.main
        guard main.object(forInfoDictionaryKey: suggestKey) as? Bool == true else { return .run }
        let installed = folders.compactMap { folder -> (url: URL, version: String)? in
            let url = folder.appendingPathComponent("Encore.app")
            return version(ofEncoreAt: url).map { (url, $0) }
        }
        return decide(app: main.bundleURL, folders: folders, installed: installed, version: version(of: main))
    }

    /// Before any window: if this version or a newer one is installed, opens that and quits.
    static func openInstalledInstead() {
        guard case .openInstalled(let url) = decideNow() else { return }
        openAfterQuitting(url)
        exit(0)
    }

    /// Once the main window is up: offers to move, as a sheet on that window. (An alert of
    /// its own, shown before the window existed, ended up behind it.)
    @MainActor
    static func offerMove() async {
        guard decideNow() == .offerMove else { return }
        let asked = UserDefaults.standard.integer(forKey: timesAskedKey)
        guard asked < timesToAsk, let window = await mainWindow() else { return }
        if ProcessInfo.processInfo.environment["ENCORE_MOVE_NOW"] == nil {
            UserDefaults.standard.set(asked + 1, forKey: timesAskedKey)
            guard await askToMove(on: window) else { return }
        }
        do {
            let app = Bundle.main.bundleURL
            let moved = try await Task.detached { try move(app) }.value
            // The copy it came from (not there to remove when macOS ran it from a hidden
            // read-only copy; opening that one again just opens the installed one).
            if !Updater.isTranslocated(app.path) {
                try? FileManager.default.trashItem(at: app, resultingItemURL: nil)
            }
            openAfterQuitting(moved)
            // Quits the way ⌘Q does, so the library is saved, from the run loop's next pass
            // and with the same backstop as an update (see Updater.install).
            NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
            DispatchQueue.global().asyncAfter(deadline: .now() + Updater.quitDeadline) { exit(0) }
        } catch {
            await showFailure(error, on: window)
        }
    }

    @MainActor
    private static func mainWindow() async -> NSWindow? {
        for _ in 0..<100 {
            if let w = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain && $0.title != "Player" }) { return w }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    private static func version(of bundle: Bundle) -> String {
        bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// Read from the file: Bundle keeps the first Info.plist it saw at a path.
    private static func version(ofEncoreAt url: URL) -> String? {
        guard let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
              info["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier else { return nil }
        return info["CFBundleShortVersionString"] as? String ?? "0"
    }

    @MainActor
    private static func askToMove(on window: NSWindow) async -> Bool {
        let alert = NSAlert()
        alert.messageText = "Move Encore to your Applications folder?"
        alert.informativeText = "It's easy to find there, and it can keep itself up to date. Encore will move and reopen."
        alert.addButton(withTitle: "Move to Applications")
        alert.addButton(withTitle: "Not Now").keyEquivalent = "\u{1b}"
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }

    @MainActor
    private static func showFailure(_ error: Error, on window: NSWindow) async {
        NSLog("Encore: couldn't move to Applications: %@", error.localizedDescription)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Encore couldn't move itself"
        alert.informativeText = "\(error.localizedDescription)\n\nIt will run from where it is for now. To move it yourself, quit Encore and drag it into your Applications folder in Finder."
        alert.addButton(withTitle: "OK")
        await alert.beginSheetModal(for: window)
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    /// Copies `app` into the first Applications folder that takes it, replacing an older
    /// Encore there, and returns where it went. The new copy is checked before the swap.
    private static func move(_ app: URL) throws -> URL {
        let fm = FileManager.default
        for folder in folders {
            // A standard (non-admin) account can't write to /Applications; its own is next.
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            guard fm.isWritableFile(atPath: folder.path) else { continue }
            let target = folder.appendingPathComponent("Encore.app")
            let exists = fm.fileExists(atPath: target.path)
            if exists, version(ofEncoreAt: target) == nil {
                throw Failure("There's a different app called Encore in \(folder.path).")
            }
            if NSWorkspace.shared.runningApplications.contains(where: { $0.bundleURL?.standardizedFileURL == target.standardizedFileURL }) {
                throw Failure("An older Encore is open. Quit it and try again.")
            }
            let staged = folder.appendingPathComponent(".Encore-\(UUID().uuidString).app")
            defer { try? fm.removeItem(at: staged) }
            // Without the download mark: macOS asked about this app when it was first opened,
            // and would ask again, and run it from a read-only copy, if the mark came along.
            try run("/usr/bin/ditto", [app.path, staged.path])
            try? run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", staged.path])
            try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", staged.path])
            if exists {
                _ = try fm.replaceItemAt(target, withItemAt: staged)
            } else {
                try fm.moveItem(at: staged, to: target)
            }
            return target
        }
        throw Failure("Encore isn't allowed to write to your Applications folder.")
    }

    private static func run(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw Failure("The copy didn't finish (\((tool as NSString).lastPathComponent) failed).") }
    }

    /// Opens the copy at `url` once this one has quit.
    private static func openAfterQuitting(_ url: URL) {
        let env = ProcessInfo.processInfo.environment
        // Test runs stay test runs in the copy they open.
        let kept = env["ENCORE_APPLICATIONS_DIR"] == nil ? [] : ["ENCORE_APPLICATIONS_DIR", "ENCORE_ROUTE"]
            .flatMap { k in env[k].map { ["--env", "\(k)=\($0)"] } ?? [] }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Paths go in as arguments, never pasted into the script.
        p.arguments = ["-c", "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.1; done; shift; exec /usr/bin/open \"$@\"",
                       "encore-move", String(ProcessInfo.processInfo.processIdentifier)] + (kept.isEmpty ? [] : ["-n"]) + kept + [url.path]
        try? p.run()
    }
}
