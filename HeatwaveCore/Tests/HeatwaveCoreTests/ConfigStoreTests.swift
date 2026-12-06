import Foundation
import Testing
@testable import HeatwaveCore

/// Every test works in its own temporary directory; none touches the real config.
@Suite struct ConfigStoreTests {
    let directory: URL
    let url: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appending(component: "heatwave-config-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appending(component: "config.json5")
    }

    func write(_ text: String, to target: URL? = nil) throws {
        try Data(text.utf8).write(to: target ?? url)
    }

    /// `#expect` cannot call a mutating method, so the reload happens here.
    func reload(_ store: inout ConfigStore) -> Bool {
        store.reloadIfChanged()
    }

    @Test func defaultPathIsInDotConfig() {
        #expect(ConfigStore.defaultURL.path.hasSuffix("/.config/heatwave/config.json5"))
        #expect(ConfigStore(path: url.path).url.path == url.path)
    }

    @Test func missingFileGivesDefaultsWithoutError() {
        let store = ConfigStore(url: url)
        #expect(store.config == .default)
        #expect(store.error == nil)
    }

    @Test func loadsFileAtInit() throws {
        try write("{ heavy: { minutes: 1 } }")
        let store = ConfigStore(url: url)
        #expect(store.config.heavy.minutes == 1)
        #expect(store.error == nil)
    }

    @Test func unchangedFileIsNotReloaded() throws {
        try write("{ heavy: { minutes: 1 } }")
        var store = ConfigStore(url: url)
        #expect(reload(&store) == false)
    }

    @Test func brokenFirstLoadGivesDefaultsAndError() throws {
        try write("{ heavy: ")
        let store = ConfigStore(url: url)
        #expect(store.config == .default)
        #expect(store.error?.hasPrefix("Invalid JSON5") == true)
    }

    @Test func invalidJSON5KeepsLastGoodConfig() throws {
        try write("{ heavy: { minutes: 1 } }")
        var store = ConfigStore(url: url)
        try write("{ heavy: { minutes: 2 ")
        #expect(reload(&store))
        #expect(store.config.heavy.minutes == 1)
        #expect(store.error != nil)
        // The same broken file is not parsed again on the next tick.
        #expect(reload(&store) == false)
    }

    @Test func invalidValueKeepsLastGoodConfig() throws {
        try write("{ heavy: { minutes: 1 } }")
        var store = ConfigStore(url: url)
        try write("{ heavy: { minutes: -1 } }")
        #expect(reload(&store))
        #expect(store.config.heavy.minutes == 1)
        #expect(store.error == "heavy.minutes must be greater than 0, got -1")
    }

    @Test func fixedFileClearsError() throws {
        try write("{ heavy: ")
        var store = ConfigStore(url: url)
        try write("{ heavy: { minutes: 3 } }")
        #expect(reload(&store))
        #expect(store.config.heavy.minutes == 3)
        #expect(store.error == nil)
    }

    @Test func deletedFileFallsBackToDefaults() throws {
        try write("{ heavy: { minutes: 1 } }")
        var store = ConfigStore(url: url)
        try FileManager.default.removeItem(at: url)
        #expect(reload(&store))
        #expect(store.config == .default)
        #expect(store.error == nil)
    }

    /// An editor's atomic save: the new file has the same size and, here, the same
    /// mtime as the old one, so only the inode tells them apart.
    @Test func atomicRenameIsDetected() throws {
        try write("{ heavy: { minutes: 1 } }")
        var store = ConfigStore(url: url)
        var old = stat()
        #expect(stat(url.path, &old) == 0)

        let temp = directory.appending(component: "config.json5.tmp")
        try write("{ heavy: { minutes: 7 } }", to: temp)
        var times = [old.st_atimespec, old.st_mtimespec]
        #expect(utimensat(AT_FDCWD, temp.path, &times, 0) == 0)
        #expect(rename(temp.path, url.path) == 0)

        var new = stat()
        #expect(stat(url.path, &new) == 0)
        #expect(new.st_size == old.st_size)
        #expect(new.st_mtimespec.tv_sec == old.st_mtimespec.tv_sec)
        #expect(new.st_mtimespec.tv_nsec == old.st_mtimespec.tv_nsec)
        #expect(new.st_ino != old.st_ino)

        #expect(reload(&store))
        #expect(store.config.heavy.minutes == 7)
    }
}
