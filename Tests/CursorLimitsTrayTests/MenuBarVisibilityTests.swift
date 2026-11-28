import XCTest
import Combine
@testable import CursorLimitsTray

@MainActor
final class MenuBarVisibilityTests: XCTestCase {
    func testDefaultsShowEverything() {
        let selection = MenuBarVisibility.Selection.allVisible
        XCTAssertTrue(selection.isProviderVisible(.cursor))
        XCTAssertTrue(selection.isRowVisible(provider: .qwen, rowID: "qwen-tp-week"))
    }

    func testProviderAndRowCanBeHiddenIndependently() {
        var selection = MenuBarVisibility.Selection.allVisible
        selection.hiddenProviders.insert("qwen")
        selection.hiddenRows.insert("cursor|c1")
        XCTAssertFalse(selection.isProviderVisible(.qwen))
        XCTAssertFalse(selection.isRowVisible(provider: .qwen, rowID: "qwen-tp-week"))
        XCTAssertFalse(selection.isRowVisible(provider: .cursor, rowID: "c1"))
        XCTAssertTrue(selection.isRowVisible(provider: .cursor, rowID: "c2"))
    }

    func testPresenterSkipsHiddenRowsAndProvider() {
        let snapshot = UsageSnapshot(
            cursor: .init(name: "Cursor", status: "", rows: [
                LimitRow(id: "c1", title: "5h", detail: "", percentUsed: 20, remainingLabel: nil, resetLabel: nil),
                LimitRow(id: "c2", title: "week", detail: "", percentUsed: 40, remainingLabel: nil, resetLabel: nil)
            ], fetchedAt: nil, error: nil),
            chatGPT: .init(name: "ChatGPT", status: "", rows: [], fetchedAt: nil, error: nil),
            claude: .init(name: "Claude", status: "", rows: [], fetchedAt: nil, error: nil),
            openCodeGo: .init(name: "OpenCode Go", status: "", rows: [], fetchedAt: nil, error: nil),
            qwen: .init(name: "Qwen", status: "", rows: [
                LimitRow(id: "qwen-tp-week", title: "week", detail: "", percentUsed: 10, remainingLabel: nil, resetLabel: nil)
            ], fetchedAt: nil, error: nil),
            isDemo: false
        )
        var selection = MenuBarVisibility.Selection.allVisible
        selection.hiddenRows.insert("cursor|c1")
        selection.hiddenProviders.insert("qwen")
        let output = MenuBarPresenter.make(
            snapshot: snapshot, cursorConnected: true, chatGPTConnected: false,
            claudeConnected: false, openCodeGoConnected: false, qwenConnected: true,
            visibility: selection)
        XCTAssertEqual(output.segments.map(\.remainingPercent), [60])
        XCTAssertEqual(output.cursorSeverity, .ok)
        XCTAssertEqual(output.qwenSeverity, .unknown)
    }

    func testRowEnabledIgnoresProviderMaster() {
        var selection = MenuBarVisibility.Selection.allVisible
        selection.hiddenProviders.insert("qwen")
        XCTAssertTrue(selection.isRowEnabled(provider: .qwen, rowID: "qwen-tp-week"))
        selection.hiddenRows.insert("qwen|qwen-tp-week")
        XCTAssertFalse(selection.isRowEnabled(provider: .qwen, rowID: "qwen-tp-week"))
    }

    func testSelectionChangesPublish() {
        let defaults = UserDefaults(suiteName: "MenuBarVisibilityTests-\(UUID().uuidString)")!
        let store = MenuBarVisibility(defaults: defaults)
        var fired = false
        let cancellable = store.$selection.dropFirst().sink { _ in fired = true }
        store.setProvider(.qwen, visible: false)
        XCTAssertTrue(fired)
        cancellable.cancel()
    }

    func testHiddenProviderStoresSurviveRecreation() {
        let defaults = UserDefaults(suiteName: "MenuBarVisibilityTests-\(UUID().uuidString)")!
        let store = MenuBarVisibility(defaults: defaults)
        store.setProvider(.qwen, visible: false)
        store.setRow(provider: .cursor, rowID: "c1", visible: false)
        let recreated = MenuBarVisibility(defaults: defaults)
        XCTAssertFalse(recreated.selection.isProviderVisible(.qwen))
        XCTAssertFalse(recreated.selection.isRowVisible(provider: .cursor, rowID: "c1"))
    }
}
