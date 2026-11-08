import Foundation

/// KISS framing as RNS writes it (PY:712-728, 761-784).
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

/// Streaming KISS decoder. It follows RNS's receive loop (PY:761-784), shared FENDs included: the FEND that closes
/// a non-DATA frame also opens the next one, while after a DATA frame bytes up to the next FEND are noise.
/// Two deliberate differences (spec §5.1): every command's payload is unescaped and returned, and a payload over
/// `maxPayload` is dropped whole.
/// The decoder has no clock; the session discards a stale partial frame with `discardPartialFrame()`.
public struct KISSDecoder: Sendable {
    public static let maxPayload = 508

    private var inFrame = false
    private var command: UInt8?
    private var payload = Data()
    private var escaped = false
    private var oversize = false

    public private(set) var oversizeDropped = 0

    public init() {}

    /// A frame has started and its command byte has arrived.
    public var hasPartialFrame: Bool { inFrame && command != nil }

    public mutating func discardPartialFrame() {
        reset()
    }

    /// Every frame closed by these bytes, unescaped, in order. Escape state survives across calls.
    public mutating func feed(_ bytes: Data) -> [KISSFrame] {
        var frames: [KISSFrame] = []
        for byte in bytes {
            if byte == KISS.fend {
                if inFrame, let command {
                    if oversize {
                        oversizeDropped += 1
                    } else {
                        frames.append(KISSFrame(command: command, payload: payload))
                    }
                    // The FEND that closes a non-DATA frame also opens the next one; only DATA's closing FEND
                    // leaves the frame (PY:761-770, FW/RNode_Firmware.ino:766-788).
                    let reopen = command != RNodeCommand.data
                    reset()
                    inFrame = reopen
                } else {
                    // Leading FEND, or a FEND straight after a FEND: (re)start a frame.
                    reset()
                    inFrame = true
                }
                continue
            }
            guard inFrame else { continue }  // noise between frames
            guard command != nil else {
                command = byte
                continue
            }
            var value = byte
            if escaped {
                if value == KISS.tfend { value = KISS.fend }
                if value == KISS.tfesc { value = KISS.fesc }
                escaped = false
            } else if value == KISS.fesc {
                escaped = true
                continue
            }
            if oversize { continue }
            if payload.count >= Self.maxPayload {
                oversize = true
                payload = Data()
            } else {
                payload.append(value)
            }
        }
        return frames
    }

    private mutating func reset() {
        inFrame = false
        command = nil
        payload = Data()
        escaped = false
        oversize = false
    }
}
