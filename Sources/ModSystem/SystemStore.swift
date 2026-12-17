import AppleSauceCore
import Foundation

/// What the clipboard holds.
struct ClipboardContent: Sendable, Equatable {
    /// The text, or nil when the clipboard holds no text.
    let text: String?
    /// Type identifiers on the clipboard, for example `public.png`. Used to say what is there instead of text.
    let types: [String]
}

/// The only way the system module reaches the clipboard, notifications and the default apps.
/// The real store uses AppKit and the AppleScript runner. Tests use a fake.
protocol SystemStore: Sendable {
    func clipboard() async -> ClipboardContent
    func setClipboard(_ text: String) async throws
    func notify(title: String?, message: String, subtitle: String?) async throws
    /// Opens a URL or a file in its default app, or starts an app.
    /// - Parameter hidden: start the app without bringing it to the front. An app that was already running
    ///   keeps its visibility.
    /// - Returns: the app that handles the item. Nil when macOS does not say which app it is.
    func open(_ target: OpenTarget, hidden: Bool) async throws -> OpenedApp?
    /// Running apps with a Dock icon (`activationPolicy == .regular`).
    func runningApps() async -> [RunningApp]
    /// Asks an app to quit, the same way as Quit in its menu (`NSRunningApplication.terminate()`). The app may
    /// save first. There is no force quit. Returns true when the app ended within `timeout` seconds.
    func terminate(pid: Int32, timeout: Double) async -> Bool
}

/// What `open` opens.
enum OpenTarget: Sendable, Equatable {
    /// A URL or a file URL.
    case item(URL)
    /// An installed app, by name or bundle ID.
    case app(String)
}

/// The app that `open` used.
struct OpenedApp: Sendable, Equatable {
    let name: String
    let bundleID: String
    let pid: Int32
    /// True when the app ran before the call.
    let wasRunning: Bool
    let hidden: Bool
}

/// One running app.
struct RunningApp: Sendable, Equatable {
    let name: String
    let bundleID: String
    let pid: Int32
    let hidden: Bool
}
