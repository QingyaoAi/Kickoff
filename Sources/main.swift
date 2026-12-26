// Kickoff — menu bar app that creates a task folder and opens it in an agent app.
//
//   Kickoff                       run as menu bar app (shortcuts configurable in the menu)
//   Kickoff --cleanup             move stale temp folders to the Trash (run by launchd at 05:00)
//   Kickoff --open-in NAME PATH…    open Finder items in a desktop app
//   Kickoff --install-finder-actions / --uninstall-finder-actions
//   Kickoff --setup / --uninstall-all

import Cocoa
import Carbon.HIToolbox
import CryptoKit
import ServiceManagement

let bundleID = "dev.kickoff.launcher"
let cleanupAgentLabel = "dev.kickoff.launcher.cleanup"
let tempPrefix = "tmp-"
let baseDirKey = "BaseDirectory"
let vscodeBundleID = "com.microsoft.VSCode"
let deepseekBundleID = "com.deepseek.dsh"
let codexBundleID = "com.openai.codex"
let antigravityBundleID = "com.google.antigravity"
let recentKey = "RecentFolders"
let recentLimit = 8

/// Where a task folder opens. Each target has its own global shortcut.
enum Opener: UInt32, CaseIterable {
    case vscode = 1, deepseek = 3, codex = 4, antigravity = 5 // also the Carbon hot key id

    var name: String {
        switch self {
        case .vscode: return "VS Code"
        case .deepseek: return "DeepSeek Harness"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        }
    }

    var defaultShortcut: Shortcut {
        switch self {
        case .vscode: return Shortcut(keyCode: kVK_ANSI_T, modifiers: controlKey | optionKey | cmdKey)
        case .deepseek: return Shortcut(keyCode: kVK_ANSI_D, modifiers: optionKey)
        case .codex: return Shortcut(keyCode: kVK_ANSI_C, modifiers: optionKey)
        case .antigravity: return Shortcut(keyCode: kVK_ANSI_A, modifiers: optionKey)
        }
    }

    var defaultsPrefix: String {
        switch self {
        case .vscode: return "HotKey"
        case .deepseek: return "DeepSeekHotKey"
        case .codex: return "CodexHotKey"
        case .antigravity: return "AntigravityHotKey"
        }
    }
}

/// Recently opened folders, newest first; entries that no longer exist are dropped.
func recentFolders() -> [URL] {
    let paths = UserDefaults.standard.stringArray(forKey: recentKey) ?? []
    return paths.map { URL(fileURLWithPath: $0, isDirectory: true) }
        .filter { FileManager.default.fileExists(atPath: $0.path) }
}

func rememberRecent(_ folder: URL) {
    var paths = (UserDefaults.standard.stringArray(forKey: recentKey) ?? []).filter { $0 != folder.path }
    paths.insert(folder.path, at: 0)
    UserDefaults.standard.set(Array(paths.prefix(recentLimit)), forKey: recentKey)
}

// MARK: - Folder logic (shared by app and cleanup mode)

func baseDirectory() -> URL? {
    guard let path = UserDefaults.standard.string(forKey: baseDirKey) else { return nil }
    return URL(fileURLWithPath: path, isDirectory: true)
}

/// Turns user input into a safe single path component.
func sanitize(_ name: String) -> String {
    var s = name.trimmingCharacters(in: .whitespacesAndNewlines)
    s = s.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    while s.hasPrefix(".") { s.removeFirst() }
    return s
}

/// Creates (or reuses) the folder for `taskName`; an empty name yields a new temp folder.
func makeTaskFolder(in base: URL, taskName: String) throws -> URL {
    let name = sanitize(taskName)
    let folderName: String
    if name.isEmpty {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        folderName = tempPrefix + f.string(from: Date())
    } else {
        folderName = name
    }
    let url = base.appendingPathComponent(folderName, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Trashes temp folders. By default only those created before the most recent 05:00,
/// so a folder made after 5am survives even if the job runs late (e.g. Mac was asleep).
/// Renamed folders no longer match the prefix and are kept.
func cleanupTempFolders(all: Bool = false) {
    guard let base = baseDirectory() else { return }
    let cal = Calendar.current
    let now = Date()
    var cutoff = cal.date(bySettingHour: 5, minute: 0, second: 0, of: now)!
    if cutoff > now { cutoff = cal.date(byAdding: .day, value: -1, to: cutoff)! }
    if all { cutoff = .distantFuture }

    let fm = FileManager.default
    let items = (try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey])) ?? []
    for url in items where url.lastPathComponent.hasPrefix(tempPrefix) {
        guard let v = try? url.resourceValues(forKeys: [.isDirectoryKey, .creationDateKey]),
              v.isDirectory == true,
              let created = v.creationDate, created < cutoff else { continue }
        do {
            try fm.trashItem(at: url, resultingItemURL: nil)
            print("Trashed \(url.path)")
        } catch {
            print("Failed to trash \(url.path): \(error)")
        }
    }
}

func runTool(_ path: String, arguments: [String]) -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    } catch {
        return -1
    }
}

func cleanupAgentPlistURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
    home.appendingPathComponent("Library/LaunchAgents/\(cleanupAgentLabel).plist")
}

