import ComposableArchitecture
@preconcurrency import CoreBluetooth
@preconcurrency import CoreBluetoothMock
import FCBComposable
import Foundation
import RNodeMock
import Testing

@testable import RNodeKit

extension CBMBackedTests {
    @Suite @MainActor
    struct SessionHandshakeTests {
        static let expectedInfo = RNodeRadioInfo(
            name: "RNode 1A2B", firmwareMajor: 1, firmwareMinor: 86, platform: 0x80, mcu: 0x81,
            reported: sidebandConfig)

        /// Detect (4 frames from one write), the five setters in RNS order with sidebandConfig's values, radio on.
        static let handshakeFrames: [KISSFrame] = [
            KISSFrame(command: 0x08, payload: Data([0x73])),
            KISSFrame(command: 0x50, payload: Data([0x00])),
            KISSFrame(command: 0x48, payload: Data([0x00])),
            KISSFrame(command: 0x49, payload: Data([0x00])),
            KISSFrame(command: 0x01, payload: Data([0x33, 0xBE, 0x27, 0xA0])),
            KISSFrame(command: 0x02, payload: Data([0x00, 0x00, 0xF4, 0x24])),
            KISSFrame(command: 0x03, payload: Data([0x00])),
            KISSFrame(command: 0x04, payload: Data([0x08])),
            KISSFrame(command: 0x05, payload: Data([0x06])),
            KISSFrame(command: 0x06, payload: Data([0x01])),
        ]

        static let radioOff = KISSFrame(command: 0x06, payload: Data([0x00]))
        static let radioOn = KISSFrame(command: 0x06, payload: Data([0x01]))
        static let leave = KISSFrame(command: 0x0A, payload: Data([0xFF]))

        static var tx30: RNodeRadioConfig {
            var config = sidebandConfig
            config.txPowerDBm = 30
            return config
        }

        static let rejectedTerminal = RNodeEvent.connection(.disconnected(reason: RNodeSession.configurationRejectedReason))

        // MARK: Events and the happy path

        @Test func eventsReplayDisconnectedBeforeAnyConnect() async {
            let session = RNodeSession(central: .testValue)
            let (events, matched) = await collect(session.events(), timeout: .seconds(2)) { _ in true }
            #expect(matched)
            #expect(events.first == .connection(.disconnected(reason: nil)))
        }

        @Test func connectWritesDetectThenTheFiveSettersThenRadioOn() async {
            let rig = await makeConnectedRig()
            #expect(rig.info != nil)
            #expect(rig.device.receivedFrames == Self.handshakeFrames)
            await rig.session.disconnect()
        }

        @Test func connectEndsConnectedThenConfigured() async {
            let rig = await makeRadio()
            let events = rig.session.events()
            await rig.session.connect(radio: rig.radio.id, config: sidebandConfig)
            let (seen, matched) = await collect(events) { $0.isConfigured }
            #expect(matched)
            #expect(seen.compactMap(\.connectionState) == [.disconnected(reason: nil), .connecting, .configuring, .connected])
            #expect(seen.last?.isConfigured == true)
            await rig.session.disconnect()
        }

        @Test func configuredInfoCarriesTheEchoes() async {
            let rig = await makeConnectedRig()
            #expect(rig.info == Self.expectedInfo)
            await rig.session.disconnect()
        }

        // MARK: Step order and detect

