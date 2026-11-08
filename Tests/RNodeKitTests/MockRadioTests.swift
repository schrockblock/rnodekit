@preconcurrency import CoreBluetooth
@preconcurrency import CoreBluetoothMock
import FCBComposable
import Foundation
import Testing

@testable import RNodeKit
@testable import RNodeMock

/// What RNS's `readLoop` made of each committed mock segment (`mock-replies-parsed.json`), checked to be
/// parsed from the committed replies (`mock-replies.json`). Neither file changes when the mock does:
/// `committedRepliesAreWhatTheMockEmitsToday` catches that, and regenerating both files brings the new
/// replies to these tests.
private enum ParsedReplies {
    static func rows() throws -> [String: [String: Any]] {
        let replies = try MockReplies.load()
        let parsed = try RNSFixtures.rows(try RNSFixtures.load(MockReplies.parsedFixture), "rows")
        #expect(parsed.map { $0["row"] as? String } == replies.map(\.row), "parsed rows are stale: re-run the generator")
        var byRow: [String: [String: Any]] = [:]
        for (segment, row) in zip(replies, parsed) {
            #expect(row["reply"] as? String == MockReplies.hexString(segment.reply),
                    "\(segment.row): parsed reply is stale: re-run the generator")
            byRow[segment.row] = row
        }
        return byRow
    }

    static func fields(_ row: [String: Any]?) throws -> [String: Any] {
        try #require(row?["fields"] as? [String: Any])
    }

    static func int(_ fields: [String: Any], _ key: String) -> Int? {
        (fields[key] as? NSNumber)?.intValue
    }

    static func double(_ fields: [String: Any], _ key: String) -> Double? {
        (fields[key] as? NSNumber)?.doubleValue
    }
}

@Suite struct MockRadioTests {
    @Test func rnsParsesTheMockDetectReply() throws {
        let rows = try ParsedReplies.rows()
        let fields = try ParsedReplies.fields(rows["detect"])
        #expect(fields["detected"] as? Bool == true)
        #expect(ParsedReplies.int(fields, "maj_version") == 1)
        #expect(ParsedReplies.int(fields, "min_version") == 86)
        #expect(fields["firmware_ok"] as? Bool == true)
        #expect(ParsedReplies.int(fields, "platform") == 0x80)
        #expect(ParsedReplies.int(fields, "mcu") == 0x81)
    }

    @Test func rnsParsesEveryMockParameterEcho() throws {
        let rows = try ParsedReplies.rows()
        let setters = try MockReplies.load().filter { $0.command.hasPrefix("set") }
        #expect(setters.count == 6 + 4 + 4 + 8 + 4 + 2)
        for segment in setters {
            let fields = try ParsedReplies.fields(rows[segment.row])
            let value = try #require(segment.value)
            let (key, expected): (String, Int) = switch segment.command {
            case "setFrequency": ("r_frequency", value)
            case "setBandwidth": ("r_bandwidth", value)
            case "setTXPower": ("r_txpower", min(value, 22))
            case "setSpreadingFactor": ("r_sf", min(max(value, 5), 12))
            case "setCodingRate": ("r_cr", min(max(value, 5), 8))
            case "setRadioState": ("r_state", value)
            default: ("unknown " + segment.command, -1)
            }
            #expect(ParsedReplies.int(fields, key) == expected, "\(segment.row): \(key)")
        }
    }

    @Test func rnsReadsTheMockPacketAndItsSignal() throws {
        let rows = try ParsedReplies.rows()
        let row = try #require(rows["injectPacket/508"])
        #expect(row["packets"] as? [String] == [MockReplies.hexString(MockReplies.packet)])
        let fields = try ParsedReplies.fields(row)
        #expect(ParsedReplies.int(fields, "r_stat_rssi") == 0x5A - 157)
        #expect(ParsedReplies.double(fields, "r_stat_snr") == 6.0)
    }