func installCleanupAgent(executable: URL = Bundle.main.executableURL!) throws {
    guard !executable.path.contains("/AppTranslocation/") else { return }
    let plistURL = cleanupAgentPlistURL()
    let plist: [String: Any] = [
        "Label": cleanupAgentLabel,
        "ProgramArguments": [executable.path, "--cleanup"],
        "StartCalendarInterval": ["Hour": 5, "Minute": 0],
        "StandardOutPath": "/tmp/Kickoff-cleanup.log",
        "StandardErrorPath": "/tmp/Kickoff-cleanup.log",
    ]
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    let domain = "gui/\(getuid())"
    if (try? Data(contentsOf: plistURL)) == data,
       runTool("/bin/launchctl", arguments: ["print", "\(domain)/\(cleanupAgentLabel)"]) == 0 {
        return
    }
    try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: plistURL, options: .atomic)
    _ = runTool("/bin/launchctl", arguments: ["bootout", domain, plistURL.path])
    _ = runTool("/bin/launchctl", arguments: ["bootstrap", domain, plistURL.path])
}

func uninstallCleanupAgent() {
    let plistURL = cleanupAgentPlistURL()
    _ = runTool("/bin/launchctl", arguments: ["bootout", "gui/\(getuid())", plistURL.path])
    try? FileManager.default.removeItem(at: plistURL)
}

// MARK: - Global hotkey (Carbon; needs no Accessibility permission)

let modifierMask = cmdKey | shiftKey | optionKey | controlKey

/// Keys whose name/menu glyph can't come from the keyboard layout.
let specialKeys: [Int: (name: String, equivalent: String)] = {
    var t: [Int: (String, String)] = [
        kVK_Space: ("Space", " "), kVK_Return: ("↩", "\r"), kVK_Tab: ("⇥", "\t"),
        kVK_Delete: ("⌫", "\u{8}"), kVK_Escape: ("⎋", "\u{1b}"),
        kVK_LeftArrow: ("←", String(UnicodeScalar(NSLeftArrowFunctionKey)!)),
        kVK_RightArrow: ("→", String(UnicodeScalar(NSRightArrowFunctionKey)!)),
        kVK_UpArrow: ("↑", String(UnicodeScalar(NSUpArrowFunctionKey)!)),
        kVK_DownArrow: ("↓", String(UnicodeScalar(NSDownArrowFunctionKey)!)),
    ]
    let fKeys = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
                 kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19]
    for (i, code) in fKeys.enumerated() {
        t[code] = ("F\(i + 1)", String(UnicodeScalar(NSF1FunctionKey + i)!))
    }
    return t
}()

/// A key combination; `modifiers` uses Carbon flags (cmdKey, optionKey, …).
struct Shortcut: Equatable {
    var keyCode: Int
    var modifiers: Int

    static func saved(for opener: Opener) -> Shortcut {
        let d = UserDefaults.standard
        let key = opener.defaultsPrefix
        guard d.object(forKey: key + "Code") != nil else { return opener.defaultShortcut }
        return Shortcut(keyCode: d.integer(forKey: key + "Code"), modifiers: d.integer(forKey: key + "Modifiers"))
    }

    func save(for opener: Opener) {
        UserDefaults.standard.set(keyCode, forKey: opener.defaultsPrefix + "Code")
        UserDefaults.standard.set(modifiers, forKey: opener.defaultsPrefix + "Modifiers")
    }

    init(keyCode: Int, modifiers: Int) {
        self.keyCode = keyCode
        self.modifiers = modifiers & modifierMask
    }

    init(event: NSEvent) {
        let f = event.modifierFlags
        var m = 0
        if f.contains(.control) { m |= controlKey }
        if f.contains(.option) { m |= optionKey }
        if f.contains(.shift) { m |= shiftKey }
        if f.contains(.command) { m |= cmdKey }
        self.init(keyCode: Int(event.keyCode), modifiers: m)
    }

    var isFunctionKey: Bool { specialKeys[keyCode]?.name.hasPrefix("F") == true }

    /// Space, Tab, arrows, F-keys… as opposed to letters, digits and punctuation.
    var isNonTypingKey: Bool { specialKeys[keyCode] != nil }

    /// Must not swallow normal typing: needs ⌘, ⌥ or ⌃; or ⇧ with a non-typing key (⇧Space);
    /// or an F-key alone. ⇧ + letter would make that capital letter impossible to type.
    var isUsable: Bool {
        modifiers & (cmdKey | optionKey | controlKey) != 0 || isFunctionKey
            || (modifiers == shiftKey && isNonTypingKey)
    }

    /// Why the user should confirm first, if this would take over something common in other apps.
    var takeoverWarning: String? {
        if modifiers == cmdKey || modifiers == cmdKey | shiftKey {
            return "Most apps use ⌘ and ⌘⇧ shortcuts. Kickoff would take over \(display) in every app."
        }
        if modifiers == shiftKey {
            return "\(display) is also used while typing (for example, some input methods and browsers use it). Kickoff would take it over in every app."
        }
        return nil
    }

    var cocoaModifiers: NSEvent.ModifierFlags {
        var f: NSEvent.ModifierFlags = []
        if modifiers & controlKey != 0 { f.insert(.control) }
        if modifiers & optionKey != 0 { f.insert(.option) }
        if modifiers & shiftKey != 0 { f.insert(.shift) }
        if modifiers & cmdKey != 0 { f.insert(.command) }
        return f
    }

    var keyName: String {
        if let special = specialKeys[keyCode] { return special.name }
        return layoutCharacter?.uppercased() ?? "Key \(keyCode)"
    }

    /// For NSMenuItem.keyEquivalent (shown in the menu).
    var menuEquivalent: String {
        if let special = specialKeys[keyCode] { return special.equivalent }
        return layoutCharacter?.lowercased() ?? ""
    }

