import Foundation
import CoreServices

/// FSEvents 流：FileEvents | NoDefer | WatchRoot（design §5.4）。回调在给定的队列上。
final class FileWatcher {
    struct Event { let path: String; let flags: UInt32; let id: UInt64 }

    private var stream: FSEventStreamRef?
    private let handler: ([Event]) -> Void

    static var currentEventId: UInt64 { FSEventsGetCurrentEventId() }

    /// 设备上 FSEvents 库的 UUID（换了就不能回放）
    static func uuid(forPath path: String) -> String {
        var st = stat()
        guard lstat(path, &st) == 0, let u = FSEventsCopyUUIDForDevice(st.st_dev) else { return "" }
        return (CFUUIDCreateString(nil, u) as String?) ?? ""
    }

    static var osBuild: String {
        var size = 0
        sysctlbyname("kern.osversion", nil, &size, nil, 0)
        guard size > 0 else { return "" }
        var buf = [CChar](repeating: 0, count: size)
        sysctlbyname("kern.osversion", &buf, &size, nil, 0)
        return String(cString: buf)
    }

    init?(paths: [String], since: UInt64?, exclude: [String], latency: Double = 0.2, queue: DispatchQueue,
          handler: @escaping ([Event]) -> Void) {
        self.handler = handler
        var ctx = FSEventStreamContext(version: 0, info: nil, retain: nil, release: nil, copyDescription: nil)
        ctx.info = Unmanaged.passUnretained(self).toOpaque()
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer
                           | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagUseCFTypes)
        let cb: FSEventStreamCallback = { _, info, n, paths, flagsPtr, ids in
            guard let info else { return }
            let me = Unmanaged<FileWatcher>.fromOpaque(info).takeUnretainedValue()
            let arr = unsafeBitCast(paths, to: NSArray.self)
            var evs: [Event] = []
            evs.reserveCapacity(n)
            for i in 0..<n {
                guard let p = arr[i] as? String else { continue }
                evs.append(Event(path: p, flags: flagsPtr[i], id: ids[i]))
            }
            me.handler(evs)
        }
        guard let s = FSEventStreamCreate(nil, cb, &ctx, paths as CFArray,
                                          since ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                                          latency, flags) else { return nil }
        if !exclude.isEmpty { FSEventStreamSetExclusionPaths(s, Array(exclude.prefix(8)) as CFArray) }
        FSEventStreamSetDispatchQueue(s, queue)
        guard FSEventStreamStart(s) else {
            FSEventStreamInvalidate(s); FSEventStreamRelease(s)
            return nil
        }
        stream = s
    }

    func stop() {
        guard let s = stream else { return }
        FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s)
        stream = nil
    }

    deinit { stop() }
}