    @Test func rnsReadsTheMockChannelStats() throws {
        let rows = try ParsedReplies.rows()
        let fields = try ParsedReplies.fields(rows["injectChannelStats"])
        // 00 64 00 32 03 E8 01 F4 3C 28 FF (PY:938-975).
        #expect(ParsedReplies.double(fields, "r_airtime_short") == 1.0)
        #expect(ParsedReplies.double(fields, "r_airtime_long") == 0.5)
        #expect(ParsedReplies.double(fields, "r_channel_load_short") == 10.0)
        #expect(ParsedReplies.double(fields, "r_channel_load_long") == 5.0)
        #expect(ParsedReplies.int(fields, "r_current_rssi") == 0x3C - 157)
        #expect(ParsedReplies.int(fields, "r_noise_floor") == 0x28 - 157)
        #expect(fields["r_interference"] is NSNull)
    }

    /// RNS raises on `ERROR 02` (PY:1081-1083) and its own `readLoop` catches it, so the read stops on the code
    /// byte with the closing FEND unread.
    @Test func rnsStopsReadingAtTheMockTXError() throws {
        let rows = try ParsedReplies.rows()
        let row = try #require(rows["injectError/2"])
        #expect(row["consumed"] as? Int == MockRNodeDevice.errorBytes(0x02).count - 1)
    }

    /// Injecting before `makeSpec` is a test bug; the mock traps instead of dropping the bytes.
    @Test func mockInjectingWithoutASpecTraps() async {
        await #expect(processExitsWith: .failure) {
            MockRNodeDevice().injectError(0x01)
        }
    }

    @Test func committedRepliesAreWhatTheMockEmitsToday() throws {
        #expect(try MockReplies.load() == MockReplies.current(), "regenerate: emitter, then generator")
    }
}

/// Writes one frame and returns the reply frames.
private func exchange(_ write: Data, _ radio: MockRadio, _ notifications: AsyncThrowingStream<Data, any Error>,
                      frames: Int = 1, type: CBCharacteristicWriteType = .withResponse) async throws -> [KISSFrame] {
    async let collected = rawCollectFrames(notifications, count: frames)
    try await rawWrite(write, radio, type: type)
    return await collected
}

