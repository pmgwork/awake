import XCTest
@testable import awake

final class DownloadMonitorTests: XCTestCase {
    @MainActor
    func testNestedDownloadChangesAndMonitoringRestart() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let nested = folder.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let monitor = DownloadMonitor(folderURL: folder, startsAutomatically: false)
        monitor.startMonitoring()
        // Let the initial scan complete before making a nested change.
        try await Task.sleep(for: .milliseconds(300))
        let partial = nested.appendingPathComponent("file.part")
        try Data().write(to: partial)
        await waitUntil { monitor.isDownloading }
        XCTAssertEqual(monitor.activeFileNames, ["file.part"])
        try FileManager.default.removeItem(at: partial)
        await waitUntil { !monitor.isDownloading }

        monitor.stopMonitoring()
        try Data().write(to: partial)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(monitor.isDownloading)
        monitor.startMonitoring()
        await waitUntil { monitor.isDownloading }
        monitor.stopMonitoring()
    }

    @MainActor
    func testFolderSwitchAndStopDiscardInFlightScan() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: first.appendingPathComponent("old.part"))
        try Data().write(to: second.appendingPathComponent("new.part"))
        let monitor = DownloadMonitor(folderURL: first, startsAutomatically: false)
        monitor.startMonitoring()
        monitor.updateFolder(path: second.path)
        await waitUntil { monitor.activeFileNames == ["new.part"] }
        monitor.reloadNow()
        monitor.stopMonitoring()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(monitor.isDownloading)
        XCTAssertTrue(monitor.activeFileNames.isEmpty)
    }

    func testStalePartialFilesAreIgnored() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let nested = folder.appendingPathComponent("extracted-archive")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let stale = Date().addingTimeInterval(-(DownloadMonitor.partialFileMaxAge + 60))
        for url in [nested.appendingPathComponent("old.part"), folder.appendingPathComponent("top.part")] {
            try Data().write(to: url)
            try FileManager.default.setAttributes([.modificationDate: stale], ofItemAtPath: url.path)
        }
        try Data().write(to: nested.appendingPathComponent("fresh.crdownload"))
        // A plain folder with a partial suffix is not a download.
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("assets.part"),
                                                withIntermediateDirectories: false)
        // macOS packages such as .app bundles are never descended into.
        let appResources = folder.appendingPathComponent("Sample.app/Contents/Resources")
        try FileManager.default.createDirectory(at: appResources, withIntermediateDirectories: true)
        try Data().write(to: appResources.appendingPathComponent("ignored.part"))
        // Safari .download bundles are still detected.
        let safariBundle = folder.appendingPathComponent("archive.zip.download")
        try FileManager.default.createDirectory(at: safariBundle, withIntermediateDirectories: true)
        try Data().write(to: safariBundle.appendingPathComponent("archive.zip"))

        // Partial files count only while written, at any depth.
        XCTAssertEqual(DownloadMonitor.partialDownloadNames(in: folder), ["archive.zip.download", "fresh.crdownload"])
    }

    func testSafariActivityRequiresAVisibleRecentFileAndIgnoresFutureDates() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bundle = root.appendingPathComponent("archive.download")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        try Data().write(to: bundle.appendingPathComponent(".DS_Store"))
        for url in [root.appendingPathComponent("clock.part"), bundle.appendingPathComponent("future")] {
            try Data().write(to: url)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(3600)], ofItemAtPath: url.path)
        }
        XCTAssertEqual(DownloadMonitor.partialDownloadNames(in: root, now: now.addingTimeInterval(1)), [])
        let file = bundle.appendingPathComponent("archive")
        try Data().write(to: file)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-10)], ofItemAtPath: file.path)
        XCTAssertEqual(DownloadMonitor.partialDownloadNames(in: root, now: now), ["archive.download"])
        XCTAssertEqual(DownloadMonitor.partialDownloadNames(in: root, now: now.addingTimeInterval(600)), [])
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(condition())
    }
}
