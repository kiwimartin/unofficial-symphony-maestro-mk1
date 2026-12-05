import Foundation
import Testing
@testable import MaestroApp
import MaestroCore
import MaestroDevice

@Suite("Converter meter bank sizes", .serialized)
@MainActor
struct ConverterMeterBankTests {
    private func makeState() -> (AppState, FakeThunderboltDriver) {
        let state = AppState()
        let driver = FakeThunderboltDriver()
        let settings = DeviceSettingsStore()
        // Peak Hold is Off by default. Explicitly enable it in the in-memory
        // fixture to exercise the newly added channels' hold values as well.
        settings.record(.uint32(MeterDisplaySettings.PeakHoldMode.infinite.wireValue),
                        for: PropertyAddress(selector: .peakHoldMode))
        state.device = ThunderboltDeviceConnection(
            identifier: SimulatedDevice.symphonyIO32ch(deviceUID: "converter-meter-test").identifier,
            audioDeviceID: 0, settingsStore: settings, driver: driver)
        state.transportType = .thunderbolt
        state.connectionMode = .hardware
        state.isHardwareInitialized = true
        state.primaryBoardType = .none
        state.secondaryBoardType = .none
        state.connectedUnit = nil
        state.converterSystem = nil
        state.meterDevice = nil
        return (state, driver)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition(), "The app meter loop did not publish the expected frame")
    }

    @Test("late discovery publishes the real port-2 playback words, even with activity on port 1")
    func port2AfterThePollStartedAt32() async throws {
        let (state, driver) = makeState()
        var words = [UInt32](repeating: 0, count: 256)
        words[64] = 128 << 24       // Host output 1: a distinct level, not to be mirrored.
        words[118] = 32 << 24       // Reported hardware log: host outputs 55/56.
        words[119] = 30 << 24
        words[127] = 64 << 24       // Host output 64 must be reachable too.
        driver.meterWords = words
        state.startMeterPolling()
        defer { state.stopMeterPolling() }
        #expect(state.outputMeterLevels.count == 32)
        try await waitUntil { state.outputMeterLevels.first == MeterReading.card(word: words[64]).level }
        state.converterSystem = try #require(ConverterSystem(
            simulationName: "ad16x+da16x+da16x|da16x+dd16x"))
        try await waitUntil { state.outputMeterLevels.count == 64 && state.outputMeterLevels[54] > -60 }
        #expect(state.inputMeterLevels.count == 32) // Not 64 invented inputs.
        for (channel, word) in [(0, 64), (54, 118), (55, 119), (63, 127)] {
            #expect(state.outputMeterLevels[channel] == MeterReading.card(word: words[word]).level)
            #expect(state.outputPeakHold[channel] == state.outputMeterLevels[channel])
        }
        #expect(state.outputMeterLevels[32] == -60) // No signal fabricated on another output.
    }

    @Test("capture and peak hold reach input 64 on a different converter inventory")
    func port2InputWords() async throws {
        let (state, driver) = makeState()
        var words = [UInt32](repeating: 0, count: 256)
        words[31] = 128 << 24
        words[32] = 64 << 24
        words[63] = 32 << 24
        driver.meterWords = words
        state.startMeterPolling()
        defer { state.stopMeterPolling() }
        state.converterSystem = try #require(ConverterSystem(simulationName: "ad16x+ad16x|ad16x+ad16x"))
        try await waitUntil { state.inputMeterLevels.count == 64 && state.inputMeterLevels[63] > -60 }
        #expect(state.outputMeterLevels.isEmpty && state.outputPeakHold.isEmpty)
        for channel in [31, 32, 63] {
            #expect(state.inputMeterLevels[channel] == MeterReading.card(word: words[channel]).level)
            #expect(state.inputPeakHold[channel] == state.inputMeterLevels[channel])
        }
    }

    @Test("discovery known at startup overrides the old connection's 32-channel count")
    func knownAtStart() throws {
        let (state, _) = makeState()
        state.converterSystem = try #require(ConverterSystem(simulationName: "da16x+da16x|da16x+da16x"))
        state.startMeterPolling()
        defer { state.stopMeterPolling() }
        #expect(state.inputMeterLevels.isEmpty && state.inputPeakHold.isEmpty)
        #expect(state.outputMeterLevels.count == 64 && state.outputPeakHold.count == 64)
    }

    @Test("bank sizes grow and shrink independently as ports and converter chains change")
    func liveLayoutChanges() throws {
        let (state, _) = makeState()
        let twoPorts = try #require(ConverterSystem(simulationName: "ad16x+ad16x|ad16x+da16x"))
        state.converterSystem = twoPorts
        state.resizeConverterMeterBanksIfNeeded()
        #expect(state.inputMeterLevels.count == 48 && state.inputPeakHold.count == 48)
        #expect(state.outputMeterLevels.count == 16 && state.outputPeakHold.count == 16)
        state.inputMeterLevels[0] = -12; state.inputPeakHold[0] = -6
        state.outputMeterLevels[0] = -18; state.outputPeakHold[0] = -9
        state.converterSystem = try #require(ConverterSystem(simulationName: "ad16x+da16x"))
        state.resizeConverterMeterBanksIfNeeded()
        #expect(state.inputMeterLevels.count == 16 && state.inputPeakHold.count == 16)
        #expect(state.inputMeterLevels[0] == -12 && state.inputPeakHold[0] == -6)
        #expect(state.outputMeterLevels[0] == -18 && state.outputPeakHold[0] == -9)
        state.converterSystem = twoPorts
        state.resizeConverterMeterBanksIfNeeded()
        #expect(state.inputMeterLevels.count == 48 && state.inputPeakHold.count == 48)
        #expect(state.inputMeterLevels[16...].allSatisfy { $0 == -60 })
        #expect(state.inputPeakHold[16...].allSatisfy { $0 == -60 })
    }

    @Test("the running loop removes port-2-only displays after a 64-to-32 selection")
    func shrinkInTheLoop() async throws {
        let (state, driver) = makeState()
        driver.meterWords = [UInt32](repeating: 0, count: 256)
        state.converterSystem = try #require(ConverterSystem(simulationName: "ad16x+da16x|ad16x+da16x"))
        state.startMeterPolling()
        defer { state.stopMeterPolling() }
        #expect(state.inputMeterLevels.count == 32 && state.outputMeterLevels.count == 32)
        state.converterSystem = try #require(ConverterSystem(simulationName: "ad16x+da16x"))
        try await waitUntil { state.inputMeterLevels.count == 16 && state.outputMeterLevels.count == 16 }
        #expect(state.inputPeakHold.count == 16 && state.outputPeakHold.count == 16)
    }

    @Test("USB, Symphony I/O and unknown converter layouts keep their existing bank sizing")
    func unrelatedLayoutsUnchanged() throws {
        let (state, _) = makeState()
        state.inputMeterLevels = [-12, -24]; state.inputPeakHold = [-6, -18]
        state.outputMeterLevels = [-9]; state.outputPeakHold = [-3]
        func unchanged() {
            #expect(state.inputMeterLevels == [-12, -24] && state.inputPeakHold == [-6, -18])
            #expect(state.outputMeterLevels == [-9] && state.outputPeakHold == [-3])
        }
        state.resizeConverterMeterBanksIfNeeded() // No converter system yet.
        unchanged()
        state.primaryBoardType = .analogADDA16
        state.resizeConverterMeterBanksIfNeeded() // Symphony I/O.
        unchanged()
        state.converterSystem = try #require(ConverterSystem(simulationName: "ad16x|da16x"))
        state.transportType = .usb // A stale converter description must not resize USB.
        state.resizeConverterMeterBanksIfNeeded()
        unchanged()
    }
}
