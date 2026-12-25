import Foundation
import Testing

/// Source scans that fail when an old way of doing a job comes back.
@Suite struct ConventionTests {
    static let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func sources() throws -> [String: String] {
        var files: [String: String] = [:]
        for folder in ["HeatwaveCore/Sources", "Heatwave"] {
            let directory = root.appending(path: folder)
            let names = try #require(FileManager.default.enumerator(atPath: directory.path)).compactMap { $0 as? String }
            for name in names where name.hasSuffix(".swift") {
                files["\(folder)/\(name)"] = try String(contentsOf: directory.appending(path: name), encoding: .utf8)
            }
        }
        return files
    }

    struct Rule: CustomTestStringConvertible {
        var pattern: String
        var instead: String
        var allowed: Set<String>
        var example: String
        var testDescription: String { instead }
    }

    static let core = "HeatwaveCore/Sources/HeatwaveCore"
    static let rules = [
        Rule(pattern: #"= Process\(\)"#, instead: "Command.run", allowed: ["\(core)/Command.swift", "\(core)/Steward/StewardTransport.swift"], example: "let process = Process()"),
        Rule(pattern: #"%\.1f GB"#, instead: "ByteText.size", allowed: ["\(core)/ByteText.swift"], example: #"String(format: "%.1f GB", value)"#),
        Rule(pattern: #"proc_pidpath\("#, instead: "SystemLibprocReader.path", allowed: ["\(core)/Sampling/SystemLibprocReader.swift"], example: "proc_pidpath(pid, &buffer, size)"),
        Rule(pattern: #"find\("claude"\)"#, instead: "ProgramFinder.claude", allowed: ["\(core)/Steward/SystemStewardReaders.swift"], example: #"ProgramFinder.find("claude")"#),
        Rule(pattern: #"hasPrefix\("```"\)"#, instead: "StewardAnswer.decode", allowed: ["\(core)/Steward/StewardAnswer.swift"], example: #"body.hasPrefix("```")"#),
    ]

    @Test(arguments: rules)
    func oneWay(rule: Rule) throws {
        let pattern = try Regex(rule.pattern)
        #expect(rule.example.contains(pattern), "the pattern misses its own example")
        let users = Set(try Self.sources().filter { $0.value.contains(pattern) }.keys)
        #expect(users == rule.allowed, "use \(rule.instead)")
    }
}
