import Darwin
import Foundation

/// Holds the current config and reloads it when the file changes.
///
/// The owner (the sampler) calls `reloadIfChanged()` on each tick. A change is a new
/// mtime, inode, device or size, so an editor's atomic save (write a temp file, rename
/// it over) is detected even when mtime and size stay the same.
///
/// - A missing file means the built-in defaults, without an error.
/// - A file that does not parse or validate keeps the last good config and sets `error`.
public struct ConfigStore: Sendable {
    /// `~/.config/heatwave/config.json5`.
    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(components: ".config", "heatwave", "config.json5")
    }

    public let url: URL
    public private(set) var config: Config = .default
    /// The reason the file was rejected, or nil when the file is good or missing.
    public private(set) var error: String?
    private var stamp: FileStamp?

    /// The file at `path` (from `--config PATH`), or `defaultURL` when nil.
    public static func url(path: String?) -> URL {
        path.map { URL(filePath: $0) } ?? defaultURL
    }

    /// Reads the config at `path` (from `--config PATH`), or at `defaultURL` when nil.
    public init(path: String?) {
        self.init(url: Self.url(path: path))
    }

    public init(url: URL) {
        self.url = url
        reloadIfChanged()
    }

    /// Reloads when the file's stat differs from the last attempt.
    /// Returns true when `config` or `error` changed.
    @discardableResult
    public mutating func reloadIfChanged() -> Bool {
        // Stat before reading: a write that lands after the stat changes the stamp
        // again and is read on the next tick.
        let current = FileStamp(url: url)
        guard current != stamp else { return false }
        stamp = current

        let before = (config, error)
        if current == nil {
            config = .default
            error = nil
        } else {
            do {
                let data = try Data(contentsOf: url)
                config = try Config.parse(data)
                error = nil
            } catch let parseError as ConfigError {
                error = parseError.description
            } catch let readError {
                error = "Cannot read \(url.path): \(readError.localizedDescription)"
            }
        }
        return before != (config, error)
    }
}

/// The parts of `stat` that change when a file is edited or replaced.
struct FileStamp: Equatable, Sendable {
    var device: Int32
    var inode: UInt64
    var size: Int64
    var mtimeSeconds: Int
    var mtimeNanoseconds: Int

    /// Nil when the file does not exist or cannot be stat'ed.
    init?(url: URL) {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        mtimeSeconds = info.st_mtimespec.tv_sec
        mtimeNanoseconds = info.st_mtimespec.tv_nsec
    }
}
