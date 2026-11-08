import Foundation

/// KISS framing as RNS writes it (PY:712-728, 761-784). The decoder half arrives in Task 2.
public enum KISS {
    public static let fend: UInt8 = 0xC0
    public static let fesc: UInt8 = 0xDB
    public static let tfend: UInt8 = 0xDC
    public static let tfesc: UInt8 = 0xDD

    /// FESC is replaced first, then FEND, so an escaped FEND's own FESC is never escaped again.
    public static func escape(_ data: Data) -> Data {
        var out = Data()
        out.reserveCapacity(data.count)
        for byte in data {
            switch byte {
            case fesc: out.append(contentsOf: [fesc, tfesc])
            case fend: out.append(contentsOf: [fesc, tfend])
            default: out.append(byte)
            }
        }
        return out
    }

    /// `C0 cmd escape(payload) C0`.
    public static func frame(command: UInt8, payload: Data) -> Data {
        var head = Data([fend, command])
        head.append(escape(payload))
        return terminated(head)
    }

    /// `C0 cmd byte C0` with the byte written raw, as RNS does for the single-byte setters (PY:599-618, 644-647).
    static func rawFrame(command: UInt8, byte: UInt8) -> Data {
        terminated(Data([fend, command, byte]))
    }

    /// Every frame ends here, so the closing FEND exists in one place.
    static func terminated(_ body: Data) -> Data {
        var out = body
        out.append(fend)
        return out
    }
}

public struct KISSFrame: Equatable, Sendable {
    public var command: UInt8
    public var payload: Data

    public init(command: UInt8, payload: Data) {
        self.command = command
        self.payload = payload
    }
}
