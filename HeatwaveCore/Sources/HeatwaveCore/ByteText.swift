import Foundation

public enum ByteText {
    static let gibibyte = 1_073_741_824.0
    static let mebibyte = 1_048_576.0

    /// "1.4 GB" from 1 GB up, "296 MB" below (binary units, as Activity Monitor).
    public static func size(_ bytes: UInt64) -> String {
        let value = Double(bytes)
        return value >= gibibyte ? String(format: "%.1f GB", value / gibibyte) : "\(Int((value / mebibyte).rounded())) MB"
    }

    /// "11.4 of 16 GB".
    public static func memory(_ memory: MemoryTotals) -> String {
        String(format: "%.1f of %.0f GB", Double(memory.usedBytes) / gibibyte, Double(memory.totalBytes) / gibibyte)
    }
}
