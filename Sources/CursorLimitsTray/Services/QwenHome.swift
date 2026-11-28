import Foundation

/// Resolves Qwen Code's home directory and the files this app reads.
enum QwenHome {
    static var directory: URL {
        if let raw = ProcessInfo.processInfo.environment["QWEN_HOME"], !raw.isEmpty {
            let expanded = (raw as NSString).expandingTildeInPath
            if expanded.hasPrefix("/") {
                return URL(fileURLWithPath: expanded, isDirectory: true)
            }
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(expanded, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".qwen", isDirectory: true)
    }

    static var credentialsURL: URL {
        directory.appendingPathComponent("subscription_credentials.json")
    }

    static var projectsURL: URL {
        directory.appendingPathComponent("projects", isDirectory: true)
    }

    static var version: String {
        let url = directory.appendingPathComponent("bin/qwen/version.txt")
        if let value = try? String(contentsOf: url, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !value.isEmpty {
            return value
        }
        return "1.0.0-preview.2"
    }

    static var userAgent: String {
        #if arch(x86_64)
        let arch = "x86_64"
        #else
        let arch = "arm64"
        #endif
        return "QwenCode/\(version) (darwin; \(arch))"
    }
}
