import Foundation
import Darwin

// Launches a guest app as its own process via posix_spawn.
//
// The guest executable must be signed with the same certificate as KileDefract
// itself - which is what side-load tools (SideStore, AltStore, ESign,
// TrollStore) do automatically when they re-sign the whole Payload bundle.

enum KDGuestLaunchError: Error, LocalizedError {
    case noExecutable
    case executableMissing(String)
    case spawnFailed(Int32, String)

    public var errorDescription: String? {
        switch self {
        case .noExecutable:
            return "This entry has no executable. Resources-only bundles cannot be launched."
        case .executableMissing(let name):
            return "Executable \"\(name)\" is missing from the app bundle."
        case .spawnFailed(let code, let message):
            return "Could not launch the guest app (errno \(code): \(message)). The binary may not be signed with the same certificate as KileDefract."
        }
    }
}

enum KDGuestLauncher {

    static func launch(app: InstalledApp, containerURL: URL) throws {
        guard let exec = app.executableName, !exec.isEmpty else {
            throw KDGuestLaunchError.noExecutable
        }
        let execURL = containerURL.appendingPathComponent(exec)
        guard FileManager.default.fileExists(atPath: execURL.path) else {
            throw KDGuestLaunchError.executableMissing(exec)
        }
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: execURL.path
        )

        var environment = ProcessInfo.processInfo.environment
        environment["KD_GUEST_BUNDLE"] = containerURL.path
        environment["KD_GUEST_ID"] = app.bundleIdentifier
        let envStrings = environment.map { "\($0.key)=\($0.value)" }

        var argv: [UnsafeMutablePointer<CChar>?] = [strdup(execURL.path), nil]
        var envp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) }
        envp.append(nil)
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, execURL.path, nil, nil, &argv, &envp)
        guard rc == 0 else {
            throw KDGuestLaunchError.spawnFailed(rc, String(cString: strerror(rc)))
        }
    }
}
