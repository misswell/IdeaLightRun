import AppKit
import IdeaLightRunCore
import SwiftUI
import XCTest
@testable import IdeaLightRunApp

final class LogConsoleViewTests: XCTestCase {
    @MainActor
    func testRerunReplacesPreviousErrorAndShowsNewOutput() async throws {
        func session() -> RunningProcessModel {
            let id = RunSessionID(projectID: "/project", configurationID: CommandLineSettings.sessionConfigurationKey)
            return RunningProcessModel(sessionID: id, configName: "命令行")
        }

        let previous = session()
        previous.appendLog(LogLine(stream: .stderr, text: "AssertionError"))
        previous.appendLog(LogLine(stream: .system, text: "进程退出，退出码 0"))
        let host = NSHostingView(rootView: LogConsoleView(model: previous))
        host.frame = NSRect(x: 0, y: 0, width: 720, height: 400)

        func displayedText() throws -> String {
            host.layoutSubtreeIfNeeded()
            return try XCTUnwrap(consoleTextView(in: host)).string
        }

        XCTAssertTrue(try displayedText().contains("AssertionError"))
        let next = session()
        next.appendLog(LogLine(stream: .system, text: "重新启动"))
        host.rootView = LogConsoleView(model: next)
        let restarted = try displayedText()
        XCTAssertTrue(restarted.contains("重新启动"))
        XCTAssertFalse(restarted.contains("AssertionError"))
        XCTAssertFalse(restarted.contains("进程退出"))

        next.appendLog(LogLine(stream: .stdout, text: "服务就绪"))
        let updated = try displayedText()
        XCTAssertTrue(updated.contains("重新启动"))
        XCTAssertTrue(updated.contains("服务就绪"))
        next.appendLog(LogLine(stream: .stdout, text: "收到请求"))
        let final = try displayedText()
        XCTAssertTrue(final.contains("收到请求"), final)
        XCTAssertFalse(final.contains("AssertionError"), final)
    }

    @MainActor
    private func consoleTextView(in view: NSView) -> NSTextView? {
        if let document = (view as? NSScrollView)?.documentView as? NSTextView { return document }
        for child in view.subviews {
            if let text = consoleTextView(in: child) { return text }
        }
        return nil
    }
}
