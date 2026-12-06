import Foundation
import Testing
@testable import HeatwaveCore

@Test func thermalStateLevels() {
    #expect(ThermalState.nominal.level == .normal)
    #expect(ThermalState.fair.level == .warning)
    #expect(ThermalState.serious.level == .critical)
    #expect(ThermalState.critical.level == .critical)
}

@Test func configURLFollowsTheConfigPath() {
    #expect(ConfigStore.url(path: "/tmp/x.json5") == URL(filePath: "/tmp/x.json5"))
    #expect(ConfigStore.url(path: nil) == ConfigStore.defaultURL)
}
