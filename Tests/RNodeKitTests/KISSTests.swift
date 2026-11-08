import Foundation
import Testing

@testable import RNodeKit

/// Bytes from a hex string such as "C0 01 DB".
func hex(_ string: String) -> Data {
    Data(string.split(separator: " ").map { UInt8($0, radix: 16)! })
}

@Suite struct KISSTests {
    @Test func escapeLeavesPlainBytesAlone() {
        #expect(KISS.escape(hex("01 02 03")) == hex("01 02 03"))
    }

    @Test func escapeReplacesFESCBeforeFEND() {
        #expect(KISS.escape(hex("C0 DB")) == hex("DB DC DB DD"))
    }

    @Test func frameWrapsCommandAndEscapedPayload() {
        #expect(KISS.frame(command: 0x00, payload: hex("C0 01")) == hex("C0 00 DB DC 01 C0"))
    }

    @Test func detectQueryIsRNSsSingleWrite() {
        #expect(RNodeCommand.detectQuery == hex("C0 08 73 C0 50 00 C0 48 00 C0 49 00 C0"))
    }

    @Test func setFrequencyIsBigEndianAndEscaped() {
        #expect(RNodeCommand.setFrequency(868_100_000) == hex("C0 01 33 BE 27 A0 C0"))
        #expect(RNodeCommand.setFrequency(0xC0DB_0001) == hex("C0 01 DB DC DB DD 00 01 C0"))
    }

    @Test func setBandwidthIsBigEndianAndEscaped() {
        #expect(RNodeCommand.setBandwidth(62_500) == hex("C0 02 00 00 F4 24 C0"))
    }

    @Test func singleByteSettersAreUnescapedLikeRNS() {
        #expect(RNodeCommand.setTXPower(17) == hex("C0 03 11 C0"))
        #expect(RNodeCommand.setSpreadingFactor(8) == hex("C0 04 08 C0"))
        #expect(RNodeCommand.setCodingRate(6) == hex("C0 05 06 C0"))
        // RNS writes the byte raw (PY:599-603); escaping would change this one.
        #expect(RNodeCommand.setTXPower(0xDB) == hex("C0 03 DB C0"))
        #expect(RNodeCommand.setTXPower(0xC0) == hex("C0 03 C0 C0"))
    }

    @Test func radioStateFrames() {
        #expect(RNodeCommand.setRadioState(on: true) == hex("C0 06 01 C0"))
        #expect(RNodeCommand.setRadioState(on: false) == hex("C0 06 00 C0"))
    }

    @Test func leaveFrame() {
        #expect(RNodeCommand.leave == hex("C0 0A FF C0"))
    }

    @Test func dataFrameEscapesThePacket() {
        #expect(RNodeCommand.data(hex("DB C0 00")) == hex("C0 00 DB DD DB DC 00 C0"))
    }
}
