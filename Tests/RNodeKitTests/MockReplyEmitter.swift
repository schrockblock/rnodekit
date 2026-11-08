import Foundation
import Testing

@testable import RNodeKit
@testable import RNodeMock

/// The mock's replies, one segment per input, for RNS's reference parser.
///
/// Regenerate in two steps:
/// 1. `env RETICA_EMIT_RNODE_REPLIES=1 swift test --package-path <K> --filter MockReplyEmitter` writes
///    `Fixtures/mock-replies.json`.
/// 2. `conda run -n rns python -I -B <K>/scripts/rns-fixtures.py <RNodeInterface.py> parse
///    <K>/Tests/RNodeKitTests/Fixtures/mock-replies.json <K>/Tests/RNodeKitTests/Fixtures/mock-replies-parsed.json`
///    runs each segment through RNS's own `readLoop` and writes `mock-replies-parsed.json`.
///
/// RNS keeps only the last echo in each `r_*` field, so every segment is parsed on its own.
enum MockReplies {
    static let fixture = "mock-replies"
    static let parsedFixture = "mock-replies-parsed"

    struct Segment: Equatable {
        /// Unique: `command/value`.
        var row: String
        var command: String
        var value: Int?
        /// The host write, empty for injected traffic.
        var input: Data
        var reply: Data
    }

    /// The host writes, in order. The setter rows are T3's (`rns-outbound.json`) minus the TX power rows
    /// 192 and 219, which exist only to pin host-side escaping (pre-flight ruling 39).
    static func inputs() -> [(command: String, value: Int?, input: Data)] {
        var rows: [(command: String, value: Int?, input: Data)] = [("detect", nil, RNodeCommand.detectQuery)]
        for hz: UInt32 in [137_000_000, 433_775_000, 868_100_000, 915_000_000, 3_000_000_000, 0xC0DB_0001] {
            rows.append(("setFrequency", Int(hz), RNodeCommand.setFrequency(hz)))
        }
        for hz: UInt32 in [7_800, 62_500, 125_000, 1_625_000] {
            rows.append(("setBandwidth", Int(hz), RNodeCommand.setBandwidth(hz)))
        }
        for dBm: UInt8 in [0, 17, 22, 37] {
            rows.append(("setTXPower", Int(dBm), RNodeCommand.setTXPower(dBm)))
        }
        for sf: UInt8 in 5...12 {
            rows.append(("setSpreadingFactor", Int(sf), RNodeCommand.setSpreadingFactor(sf)))
        }
        for cr: UInt8 in 5...8 {
            rows.append(("setCodingRate", Int(cr), RNodeCommand.setCodingRate(cr)))
        }
        for state in [1, 0] {
            rows.append(("setRadioState", state, RNodeCommand.setRadioState(on: state == 1)))
        }
        return rows
    }

    /// 508 bytes, dense in C0 and DB, the same pattern as the generator's `packet_pattern`.
    static let packet: Data = Data((0..<508).map { index -> UInt8 in
        if index % 5 == 0 { return 0xC0 }
        if index % 7 == 0 { return 0xDB }
        return UInt8((index * 13 + 5) % 256)
    })
    static let rssiByte: UInt8 = 0x5A
    static let snrByte: UInt8 = 0x18
    static let channelStats = Data([0x00, 0x64, 0x00, 0x32, 0x03, 0xE8, 0x01, 0xF4, 0x3C, 0x28, 0xFF])
    static let errorCode: UInt8 = 0x02

    /// What a fresh default mock emits today. One device answers every input in order, as one link would.
    static func current() -> [Segment] {
        let device = MockRNodeDevice()
        var segments = inputs().map { row in
            Segment(row: row.value.map { "\(row.command)/\($0)" } ?? row.command, command: row.command,
                    value: row.value, input: row.input, reply: device.reply(to: row.input))
        }
        segments.append(Segment(row: "injectPacket/508", command: "injectPacket", value: packet.count, input: Data(),
                                reply: MockRNodeDevice.packetBytes(packet, rssiByte: rssiByte, snrByte: snrByte)))
        segments.append(Segment(row: "injectChannelStats", command: "injectChannelStats", value: nil, input: Data(),
                                reply: MockRNodeDevice.channelStatsBytes(channelStats)))
        segments.append(Segment(row: "injectError/2", command: "injectError", value: Int(errorCode), input: Data(),
                                reply: MockRNodeDevice.errorBytes(errorCode)))
        return segments
    }

    static func load() throws -> [Segment] {
        let fixture = try RNSFixtures.load(Self.fixture)
        return try RNSFixtures.rows(fixture, "segments").map { row in
            Segment(row: try #require(row["row"] as? String), command: try #require(row["command"] as? String),
                    value: row["value"] as? Int, input: try RNSFixtures.hex(row, "input"),
                    reply: try RNSFixtures.hex(row, "reply"))
        }
    }

    static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    static func json(_ segments: [Segment]) throws -> Data {
        let rows: [[String: Any]] = segments.map { segment in
            var row: [String: Any] = ["row": segment.row, "command": segment.command,
                                      "input": hexString(segment.input), "reply": hexString(segment.reply)]
            if let value = segment.value { row["value"] = value }
            return row
        }
        let object: [String: Any] = [
            "source": "MockRNodeDevice (Tests/RNodeKitTests/MockReplyEmitter.swift)",
            "segments": rows,
        ]
        return try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
            + Data("\n".utf8)
    }
}

@Suite struct MockReplyEmitter {
    /// Skipped unless asked for, so it never counts as a passing test.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["RETICA_EMIT_RNODE_REPLIES"] == "1"))
    func writeRepliesForTheReferenceParser() throws {
        let url = RNSFixtures.testsDirectory.appendingPathComponent("Fixtures")
            .appendingPathComponent(MockReplies.fixture + ".json")
        try MockReplies.json(MockReplies.current()).write(to: url)
    }
}
