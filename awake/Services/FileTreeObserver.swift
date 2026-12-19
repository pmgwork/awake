import Foundation
import CoreServices

/// Coalesced notifications include changes inside existing subdirectories.
/// Create and release on the main actor, which also owns the callback queue.
@MainActor
final class FileTreeObserver {
    private var stream: FSEventStreamRef?
    private let onChange: @MainActor () -> Void

    init?(
        url: URL,
        latency: CFTimeInterval = 0.2,
        noDefer: Bool = true,
        onChange: @escaping @MainActor () -> Void
    ) {
        self.onChange = onChange
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        var flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot)
        if noDefer {
            flags |= FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer)
        }
        guard let stream = FSEventStreamCreate(
            nil,
            { _, info, _, _, _, _ in
                guard let info else { return }
                MainActor.assumeIsolated {
                    Unmanaged<FileTreeObserver>.fromOpaque(info).takeUnretainedValue().onChange()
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