extension CBMBackedTests {
    @Suite @MainActor
    struct MockRadioTests {
        @Test func mockAnswersTheDetectQuery() async throws {
            let radio = await makeMockRadio()
            let notifications = try await rawConnect(radio)
            let frames = try await exchange(RNodeCommand.detectQuery, radio, notifications, frames: 4)
            #expect(frames == [
                KISSFrame(command: 0x08, payload: Data([0x46])),
                KISSFrame(command: 0x50, payload: Data([0x01, 0x56])),
                KISSFrame(command: 0x48, payload: Data([0x80])),
                KISSFrame(command: 0x49, payload: Data([0x81])),
            ])
        }

        @Test func mockClampsTXPowerToItsMaximum() async throws {
            let radio = await makeMockRadio()
            let notifications = try await rawConnect(radio)
            let frames = try await exchange(RNodeCommand.setTXPower(30), radio, notifications)
            #expect(frames == [KISSFrame(command: 0x03, payload: Data([22]))])
            #expect(radio.device.txPowerDBm == 22)
        }

        @Test func mockClampsSpreadingFactorAndCodingRate() async throws {
            let radio = await makeMockRadio()
            let notifications = try await rawConnect(radio)
            async let collected = rawCollectFrames(notifications, count: 2)
            try await rawWrite(RNodeCommand.setSpreadingFactor(13), radio)
            try await rawWrite(RNodeCommand.setCodingRate(4), radio)
            #expect(await collected == [KISSFrame(command: 0x04, payload: Data([12])),
                                        KISSFrame(command: 0x05, payload: Data([5]))])
            #expect(radio.device.spreadingFactor == 12)
            #expect(radio.device.codingRate == 5)
        }

        @Test func mockAddsItsFrequencyOffset() async throws {
            let radio = await makeMockRadio()
            radio.device.frequencyOffsetHz = 150
            let notifications = try await rawConnect(radio)
            let frames = try await exchange(RNodeCommand.setFrequency(868_100_000), radio, notifications)
            // 868_100_150 = 33 BE 28 36.
            #expect(frames == [KISSFrame(command: 0x01, payload: Data([0x33, 0xBE, 0x28, 0x36]))])
            #expect(radio.device.frequencyHz == 868_100_150)
        }

        @Test func mockAnswersRadioOnTwice() async throws {
            let radio = await makeMockRadio()
            let notifications = try await rawConnect(radio)
            let frames = try await exchange(RNodeCommand.setRadioState(on: true), radio, notifications, frames: 2)
            #expect(frames == [KISSFrame(command: 0x06, payload: Data([0x01])),
                               KISSFrame(command: 0x06, payload: Data([0x01]))])
            #expect(radio.device.radioOnline)
        }

        @Test func mockFailingRadioReportsInitErrorAndStateOff() async throws {
            let radio = await makeMockRadio()
            radio.device.radioStartFails = true
            let notifications = try await rawConnect(radio)
            let frames = try await exchange(RNodeCommand.setRadioState(on: true), radio, notifications, frames: 2)
            #expect(frames == [KISSFrame(command: 0x90, payload: Data([0x01])),
                               KISSFrame(command: 0x06, payload: Data([0x00]))])
            #expect(!radio.device.radioOnline)
        }

        @Test func mockSplitsNotificationsAtItsChunkSize() async throws {
            let radio = await makeMockRadio()
            radio.device.notificationChunk = 3
            let notifications = try await rawConnect(radio)
            async let collected = rawCollect(notifications, count: 3)
            try await rawWrite(RNodeCommand.setFrequency(868_100_000), radio)
            let chunks = await collected
            #expect(chunks.map(\.count) == [3, 3, 1])
            #expect(chunks.reduce(Data(), +) == Data([0xC0, 0x01, 0x33, 0xBE, 0x27, 0xA0, 0xC0]))
        }

        @Test func mockRecordsDataPackets() async throws {
            let radio = await makeMockRadio()
            _ = try await rawConnect(radio)
            let packet = Data([0x01, 0xC0, 0xDB, 0x02])
            // A with-response write completes after the mock's write callback has run.
            try await rawWrite(RNodeCommand.data(packet), radio)
            #expect(radio.device.receivedPackets == [packet])
            #expect(radio.device.receivedWrites == [RNodeCommand.data(packet)])
        }

        @Test func mockAcceptsWritesWithoutResponse() async throws {
            let radio = await makeMockRadio(device: MockRNodeDevice(rxProperties: [.writeWithoutResponse]))
            let notifications = try await rawConnect(radio)
            let frames = try await exchange(RNodeCommand.setSpreadingFactor(7), radio, notifications,
                                            type: .withoutResponse)
            #expect(frames == [KISSFrame(command: 0x04, payload: Data([7]))])
            #expect(radio.device.lastWriteTypes == [.withoutResponse])
        }

        @Test func mockCallsOnWriteBeforeReplying() async throws {
            let radio = await makeMockRadio()
            let device = radio.device
            let stats = Data([0x00, 0x64, 0x00, 0x32, 0x03, 0xE8, 0x01, 0xF4, 0x3C, 0x28, 0xFF])
            device.onWrite = { _ in device.injectChannelStats(stats) }
            let notifications = try await rawConnect(radio)
            let frames = try await exchange(RNodeCommand.setBandwidth(125_000), radio, notifications, frames: 2)
            #expect(frames == [KISSFrame(command: 0x25, payload: stats),
                               KISSFrame(command: 0x02, payload: Data([0x00, 0x01, 0xE8, 0x48]))])
        }

        @Test func mockSetNotifyErrorIsDeliveredToTheCentral() async throws {
            let radio = await makeMockRadio()
            radio.device.setNotifyErrors = [CBATTError(.insufficientEncryption)]
            try await rawConnectWithoutSubscribing(radio)
            await #expect(throws: BluetoothError.att(.insufficientEncryption)) {
                try await radio.central.setNotify(true, radio.id, RNodeGATT.txUUID)
            }
            #expect(radio.device.subscribeCount == 1)
            // The list is spent: the next attempt subscribes.
            try await radio.central.setNotify(true, radio.id, RNodeGATT.txUUID)
            #expect(radio.device.subscribeCount == 2)
        }
    }
}
