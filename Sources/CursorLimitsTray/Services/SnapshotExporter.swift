import AppKit
import SwiftUI

@MainActor
enum SnapshotExporter {
    static func writeDemoMain(to path: String) {
        write(
            view: SnapshotCanvas(snapshot: .demo, showConnectChatGPT: false, showConnectClaude: false),
            size: NSSize(width: 360, height: 1500),
            to: path
        )
    }

    static func writeLiveMain(to path: String) async {
        let poller = UsagePoller()
        _ = SessionSecrets.cursorAuth()
        _ = await poller.autoConnectChatGPTIfNeeded()
        _ = await poller.autoConnectClaudeIfNeeded()
        await poller.refresh()
        if AppPreferences.qwenWebSource != .off {
            await QwenWebSession.refreshIfNeeded(
                source: AppPreferences.qwenWebSource,
                force: true
            )
            try? await Task.sleep(nanoseconds: 300_000_000)
            await poller.refresh()
        }
        var snap = poller.snapshot
        let showConnectG = snap.chatGPT.rows.isEmpty
        let showConnectA = snap.claude.rows.isEmpty
        if snap.cursor.rows.isEmpty && snap.chatGPT.rows.isEmpty
            && snap.claude.rows.isEmpty && snap.qwen.rows.isEmpty {
            snap = .demo
        }
        write(
            view: SnapshotCanvas(
                snapshot: snap,
                showConnectChatGPT: showConnectG,
                showConnectClaude: showConnectA
            ),
            size: NSSize(width: 360, height: 1500),
            to: path
        )
    }

    static func writeSettings(to path: String, cursorOK: Bool, chatOK: Bool, claudeOK: Bool = false) {
        write(
            view: SettingsSnapshotCanvas(cursorOK: cursorOK, chatOK: chatOK, claudeOK: claudeOK),
            size: NSSize(width: 480, height: 480),
            to: path
        )
    }

    private static func write<V: View>(view: V, size: NSSize, to path: String) {
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderBack(nil)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            fputs("SnapshotExporter: no bitmap rep\n", stderr)
            window.close()
            return
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        window.close()

        guard let png = rep.representation(using: .png, properties: [:]) else {
            fputs("SnapshotExporter: PNG encode failed\n", stderr)
            return
        }
        do {
            try FileManager.default.createDirectory(
                at: URL(fileURLWithPath: path).deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try png.write(to: URL(fileURLWithPath: path))
            fputs("Wrote snapshot \(path)\n", stderr)
        } catch {
            fputs("SnapshotExporter write error: \(error)\n", stderr)
        }
    }
}
