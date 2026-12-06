import Darwin

/// Converts mach ticks (`mach_absolute_time`, rusage CPU times) to nanoseconds.
/// On Apple silicon the ratio is 125/3: one tick is 41.67 ns.
public struct MachTimebase: Sendable, Equatable {
    public var numer: UInt32
    public var denom: UInt32

    public init(numer: UInt32, denom: UInt32) {
        self.numer = numer
        self.denom = denom
    }

    public static let current: MachTimebase = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return MachTimebase(numer: info.numer, denom: info.denom)
    }()

    public func nanoseconds(_ ticks: UInt64) -> UInt64 {
        let (high, low) = ticks.multipliedFullWidth(by: UInt64(numer))
        return UInt64(denom).dividingFullWidth((high, low)).quotient
    }
}

/// Monotonic seconds that stop during sleep, like process CPU time.
public enum MonotonicClock {
    public static func now() -> Double {
        Double(MachTimebase.current.nanoseconds(mach_absolute_time())) / 1e9
    }
}