    var modifierSymbols: String {
        var s = ""
        if modifiers & controlKey != 0 { s += "⌃" }
        if modifiers & optionKey != 0 { s += "⌥" }
        if modifiers & shiftKey != 0 { s += "⇧" }
        if modifiers & cmdKey != 0 { s += "⌘" }
        return s
    }

    var display: String { modifierSymbols + keyName }

    /// The character this key types on the current ASCII-capable layout (works while a Chinese IME is active).
    private var layoutCharacter: String? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
        var deadKeys: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var length = 0
        let status = data.withUnsafeBytes { raw in
            UCKeyTranslate(raw.bindMemory(to: UCKeyboardLayout.self).baseAddress!, UInt16(keyCode),
                           UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                           OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys, chars.count, &length, &chars)
        }
        guard status == noErr, length > 0 else { return nil }
        let s = String(utf16CodeUnits: chars, count: length).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    /// True if an enabled macOS shortcut (Spotlight, Mission Control, input source, …) uses this combination.
    var isSystemShortcut: Bool {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr,
              let items = list?.takeRetainedValue() as? [[String: Any]] else { return false }
        return items.contains { item in
            (item[kHISymbolicHotKeyEnabled as String] as? Bool) == true &&
            (item[kHISymbolicHotKeyCode as String] as? Int) == keyCode &&
            // keep the fn/🌐 bit so e.g. fn-A (a system shortcut) doesn't match plain A
            ((item[kHISymbolicHotKeyModifiers as String] as? Int) ?? -1) & (modifierMask | Int(kEventKeyModifierFnMask)) == modifiers
        }
    }
}

final class HotKey {
    private var ref: EventHotKeyRef?
    private let id: UInt32
    private static var actions: [UInt32: () -> Void] = [:]

    /// One handler serves every HotKey and dispatches on the hot key id.
    private static let handler: Void = {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hotKeyID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            let id = hotKeyID.id
            DispatchQueue.main.async { HotKey.actions[id]?() }
            return noErr
        }, 1, &spec, nil, nil)
    }()

    init(id: UInt32, action: @escaping () -> Void) {
        self.id = id
        HotKey.actions[id] = action
        _ = HotKey.handler
    }

    /// Registers exclusively, so it fails if another app holds the combination exclusively.
    /// (Apps registering non-exclusively can't be detected by any public API.)
    func register(_ shortcut: Shortcut) -> Bool {
        unregister()
        let hotKeyID = EventHotKeyID(signature: OSType(0x4B43_4B31), id: id) // 'KCK1'
        let status = RegisterEventHotKey(UInt32(shortcut.keyCode), UInt32(shortcut.modifiers), hotKeyID,
                                         GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref)
        if status != noErr { ref = nil }
        return status == noErr
    }

    func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
    }
}

// MARK: - Desktop apps

/// The user's login shell, so the fallback `codex` command resolves as it does in Terminal.
func loginShell() -> String {
    if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell { return String(cString: shell) }
    return "/bin/zsh"
}

func showOpenError(_ opener: Opener, _ message: String) {
    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = "Couldn't open \(opener.name)"
    alert.informativeText = message
    alert.runModal()
}

/// Manages the optional dsh-kickoff plugin link for DeepSeek Harness Desktop.
enum DeepSeekPluginSetup {
    enum Status {
        case installed
        case skipped(String)
        case failed(String)
    }

    static func dshRoot(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        if let custom = ProcessInfo.processInfo.environment["DSH_HOME"], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return home.appendingPathComponent(".dsh", isDirectory: true)
    }

