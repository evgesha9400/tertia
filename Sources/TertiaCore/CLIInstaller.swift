import Darwin
import Foundation

public enum CLIInstallStatus: Equatable, Sendable {
    case notInstalled
    case installed(linkURL: URL, targetURL: URL, isCurrent: Bool)

    public var isInstalled: Bool { if case .installed = self { true } else { false } }
    public var isCurrent: Bool { if case .installed(_, _, let current) = self { current } else { false } }
    public var linkURL: URL? { if case .installed(let url, _, _) = self { url } else { nil } }
}

public enum CLIInstallerError: Error, LocalizedError, Equatable, Sendable {
    case helperNotFound
    case nonTertiaFileExists(URL)
    case directoryNotWritable(URL)
    case operationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .helperNotFound: "Tertia.app CLI helper was not found."
        case .nonTertiaFileExists(let url): "An unrelated file already exists at \(url.path)."
        case .directoryNotWritable(let url): "Directory is not writable: \(url.path)."
        case .operationFailed(let message): message
        }
    }
}

/// Manages installing and removing the `tertia` symlink on `PATH`.
public struct CLIInstaller: Sendable {
    public let helperURL: URL?
    public let searchDirectories: [URL]
    public let commandName: String

    public init(helperURL: URL?, searchDirectories: [URL], commandName: String = "tertia") {
        self.helperURL = helperURL; self.searchDirectories = searchDirectories; self.commandName = commandName
    }

    public static var live: CLIInstaller { CLIInstaller(helperURL: defaultHelperURL(), searchDirectories: defaultSearchDirectories()) }

    public static func defaultSearchDirectories(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        [
            homeDirectory.appendingPathComponent(".local/bin", isDirectory: true),
            homeDirectory.appendingPathComponent("bin", isDirectory: true),
            URL(fileURLWithPath: "/usr/local/bin", isDirectory: true),
            URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true),
        ]
    }

    public static func defaultHelperURL(bundleURL: URL = Bundle.main.bundleURL, homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        let bundleCandidate = bundleURL.pathExtension == "app" ? [bundleURL.appendingPathComponent("Contents/Helpers/tertia")] : []
        let candidates = bundleCandidate + [
            homeDirectory.appendingPathComponent("Applications/Tertia.app/Contents/Helpers/tertia"),
            URL(fileURLWithPath: "/Applications/Tertia.app/Contents/Helpers/tertia"),
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    public static func displayPath(_ url: URL, homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
        let home = homeDirectory.standardizedFileURL.path, path = url.standardizedFileURL.path
        return path == home ? "~" : (path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path)
    }

    public static func isDirectoryInPATH(_ dir: URL, pathEnv: String? = ProcessInfo.processInfo.environment["PATH"]) -> Bool {
        let target = dir.resolvingSymlinksInPath().standardizedFileURL.path
        return (pathEnv ?? "").split(separator: ":").contains { URL(fileURLWithPath: String($0)).resolvingSymlinksInPath().standardizedFileURL.path == target }
    }

    public func status(in directory: URL? = nil) -> CLIInstallStatus {
        var stale: CLIInstallStatus?
        for dir in directory.map({ [$0] }) ?? searchDirectories {
            guard let target = managedTarget(at: dir.appendingPathComponent(commandName)) else { continue }
            let linkURL = dir.appendingPathComponent(commandName)
            let current = helperURL.map { canonical($0) == canonical(target) } ?? false
            let entry = CLIInstallStatus.installed(linkURL: linkURL, targetURL: target, isCurrent: current)
            if current { return entry }
            if stale == nil { stale = entry }
        }
        return stale ?? .notInstalled
    }

    public func install(in directory: URL? = nil) throws -> (linkURL: URL, targetURL: URL, replaced: Bool) {
        guard let target = helperURL, FileManager.default.fileExists(atPath: target.path) else { throw CLIInstallerError.helperNotFound }
        let destDir = try resolveInstallDirectory(explicit: directory)
        let linkURL = destDir.appendingPathComponent(commandName)
        let existed = lstatExists(linkURL)
        if existed, managedTarget(at: linkURL) == nil { throw CLIInstallerError.nonTertiaFileExists(linkURL) }

        let tmp = destDir.appendingPathComponent(".\(commandName).tmp.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString)")
        do { try FileManager.default.createSymbolicLink(atPath: tmp.path, withDestinationPath: target.standardizedFileURL.path) }
        catch { throw CLIInstallerError.operationFailed(error.localizedDescription) }
        if Darwin.rename(tmp.path, linkURL.path) != 0 {
            let code = errno; try? FileManager.default.removeItem(at: tmp)
            throw CLIInstallerError.operationFailed(String(cString: Darwin.strerror(code)))
        }
        return (linkURL, target, existed)
    }

    public func uninstall(in directory: URL? = nil) throws -> [URL] {
        var removed: [URL] = []
        for dir in directory.map({ [$0] }) ?? searchDirectories {
            let linkURL = dir.appendingPathComponent(commandName)
            guard lstatExists(linkURL) else { continue }
            guard managedTarget(at: linkURL) != nil else {
                if directory != nil { throw CLIInstallerError.nonTertiaFileExists(linkURL) }
                continue
            }
            try FileManager.default.removeItem(at: linkURL); removed.append(linkURL)
        }
        return removed
    }

    private func resolveInstallDirectory(explicit: URL?) throws -> URL {
        if let explicit { return try ensureWritableDirectory(explicit) }
        if let existing = searchDirectories.first(where: { managedTarget(at: $0.appendingPathComponent(commandName)) != nil && isWritableDir($0) }) { return existing }
        if let writable = searchDirectories.first(where: { isWritableDir($0) }) { return writable }
        guard let fallback = searchDirectories.first else { throw CLIInstallerError.directoryNotWritable(URL(fileURLWithPath: "/")) }
        return try ensureWritableDirectory(fallback)
    }

    private func ensureWritableDirectory(_ dir: URL) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard isWritableDir(dir) else { throw CLIInstallerError.directoryNotWritable(dir) }
        return dir
    }

    private func isWritableDir(_ dir: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir) && isDir.boolValue && Darwin.access(dir.path, W_OK | X_OK) == 0
    }

    private func lstatExists(_ url: URL) -> Bool { var st = Darwin.stat(); return Darwin.lstat(url.path, &st) == 0 }

    private func managedTarget(at linkURL: URL) -> URL? {
        guard let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: linkURL.path) else { return nil }
        let resolved = URL(fileURLWithPath: dest, relativeTo: linkURL.deletingLastPathComponent()).standardizedFileURL
        if let helperURL, canonical(resolved) == canonical(helperURL) { return resolved }
        let p = resolved.path
        return (p.hasSuffix("/Tertia.app/Contents/Helpers/tertia") || p.hasSuffix("/Tertia.app/Contents/MacOS/Tertia")) ? resolved : nil
    }

    private func canonical(_ url: URL) -> String {
        url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).standardizedFileURL.path
    }
}
