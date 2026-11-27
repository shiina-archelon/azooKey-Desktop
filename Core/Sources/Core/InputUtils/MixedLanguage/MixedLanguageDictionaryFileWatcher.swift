#if os(macOS)
import CoreServices
import Darwin
import Foundation

final class MixedLanguageDictionaryFileWatcher {
    private final class EventHandler: Sendable {
        let paths: Set<String>
        let onChange: @Sendable () -> Void

        init(paths: Set<String>, onChange: @escaping @Sendable () -> Void) {
            self.paths = paths
            self.onChange = onChange
        }
    }

    private let stream: FSEventStreamRef
    let targetURL: URL

    init?(fileURL: URL, onChange: @escaping @Sendable () -> Void) {
        let since = FSEventsGetCurrentEventId()
        let target = fileURL.resolvingSymlinksInPath()
        let directory = Self.canonicalDirectory(fileURL.deletingLastPathComponent())
        let targetDirectory = Self.canonicalDirectory(target.deletingLastPathComponent())
        let directories: Set<String> = [directory.path, targetDirectory.path]
        let handler = EventHandler(paths: [
            directory.appendingPathComponent(fileURL.lastPathComponent).path,
            targetDirectory.appendingPathComponent(target.lastPathComponent).path
        ], onChange: onChange)
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(handler).toOpaque(),
            retain: { info in
                guard let info else {
                    return nil
                }
                _ = Unmanaged<EventHandler>.fromOpaque(info).retain()
                return info
            },
            release: { info in
                if let info { Unmanaged<EventHandler>.fromOpaque(info).release() }
            },
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else {
                return
            }
            let handler = Unmanaged<EventHandler>.fromOpaque(info).takeUnretainedValue()
            let eventPaths = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            let rescan = FSEventStreamEventFlags(
                kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagEventIdsWrapped
            )
            if (0..<count).contains(where: { flags[$0] & rescan != 0 || handler.paths.contains(String(cString: eventPaths[$0])) }) {
                handler.onChange()
            }
        }
        let options = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot)
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, Array(directories) as CFArray, since, 0.15, options
        ) else {
            return nil
        }
        FSEventStreamSetDispatchQueue(stream, DispatchQueue(label: "azooKey.MixedLanguageDictionary", qos: .utility))
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        self.stream = stream
        self.targetURL = target
    }

    private static func canonicalDirectory(_ url: URL) -> URL {
        // FSEventsのパスに合わせ、ディレクトリの別名を実際のパスへ解決する。
        guard let path = url.withUnsafeFileSystemRepresentation({ $0.flatMap { realpath($0, nil) } }) else {
            return url
        }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }

    deinit {
        FSEventStreamStop(self.stream)
        FSEventStreamInvalidate(self.stream)
        FSEventStreamRelease(self.stream)
    }
}
#endif
