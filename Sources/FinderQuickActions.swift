import Cocoa

extension Opener {
    var finderActionName: String {
        switch self {
        case .vscode: return "Open in VS Code"
        case .deepseek: return "Open in DeepSeek App"
        case .codex: return "Open in ChatGPT (Codex)"
        case .antigravity: return "Open in Antigravity"
        }
    }
}

struct FinderQuickActions {
    enum Status {
        case absent, managed, legacy, external
    }

    private static let managedKey = "KickoffManagedFinderQuickAction"
    private static let disabledKey = "DisabledFinderQuickActions"
    let home: URL
    let app: Bundle
    let defaults: UserDefaults
    let pbsSuiteName: String

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         app: Bundle = .main, defaults: UserDefaults = .standard,
         pbsSuiteName: String = "pbs") {
        self.home = home
        self.app = app
        self.defaults = defaults
        self.pbsSuiteName = pbsSuiteName
    }

    private func resolvedExecutableURL() -> URL? {
        guard let executable = app.executableURL else { return nil }
        if executable.path.contains("/AppTranslocation/") {
            let installed = URL(fileURLWithPath: "/Applications/Kickoff.app/Contents/MacOS/Kickoff")
            return FileManager.default.isExecutableFile(atPath: installed.path) ? installed : nil
        }
        return executable
    }

    private func serviceKey(for opener: Opener) -> String {
        "(null) - \(opener.finderActionName) - runWorkflowAsService"
    }

    private func enableInPBS(for opener: Opener, force: Bool) -> Bool {
        guard let pbs = UserDefaults(suiteName: pbsSuiteName) else { return false }
        var status = pbs.dictionary(forKey: "NSServicesStatus") ?? [:]
        let key = serviceKey(for: opener)
        let previousEntry = status[key]
        var entry = previousEntry as? [String: Any] ?? [:]
        var modes = entry["presentation_modes"] as? [String: Any] ?? [:]
        if !force && modes["FinderPreview"] != nil { return false }

        modes["ContextMenu"] = true
        modes["FinderPreview"] = true
        modes["ServicesMenu"] = true
        if modes["TouchBar"] == nil {
            modes["TouchBar"] = false
        }
        entry["presentation_modes"] = modes
        if (entry["enabled_context_menu"] as? Bool) == false {
            entry.removeValue(forKey: "enabled_context_menu")
        }
        if (entry["enabled_services_menu"] as? Bool) == false {
            entry.removeValue(forKey: "enabled_services_menu")
        }
        if let previousDict = previousEntry as? [String: Any],
           NSDictionary(dictionary: previousDict).isEqual(to: entry) {
            return false
        }
        status[key] = entry
        pbs.set(status, forKey: "NSServicesStatus")
        pbs.synchronize()
        return true
    }

    private func removeFromPBS(for opener: Opener) -> Bool {
        guard let pbs = UserDefaults(suiteName: pbsSuiteName) else { return false }
        let key = serviceKey(for: opener)
        var changed = false
        if var status = pbs.dictionary(forKey: "NSServicesStatus"), status.removeValue(forKey: key) != nil {
            pbs.set(status, forKey: "NSServicesStatus")
            changed = true
        }
        let orderingKey = "SERVICE-\(key)"
        if var ordering = pbs.dictionary(forKey: "FinderOrdering"), ordering.removeValue(forKey: orderingKey) != nil {
            pbs.set(ordering, forKey: "FinderOrdering")
            changed = true
        }
        if changed {
            pbs.synchronize()
        }
        return changed
    }

    private func refreshServices(synchronous: Bool) {
        guard pbsSuiteName == "pbs" else { return }
        NSUpdateDynamicServices()
        let runPBS = {
            for flag in ["-flush", "-update"] {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/System/Library/CoreServices/pbs")
                process.arguments = [flag]
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                try? process.run()
                process.waitUntilExit()
            }
        }
        if synchronous {
            runPBS()
        } else {
            DispatchQueue.global(qos: .utility).async(execute: runPBS)
        }
    }

    private func workflow(for opener: Opener) -> URL {
        home.appendingPathComponent("Library/Services/\(opener.finderActionName).workflow", isDirectory: true)
    }

    func status(for opener: Opener) -> Status {
        let url = workflow(for: opener)
        guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        let info = try? readPlist(contents.appendingPathComponent("Info.plist"))
        if info?[Self.managedKey] as? String == opener.finderActionName { return .managed }

        // Only adopt the known single-action workflows used by earlier setups.
        guard let services = info?["NSServices"] as? [[String: Any]], services.count == 1,
              services[0]["NSMessage"] as? String == "runWorkflowAsService",
              (services[0]["NSRequiredContext"] as? [String: String])?["NSApplicationIdentifier"] == "com.apple.finder",
              (services[0]["NSMenuItem"] as? [String: String])?["default"] == opener.finderActionName,
              let document = try? readPlist(contents.appendingPathComponent("document.wflow")),
              let actions = document["actions"] as? [[String: Any]], actions.count == 1,
              let action = actions[0]["action"] as? [String: Any],
              let parameters = action["ActionParameters"] as? [String: Any] else { return .external }

        let actionID = action["BundleIdentifier"] as? String
        let applicationPath = parameters["appPath"] as? String
        if actionID == "com.apple.Automator.OpenFinderItems" {
            if opener == .vscode && applicationPath == "/Applications/Visual Studio Code.app" { return .legacy }
            if opener == .antigravity && applicationPath == "/Applications/Antigravity IDE.app" { return .legacy }
        }
        if actionID == "com.apple.Automator.RunScript", let source = parameters["source"] as? String {
            switch opener {
            case .codex where source.contains("/usr/bin/open -b com.openai.codex "):
                return .legacy
            case .deepseek where source.contains("dev.kickoff.launcher/DeepSeek") && source.contains("dsh://open"):
                return .legacy
            case .antigravity where source.contains(".gemini/config/projects") && source.contains("antigravity://open?project="):
                return .legacy
            default:
                break
            }
        }
        return .external
    }

    func installDefaults(forceEnableInPBS: Bool = false, synchronousRefresh: Bool = false) throws {
        guard resolvedExecutableURL() != nil else { return }
        let disabled = defaults.stringArray(forKey: Self.disabledKey) ?? []
        var changed = false
        for opener in Opener.allCases where !disabled.contains(opener.finderActionName) {
            if try install(opener, forceEnableInPBS: forceEnableInPBS) { changed = true }
        }
        if changed || forceEnableInPBS {
            refreshServices(synchronous: synchronousRefresh)
        }
    }

    func setInstalled(_ installed: Bool, for opener: Opener) throws {
        let changed = installed ? try install(opener, forceEnableInPBS: true) : try remove(opener)
        var disabled = Set(defaults.stringArray(forKey: Self.disabledKey) ?? [])
        if installed { disabled.remove(opener.finderActionName) } else { disabled.insert(opener.finderActionName) }
        defaults.set(disabled.sorted(), forKey: Self.disabledKey)
        if changed { refreshServices(synchronous: false) }
    }

    func uninstall(synchronousRefresh: Bool = false) throws {
        var changed = false
        for opener in Opener.allCases {
            if try remove(opener) { changed = true }
        }
        if changed { refreshServices(synchronous: synchronousRefresh) }
    }

    private func install(_ opener: Opener, forceEnableInPBS: Bool) throws -> Bool {
        let previous = status(for: opener)
        guard previous != .external else { return false }

        let name = opener.finderActionName
        let bundle = workflow(for: opener)
        let contents = bundle.appendingPathComponent("Contents", isDirectory: true)
        let info: [String: Any] = [
            Self.managedKey: name,
            "NSServices": [[
                "NSBackgroundColorName": "background",
                "NSIconName": "NSActionTemplate",
                "NSMenuItem": ["default": name],
                "NSMessage": "runWorkflowAsService",
                "NSRequiredContext": ["NSApplicationIdentifier": "com.apple.finder"],
                "NSSendFileTypes": [opener == .vscode ? "public.item" : "public.folder"],
            ]],
        ]
        let infoData = try plistData(info)
        let documentData = try workflowDocument(for: opener)
        var workflowChanged = false
        if previous != .managed ||
           (try? Data(contentsOf: contents.appendingPathComponent("Info.plist"))) != infoData ||
           (try? Data(contentsOf: contents.appendingPathComponent("document.wflow"))) != documentData {
            let fm = FileManager.default
            let services = bundle.deletingLastPathComponent()
            try fm.createDirectory(at: services, withIntermediateDirectories: true)
            let staging = services.appendingPathComponent(".kickoff-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: staging) }
            let stagedBundle = staging.appendingPathComponent(bundle.lastPathComponent, isDirectory: true)
            let stagedContents = stagedBundle.appendingPathComponent("Contents", isDirectory: true)
            try fm.createDirectory(at: stagedContents, withIntermediateDirectories: true)
            try infoData.write(to: stagedContents.appendingPathComponent("Info.plist"))
            try documentData.write(to: stagedContents.appendingPathComponent("document.wflow"))

            if previous == .legacy {
                let backups = home.appendingPathComponent("Library/Application Support/dev.kickoff.launcher/Finder Quick Action Backups", isDirectory: true)
                try fm.createDirectory(at: backups, withIntermediateDirectories: true)
                var backup = backups.appendingPathComponent(bundle.lastPathComponent)
                if fm.fileExists(atPath: backup.path) {
                    backup = backups.appendingPathComponent("\(name) (\(UUID().uuidString)).workflow")
                }
                try fm.copyItem(at: bundle, to: backup)
            }
            if previous == .absent {
                try fm.moveItem(at: stagedBundle, to: bundle)
            } else {
                _ = try fm.replaceItemAt(bundle, withItemAt: stagedBundle, options: .usingNewMetadataOnly)
            }
            workflowChanged = true
        }
        let pbsChanged = enableInPBS(for: opener, force: forceEnableInPBS || previous == .absent || previous == .legacy)
        return workflowChanged || pbsChanged
    }

    private func remove(_ opener: Opener) throws -> Bool {
        guard status(for: opener) == .managed else { return false }
        try FileManager.default.removeItem(at: workflow(for: opener))
        _ = removeFromPBS(for: opener)
        return true
    }

    private func workflowDocument(for opener: Opener) throws -> Data {
        guard let template = app.url(forResource: "FinderQuickAction", withExtension: "wflow"),
              let executable = resolvedExecutableURL() else { throw CocoaError(.fileNoSuchFile) }
        var document = try readPlist(template)
        guard var actions = document["actions"] as? [[String: Any]], actions.count == 1,
              var action = actions[0]["action"] as? [String: Any],
              var metadata = document["workflowMetaData"] as? [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
        let fileType = "com.apple.Automator.fileSystemObject" + (opener == .vscode ? "" : ".folder")
        metadata["inputTypeIdentifier"] = fileType
        metadata["serviceInputTypeIdentifier"] = fileType
        document["workflowMetaData"] = metadata
        let source = """
            on run {input, parameters}
                set commandLine to (quoted form of \(appleScriptString(executable.path))) & " --open-in " & (quoted form of \(appleScriptString(opener.finderActionName)))
                repeat with selectedItem in input
                    set commandLine to commandLine & " " & quoted form of (POSIX path of (selectedItem as alias))
                end repeat
                if input is not {} then do shell script commandLine
                return input
            end run
            """
        action["ActionParameters"] = ["source": source]
        actions[0]["action"] = action
        document["actions"] = actions
        return try plistData(document)
    }

    private func appleScriptString(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private func readPlist(_ url: URL) throws -> [String: Any] {
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        guard let dictionary = plist as? [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
        return dictionary
    }

    private func plistData(_ plist: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }
}
