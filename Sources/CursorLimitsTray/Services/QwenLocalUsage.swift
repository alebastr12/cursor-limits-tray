import Foundation

/// Local Qwen Code token totals from the JSONL session records.
///
/// Qwen exposes no server-side remaining-credit API for the Plus subscription,
/// so this is explicitly local usage, not a quota percentage.
enum QwenLocalUsage {
    static func tokensLast7Days(projectsURL: URL, now: Date = Date()) -> Int {
        let manager = FileManager.default
        guard let enumerator = manager.enumerator(
            at: projectsURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        let cutoff = now.addingTimeInterval(-7 * 24 * 60 * 60)
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]

        var total = 0
        for case let url as URL in enumerator where url.pathExtension == "jsonl" {
            guard let contents = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for line in contents.split(separator: "\n", omittingEmptySubsequences: true) {
                guard let data = line.data(using: .utf8),
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      object["type"] as? String == "assistant",
                      let timestamp = object["timestamp"] as? String,
                      let date = fractional.date(from: timestamp) ?? plain.date(from: timestamp),
                      date >= cutoff,
                      date <= now.addingTimeInterval(60)
                else { continue }

                let usage = (object["message"] as? [String: Any])?["usage"] as? [String: Any]
                    ?? object["usage"] as? [String: Any]
                guard let usage else { continue }
                for key in [
                    "input_tokens",
                    "output_tokens",
                    "cache_read_input_tokens",
                    "cache_creation_input_tokens"
                ] {
                    total += intValue(usage[key])
                }
            }
        }
        return total
    }

    static func formatTokens(_ value: Int) -> String {
        guard value >= 1_000 else { return String(value) }
        let divisor: Double = value >= 1_000_000 ? 1_000_000 : 1_000
        let suffix = value >= 1_000_000 ? "M" : "K"
        var text = String(
            format: "%.1f",
            locale: Locale(identifier: "en_US_POSIX"),
            Double(value) / divisor
        )
        if text.hasSuffix(".0") {
            text.removeLast(2)
        }
        return text + suffix
    }

    private static func intValue(_ value: Any?) -> Int {
        switch value {
        case let number as NSNumber: return number.intValue
        case let string as String: return Int(string) ?? 0
        default: return 0
        }
    }
}