        @Test func aSetterIsNotWrittenBeforeThePreviousEcho() async {
            let clock = TestClock<Duration>()
            let device = MockRNodeDevice()
            device.silentCommands = [RNodeCommand.frequency]
            let rig = await makeRadio(device, clock: clock)
            let events = rig.session.events()
            let connecting = Task { await rig.session.connect(radio: rig.radio.id, config: sidebandConfig) }
            #expect(await waitForReplyTimer(rig.session, step: RNodeCommand.frequency))
            await clock.advance(by: .milliseconds(4900))
            let early = await waitUntil(timeout: .milliseconds(300)) {
                device.receivedFrames.contains { $0.command == RNodeCommand.bandwidth }
            }
            #expect(!early)
            // 1 ms past the deadline: a timer task reaching the clock late still fires (TestClock suspends a sleep
            // whose deadline equals `now`).
            await clock.advance(by: .milliseconds(101))
            #expect(await waitUntil { device.receivedFrames.contains { $0.command == RNodeCommand.bandwidth } })
            let (seen, _) = await collect(events) { $0.rejection != nil }
            #expect(seen.compactMap(\.rejection) == [[
                RNodeParameterMismatch(field: .frequency, requested: 868_100_000, reported: nil),
            ]])
            await rig.session.disconnect()
            await connecting.value
        }

        @Test func missingDetectIsRetryable() async {
            await expectRetryableWhenSilent(RNodeCommand.detect)
        }

        /// Spec §5.2 step 1 requires PLATFORM as well as DETECT (preflight #24).
        @Test func missingPlatformIsRetryable() async {
            await expectRetryableWhenSilent(RNodeCommand.platform)
        }

        private func expectRetryableWhenSilent(_ command: UInt8) async {
            let clock = TestClock<Duration>()
            let device = MockRNodeDevice()
            device.silentCommands = [command]
            let rig = await makeRadio(device, clock: clock)
            let events = rig.session.events()
            let connecting = Task { await rig.session.connect(radio: rig.radio.id, config: sidebandConfig) }
            #expect(await waitForReplyTimer(rig.session, step: RNodeCommand.detect))
            await clock.advance(by: .milliseconds(5001))
            let (seen, matched) = await collect(events) { $0.isReconnecting }
            #expect(matched)
            #expect(seen.last == .connection(.reconnecting(attempt: 1)))
            #expect(!seen.contains { $0.isTerminal })
            #expect(!device.receivedFrames.contains { $0.command == RNodeCommand.frequency })
            await rig.session.disconnect()
            await connecting.value
        }

        // MARK: Firmware floor

        @Test func firmware151IsTerminal() async {
            let device = MockRNodeDevice(firmware: (1, 51))
            let rig = await makeRadio(device)
            let events = rig.session.events()
            await rig.session.connect(radio: rig.radio.id, config: sidebandConfig)
            let (seen, matched) = await collect(events) { $0.isTerminal }
            #expect(matched)
            #expect(seen.last == .connection(.disconnected(reason: RNodeSession.firmwareTooOldReason)))
            #expect(!seen.contains { $0.isReconnecting })
            #expect(!device.receivedFrames.contains { (0x01...0x06).contains($0.command) })
            await rig.session.disconnect()
        }

        @Test func firmware152Connects() async {
            let rig = await makeConnectedRig(MockRNodeDevice(firmware: (1, 52)))
            #expect(rig.info?.firmwareMajor == 1)
            #expect(rig.info?.firmwareMinor == 52)
            await rig.session.disconnect()
        }

        // MARK: Validation

        @Test func frequencyWithin100HzIsAccepted() async {
            let device = MockRNodeDevice()
            device.frequencyOffsetHz = 100
            let rig = await makeRadio(device)
            let events = rig.session.events()
            await rig.session.connect(radio: rig.radio.id, config: sidebandConfig)
            let (seen, matched) = await collect(events) { $0.isConfigured || $0.isTerminal }
            #expect(matched)
            #expect(seen.contains(.connection(.connected)))
            #expect(seen.last?.configuredInfo?.reported.frequencyHz == 868_100_100)
            await rig.session.disconnect()
        }

        @Test func frequencyOff101HzIsRejected() async {
            let device = MockRNodeDevice()
            device.frequencyOffsetHz = 101
            let seen = await rejectedEvents(device, config: sidebandConfig)
            #expect(seen.compactMap(\.rejection) == [[
                RNodeParameterMismatch(field: .frequency, requested: 868_100_000, reported: 868_100_101),
            ]])
            #expect(seen.last == Self.rejectedTerminal)
        }

        /// The tolerance is two-sided: a radio tuned 101 Hz low is rejected too.
        @Test func frequencyLowBy101HzIsRejected() async {
            let device = MockRNodeDevice()
            device.frequencyOffsetHz = -101
            let seen = await rejectedEvents(device, config: sidebandConfig)
            #expect(seen.compactMap(\.rejection) == [[
                RNodeParameterMismatch(field: .frequency, requested: 868_100_000, reported: 868_099_899),
            ]])
            #expect(seen.last == Self.rejectedTerminal)
        }

        @Test func clampedTXPowerIsRejectedBeforeTheRadioTurnsOn() async {
            let device = MockRNodeDevice(maxTXPower: 22)
            let seen = await rejectedEvents(device, config: Self.tx30)
            #expect(seen.compactMap(\.rejection) == [[
                RNodeParameterMismatch(field: .txPower, requested: 30, reported: 22),
            ]])
            #expect(Array(device.receivedFrames.suffix(2)) == [Self.radioOff, Self.leave])
            #expect(!device.receivedFrames.contains(Self.radioOn))
            #expect(device.radioOnline == false)
        }

        @Test func aMissingEchoIsAMismatchWithNoReply() async {
            let clock = TestClock<Duration>()
            let device = MockRNodeDevice()
            device.silentCommands = [RNodeCommand.codingRate]
            let rig = await makeRadio(device, clock: clock)
            let events = rig.session.events()
            let connecting = Task { await rig.session.connect(radio: rig.radio.id, config: sidebandConfig) }
            #expect(await waitForReplyTimer(rig.session, step: RNodeCommand.codingRate))
            await clock.advance(by: .milliseconds(5001))
            let (seen, matched) = await collect(events) { $0.isTerminal || $0.isReconnecting }
            #expect(matched)
            #expect(seen.compactMap(\.rejection) == [[
                RNodeParameterMismatch(field: .codingRate, requested: 6, reported: nil),
            ]])
            #expect(seen.last == Self.rejectedTerminal)
            await rig.session.disconnect()
            await connecting.value
        }

        @Test func everyMismatchIsListed() async {
            let device = MockRNodeDevice(maxTXPower: 22)
            device.frequencyOffsetHz = 500
            let seen = await rejectedEvents(device, config: Self.tx30)
            #expect(seen.compactMap(\.rejection) == [[
                RNodeParameterMismatch(field: .frequency, requested: 868_100_000, reported: 868_100_500),
                RNodeParameterMismatch(field: .txPower, requested: 30, reported: 22),
            ]])
        }

        @Test func aRejectedConfigurationDoesNotRetry() async {
            let clock = TestClock<Duration>()
            let rig = await makeRadio(MockRNodeDevice(maxTXPower: 22), clock: clock)
            let events = rig.session.events()
            await rig.session.connect(radio: rig.radio.id, config: Self.tx30)
            let (seen, matched) = await collect(events) { $0.isTerminal || $0.isReconnecting }
            #expect(matched)
            #expect(seen.last == Self.rejectedTerminal)
            let later = rig.session.events()
            await clock.advance(by: .seconds(60))
            let (after, _) = await collect(later, timeout: .milliseconds(500)) { $0.isReconnecting }
            #expect(!after.contains { $0.isReconnecting })
            #expect(rig.connects == 1)
            await rig.session.disconnect()
        }

        @Test func rejectionIsReportedBeforeTheTerminalEnd() async {
            let seen = await rejectedEvents(MockRNodeDevice(maxTXPower: 22), config: Self.tx30)
            let rejected = seen.firstIndex { $0.rejection != nil }
            let terminal = seen.firstIndex(of: Self.rejectedTerminal)
            #expect(rejected != nil)
            #expect(terminal != nil)
            if let rejected, let terminal { #expect(rejected < terminal) }
        }

        /// A rejection stays terminal even if the link drops while radio-off and LEAVE are being written
        /// (TestClock unadvanced, so the 1 s LEAVE bound never ends the write: only the drop can).
        @Test func aDropWhileLeavingAfterARejectionStaysTerminal() async {
            let clock = TestClock<Duration>()
            let gate = AsyncGate()
            let reached = LockIsolated(false)
            let rig = await makeRadio(MockRNodeDevice(maxTXPower: 22), clock: clock, wrap: {
                gatedWrites($0, matching: { $0 == RNodeCommand.leave }, gate: gate, reached: reached)
            })
            let events = rig.session.events()
            let connecting = Task { await rig.session.connect(radio: rig.radio.id, config: Self.tx30) }
            #expect(await waitUntil { reached.value })
            rig.device.simulateDisconnect()
            let (seen, matched) = await collect(events) { $0.isTerminal || $0.isReconnecting }
            #expect(matched)
            #expect(seen.compactMap(\.rejection).count == 1)
            #expect(seen.last == Self.rejectedTerminal)
            #expect(!seen.contains { $0.isReconnecting })
            await gate.open()
            await rig.session.disconnect()
            await connecting.value
        }

        @Test func aRadioThatWillNotStartIsRejected() async {
            let device = MockRNodeDevice()
            device.radioStartFails = true
            let seen = await rejectedEvents(device, config: sidebandConfig)
            #expect(seen.contains(.radioError(code: 1)))
            #expect(seen.compactMap(\.rejection) == [[
                RNodeParameterMismatch(field: .radioState, requested: 1, reported: 0),
            ]])
            #expect(seen.last == Self.rejectedTerminal)
            #expect(device.receivedFrames.last == Self.leave)
        }

        /// The firmware echoes RADIO_STATE 01 twice (FW/RNode_Firmware.ino:537, 929-930).
        @Test func aDuplicateRadioStateEchoIsIgnored() async {
            let raw = LockIsolated<[Data]>([])
            let rig = await makeRadio(wrap: { teeNotifications($0, into: raw) })
            let events = rig.session.events()
            await rig.session.connect(radio: rig.radio.id, config: sidebandConfig)
            let (seen, configured) = await collect(events) { $0.isConfigured }
            #expect(configured)
            let (after, _) = await collect(events, timeout: .milliseconds(500)) { $0.isConfigured }
            var decoder = KISSDecoder()
            var notified: [KISSFrame] = []
            for data in raw.value { notified += decoder.feed(data) }
            #expect(notified.filter { $0 == Self.radioOn }.count == 2)   // precondition: the radio sent both
            let all = seen + after
            #expect(all.filter(\.isConfigured).count == 1)
            #expect(!all.contains { if case .radioError = $0 { return true } else { return false } })
            #expect(!all.contains { $0.rejection != nil })
            #expect(await rig.session.connectionState == .connected)
            await rig.session.disconnect()
        }

        @Test func statsDuringTheHandshakeDoNotFailAStep() async {
            let device = MockRNodeDevice()
            let chtm = Data([0x00, 0x64, 0x00, 0x32, 0x03, 0xE8, 0x01, 0xF4, 0x3C, 0x28, 0xFF])
            device.onWrite = { [weak device] data in
                if data.count >= 2, data[data.startIndex + 1] == RNodeCommand.bandwidth {
                    device?.injectChannelStats(chtm)
                }
            }
            let rig = await makeRadio(device)
            let events = rig.session.events()
            await rig.session.connect(radio: rig.radio.id, config: sidebandConfig)
            let (seen, configured) = await collect(events) { $0.isConfigured }
            #expect(configured)
            #expect(seen.contains(.channelStats(RNodeChannelStats(
                airtimeShort: 1.0, airtimeLong: 0.5, channelLoadShort: 10.0, channelLoadLong: 5.0,
                currentRSSI: -97, noiseFloor: -117, interferenceRSSI: nil))))
            #expect(seen.contains(.connection(.connected)))
            #expect(!seen.contains { $0.isReconnecting })
            await rig.session.disconnect()
        }

        // MARK: Handshake timeout

        /// setNotify is where iOS pairs: however long it takes, the 30 s starts after it returns (ruling #20).
        @Test func handshakeTimeoutStartsAfterSubscribe() async {
            let clock = TestClock<Duration>()
            let gate = AsyncGate()
            let reached = LockIsolated(false)
            let rig = await makeRadio(clock: clock, wrap: { gatedSetNotify($0, gate: gate, reached: reached) })
            let events = rig.session.events()
            let connecting = Task { await rig.session.connect(radio: rig.radio.id, config: sidebandConfig) }
            #expect(await waitUntil { reached.value })
            await clock.advance(by: .seconds(45))
            await gate.open()
            let (seen, matched) = await collect(events, timeout: .seconds(10)) {
                $0.connectionState == .connected || $0.isReconnecting
            }
            #expect(matched)
            #expect(seen.last == .connection(.connected))
            #expect(!seen.contains { $0.isReconnecting })
            await rig.session.disconnect()
            await connecting.value
        }

        /// The frequency write is held before it reaches the radio, so no echo timer runs: only the handshake
        /// timer can end the attempt (ruling #18).
        @Test func handshakeTimesOutAfter30Seconds() async {
            let clock = TestClock<Duration>()
            let gate = AsyncGate()
            let reached = LockIsolated(false)
            let isFrequency: @Sendable (Data) -> Bool = { $0.count >= 2 && $0[$0.startIndex + 1] == RNodeCommand.frequency }
            let rig = await makeRadio(clock: clock, wrap: { gatedWrites($0, matching: isFrequency, gate: gate, reached: reached) })
            let events = rig.session.events()
            let connecting = Task { await rig.session.connect(radio: rig.radio.id, config: sidebandConfig) }
            #expect(await waitUntil { reached.value })
            #expect(await sessionWaitUntil { await rig.session.handshakeTimerArmed })
            await clock.advance(by: .milliseconds(29_999))
            let (early, reconnectedEarly) = await collect(events, timeout: .milliseconds(300)) { $0.isReconnecting }
            #expect(!reconnectedEarly)
            #expect(early.last == .connection(.configuring))
            let later = rig.session.events()
            await clock.advance(by: .milliseconds(2))   // to 30.001 s: past the deadline, not on it
            let (seen, matched) = await collect(later) { $0.isReconnecting }
            #expect(matched)
            #expect(seen.last == .connection(.reconnecting(attempt: 1)))
            await gate.open()
            await rig.session.disconnect()
            await connecting.value
        }

        // MARK: Adapter and radio lookup

        @Test func connectWhilePoweredOffWaitsThenConnects() async {
            let rig = await makeRadio(initialState: .poweredOff)
            let events = rig.session.events()
            let connecting = Task { await rig.session.connect(radio: rig.radio.id, config: sidebandConfig) }
            let (seenOff, sawUnavailable) = await collect(events) { $0.isAdapterUnavailable }
            #expect(sawUnavailable)
            #expect(seenOff.filter(\.isAdapterUnavailable) == [.adapterUnavailable(.poweredOff)])
            let after = rig.session.events()
            CBMCentralManagerMock.simulatePowerOn()
            let (_, configured) = await collect(after, timeout: .seconds(10)) { $0.isConfigured }
            #expect(configured)
            await rig.session.disconnect()
            await connecting.value
        }

        @Test func unknownRadioIsTerminal() async {
            let rig = await makeRadio()
            let events = rig.session.events()
            await rig.session.connect(radio: UUID(), config: sidebandConfig)
            let (seen, matched) = await collect(events) { $0.isTerminal }
            #expect(matched)
            #expect(seen.compactMap(\.connectionState) == [
                .disconnected(reason: nil), .connecting, .disconnected(reason: "radio not found"),
            ])
            #expect(!rig.log.value.contains("connect"))
            await rig.session.disconnect()
        }

        // MARK: Disconnect

        @Test func disconnectWritesLeaveFirst() async {
            let rig = await makeConnectedRig()
            #expect(rig.info != nil)
            await rig.session.disconnect()
            let log = rig.rig.log.value
            let drop = log.lastIndex(of: "disconnect")
            #expect(drop != nil)
            if let drop { #expect(drop > 0 && log[drop - 1] == "write:0A") }
            #expect(rig.device.receivedFrames.last == Self.leave)
        }

        /// The LEAVE bound is 1 s on the injected clock, pinned from both sides (controller ruling, fix round 1):
        /// still waiting at 0.999 s, returned at 1.001 s.
        @Test func disconnectReturnsWhenLeaveIsNotAcknowledged() async {
            let clock = TestClock<Duration>()
            let gate = AsyncGate()
            let reached = LockIsolated(false)
            let rig = await makeConnectedRig(clock: clock, wrap: {
                gatedWrites($0, matching: { $0 == RNodeCommand.leave }, gate: gate, reached: reached)
            })
            #expect(rig.info != nil)
            let session = rig.session
            let done = LockIsolated(false)
            Task {
                await session.disconnect()
                done.setValue(true)
            }
            // The bound's deadline is fixed before the LEAVE write starts, so `reached` means it is set.
            #expect(await waitUntil { reached.value })
            await clock.advance(by: .milliseconds(999))
            #expect(!(await waitUntil(timeout: .milliseconds(300)) { done.value }))
            await clock.advance(by: .milliseconds(2))
            #expect(await waitUntil { done.value })
            await gate.open()
        }

        @Test func disconnectEndsDisconnectedNil() async {
            let rig = await makeConnectedRig()
            #expect(rig.info != nil)
            await rig.session.disconnect()
            let (seen, _) = await collect(rig.session.events(), timeout: .seconds(1)) { _ in true }
            #expect(seen.first == .connection(.disconnected(reason: nil)))
            let stillConnected = await rig.rig.radio.central.retrieveConnected([RNodeGATT.serviceUUID])
            #expect(!stillConnected.map(\.id).contains(rig.rig.radio.id))
        }

        // MARK: Helpers

        /// Connects with `config` and returns the events up to the terminal end (or a reconnect, which fails the
        /// caller's terminal assertion).
        private func rejectedEvents(_ device: MockRNodeDevice, config: RNodeRadioConfig) async -> [RNodeEvent] {
            let rig = await makeRadio(device)
            let events = rig.session.events()
            await rig.session.connect(radio: rig.radio.id, config: config)
            let (seen, matched) = await collect(events) { $0.isTerminal || $0.isReconnecting }
            #expect(matched)
            await rig.session.disconnect()
            return seen
        }
    }
}