    static func dshDesktopCLI(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        let candidates = [
            URL(fileURLWithPath: "/Applications/DeepSeek Harness.app/Contents/Resources/runtime/cli/bin/dsh"),
            home.appendingPathComponent("Applications/DeepSeek Harness.app/Contents/Resources/runtime/cli/bin/dsh"),
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    static func bundledPluginURL() -> URL? {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("dsh-kickoff", isDirectory: true) else {
            return nil
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        return url
    }

    static func desktopProfileURL() -> URL {
        dshRoot().appendingPathComponent("profiles/desktop", isDirectory: true)
    }

    static func isLinkedToCurrentBundle() -> Bool {
        guard let plugin = bundledPluginURL() else { return false }
        let linkURL = desktopProfileURL().appendingPathComponent("node_modules/dsh-kickoff")
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: linkURL.path, isDirectory: &isDir) else { return false }
        let resolvedLink = linkURL.resolvingSymlinksInPath().standardizedFileURL
        let resolvedPlugin = plugin.resolvingSymlinksInPath().standardizedFileURL
        return resolvedLink.path == resolvedPlugin.path
    }

    static func canOfferMenuInstall() -> Bool {
        let packageJSON = desktopProfileURL().appendingPathComponent("package.json")
        return dshDesktopCLI() != nil
            && FileManager.default.fileExists(atPath: packageJSON.path)
            && bundledPluginURL() != nil
            && !isLinkedToCurrentBundle()
    }

    static func retireLegacyWebPlugin() {
        let fm = FileManager.default
        let root = dshRoot()
        let webProfile = root.appendingPathComponent("profiles/web", isDirectory: true)
        let pkgURL = webProfile.appendingPathComponent("package.json")
        if let data = try? Data(contentsOf: pkgURL),
           var pkg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if var dsh = pkg["dsh"] as? [String: Any],
               var profile = dsh["profile"] as? [String: Any],
               let bundles = profile["bundles"] as? [String],
               bundles.contains("dsh-kickoff") {
                profile["bundles"] = bundles.filter { $0 != "dsh-kickoff" }
                dsh["profile"] = profile
                pkg["dsh"] = dsh
                if let out = try? JSONSerialization.data(withJSONObject: pkg, options: [.prettyPrinted, .sortedKeys]) {
                    var withNewline = out
                    withNewline.append(0x0A)
                    try? withNewline.write(to: pkgURL, options: .atomic)
                }
            }
            let deps = pkg["dependencies"] as? [String: Any]
            if deps?["dsh-kickoff"] == nil {
                try? fm.removeItem(at: webProfile.appendingPathComponent("node_modules/dsh-kickoff"))
            }
        }
        try? fm.removeItem(at: root.appendingPathComponent("kickoff-web-url"))
    }

    static func install() -> Status {
        retireLegacyWebPlugin()
        guard let plugin = bundledPluginURL() else {
            return .failed("Bundled dsh-kickoff plugin is missing.")
        }
        let fm = FileManager.default
        let profile = desktopProfileURL()
        let pkgURL = profile.appendingPathComponent("package.json")
        guard let cli = dshDesktopCLI(), fm.fileExists(atPath: pkgURL.path) else {
            return .skipped("Open and quit DeepSeek Harness Desktop once, then use Install DeepSeek Harness Plugin in Kickoff's menu.")
        }
        let linkSpec = "link:\(plugin.path)"
        if runTool(cli.path, arguments: ["plugin", "--profile", "desktop", "add", "--offline", "--ignore-scripts", linkSpec]) == 0 {
            return .installed
        }
        // Fallback migration when an unrelated dependency blocks offline pnpm.
        if let data = try? Data(contentsOf: pkgURL),
           var pkg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           var deps = pkg["dependencies"] as? [String: Any],
           let existing = deps["dsh-kickoff"] as? String,
           existing.hasPrefix("link:"),
           existing.hasSuffix("Kickoff.app/Contents/Resources/dsh-kickoff") {
            do {
                deps["dsh-kickoff"] = linkSpec
                pkg["dependencies"] = deps
                var out = try JSONSerialization.data(withJSONObject: pkg, options: [.prettyPrinted, .sortedKeys])
                out.append(0x0A)
                try out.write(to: pkgURL, options: .atomic)
                let nodeModules = profile.appendingPathComponent("node_modules", isDirectory: true)
                try fm.createDirectory(at: nodeModules, withIntermediateDirectories: true)
                let symlink = nodeModules.appendingPathComponent("dsh-kickoff")
                try? fm.removeItem(at: symlink)
                try fm.createSymbolicLink(at: symlink, withDestinationURL: plugin)
                return .installed
            } catch {
                return .failed("Desktop plugin migration failed: \(error.localizedDescription)")
            }
        }
        return .failed("Desktop plugin setup failed. Quit DeepSeek Harness and try again.")
    }

    static func uninstall() {
        guard let plugin = bundledPluginURL() else { return }
        let linkURL = desktopProfileURL().appendingPathComponent("node_modules/dsh-kickoff")
        guard isLinkedToCurrentBundle() else { return }
        if let cli = dshDesktopCLI(),
           runTool(cli.path, arguments: ["plugin", "--profile", "desktop", "remove", "--offline", "dsh-kickoff"]) == 0 {
            return
        }
        let dest = linkURL.resolvingSymlinksInPath().standardizedFileURL
        let expected = plugin.resolvingSymlinksInPath().standardizedFileURL
        if dest.path == expected.path {
            try? FileManager.default.removeItem(at: linkURL)
        }
    }
}

/// The Desktop plugin reads and acknowledges these requests through its authenticated host.
func openInDeepSeek(_ folder: URL, completion: @escaping (String?) -> Void) {
    guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: deepseekBundleID) else {
        return completion("Install DeepSeek Harness Desktop and try again.")
    }
    let fm = FileManager.default
    let requests = fm.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/dev.kickoff.launcher/DeepSeek", isDirectory: true)
    let timestamp = Int64(Date().timeIntervalSince1970 * 1_000)
    let request = requests.appendingPathComponent("\(timestamp)-\(UUID().uuidString).request")
    do {
        try fm.createDirectory(at: requests, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data(folder.path.utf8).write(to: request, options: .atomic)
    } catch {
        return completion(error.localizedDescription)
    }

    let deadline = DispatchTime.now() + 60
    func checkAcknowledgement() {
        guard fm.fileExists(atPath: request.path) else { return completion(nil) }
        guard DispatchTime.now() < deadline else {
            try? fm.removeItem(at: request)
            return completion("DeepSeek Harness didn't open the folder. Check that the dsh-kickoff plugin is installed and enabled, then reopen the app and try again.")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { checkAcknowledgement() }
    }
    NSWorkspace.shared.open([URL(string: "dsh://open")!], withApplicationAt: app,
                            configuration: NSWorkspace.OpenConfiguration()) { _, error in
        DispatchQueue.main.async {
            if let error {
                try? fm.removeItem(at: request)
                completion(error.localizedDescription)
            } else {
                checkAcknowledgement()
            }
        }
    }
}

func openInCodex(_ folder: URL, completion: @escaping (String?) -> Void) {
    guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: codexBundleID) else {
        return completion("Install the Codex desktop app and try again.")
    }
    let cli = app.appendingPathComponent("Contents/Resources/codex-cli/bin/codex")
    let process = Process()
    if FileManager.default.isExecutableFile(atPath: cli.path) {
        process.executableURL = cli
        process.arguments = ["app", "--", folder.path]
    } else {
        process.executableURL = URL(fileURLWithPath: loginShell())
        process.arguments = ["-l", "-c", "exec codex app -- \"$1\"", "kickoff", folder.path]
    }
    process.currentDirectoryURL = folder
    process.standardInput = FileHandle.nullDevice
    process.terminationHandler = { process in
        DispatchQueue.main.async {
            let status = process.terminationStatus
            completion(status == 0 ? nil : "The codex app command exited with status \(status). Check that the Codex CLI is installed and up to date.")
        }
    }
    do {
        try process.run()
    } catch {
        completion(error.localizedDescription)
    }
}

/// Antigravity watches its local project directory and opens projects by ID.
func antigravityProjectLink(for folder: URL, in projects: URL) throws -> URL {
    let canonicalFolder = folder.resolvingSymlinksInPath().standardizedFileURL
    let digest = SHA256.hash(data: Data(canonicalFolder.path.utf8))
    let id = "kickoff-" + digest.map { String(format: "%02x", $0) }.joined()
    let file = projects.appendingPathComponent(id + ".json")
    let fm = FileManager.default
    if !fm.fileExists(atPath: file.path) {
        let project: [String: Any] = [
            "id": id,
            "name": folder.lastPathComponent,
            "projectResources": ["resources": [["folderUri": canonicalFolder.absoluteString]]],
        ]
        let data = try JSONSerialization.data(withJSONObject: project, options: [.prettyPrinted, .sortedKeys])
        try fm.createDirectory(at: projects, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try data.write(to: file, options: .atomic)
    }
    return URL(string: "antigravity://open?project=\(id)")!
}

private enum AntigravityLogState: Equatable {
    case waitingForNewSession, booting, authValid, rendererReady
}

private var antigravityColdLaunchToken: UInt64 = 0
private var antigravityColdLaunchActive = false
private var antigravityColdLaunchBaselineFirstLine: String?

private func firstLogLine(at url: URL) -> String? {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? handle.close() }
    guard let data = try? handle.read(upToCount: 512), !data.isEmpty else { return nil }
    let lineData = data.firstIndex(of: 0x0A).map { data[..<$0] } ?? data
    return String(decoding: lineData, as: UTF8.self)
}

private func antigravityLogState(at url: URL, previousFirstLine: String?) -> AntigravityLogState {
    guard let firstLine = firstLogLine(at: url), !firstLine.isEmpty, firstLine != previousFirstLine else {
        return .waitingForNewSession
    }
    guard let handle = try? FileHandle(forReadingFrom: url) else { return .waitingForNewSession }
    defer { try? handle.close() }
    guard let data = try? handle.read(upToCount: 262_144), !data.isEmpty else { return .waitingForNewSession }
    let text = String(decoding: data, as: UTF8.self)
    if text.split(separator: "\n").contains(where: { $0.contains("client=\"hub-renderer\"") && $0.contains("connected") }) {
        return .rendererReady
    }
    if text.contains("rpc=get_auth_status valid=true") {
        return .authValid
    }
    return .booting
}

func openInAntigravity(_ folder: URL, completion: @escaping (String?) -> Void) {
    let workspace = NSWorkspace.shared
    guard let app = workspace.urlForApplication(withBundleIdentifier: antigravityBundleID) else {
        return completion("Install the Antigravity desktop app and try again.")
    }
    let fm = FileManager.default
    let home = fm.homeDirectoryForCurrentUser
    let projects = home.appendingPathComponent(".gemini/config/projects", isDirectory: true)
    let link: URL
    do {
        link = try antigravityProjectLink(for: folder, in: projects)
    } catch {
        return completion(error.localizedDescription)
    }

    func sendDeepLink() {
        workspace.open([link], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            DispatchQueue.main.async { completion(error?.localizedDescription) }
        }
    }

    let running = NSRunningApplication.runningApplications(withBundleIdentifier: antigravityBundleID)
        .filter { !$0.isTerminated }
    if !running.isEmpty && !antigravityColdLaunchActive {
        return sendDeepLink()
    }

    // Launching Antigravity cold with an antigravity:// URL triggers a double-window race
    // and can drop the deep link before auth completes; launch bare and send the link once ready.
    antigravityColdLaunchToken += 1
    let token = antigravityColdLaunchToken
    let lsLog = home.appendingPathComponent("Library/Logs/Antigravity/language_server.log")
    if !antigravityColdLaunchActive {
        antigravityColdLaunchBaselineFirstLine = firstLogLine(at: lsLog)
        antigravityColdLaunchActive = true
    }
    let baselineFirstLine = antigravityColdLaunchBaselineFirstLine

    func finishColdLaunch() {
        antigravityColdLaunchActive = false
        antigravityColdLaunchBaselineFirstLine = nil
    }

    func waitForRenderer(runningApp: NSRunningApplication?) {
        let deadline = DispatchTime.now() + 12.0
        var authValidAt: DispatchTime?
        func poll() {
            guard antigravityColdLaunchToken == token else { return completion(nil) }
            if runningApp?.isTerminated == true {
                finishColdLaunch()
                return completion(nil)
            }
            switch antigravityLogState(at: lsLog, previousFirstLine: baselineFirstLine) {
            case .rendererReady:
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    guard antigravityColdLaunchToken == token else { return completion(nil) }
                    finishColdLaunch()
                    sendDeepLink()
                }
                return
            case .authValid:
                let now = DispatchTime.now()
                let since = authValidAt ?? now
                authValidAt = since
                if now >= since + 1.5 {
                    finishColdLaunch()
                    return sendDeepLink()
                }
            case .waitingForNewSession, .booting:
                break
            }
            if DispatchTime.now() >= deadline {
                finishColdLaunch()
                return sendDeepLink()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { poll() }
        }
        poll()
    }

    if running.isEmpty {
        workspace.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration()) { runningApp, error in
            DispatchQueue.main.async {
                guard antigravityColdLaunchToken == token else { return completion(nil) }
                if let error {
                    finishColdLaunch()
                    return completion(error.localizedDescription)
                }
                waitForRenderer(runningApp: runningApp)
            }
        }
    } else {
        waitForRenderer(runningApp: running.first)
    }
}

