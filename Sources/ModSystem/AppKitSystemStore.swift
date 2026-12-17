// The real system store. AppKit exists on macOS only.
#if os(macOS)
import AppKit
import AppleSauceCore
import CoreServices
import Foundation
import UserNotifications

/// The real system store. It uses `NSPasteboard`, `NSWorkspace` and the AppleScript runner.
actor AppKitSystemStore: SystemStore {
    func clipboard() async -> ClipboardContent {
        let pasteboard = NSPasteboard.general
        return ClipboardContent(
            text: pasteboard.string(forType: .string), types: (pasteboard.types ?? []).map(\.rawValue))
    }

    func setClipboard(_ text: String) async throws {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            throw ToolError(
                .internalError, "macOS did not accept the text for the clipboard.",
                fix: "Try again. If this stays, report it.")
        }
    }

    /// The script gets the values as `argv` items. They are never put into the script text.
    static let notifyScript = """
        on run argv
            set theTitle to item 1 of argv
            set theMessage to item 2 of argv
            set theSubtitle to item 3 of argv
            if theSubtitle is "" then
                display notification theMessage with title theTitle
            else
                display notification theMessage with title theTitle subtitle theSubtitle
            end if
        end run
        """

    /// Inside applesauce.app the notification shows the applesauce icon. A bare binary cannot use the
    /// notification framework, and a missing or denied permission falls back too: then the AppleScript
    /// notification shows the Script Editor icon, but the user still sees it.
    /// Without a title, the notification center shows the app name. The script would show "Script Editor", so it
    /// gets "applesauce".
    func notify(title: String?, message: String, subtitle: String?) async throws {
        if Bundle.main.bundleURL.pathExtension == "app",
            await Self.postWithNotificationCenter(title: title, message: message, subtitle: subtitle)
        {
            return
        }
        _ = try await AppleScript.run(
            Self.notifyScript, arguments: [title ?? "applesauce", message, subtitle ?? ""], timeout: 15)
    }

    /// True when the notification center took the notification. Without permission yet, it asks in the
    /// background and returns false at once, so this notification uses the fallback and the next ones the icon.
    private static func postWithNotificationCenter(title: String?, message: String, subtitle: String?) async -> Bool {
        let allowed = try? await withTimeout(seconds: 5) { try await permission() }
        guard allowed == true else { return false }
        return
            (try? await withTimeout(seconds: 10) { try await add(title: title, message: message, subtitle: subtitle) })
            ?? false
    }

    // The completion handler forms keep non-Sendable notification objects out of the async boundaries.
    private static func permission() async throws -> Bool {
        // macOS only lets a registered app ask. npm and Claude desktop install into folders it does not scan,
        // so the app registers itself. Doing it again is harmless.
        _ = LSRegisterURL(Bundle.main.bundleURL as CFURL, true)
        return try await withCheckedThrowingContinuation { continuation in
            UNUserNotificationCenter.current().getNotificationSettings { settings in
                switch settings.authorizationStatus {
                case .authorized, .provisional:
                    continuation.resume(returning: true)
                case .notDetermined:
                    // The prompt waits for the user. Do not hold the tool call for it.
                    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
                    continuation.resume(returning: false)
                default:
                    continuation.resume(returning: false)
                }
            }
        }
    }

    private static func add(title: String?, message: String, subtitle: String?) async throws -> Bool {
        let content = UNMutableNotificationContent()
        if let title { content.title = title }
        content.body = message
        if let subtitle { content.subtitle = subtitle }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        return try await withCheckedThrowingContinuation { continuation in
            UNUserNotificationCenter.current().add(request) { error in
                continuation.resume(returning: error == nil)
            }
        }
    }

    func open(_ target: OpenTarget, hidden: Bool) async throws -> OpenedApp? {
        switch target {
        case .app(let text):
            let appURL = try Self.installedApp(text)
            return try await launch(
                appURL, items: [], hidden: hidden, shown: appURL.deletingPathExtension().lastPathComponent)
        case .item(let url):
            let shown = url.isFileURL ? url.path : url.absoluteString
            guard let appURL = NSWorkspace.shared.urlForApplication(toOpen: url) else {
                throw ToolError(
                    .internalError, "macOS has no app to open \(shown).",
                    fix: "Check that an app is set to open this kind of item.")
            }
            return try await launch(appURL, items: [url], hidden: hidden, shown: shown)
        }
    }

    /// Opens `items` with the app at `appURL`, or only starts the app when `items` is empty.
    private func launch(_ appURL: URL, items: [URL], hidden: Bool, shown: String) async throws -> OpenedApp {
        let bundleID = Bundle(url: appURL)?.bundleIdentifier ?? appURL.path
        let wasRunning = !AppLaunches.runningPIDs(bundleID: bundleID).isEmpty
        let configuration = NSWorkspace.OpenConfiguration()
        if hidden {
            configuration.activates = false
            // Hide only an app that this call starts. A running app keeps its visibility.
            configuration.hides = !wasRunning
        }
        let app: NSRunningApplication
        do {
            app =
                items.isEmpty
                ? try await NSWorkspace.shared.openApplication(at: appURL, configuration: configuration)
                : try await NSWorkspace.shared.open(items, withApplicationAt: appURL, configuration: configuration)
        } catch {
            throw ToolError(
                .internalError, "macOS could not open \(shown) (\(error.localizedDescription)).",
                fix: "Check that the app works when you open it yourself.")
        }
        return OpenedApp(
            name: app.localizedName ?? appURL.deletingPathExtension().lastPathComponent, bundleID: bundleID,
            pid: app.processIdentifier, wasRunning: wasRunning, hidden: wasRunning ? app.isHidden : hidden)
    }

    /// Folders where installed apps are.
    static var appFolders: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            "/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
        ].map { URL(fileURLWithPath: $0) } + [home.appendingPathComponent("Applications")]
    }

    /// Finds an installed app by bundle ID or by name. Only `.app` bundles that macOS knows, or that are in the
    /// app folders, are found. A path is not accepted.
    static func installedApp(_ text: String) throws -> URL {
        let wanted = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: wanted) { return url }
        var name = wanted
        if name.lowercased().hasSuffix(".app") { name = String(name.dropLast(4)) }
        if let running = AppLaunches.regularApps().first(where: {
            $0.localizedName?.caseInsensitiveCompare(name) == .orderedSame
        }), let url = running.bundleURL {
            return url
        }
        for folder in appFolders {
            let items = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            if let match = items.first(where: { $0.caseInsensitiveCompare(name + ".app") == .orderedSame }) {
                return folder.appendingPathComponent(match)
            }
        }
        throw ToolError(
            .notFound, "There is no app named '\(wanted)' on this Mac.",
            fix:
                "Use the app name as it shows in the Applications folder, or its bundle ID (for example com.apple.Notes)."
        )
    }

    func runningApps() async -> [RunningApp] {
        AppLaunches.regularApps()
            .map {
                RunningApp(
                    name: $0.localizedName ?? $0.bundleIdentifier ?? "pid \($0.processIdentifier)",
                    bundleID: $0.bundleIdentifier ?? "", pid: $0.processIdentifier, hidden: $0.isHidden)
            }
    }

    func terminate(pid: Int32, timeout: Double) async -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return true }
        if app.isTerminated { return true }
        _ = app.terminate()
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        while ContinuousClock.now < deadline {
            if app.isTerminated || NSRunningApplication(processIdentifier: pid) == nil { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return app.isTerminated
    }
}
#endif
