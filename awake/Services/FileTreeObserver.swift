import Foundation
import CoreServices

/// Coalesced notifications include changes inside existing subdirectories.
/// Create and release on the main actor, which also owns the callback queue.
@MainActor
final class FileTreeObserver {
    private var stream: FSEventStreamRef?
    private let fileEvents: Bool
    private let onChange: @MainActor (Set<String>?) -> Void

    init?(
        url: URL,
        latency: CFTimeInterval = 0.2,
        noDefer: Bool = true,
        fileEvents: Bool = false,
        onChange: @escaping @MainActor (Set<String>?) -> Void
    ) {
        self.fileEvents = fileEvents
        self.onChange = onChange
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        var flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot)
        if fileEvents { flags |= FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents) }
        if noDefer {
            flags |= FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer)
        }
        guard let stream = FSEventStreamCreate(
            nil,
            { _, info, count, paths, flags, _ in
                guard let info else { return }
                MainActor.assumeIsolated {
                    let observer = Unmanaged<FileTreeObserver>.fromOpaque(info).takeUnretainedValue()
                    guard observer.fileEvents else { return observer.onChange(nil) }
                    let rescan = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs
                        | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagUserDropped
                        | kFSEventStreamEventFlagKernelDropped)
                    let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
                    var changed = Set<String>()
                    for index in 0..<count {
                        guard flags[index] & rescan == 0 else { return observer.onChange(nil) }
                        changed.insert(String(cString: names[index]))
                    }
                    observer.onChange(changed)
                }
            },
            &context, [url.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency,
            flags
        ) else { return nil }
        FSEventStreamSetDispatchQueue(stream, .main)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        self.stream = stream
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}
