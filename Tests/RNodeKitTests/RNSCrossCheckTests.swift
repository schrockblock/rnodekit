import Foundation
import Testing

@testable import RNodeKit

/// Reads the fixtures `scripts/rns-fixtures.py` recorded from RNS's own `RNodeInterface`.
/// `Bundle.module` is unavailable because `Fixtures` is excluded from the target, so the files
/// are found through `#filePath`, as MeshCoreKit's `ParserCrossCheckTests` does.
enum RNSFixtures {
    static let testsDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    static let packageRoot = testsDirectory.deletingLastPathComponent().deletingLastPathComponent()

    /// `name` is the file name without `.json`.
    static func load(_ name: String) throws -> [String: Any] {
        let url = testsDirectory.appendingPathComponent("Fixtures").appendingPathComponent(name + ".json")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        guard let dictionary = object as? [String: Any] else {
            throw FixtureError.notAnObject(name)
        }
        return dictionary
    }

    static func rows(_ fixture: [String: Any], _ key: String) throws -> [[String: Any]] {
        guard let rows = fixture[key] as? [[String: Any]], !rows.isEmpty else {
            throw FixtureError.missing(key)
        }
        return rows
    }

    static func data(fromHex hex: String) throws -> Data {
        guard hex.count.isMultiple(of: 2) else { throw FixtureError.badHex(hex) }
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { throw FixtureError.badHex(hex) }
            data.append(byte)
            index = next
        }
        return data
    }

    static func hex(_ row: [String: Any], _ key: String) throws -> Data {
        guard let string = row[key] as? String else { throw FixtureError.missing(key) }
        return try data(fromHex: string)
    }

    static func int(_ row: [String: Any], _ key: String) throws -> Int {
        guard let value = row[key] as? Int else { throw FixtureError.missing(key) }
        return value
    }

    /// The sha256 `scripts/SOURCES.md` pins for `RNodeInterface.py`.
    static func pinnedSourceSHA() throws -> String {
        let url = packageRoot.appendingPathComponent("scripts").appendingPathComponent("SOURCES.md")
        let text = try String(contentsOf: url, encoding: .utf8)
        let marker = "RNodeInterface.py` sha256: `"
        guard let start = text.range(of: marker)?.upperBound,
              let end = text[start...].firstIndex(of: "`")
        else { throw FixtureError.missing("sha256 in SOURCES.md") }
        return String(text[start..<end])
    }

    enum FixtureError: Error {
        case notAnObject(String)
        case missing(String)
        case badHex(String)
    }
}

@Suite struct RNSCrossCheckTests {
    private static let outbound = "rns-outbound"

    @Test func escapeMatchesRNSForEveryCase() throws {
        let fixture = try RNSFixtures.load(Self.outbound)
        let rows = try RNSFixtures.rows(fixture, "escape")
        #expect(rows.count == 6)
        for row in rows {
            let input = try RNSFixtures.hex(row, "input")
            let expected = try RNSFixtures.hex(row, "output")
            #expect(KISS.escape(input) == expected, "escape of \(input.count) bytes")
        }
    }

    @Test func detectAndLeaveMatchRNS() throws {
        let fixture = try RNSFixtures.load(Self.outbound)
        let detect = try RNSFixtures.data(fromHex: #require(fixture["detect"] as? String))
        let leave = try RNSFixtures.data(fromHex: #require(fixture["leave"] as? String))
        #expect(RNodeCommand.detectQuery == detect)
        #expect(RNodeCommand.leave == leave)
    }

    @Test func setFrequencyMatchesRNSForEveryRow() throws {
        let fixture = try RNSFixtures.load(Self.outbound)
        let rows = try RNSFixtures.rows(fixture, "setFrequency")
        #expect(rows.count == 6)
        for row in rows {
            let hz = try RNSFixtures.int(row, "hz")
            #expect(RNodeCommand.setFrequency(UInt32(hz)) == (try RNSFixtures.hex(row, "frame")), "\(hz) Hz")
        }
    }

    @Test func setBandwidthMatchesRNSForEveryRow() throws {
        let fixture = try RNSFixtures.load(Self.outbound)
        let rows = try RNSFixtures.rows(fixture, "setBandwidth")
        #expect(rows.count == 4)
        for row in rows {
            let hz = try RNSFixtures.int(row, "hz")
            #expect(RNodeCommand.setBandwidth(UInt32(hz)) == (try RNSFixtures.hex(row, "frame")), "\(hz) Hz")
        }
    }

    @Test func singleByteSettersMatchRNSForEveryRow() throws {
        let fixture = try RNSFixtures.load(Self.outbound)
        let power = try RNSFixtures.rows(fixture, "setTXPower")
        let spreading = try RNSFixtures.rows(fixture, "setSpreadingFactor")
        let coding = try RNSFixtures.rows(fixture, "setCodingRate")
        let state = try RNSFixtures.rows(fixture, "setRadioState")
        // 192 and 219 are C0 and DB: RNS writes them unescaped, so these rows pin that.
        #expect(power.count == 6)
        #expect(spreading.count == 8)
        #expect(coding.count == 4)
        #expect(state.count == 2)
        for row in power {
            let value = try RNSFixtures.int(row, "value")
            #expect(RNodeCommand.setTXPower(UInt8(value)) == (try RNSFixtures.hex(row, "frame")), "TX power \(value)")
        }
        for row in spreading {
            let value = try RNSFixtures.int(row, "value")
            #expect(RNodeCommand.setSpreadingFactor(UInt8(value)) == (try RNSFixtures.hex(row, "frame")), "SF \(value)")
        }
        for row in coding {
            let value = try RNSFixtures.int(row, "value")
            #expect(RNodeCommand.setCodingRate(UInt8(value)) == (try RNSFixtures.hex(row, "frame")), "CR \(value)")
        }
        for row in state {
            let value = try RNSFixtures.int(row, "value")
            #expect(RNodeCommand.setRadioState(on: value == 1) == (try RNSFixtures.hex(row, "frame")), "state \(value)")
        }
    }

    @Test func dataFramesMatchRNSForEverySize() throws {
        let fixture = try RNSFixtures.load(Self.outbound)
        let rows = try RNSFixtures.rows(fixture, "data")
        #expect(rows.map { $0["size"] as? Int } == [1, 254, 255, 500, 508])
        for row in rows {
            let packet = try RNSFixtures.hex(row, "packet")
            #expect(packet.count == (try RNSFixtures.int(row, "size")))
            #expect(RNodeCommand.data(packet) == (try RNSFixtures.hex(row, "frame")), "\(packet.count) bytes")
        }
    }

    @Test func fixtureRecordsThePinnedSource() throws {
        let fixture = try RNSFixtures.load(Self.outbound)
        let recorded = try #require(fixture["sha256"] as? String)
        #expect(recorded == (try RNSFixtures.pinnedSourceSHA()))
        #expect(fixture["rns_version"] as? String == "1.4.2")
    }
}
