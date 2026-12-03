import Foundation

/// How the bundled sidecar's Node process is started, and its log prepared.
///
/// Pure so MARVINTests can pin both. `SidecarManager` (app target) uses them.
public enum SidecarLaunch {
    /// V8 old-space ceiling for the sidecar, in MB.
    ///
    /// 2026-12-03 04:50: the sidecar died with "Reached heap limit" at Node's
    /// default ~4 GB ceiling (Mark-Compact 4036 -> 4030 MB). This is headroom,
    /// not a fix: it buys hours, and the `process.memory` telemetry line the
    /// sidecar now writes every 10 minutes shows whether the heap still grows.
    /// A ceiling, not a reservation: memory is only used if the heap needs it.
    public static let heapLimitMB = 8192

    /// `node` argv: V8 flags first, then the standalone `server.js`.
    public static func nodeArguments(serverPath: String) -> [String] {
        ["--max-old-space-size=\(heapLimitMB)", serverPath]
    }

    /// Rotate past `rotateAtBytes` (one previous log, `sidecar.log.1`, is
    /// kept), then make sure the file exists WITHOUT truncating it.
    ///
    /// The launch used `FileManager.createFile(atPath:contents:nil)` on every
    /// start, which empties an existing file: each restart after a crash wiped
    /// the crash's own record, V8's "Last few GCs" and JS stack trace included
    /// (seen 2026-12-03: the log held only the new process's first minute).
    public static func prepareLog(at url: URL, rotateAtBytes: Int = 10 * 1024 * 1024) {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let size = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
        if size > rotateAtBytes {
            let prev = url.appendingPathExtension("1")
            try? fm.removeItem(at: prev)
            try? fm.moveItem(at: url, to: prev)
        }
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil, attributes: nil)
        }
    }
}
