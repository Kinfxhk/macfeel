// Backend.swift — how macfeel actually writes preferences.
//
// Two implementations, chosen by entitlement at build time:
//   CLIBackend  — spawns /usr/bin/defaults, can also restart Dock/Finder.
//                 Used by the Developer ID build (no sandbox).
//   CFBackend   — pure CFPreferences, works inside App Sandbox *with* the
//                 temporary-exception entitlement. Cannot signal other apps.
//
// Measured on macOS 27.2: a sandboxed app without the exception writes into its
// own container and reads the value back happily — the real plist never changes.
// So never judge success by the write call; read the domain again.

import Foundation
import AppKit

struct PreferencesError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

protocol PreferencesBackend {
    /// Can this build restart Dock / Finder / the menu bar?
    var canRestartShell: Bool { get }
    var name: String { get }

    /// nil means the export failed. An empty dictionary is a valid snapshot.
    func exportDomain(_ domain: String) -> [String: Any]?
    func write(_ tweak: Tweak, _ value: TweakValue) throws
    func delete(_ tweak: Tweak) throws
    /// Returns true when the process was actually restarted.
    func restart(_ hint: String) -> Bool
}

// MARK: - Developer ID build

final class CLIBackend: PreferencesBackend {
    let canRestartShell = true
    var name: String { "defaults" }

    private let defaults: String

    init(defaults: String = "/usr/bin/defaults") { self.defaults = defaults }

    func exportDomain(_ domain: String) -> [String: Any]? {
        let args = domain == ".GlobalPreferences" ? ["export", "-g", "-"] : ["export", domain, "-"]
        guard let data = try? run(args, export: true) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }

    func write(_ tweak: Tweak, _ value: TweakValue) throws {
        var args = ["write", tweak.isGlobal ? "-g" : tweak.domain, tweak.key]
        args += value.defaultsArguments
        try run(args)
    }

    func delete(_ tweak: Tweak) throws {
        try run(["delete", tweak.isGlobal ? "-g" : tweak.domain, tweak.key])
    }

    func restart(_ hint: String) -> Bool {
        let bundle: String
        switch hint {
        case "dock": bundle = "com.apple.dock"
        case "finder": bundle = "com.apple.finder"
        case "uiserver": bundle = "com.apple.systemuiserver"
        default: return false
        }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first else { return false }
        return app.terminate()
    }

    @discardableResult
    private func run(_ args: [String], export: Bool = false) throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: defaults)
        p.arguments = args
        // Only one stream is needed. A second undrained pipe can block defaults.
        let pipe = Pipe()
        p.standardOutput = export ? pipe : FileHandle.nullDevice
        p.standardError = export ? FileHandle.nullDevice : pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            let detail = export ? "" : String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw PreferencesError(message: detail.isEmpty ? "defaults failed (\(p.terminationStatus))" : detail)
        }
        return data
    }
}

// MARK: - Mac App Store build

final class CFBackend: PreferencesBackend {
    let canRestartShell = false
    var name: String { "CFPreferences" }

    private func appID(_ tweak: Tweak) -> CFString {
        tweak.isGlobal ? kCFPreferencesAnyApplication : (tweak.domain as CFString)
    }

    func exportDomain(_ domain: String) -> [String: Any]? {
        let app = domain == ".GlobalPreferences" ? kCFPreferencesAnyApplication : (domain as CFString)
        return CFPreferencesCopyMultiple(nil, app, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String: Any]
    }

    func write(_ tweak: Tweak, _ value: TweakValue) throws {
        CFPreferencesSetValue(tweak.key as CFString, value.preferencesObject as CFTypeRef,
                              appID(tweak), kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        try synchronize(tweak)
    }

    func delete(_ tweak: Tweak) throws {
        CFPreferencesSetValue(tweak.key as CFString, nil, appID(tweak),
                              kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        try synchronize(tweak)
    }

    private func synchronize(_ tweak: Tweak) throws {
        if !CFPreferencesSynchronize(appID(tweak), kCFPreferencesCurrentUser, kCFPreferencesAnyHost) {
            throw PreferencesError(message: "CFPreferencesSynchronize failed for \(tweak.key)")
        }
    }

    func restart(_ hint: String) -> Bool { false }
}

enum BackendFactory {
    static var isSandboxed: Bool {
        NSHomeDirectory().contains("/Library/Containers/")
    }

    static func make() -> PreferencesBackend {
        isSandboxed ? CFBackend() : CLIBackend()
    }
}
