extension ThermalState {
    /// The level the heat rule reports and the popover colors the state with:
    /// `fair` is a warning, `serious` and `critical` are critical.
    public var level: Level {
        switch self {
        case .nominal: .normal
        case .fair: .warning
        case .serious, .critical: .critical
        }
    }
}