func openItem(_ item: URL, in opener: Opener, completion: @escaping (String?) -> Void) {
    switch opener {
    case .vscode:
        let workspace = NSWorkspace.shared
        guard let app = workspace.urlForApplication(withBundleIdentifier: vscodeBundleID) else {
            workspace.activateFileViewerSelecting([item])
            return completion(nil)
        }
        workspace.open([item], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            DispatchQueue.main.async { completion(error?.localizedDescription) }
        }
    case .deepseek: openInDeepSeek(item, completion: completion)
    case .codex: openInCodex(item, completion: completion)
    case .antigravity: openInAntigravity(item, completion: completion)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var hotKeys: [Opener: HotKey] = [:]
    private var hotKeyActive: [Opener: Bool] = [:]
    private var newTaskItems: [Opener: NSMenuItem] = [:]
    private var shortcutItems: [Opener: NSMenuItem] = [:]
    private var loginItem: NSMenuItem!
    private var dshPluginItem: NSMenuItem!
    private var baseItem: NSMenuItem!
    private var recentItem: NSMenuItem!
    private let finderQuickActions = FinderQuickActions()
    private let finderMenu = NSMenu(title: "Finder Quick Actions")

    func applicationDidFinishLaunching(_ note: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "folder.badge.plus", accessibilityDescription: "Kickoff")

        let menu = NSMenu()
        for opener in Opener.allCases {
            let item = menu.addItem(withTitle: "New Task in \(opener.name)…", action: #selector(newTaskFromMenu(_:)), keyEquivalent: "")
            item.tag = Int(opener.rawValue)
            newTaskItems[opener] = item
        }
        recentItem = menu.addItem(withTitle: "Recent Folders", action: nil, keyEquivalent: "")
        recentItem.submenu = NSMenu()
        let finderItem = menu.addItem(withTitle: "Finder Quick Actions", action: nil, keyEquivalent: "")
        finderItem.submenu = finderMenu
        finderMenu.autoenablesItems = false
        menu.addItem(.separator())
        baseItem = menu.addItem(withTitle: "", action: #selector(revealBase), keyEquivalent: "")
        menu.addItem(withTitle: "Choose Agent Folder…", action: #selector(chooseBase), keyEquivalent: "")
        for opener in Opener.allCases {
            let item = menu.addItem(withTitle: "", action: #selector(setShortcutFromMenu(_:)), keyEquivalent: "")
            item.tag = Int(opener.rawValue)
            shortcutItems[opener] = item
        }
        menu.addItem(withTitle: "Trash All Temp Folders Now", action: #selector(cleanupNow), keyEquivalent: "")
        loginItem = menu.addItem(withTitle: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        dshPluginItem = menu.addItem(withTitle: "Install DeepSeek Harness Plugin", action: #selector(installDeepSeekPluginFromMenu), keyEquivalent: "")
        dshPluginItem.isHidden = true
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.delegate = self
        statusItem.menu = menu

        for opener in Opener.allCases {
            hotKeys[opener] = HotKey(id: opener.rawValue) { [weak self] in self?.newTask(opener) }
        }
        resumeHotKeys()
        do {
            try finderQuickActions.installDefaults()
        } catch {
            showFinderActionError(error)
        }
        DispatchQueue.global(qos: .utility).async {
            try? installCleanupAgent()
        }
    }

    /// Registers every shortcut that isn't registered, from the saved settings.
    private func resumeHotKeys() {
        for opener in Opener.allCases where hotKeyActive[opener] != true {
            hotKeyActive[opener] = hotKeys[opener]!.register(.saved(for: opener))
        }
    }

    @objc func newTaskFromMenu(_ sender: NSMenuItem) { newTask(Opener(rawValue: UInt32(sender.tag))!) }

    func newTask(_ opener: Opener) {
        guard let base = baseDirectory() ?? promptForBase() else { return }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.icon = NSImage(systemSymbolName: "folder.badge.plus", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 48, weight: .regular))
        alert.messageText = "Kickoff a New Task in \(opener.name)"
        alert.informativeText = "Task name (leave empty for a temp folder, removed at 5:00 AM unless renamed):"
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.placeholderString = "e.g. paper-rebuttal"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            let folder = try makeTaskFolder(in: base, taskName: field.stringValue)
            open(folder, in: opener)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    private func open(_ folder: URL, in opener: Opener) {
        rememberRecent(folder)
        openItem(folder, in: opener) { message in
            if let message { showOpenError(opener, message) }
        }
    }

    private func promptForBase() -> URL? {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.message = "Choose the folder where agent task folders are created"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use This Folder"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        UserDefaults.standard.set(url.path, forKey: baseDirKey)
        return url
    }

    @objc func openRecent(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { open(url, in: .vscode) }
    }

    @objc func clearRecent() { UserDefaults.standard.removeObject(forKey: recentKey) }

    private func refreshRecentMenu() {
        let sub = recentItem.submenu!
        sub.removeAllItems()
        let recents = recentFolders()
        recentItem.isEnabled = !recents.isEmpty
        for url in recents {
            let item = sub.addItem(withTitle: url.lastPathComponent, action: #selector(openRecent(_:)), keyEquivalent: "")
            item.representedObject = url
            item.toolTip = (url.path as NSString).abbreviatingWithTildeInPath
        }
        if !recents.isEmpty {
            sub.addItem(.separator())
            sub.addItem(withTitle: "Clear Menu", action: #selector(clearRecent), keyEquivalent: "")
        }
    }

    private func refreshFinderMenu() {
        finderMenu.removeAllItems()
        for opener in Opener.allCases {
            let status = finderQuickActions.status(for: opener)
            let title = opener.finderActionName + (status == .external ? " (Installed Outside Kickoff)" : "")
            let item = finderMenu.addItem(withTitle: title, action: #selector(toggleFinderAction(_:)), keyEquivalent: "")
            item.tag = Int(opener.rawValue)
            item.target = self
            item.state = status == .managed ? .on : status == .absent ? .off : .mixed
            item.isEnabled = status != .external
        }
        finderMenu.addItem(.separator())
        let settings = finderMenu.addItem(withTitle: "Finder Extension Settings…", action: #selector(openFinderSettings), keyEquivalent: "")
        settings.target = self
    }

    @objc func toggleFinderAction(_ sender: NSMenuItem) {
        guard let opener = Opener(rawValue: UInt32(sender.tag)) else { return }
        do {
            try finderQuickActions.setInstalled(sender.state != .on, for: opener)
        } catch {
            showFinderActionError(error)
        }
    }

    @objc func openFinderSettings() {
        let pane: String
        if #available(macOS 15, *) {
            pane = "com.apple.LoginItems-Settings.extension"
        } else {
            pane = "com.apple.ExtensionsPreferences"
        }
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:" + pane)!)
    }

    private func showFinderActionError(_ error: Error) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert(error: error)
        alert.messageText = "Couldn't update Finder Quick Actions"
        alert.runModal()
    }

    @objc func chooseBase() { _ = promptForBase() }

    @objc func revealBase() {
        if let base = baseDirectory() { NSWorkspace.shared.open(base) }
    }

    @objc func setShortcutFromMenu(_ sender: NSMenuItem) { setShortcut(Opener(rawValue: UInt32(sender.tag))!) }

    func setShortcut(_ opener: Opener) {
        let current = Shortcut.saved(for: opener)
        // Pause every shortcut, so pressing one records it instead of firing it.
        hotKeys.values.forEach { $0.unregister() }
        hotKeyActive.removeAll()
        defer { resumeHotKeys() }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.icon = NSImage(systemSymbolName: "keyboard", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 48, weight: .regular))
        alert.messageText = "Set Shortcut for New Task in \(opener.name)"
        alert.informativeText = """
            Press the new key combination: ⌘, ⌥ or ⌃ with any key, ⇧ with Space, Tab or an arrow, or an F-key alone.

            If the modifiers appear below but the full combination doesn't, macOS or another app \
            already uses it. Try a different one.
            """
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Reset to \(opener.defaultShortcut.display)")
        let label = NSTextField(labelWithString: current.display)
        label.font = .systemFont(ofSize: 24, weight: .medium)
        label.alignment = .center
        label.frame = NSRect(x: 0, y: 0, width: 260, height: 34)
        alert.accessoryView = label

        var candidate = current
        var holdingModifiers = false
        let monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            let pressed = Shortcut(event: event)
            if event.type == .flagsChanged {
                // Live feedback while modifiers are held, so it's clear the recorder is listening.
                if pressed.modifiers != 0 {
                    label.stringValue = pressed.modifierSymbols + "…"
                    holdingModifiers = true
                } else if holdingModifiers { // released without pressing a key
                    label.stringValue = candidate.display
                    holdingModifiers = false
                }
                return event
            }
            holdingModifiers = false
            if pressed.isUsable {
                candidate = pressed
                label.stringValue = pressed.display
                return nil
            }
            // Plain Return / Esc keep working as Save / Cancel.
            if pressed.modifiers == 0 && (pressed.keyCode == kVK_Return || pressed.keyCode == kVK_Escape) { return event }
            NSSound.beep()
            label.stringValue = pressed.modifiers == shiftKey ? "⇧ + letter blocks typing" : "Add ⌘, ⌥ or ⌃"
            return nil
        }
        let response = alert.runModal()
        if let monitor { NSEvent.removeMonitor(monitor) }

        switch response {
        case .alertFirstButtonReturn: apply(candidate, previous: current, for: opener)
        case .alertThirdButtonReturn: apply(opener.defaultShortcut, previous: current, for: opener)
        default: break
        }
    }

    /// Validates and registers `shortcut`; on a problem, explains it and reopens the recorder.
    private func apply(_ shortcut: Shortcut, previous: Shortcut, for opener: Opener) {
        func reject(_ message: String) {
            let alert = NSAlert()
            alert.messageText = "\(shortcut.display) can't be used"
            alert.informativeText = message
            alert.runModal()
            setShortcut(opener)
        }

        if let other = Opener.allCases.first(where: { $0 != opener && Shortcut.saved(for: $0) == shortcut }) {
            return reject("It is already the shortcut for New Task in \(other.name).")
        }
        if shortcut != previous {
            if shortcut.isSystemShortcut {
                return reject("It is already a macOS shortcut. Pick another one, or turn that one off in System Settings › Keyboard › Keyboard Shortcuts.")
            }
            if let warning = shortcut.takeoverWarning {
                let alert = NSAlert()
                alert.messageText = "Use \(shortcut.display)?"
                alert.informativeText = warning
                alert.addButton(withTitle: "Use Anyway")
                alert.addButton(withTitle: "Choose Another")
                if alert.runModal() != .alertFirstButtonReturn {
                    return setShortcut(opener)
                }
            }
        }
        guard hotKeys[opener]!.register(shortcut) else {
            return reject("Another app has reserved it. Pick another one.")
        }
        hotKeyActive[opener] = true
        shortcut.save(for: opener)
    }

    @objc func cleanupNow() { cleanupTempFolders(all: true) }

    @objc func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc func installDeepSeekPluginFromMenu() {
        DispatchQueue.global(qos: .userInitiated).async {
            let status = DeepSeekPluginSetup.install()
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                switch status {
                case .installed:
                    alert.messageText = "DeepSeek Harness Plugin Installed"
                    alert.informativeText = "Reopen DeepSeek Harness to load the plugin."
                case .skipped(let message):
                    alert.messageText = "DeepSeek Harness Plugin Skipped"
                    alert.informativeText = message
                case .failed(let message):
                    alert.messageText = "Couldn't Install DeepSeek Harness Plugin"
                    alert.informativeText = message
                }
                alert.runModal()
            }
        }
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusItem.menu else { return }
        refreshRecentMenu()
        refreshFinderMenu()
        baseItem.title = "Folder: " + (baseDirectory().map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? "(not set)")
        baseItem.isEnabled = baseDirectory() != nil
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        dshPluginItem.isHidden = !DeepSeekPluginSetup.canOfferMenuInstall()

        for opener in Opener.allCases {
            let shortcut = Shortcut.saved(for: opener)
            let active = hotKeyActive[opener] == true
            newTaskItems[opener]!.keyEquivalent = active ? shortcut.menuEquivalent : ""
            newTaskItems[opener]!.keyEquivalentModifierMask = shortcut.cocoaModifiers
            shortcutItems[opener]!.title = "Set \(opener.name) Shortcut…"
                + (active ? "" : " (\(shortcut.display) is taken by another app)")
        }
    }
}

// MARK: - Entry point

func runFinderOpen(_ arguments: ArraySlice<String>) -> Never {
    guard let name = arguments.first,
          let opener = Opener.allCases.first(where: { $0.finderActionName == name }),
          arguments.count > 1 else {
        fputs("Usage: Kickoff --open-in NAME PATH…\n", stderr)
        exit(2)
    }
    let fileManager = FileManager.default
    let paths = arguments.dropFirst()
    var items: [URL] = []
    for path in paths {
        var isDirectory: ObjCBool = false
        guard path.hasPrefix("/"), fileManager.fileExists(atPath: path, isDirectory: &isDirectory),
              opener == .vscode || isDirectory.boolValue else {
            fputs("Cannot open this Finder item in \(opener.name): \(path)\n", stderr)
            exit(1)
        }
        items.append(URL(fileURLWithPath: path, isDirectory: isDirectory.boolValue))
    }

    var remaining = items.makeIterator()
    func openNext() {
        guard let item = remaining.next() else { exit(0) }
        openItem(item, in: opener) { message in
            if let message {
                fputs("Couldn't open \(opener.name): \(message)\n", stderr)
                exit(1)
            }
            DispatchQueue.main.async { openNext() }
        }
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    DispatchQueue.main.async { openNext() }
    app.run()
    exit(1)
}

let arguments = CommandLine.arguments.dropFirst()
if let command = arguments.first {
    switch command {
    case "--cleanup":
        cleanupTempFolders()
        exit(0)
    case "--open-in":
        runFinderOpen(arguments.dropFirst())
    case "--install-finder-actions", "--uninstall-finder-actions":
        do {
            let finderQuickActions = FinderQuickActions()
            if command == "--install-finder-actions" {
                try finderQuickActions.installDefaults(forceEnableInPBS: true, synchronousRefresh: true)
            } else {
                try finderQuickActions.uninstall(synchronousRefresh: true)
            }
            exit(0)
        } catch {
            fputs("Couldn't update Finder Quick Actions: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    case "--setup":
        do {
            try FinderQuickActions().installDefaults(forceEnableInPBS: true, synchronousRefresh: true)
            if let executable = Bundle.main.executableURL {
                try installCleanupAgent(executable: executable)
            }
        } catch {
            fputs("Setup failed: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
        switch DeepSeekPluginSetup.install() {
        case .installed:
            print("DeepSeek Harness plugin installed. Reopen DeepSeek Harness to load it.")
        case .skipped(let message):
            print(message)
        case .failed(let message):
            fputs("\(message)\n", stderr)
        }
        exit(0)
    case "--uninstall-all":
        try? FinderQuickActions().uninstall(synchronousRefresh: true)
        uninstallCleanupAgent()
        DeepSeekPluginSetup.uninstall()
        let support = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/\(bundleID)/DeepSeek", isDirectory: true)
        try? FileManager.default.removeItem(at: support)
        UserDefaults.standard.removePersistentDomain(forName: bundleID)
        exit(0)
    default:
        break
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
