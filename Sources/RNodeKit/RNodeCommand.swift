import Foundation

/// RNode command bytes and host-side frame builders. Host writes follow RNS (PY:491-499, 575-647, 712-728);
/// frequency and bandwidth are big-endian 32-bit and escaped, the single-byte setters are written raw.
public enum RNodeCommand {
    public static let data: UInt8 = 0x00
    public static let frequency: UInt8 = 0x01
    public static let bandwidth: UInt8 = 0x02
    public static let txPower: UInt8 = 0x03
    public static let spreadingFactor: UInt8 = 0x04
    public static let codingRate: UInt8 = 0x05
    public static let radioState: UInt8 = 0x06
    public static let detect: UInt8 = 0x08
    public static let leaveCommand: UInt8 = 0x0A
    public static let statRSSI: UInt8 = 0x23
    public static let statSNR: UInt8 = 0x24
    public static let statChannel: UInt8 = 0x25
    public static let platform: UInt8 = 0x48
    public static let mcu: UInt8 = 0x49
    public static let firmwareVersion: UInt8 = 0x50
    public static let reset: UInt8 = 0x55
    public static let error: UInt8 = 0x90

    public static let detectRequest: UInt8 = 0x73
    public static let detectResponse: UInt8 = 0x46
    public static let resetByte: UInt8 = 0xF8

    /// `C0 08 73 C0 50 00 C0 48 00 C0 49 00 C0`: detect, firmware version, platform and MCU in one write (PY:491-492).
    public static let detectQuery: Data = {
        var body = Data([KISS.fend, detect, detectRequest])
        for query in [firmwareVersion, platform, mcu] {
            body.append(contentsOf: [KISS.fend, query, 0x00])
        }
        return KISS.terminated(body)
    }()

    /// `C0 0A FF C0` (PY:497-498).
    public static let leave: Data = KISS.rawFrame(command: leaveCommand, byte: 0xFF)

    public static func setFrequency(_ hz: UInt32) -> Data {
        KISS.frame(command: frequency, payload: bigEndian(hz))
    }

    public static func setBandwidth(_ hz: UInt32) -> Data {
        KISS.frame(command: bandwidth, payload: bigEndian(hz))
    }

    /// Written raw, as RNS does (PY:599-603).
    public static func setTXPower(_ dBm: UInt8) -> Data {
        KISS.rawFrame(command: txPower, byte: dBm)
    }

    public static func setSpreadingFactor(_ sf: UInt8) -> Data {
        KISS.rawFrame(command: spreadingFactor, byte: sf)
    }

    public static func setCodingRate(_ cr: UInt8) -> Data {
        KISS.rawFrame(command: codingRate, byte: cr)
    }

    public static func setRadioState(on: Bool) -> Data {
        KISS.rawFrame(command: radioState, byte: on ? 0x01 : 0x00)
    }

    public static func data(_ packet: Data) -> Data {
        KISS.frame(command: data, payload: packet)
    }

    private static func bigEndian(_ value: UInt32) -> Data {
        Data([UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
              UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)])
    }
}
