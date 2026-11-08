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
    struct SessionTrafficTests {
        /// Has a FEND and a FESC in it, so the frame is escaped.
        nonisolated static let packet = Data([0x01, 0xC0, 0x02, 0xDB, 0x03]) + Data(repeating: 0x42, count: 27)
        nonisolated static let sentinel = Data("sentinel".utf8)
        /// 00 64 00 32 03 E8 01 F4 3C 28 FF: 1.0 %, 0.5 %, 10.0 %, 5.0 %, -97 dBm, -117 dBm, no interference.
        nonisolated static let chtm = Data([0x00, 0x64, 0x00, 0x32, 0x03, 0xE8, 0x01, 0xF4, 0x3C, 0x28, 0xFF])

        // MARK: Sending

        @Test func sendWritesOneDataFrame() async throws {
            let rig = await makeConnectedRig()
            #expect(rig.info != nil)
            let before = rig.device.receivedWrites.count
            try await rig.session.send(Self.packet)
            #expect(rig.device.receivedPackets.last == Self.packet)
            #expect(Array(rig.device.receivedWrites.dropFirst(before)) == [RNodeCommand.data(Self.packet)])
            await rig.session.disconnect()
        }

        @Test func sendOf508BytesSucceeds() async throws {
            let rig = await makeConnectedRig()
            #expect(rig.info != nil)
            let packet = Data((0..<508).map { UInt8(truncatingIfNeeded: $0) })
            try await rig.session.send(packet)
            #expect(rig.device.receivedPackets.last == packet)
            await rig.session.disconnect()
        }

        @Test func sendOf509BytesThrowsBeforeTouchingBLE() async {
            let rig = await makeConnectedRig()
            #expect(rig.info != nil)
            let before = rig.device.receivedWrites.count
            await #expect(throws: RNodeSessionError.packetTooLarge) {
                try await rig.session.send(Data(repeating: 0x11, count: 509))
            }
            #expect(rig.device.receivedWrites.count == before)
            await rig.session.disconnect()
        }

        @Test func sendOfZeroBytesThrows() async {
            let rig = await makeConnectedRig()
            #expect(rig.info != nil)
            let before = rig.device.receivedWrites.count
            await #expect(throws: RNodeSessionError.emptyPacket) {
                try await rig.session.send(Data())
            }
            #expect(rig.device.receivedWrites.count == before)
            await rig.session.disconnect()
        }

        /// Never connected, and mid-handshake (`.configuring`, a radio known and subscribed): both refuse.
        @Test func sendBeforeConnectedThrowsNotConnected() async {
            let idle = RNodeSession(central: .testValue)
            await #expect(throws: RNodeSessionError.notConnected) { try await idle.send(Self.packet) }

            let clock = TestClock<Duration>()
            let device = MockRNodeDevice()
            device.silentCommands = [RNodeCommand.frequency]
            let rig = await makeRadio(device, clock: clock)
            let connecting = Task { await rig.session.connect(radio: rig.radio.id, config: sidebandConfig) }
            #expect(await waitForReplyTimer(rig.session, step: RNodeCommand.frequency))
            #expect(await rig.session.connectionState == .configuring)
            await #expect(throws: RNodeSessionError.notConnected) { try await rig.session.send(Self.packet) }
            #expect(device.receivedPackets.isEmpty)
            await rig.session.disconnect()
            await connecting.value
        }

        /// Spec §5.3: acknowledged writes whenever RX advertises `.write`, even alongside `.writeWithoutResponse`.
        @Test func writesUseWithResponseWhenRXAdvertisesWrite() async throws {
            let rig = await makeConnectedRig(MockRNodeDevice(rxProperties: [.write, .writeWithoutResponse]))
            #expect(rig.info != nil)
            try await rig.session.send(Self.packet)
            #expect(rig.device.receivedPackets.last == Self.packet)
            #expect(!rig.device.lastWriteTypes.isEmpty)
            #expect(rig.device.lastWriteTypes.allSatisfy { $0 == .withResponse })
            await rig.session.disconnect()
        }

        @Test func writesUseWithoutResponseOnlyWithoutWrite() async throws {
            let rig = await makeConnectedRig(MockRNodeDevice(rxProperties: [.writeWithoutResponse]))
            #expect(rig.info != nil)
            try await rig.session.send(Self.packet)
            #expect(await waitUntil { rig.device.receivedPackets.last == Self.packet })
            #expect(!rig.device.lastWriteTypes.isEmpty)
            #expect(rig.device.lastWriteTypes.allSatisfy { $0 == .withoutResponse })
            await rig.session.disconnect()
        }

        /// Ruling #26: the live central reports 20 without response and 512 with, so only the without-response
        /// length gives 20-byte chunks.
        @Test func chunksNeverExceedTheWithoutResponseLength() async throws {
            let packet = Data((0..<300).map { UInt8(truncatingIfNeeded: $0 * 7) })
            let writes = try await chunkWrites(of: packet, withoutResponse: 20, withResponse: 512)
            #expect(writes.count > 1)
            #expect(writes.dropLast().allSatisfy { $0.count == 20 })
            #expect((writes.last?.count ?? 0) <= 20)
        }

        /// Ruling #26: CBM caps its MTU at 517, so the 600 comes from a wrapper. The packet is half FENDs, so its
        /// escaped frame is longer than 600.
        @Test func chunksAreCappedAt512() async throws {
            let packet = Data((0..<508).map { $0 % 2 == 0 ? 0xC0 : UInt8(truncatingIfNeeded: $0) })
            let writes = try await chunkWrites(of: packet, withoutResponse: 600, withResponse: 600)
            #expect(writes.count > 1)
            #expect(writes.dropLast().allSatisfy { $0.count == 512 })
            #expect((writes.last?.count ?? 0) <= 512)
        }

        /// Ruling #27: a central reporting 0 (CBM when not connected) still gets 20-byte chunks.
        @Test func chunkSizeHasAFloorOf20() async throws {
            let packet = Data((0..<100).map { UInt8(truncatingIfNeeded: $0) })
            let writes = try await chunkWrites(of: packet, withoutResponse: 0, withResponse: 0)
            #expect(writes.count > 1)
            #expect(writes.dropLast().allSatisfy { $0.count == 20 })
            #expect((writes.last?.count ?? 0) <= 20)
        }

        /// FCB holds one write continuation per characteristic: without the slot, a second write fails the first.
        @Test func concurrentSendsAllComplete() async {
            let rig = await makeConnectedRig()
            #expect(rig.info != nil)
            let packets = (0..<10).map { Data(repeating: UInt8(0x10 + $0), count: 40 + $0) }
            let session = rig.session
            let failures = await withTaskGroup(of: Bool.self) { group in
                for packet in packets {
                    group.addTask {
                        do {
                            try await session.send(packet)
                            return false
                        } catch {
                            return true
                        }
                    }
                }
                var failed = 0
                for await didFail in group where didFail { failed += 1 }
                return failed
            }
            #expect(failures == 0)
            #expect(await waitUntil { rig.device.receivedPackets.count >= 10 })
            #expect(rig.device.receivedPackets.count == 10)
            #expect(Set(rig.device.receivedPackets) == Set(packets))
            await rig.session.disconnect()
        }

        @Test func chunksOfTwoFramesNeverInterleave() async throws {
            let rig = await makeConnectedRig(wrap: { lengths($0, withoutResponse: 20, withResponse: 512) })
            #expect(rig.info != nil)
            let before = rig.device.receivedFrames.count
            let first = Data(repeating: 0xAA, count: 300)
            let second = Data(repeating: 0x55, count: 300)
            let session = rig.session
            async let a: Void = session.send(first)
            async let b: Void = session.send(second)
            try await a
            try await b
            let frames = Array(rig.device.receivedFrames.dropFirst(before))
            let expected = [KISSFrame(command: RNodeCommand.data, payload: first),
                            KISSFrame(command: RNodeCommand.data, payload: second)]
            #expect(frames == expected || frames == expected.reversed())
            await rig.session.disconnect()
        }

        // MARK: Receiving

        @Test func receivedPacketCarriesItsSignal() async {
            let rig = await makeConnectedRig()
            #expect(rig.info != nil)
            rig.device.injectPacket(Self.packet, rssiByte: 0x5A, snrByte: 0x18)
            let packets = await packetsUntil(Self.packet, rig.events)
            #expect(packets == [.packet(Self.packet, rssi: -67, snr: 6.0)])
            await rig.session.disconnect()
        }

        @Test func signalIsClearedAfterEachPacket() async {
            let rig = await makeConnectedRig()
            #expect(rig.info != nil)
            let second = Data([0x07, 0x08, 0x09])
            rig.device.injectPacket(Self.packet, rssiByte: 0x5A, snrByte: 0x18)
            rig.device.injectPacket(second, rssiByte: nil, snrByte: nil)
            let packets = await packetsUntil(second, rig.events)
            #expect(packets.count == 2)
            if case .packet(_, let rssi, let snr)? = packets.first {
                #expect(rssi != nil && snr != nil)   // precondition: the first packet had its signal
            }
            #expect(packets.last == .packet(second, rssi: nil, snr: nil))
            await rig.session.disconnect()
        }

        @Test func negativeSNRIsSigned() async {
            let rig = await makeConnectedRig()
            #expect(rig.info != nil)
            rig.device.injectPacket(Self.packet, rssiByte: 0x5A, snrByte: 0xF0)
            let packets = await packetsUntil(Self.packet, rig.events)
            guard case .packet(_, _, let snr)? = packets.last else {
                Issue.record("no packet")
                return
            }
            #expect(snr == -4.0)
            await rig.session.disconnect()
        }

        /// Review Focus 5 and ruling #38: stats arrive, the link drops before their DATA frame, and the next packet
        /// after the reconnect carries no stale signal.
        @Test func staleSignalIsNotAttachedAfterAReconnect() async {
            let rig = await makeConnectedRig()
            #expect(rig.info != nil)
            rig.device.injectRawBytes(Data([0xC0, 0x23, 0x5A, 0xC0, 0xC0, 0x24, 0x18, 0xC0]))
            // Precondition: the session holds the stats.
            #expect(await sessionWaitUntil {
                let rssi = await rig.session.heldRSSI
                let snr = await rig.session.heldSNR
                return rssi != nil && snr != nil
            })
            rig.device.simulateDisconnect()
            let (seen, configured) = await collect(rig.events, timeout: .seconds(10)) { $0.isConfigured }
            #expect(configured)
            #expect(seen.contains(.connection(.reconnecting(attempt: 1))))
            rig.device.injectPacket(Self.packet, rssiByte: nil, snrByte: nil)
            let packets = await packetsUntil(Self.packet, rig.events)
            #expect(packets == [.packet(Self.packet, rssi: nil, snr: nil)])
            await rig.session.disconnect()
        }

        @Test func packetSplitAcrossNotificationsArrivesWhole() async {
            let rig = await makeConnectedRig()
            #expect(rig.info != nil)
            rig.device.notificationChunk = 7
            let packet = Data((0..<508).map { $0 % 50 == 0 ? 0xDB : UInt8(truncatingIfNeeded: $0 * 3) })
            rig.device.injectPacket(packet)
            rig.device.injectPacket(Self.sentinel, rssiByte: nil, snrByte: nil)
            let packets = await packetsUntil(Self.sentinel, rig.events)
            #expect(packets == [.packet(packet, rssi: -67, snr: 6.0), .packet(Self.sentinel, rssi: nil, snr: nil)])
            await rig.session.disconnect()
        }

        @Test func emptyDataFrameIsDropped() async {
            let raw = LockIsolated<[Data]>([])
            let rig = await makeConnectedRig(wrap: { teeNotifications($0, into: raw) })
            #expect(rig.info != nil)
            let empty = Data([0xC0, 0x00, 0xC0])
            rig.device.injectRawBytes(empty)
            rig.device.injectPacket(Self.sentinel, rssiByte: nil, snrByte: nil)
            let packets = await packetsUntil(Self.sentinel, rig.events)
            #expect(raw.value.contains(empty))   // precondition: the session was given the empty frame
            #expect(packets == [.packet(Self.sentinel, rssi: nil, snr: nil)])
            await rig.session.disconnect()
        }

        /// Stats belong to the DATA frame that follows them (spec §5.4), even an empty one that is not delivered:
        /// they must not ride on the next real packet.
        @Test func statsBeforeAnEmptyDataFrameAreCleared() async {
            let raw = LockIsolated<[Data]>([])
            let rig = await makeConnectedRig(wrap: { teeNotifications($0, into: raw) })
            #expect(rig.info != nil)
            let statsThenEmpty = Data([0xC0, 0x23, 0x5A, 0xC0, 0xC0, 0x24, 0x18, 0xC0, 0xC0, 0x00, 0xC0])
            rig.device.injectRawBytes(statsThenEmpty)
            rig.device.injectPacket(Self.sentinel, rssiByte: nil, snrByte: nil)
            let packets = await packetsUntil(Self.sentinel, rig.events)
            #expect(raw.value.contains(statsThenEmpty))   // precondition: the session was given the frames
            #expect(packets == [.packet(Self.sentinel, rssi: nil, snr: nil)])
            await rig.session.disconnect()
        }

        @Test func oversizeFrameIsDropped() async {
            let raw = LockIsolated<[Data]>([])
            let rig = await makeConnectedRig(wrap: { teeNotifications($0, into: raw) })
            #expect(rig.info != nil)
            let oversize = Data([0xC0, 0x00]) + Data(repeating: 0x11, count: 509) + Data([0xC0])
            rig.device.injectRawBytes(oversize)
            rig.device.injectPacket(Self.sentinel, rssiByte: nil, snrByte: nil)
            let packets = await packetsUntil(Self.sentinel, rig.events)
            #expect(raw.value.contains(oversize))   // precondition: the session was given the oversize frame
            #expect(await rig.session.decoder.oversizeDropped == 1)
            #expect(packets == [.packet(Self.sentinel, rssi: nil, snr: nil)])
            await rig.session.disconnect()
        }

        // MARK: Telemetry and radio errors

        @Test func channelStatsAreDecoded() async {
            let rig = await makeConnectedRig()
            #expect(rig.info != nil)
            rig.device.injectChannelStats(Self.chtm)
            let (seen, matched) = await collect(rig.events) { if case .channelStats = $0 { true } else { false } }
            #expect(matched)
            #expect(seen.last == .channelStats(RNodeChannelStats(
                airtimeShort: 1.0, airtimeLong: 0.5, channelLoadShort: 10.0, channelLoadLong: 5.0,
                currentRSSI: -97, noiseFloor: -117, interferenceRSSI: nil)))
            await rig.session.disconnect()
        }

        @Test func channelStatsWithInterferenceCarryIt() async {
            let rig = await makeConnectedRig()
            #expect(rig.info != nil)
            var payload = Self.chtm
            payload[10] = 0x50
            rig.device.injectChannelStats(payload)
            let (seen, matched) = await collect(rig.events) { if case .channelStats = $0 { true } else { false } }
            #expect(matched)
            guard case .channelStats(let stats)? = seen.last else { return }
            #expect(stats.interferenceRSSI == -77)
            await rig.session.disconnect()
        }

        @Test func wrongLengthChannelStatsAreIgnored() async {
            let raw = LockIsolated<[Data]>([])
            let rig = await makeConnectedRig(wrap: { teeNotifications($0, into: raw) })
            #expect(rig.info != nil)
            rig.device.injectChannelStats(Self.chtm.prefix(10))
            rig.device.injectPacket(Self.sentinel, rssiByte: nil, snrByte: nil)
            let (seen, matched) = await collect(rig.events) { $0 == .packet(Self.sentinel, rssi: nil, snr: nil) }
            #expect(matched)
            // Precondition: the session was given the 10-byte CHTM frame.
            #expect(raw.value.contains { $0.count >= 12 && $0.prefix(2) == Data([0xC0, RNodeCommand.statChannel]) })
            #expect(!seen.contains { if case .channelStats = $0 { true } else { false } })
            await rig.session.disconnect()
        }

        @Test func radioErrorIsReported() async {
            let rig = await makeConnectedRig()
            #expect(rig.info != nil)
            rig.device.injectError(0x05)
            rig.device.injectPacket(Self.sentinel, rssiByte: nil, snrByte: nil)
            let (seen, matched) = await collect(rig.events) { $0 == .packet(Self.sentinel, rssi: nil, snr: nil) }
            #expect(matched)
            #expect(seen.contains(.radioError(code: 5)))
            #expect(!seen.contains { $0.connectionState != nil })
            #expect(await rig.session.connectionState == .connected)
            await rig.session.disconnect()
        }

        /// ERROR_INITRADIO while connected: reported, the link ends retryably, is dropped, and configures again.
        @Test func initRadioErrorReconnects() async {
            let rig = await makeConnectedRig()
            #expect(rig.info != nil)
            let mark = Mark(rig)
            rig.device.injectError(0x01)
            let (seen, matched) = await collect(rig.events) { $0.isReconnecting }
            #expect(matched)
            #expect(Array(seen.suffix(2)) == [.radioError(code: 1), .connection(.reconnecting(attempt: 1))])
            await expectLinkDroppedThenConfigured(rig, since: mark)
            await rig.session.disconnect()
        }

        @Test func txFailedErrorReconnects() async {
            let rig = await makeConnectedRig()
            #expect(rig.info != nil)
            let mark = Mark(rig)
            rig.device.injectError(0x02)
            let (seen, matched) = await collect(rig.events) { $0.isReconnecting }
            #expect(matched)
            #expect(Array(seen.suffix(2)) == [.radioError(code: 2), .connection(.reconnecting(attempt: 1))])
            await expectLinkDroppedThenConfigured(rig, since: mark)
            await rig.session.disconnect()
        }

        /// The mock's RESET leaves BLE up (a real reboot usually drops it): the session drops it, then configures again.
        @Test func resetWhileConnectedReconnects() async {
            let rig = await makeConnectedRig()
            #expect(rig.info != nil)
            let mark = Mark(rig)
            rig.device.injectReset()
            let (seen, matched) = await collect(rig.events) { $0.isReconnecting }
            #expect(matched)
            #expect(seen.last == .connection(.reconnecting(attempt: 1)))
            await expectLinkDroppedThenConfigured(rig, since: mark)
            await rig.session.disconnect()
        }

        /// RESET means a reboot only with its F8 marker (FW/Utilities.h:830-835).
        @Test func resetWithoutItsMarkerIsIgnored() async {
            let raw = LockIsolated<[Data]>([])
            let rig = await makeConnectedRig(wrap: { teeNotifications($0, into: raw) })
            #expect(rig.info != nil)
            let unmarked = Data([0xC0, RNodeCommand.reset, 0x00, 0xC0])
            rig.device.injectRawBytes(unmarked)
            rig.device.injectPacket(Self.sentinel, rssiByte: nil, snrByte: nil)
            let (seen, matched) = await collect(rig.events) { $0 == .packet(Self.sentinel, rssi: nil, snr: nil) }
            #expect(matched)
            #expect(raw.value.contains(unmarked))   // precondition: the session was given the frame
            #expect(!seen.contains { $0.connectionState != nil })
            #expect(await rig.session.connectionState == .connected)
            #expect(rig.device.linkDrops == 0)
            await rig.session.disconnect()
        }

        // MARK: Partial frames

        @Test func stalledPartialFrameIsDiscardedAfter1250ms() async {
            let clock = TestClock<Duration>()
            let rig = await makeConnectedRig(clock: clock)
            #expect(rig.info != nil)
            await openPartialFrame(Data([0xC0, 0x00, 0x01, 0x02]), rig: rig, clock: clock)
            await clock.advance(by: .milliseconds(1250))
            #expect(await sessionWaitUntil { !(await rig.session.partialFrameTimerArmed) })
            rig.device.injectPacket(Self.sentinel, rssiByte: nil, snrByte: nil)
            let packets = await packetsUntil(Self.sentinel, rig.events)
            #expect(packets == [.packet(Self.sentinel, rssi: nil, snr: nil)])
            await rig.session.disconnect()
        }

        @Test func partialFrameWithinTheTimeoutIsKept() async {
            let clock = TestClock<Duration>()
            let rig = await makeConnectedRig(clock: clock)
            #expect(rig.info != nil)
            await openPartialFrame(Data([0xC0, 0x00, 0x01]), rig: rig, clock: clock)
            await clock.advance(by: .milliseconds(1249))
            let discarded = await sessionWaitUntil(timeout: .milliseconds(300)) {
                !(await rig.session.partialFrameTimerArmed)
            }
            #expect(!discarded)
            rig.device.injectRawBytes(Data([0x02, 0xC0]))
            let expected = Data([0x01, 0x02])
            let packets = await packetsUntil(expected, rig.events)
            #expect(packets == [.packet(expected, rssi: nil, snr: nil)])
            await rig.session.disconnect()
        }

        // MARK: Helpers

        /// Connects through a central whose `maximumWriteValueLength` is wrapped (ruling #26), sends `packet`, and
        /// returns the RX writes the send made. Asserts they reassemble into the frame and the radio got the packet.
        private func chunkWrites(of packet: Data, withoutResponse: Int, withResponse: Int) async throws -> [Data] {
            let rig = await makeConnectedRig(wrap: {
                lengths($0, withoutResponse: withoutResponse, withResponse: withResponse)
            })
            #expect(rig.info != nil)
            let before = rig.device.receivedWrites.count
            try await rig.session.send(packet)
            let writes = Array(rig.device.receivedWrites.dropFirst(before))
            #expect(Data(writes.joined()) == RNodeCommand.data(packet))
            #expect(rig.device.receivedPackets.last == packet)
            await rig.session.disconnect()
            return writes
        }

        /// Injects bytes that leave a frame open, after making sure no other sleep is pending, and returns once
        /// the partial-frame timer's sleep is registered on `clock` (so an advance to its deadline fires it).
        private func openPartialFrame(_ bytes: Data, rig: ConnectedRig, clock: TestClock<Duration>) async {
            #expect(await waitForNoSleep(clock))
            rig.device.injectRawBytes(bytes)
            #expect(await sessionWaitUntil { await rig.session.partialFrameTimerArmed })
            #expect(await waitForSleep(clock))
        }

        /// Where the call log and the radio's drop count stood before an injection.
        struct Mark {
            let log: Int
            let drops: Int
            init(_ rig: ConnectedRig) {
                log = rig.rig.log.value.count
                drops = rig.device.linkDrops
            }
        }

        /// After a link-ending frame: the session dropped the still-up BLE link (the radio saw it end, and the
        /// session's `disconnect` came before its next `connect`), then configured again.
        private func expectLinkDroppedThenConfigured(_ rig: ConnectedRig, since mark: Mark) async {
            let (_, configured) = await collect(rig.events, timeout: .seconds(10)) { $0.isConfigured }
            #expect(configured)
            // Read at `.configured`: the old link ended, once, before the new handshake finished.
            #expect(rig.device.linkDrops == mark.drops + 1)
            let calls = Array(rig.rig.log.value.dropFirst(mark.log))
            let drop = calls.firstIndex(of: "disconnect")
            let reconnect = calls.firstIndex(of: "connect")
            #expect(drop != nil)
            #expect(reconnect != nil)
            if let drop, let reconnect { #expect(drop < reconnect) }
        }

        /// The `.packet` events up to and including the one carrying `last` (5 s real-time bound).
        private func packetsUntil(_ last: Data, _ events: AsyncStream<RNodeEvent>) async -> [RNodeEvent] {
            let (seen, matched) = await collect(events) {
                if case .packet(last, _, _) = $0 { true } else { false }
            }
            #expect(matched)
            return seen.filter { if case .packet = $0 { true } else { false } }
        }
    }
}

/// Wraps a LIVE central's `maximumWriteValueLength` (ruling #26): CBM caps its MTU at 517 and reports 512 with
/// response, so other lengths, and asymmetric ones, come from here.
private func lengths(_ base: BluetoothCentralClient, withoutResponse: Int, withResponse: Int) -> BluetoothCentralClient {
    var client = base
    client.maximumWriteValueLength = { _, type in type == .withoutResponse ? withoutResponse : withResponse }
    return client
}

/// Polls until `clock` has no pending sleep (cancelled timers deregister asynchronously).
private func waitForNoSleep(_ clock: TestClock<Duration>, timeout: Duration = .seconds(5)) async -> Bool {
    let real = ContinuousClock()
    let deadline = real.now.advanced(by: timeout)
    while real.now < deadline {
        do {
            try await clock.checkSuspension()
            return true
        } catch {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
    return false
}
