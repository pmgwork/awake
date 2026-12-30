import Foundation
import Combine

@MainActor
public final class DownloadMonitor: ObservableObject {
    public static let shared = DownloadMonitor(startsAutomatically: false)

    @Published public private(set) var isDownloading = false
    @Published public private(set) var activeDownloadCount = 0
    @Published public private(set) var activeFileNames: [String] = []

    nonisolated private static let partialSuffixes = [
        ".crdownload",
        ".download",
        ".part",
        ".partial",
        ".opdownload",
    ]

    private var folderURL: URL
    private var timer: Timer?
    private let queue = DispatchQueue(label: "pmgwork.awake.download-monitor", qos: .utility)
    private var reloadInProgress = false
    private var observer: FileTreeObserver?
    private var generation = 0
    private var reloadPending = false
    private var isMonitoring = false

    public init(
        folderURL: URL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!,
        startsAutomatically: Bool = true
    ) {
        self.folderURL = folderURL
        if startsAutomatically { startMonitoring() }
    }

    deinit { timer?.invalidate() }

    public func updateFolder(path: String) {
        let expandedPath = NSString(string: path).expandingTildeInPath
        folderURL = URL(fileURLWithPath: expandedPath, isDirectory: true)
        generation += 1
        if isMonitoring {
            installObserver()
            reloadNow()
        }
    }

    public func reloadNow() {
        guard !reloadInProgress else {
            reloadPending = true
            return
        }
        reloadInProgress = true
        reloadPending = false
        let generation = self.generation
        let folderURL = self.folderURL
        queue.async { [weak self] in
            let names = Self.partialDownloadNames(in: folderURL)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.reloadInProgress = false
                if self.generation == generation {
                    if self.activeFileNames != names { self.activeFileNames = names }
                    if self.activeDownloadCount != names.count { self.activeDownloadCount = names.count }
                    if self.isDownloading != !names.isEmpty { self.isDownloading = !names.isEmpty }
                }
                if self.isMonitoring && (self.reloadPending || self.generation != generation) {
                    self.reloadNow()
                }
            }
        }
    }

    /// Partial files count only while they are being written. Interrupted
    /// downloads, extracted archives, and projects can leave stale files with
    /// these suffixes that would otherwise keep the Mac awake indefinitely.
    nonisolated public static let partialFileMaxAge: TimeInterval = 10 * 60

    nonisolated public static func partialDownloadNames(
        in folderURL: URL,
        fileManager: FileManager = .default,
        now: Date = Date()
    ) -> [String] {
        guard let enumerator = fileManager.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.nameKey, .contentModificationDateKey, .isDirectoryKey, .isPackageKey],
            options: [.skipsHiddenFiles],
            errorHandler: { _, _ in true }
        ) else { return [] }

        var names: [String] = []
        for case let url as URL in enumerator {
            let lowercasedName = url.lastPathComponent.lowercased()
            let isBundle = lowercasedName.hasSuffix(".download")
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            let isPackage = values?.isPackage ?? false
            // Never walk inside .app, .xcodeproj, or other macOS packages.
            if isPackage && !isBundle {
                enumerator.skipDescendants()
                continue
            }
            guard partialSuffixes.contains(where: lowercasedName.hasSuffix) else { continue }
            let isDirectory = values?.isDirectory ?? false
            // Only Safari writes downloads as folders; other folders with these
            // suffixes (such as `assets.part`) are not downloads.
            if isDirectory && !isBundle { continue }
            if isBundle {
                enumerator.skipDescendants()
            }
            if !isRecentlyModified(url, isBundle: isBundle && isDirectory, fileManager: fileManager, now: now) {
                continue
            }
            names.append(url.lastPathComponent)
        }
        return names.sorted()
    }

    nonisolated private static func isRecentlyModified(
        _ url: URL,
        isBundle: Bool,
        fileManager: FileManager,
        now: Date
    ) -> Bool {
        func recent(_ file: URL) -> Bool {
            guard let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else {
                return false
            }
            return (0..<partialFileMaxAge).contains(now.timeIntervalSince(date))
        }
        guard isBundle else { return recent(url) }
        // The folder date also changes when Finder adds a hidden .DS_Store.
        // Only actual writes to visible files count as Safari progress.
        guard let contents = try? fileManager.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return false }
        return contents.contains {
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true && recent($0)
        }
    }

    public func startMonitoring() {
        guard !isMonitoring else { return }
        isMonitoring = true
        installObserver()
        reloadNow()
        // Recover missed notifications, replaced folders, or unavailable streams.
        // Normal changes trigger a scan through FSEvents instead of polling trees.
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.reloadNow() }
        }
    }

    public func stopMonitoring() {
        isMonitoring = false
        timer?.invalidate()
        timer = nil
        observer = nil
        generation += 1
        reloadPending = false
        if !activeFileNames.isEmpty { activeFileNames = [] }
        if activeDownloadCount != 0 { activeDownloadCount = 0 }
        if isDownloading { isDownloading = false }
    }

    private func installObserver() {
        observer = nil
        // Coalesce bursty browser chunk writes so large download folders are
        // not scanned multiple times per second.
        observer = FileTreeObserver(url: folderURL, latency: 1.0, noDefer: false) { [weak self] _ in
            self?.reloadNow()
        }
    }
}
