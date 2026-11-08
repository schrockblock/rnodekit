@preconcurrency import CoreBluetooth
@preconcurrency import CoreBluetoothMock
import Foundation
import RNodeKit

/// A scripted RNode as a CoreBluetoothMock peripheral, speaking KISS over the NUS RX (write) / TX (notify) pair.
///
/// Every reply is rebuilt from the firmware's serial callback at RNode_Firmware `56775c5` (1.86), not from
/// RNodeKit's decoder; comments cite `FW/<file>:<line>`. `scripts/rns-fixtures.py parse` feeds the replies to
/// RNS's own `readLoop` (see `MockReplyEmitter` in the tests). No firmware code is copied, only behaviour.
///
/// Not modelled: the radio lock (`FW/RNode_Firmware.ino:564-570`; a radio-on before every parameter is set
/// would answer state 00), TX itself (a DATA frame is recorded, never transmitted, and no `ERROR 02` is sent
/// while the radio is off, `:762`), the periodic channel-stats push (`:712`; inject it), and every command the
/// kit never sends (airtime locks, framebuffer, ROM, statistics queries).
public final class MockRNodeDevice: @unchecked Sendable {
    private let delegate: Delegate

    public init(name: String = "RNode 1A2B", firmware: (major: UInt8, minor: UInt8) = (1, 0x56),
                platform: UInt8 = 0x80, mcu: UInt8 = 0x81, maxTXPower: UInt8 = 22,
                rxProperties: CBCharacteristicProperties = [.write]) {
        let identity = Delegate.Identity(name: name, firmwareMajor: firmware.major, firmwareMinor: firmware.minor,
                                         platform: platform, mcu: mcu, maxTXPower: maxTXPower,
                                         rxProperties: rxProperties)
        self.delegate = Delegate(identity: identity)
    }

    // MARK: - Spec

    /// Advertises and connects as `name` (FW/Bluetooth.h:139), MTU 512 as MeshCoreKit's mock does, so the
    /// without-response maximum is 509. RX carries `rxProperties` (FW/BLESerial.cpp:153-160: `.write`).
    public func makeSpec(identifier: UUID) -> CBMPeripheralSpec {
        let name = delegate.identity.name
        let rx = CBMCharacteristicMock(type: CBMUUID(string: RNodeGATT.rxUUID.uuidString),
                                       properties: delegate.identity.rxProperties)
        let tx = CBMCharacteristicMock(type: CBMUUID(string: RNodeGATT.txUUID.uuidString), properties: [.notify])
        delegate.txCharacteristic = tx
        let service = CBMServiceMock(type: CBMUUID(string: RNodeGATT.serviceUUID.uuidString), primary: true,
                                     characteristics: rx, tx)
        let spec = CBMPeripheralSpec
            .simulatePeripheral(identifier: identifier, proximity: .near)
            .advertising(advertisementData: [
                CBMAdvertisementDataLocalNameKey: name,
                CBMAdvertisementDataServiceUUIDsKey: [CBMUUID(string: RNodeGATT.serviceUUID.uuidString)],
                CBMAdvertisementDataIsConnectable: true as NSNumber,
            ], withInterval: 0.05)
            .connectable(name: name, services: [service], delegate: delegate, connectionInterval: 0.01, mtu: 512)
            .allowForRetrieval()
            .build()
        delegate.spec = spec
        return spec
    }

    // MARK: - Radio state, as the firmware holds it

    /// `lora_freq` (FW/Config.h:134), including `frequencyOffsetHz` once set.
    public var frequencyHz: UInt32 { delegate.withState { $0.frequencyHz } }
    /// `lora_bw` (FW/Config.h:133).
    public var bandwidthHz: UInt32 { delegate.withState { $0.bandwidthHz } }
    /// `lora_txp` (FW/Config.h:132): 0xFF until set.
    public var txPowerDBm: UInt8 { delegate.withState { $0.txPowerDBm } }
    /// `lora_sf` (FW/Config.h:130).
    public var spreadingFactor: UInt8 { delegate.withState { $0.spreadingFactor } }
    /// `lora_cr` (FW/Config.h:131).
    public var codingRate: UInt8 { delegate.withState { $0.codingRate } }
    /// `radio_online` (FW/Config.h:139).
    public var radioOnline: Bool { delegate.withState { $0.radioOnline } }

    /// Added to a set frequency, as if the modem tuned elsewhere. A test lever: it applies whether or not the radio
    /// is on, while real firmware reads the modem's frequency back only `if (radio_online)` (`getFrequency()`,
    /// FW/Utilities.h:1426-1437), so a real radio set while off echoes the exact request.
    public var frequencyOffsetHz: Int32 {
        get { delegate.withState { $0.frequencyOffsetHz } }
        set { delegate.withState { $0.frequencyOffsetHz = newValue } }
    }
    /// `RADIO_STATE 01` answers `ERROR 01` and then state 00 (FW/RNode_Firmware.ino:512-518, 929-930).
    public var radioStartFails: Bool {
        get { delegate.withState { $0.radioStartFails } }
        set { delegate.withState { $0.radioStartFails = newValue } }
    }
    /// `RADIO_STATE 01` is echoed twice, once by `startRadio()` and once by the handler
    /// (FW/RNode_Firmware.ino:537 or :554, then :929-930). False sends only one echo.
    public var doubleRadioStateEcho: Bool {
        get { delegate.withState { $0.doubleRadioStateEcho } }
        set { delegate.withState { $0.doubleRadioStateEcho = newValue } }
    }
    /// Commands the mock records but neither acts on nor answers.
    public var silentCommands: Set<UInt8> {
        get { delegate.withState { $0.silentCommands } }
        set { delegate.withState { $0.silentCommands = newValue } }
    }
    /// Outgoing bytes are split into notifications of at most this many bytes.
    public var notificationChunk: Int {
        get { delegate.withState { $0.notificationChunk } }
        set { delegate.withState { $0.notificationChunk = newValue } }
    }
    /// Called synchronously inside each RX write, after it is recorded and before it is answered.
    public var onWrite: (@Sendable (Data) -> Void)? {
        get { delegate.withState { $0.onWrite } }
        set { delegate.withState { $0.onWrite = newValue } }
    }

    // MARK: - Traffic

    /// Every RX write, raw, in arrival order.
    public var receivedWrites: [Data] { delegate.withState { $0.receivedWrites } }
    /// Every host frame the writes decoded to, in order, answered or not.
    public var receivedFrames: [KISSFrame] { delegate.withState { $0.receivedFrames } }
    /// The payload of every DATA frame.
    public var receivedPackets: [Data] { delegate.withState { $0.receivedPackets } }
    /// One entry per RX write: `.withResponse` from CBM's write-request callback, `.withoutResponse` from its
    /// write-command callback.
    public var lastWriteTypes: [CBCharacteristicWriteType] { delegate.withState { $0.lastWriteTypes } }

    /// RSSI, SNR, then DATA, as the receive path writes them (FW/RNode_Firmware.ino:450-459). A nil byte leaves
    /// that stat frame out.
    public func injectPacket(_ packet: Data, rssiByte: UInt8? = 0x5A, snrByte: UInt8? = 0x18) {
        delegate.notify(Self.packetBytes(packet, rssiByte: rssiByte, snrByte: snrByte))
    }

    /// CHTM, its 11 bytes escaped (FW/Utilities.h:959-983).
    public func injectChannelStats(_ payload: Data) {
        delegate.notify(Self.channelStatsBytes(payload))
    }

    public func injectError(_ code: UInt8) {
        delegate.notify(Self.errorBytes(code))
    }

    /// `C0 55 F8 C0` (FW/Utilities.h:830-835).
    public func injectReset() {
        delegate.notify(FirmwareFrames.raw(RNodeCommand.reset, [RNodeCommand.resetByte]))
    }

    public func injectRawBytes(_ bytes: Data) {
        delegate.notify(bytes)
    }

    // MARK: - Link and security

    /// Popped one per subscribe attempt and returned from CBM's set-notify request; empty means success.
    public var setNotifyErrors: [any Error] {
        get { delegate.withState { $0.setNotifyErrors } }
        set { delegate.withState { $0.setNotifyErrors = newValue } }
    }
    /// Subscribe (enable-notify) attempts on TX, failed ones included.
    public var subscribeCount: Int { delegate.withState { $0.subscribeCount } }
    /// Times the link ended as the radio sees it (CBM's spec `didDisconnect`), whichever side dropped it.
    public var linkDrops: Int { delegate.withState { $0.linkDrops } }
    /// One-shot: the next successful subscribe drops the link this long afterwards (a post-pairing drop).
    public var disconnectAfterSubscribe: Duration? {
        get { delegate.withState { $0.disconnectAfterSubscribe } }
        set { delegate.withState { $0.disconnectAfterSubscribe = newValue } }
    }
    /// One-shot: the link drops right after the next detect reply is sent.
    public var disconnectAfterDetect: Bool {
        get { delegate.withState { $0.disconnectAfterDetect } }
        set { delegate.withState { $0.disconnectAfterDetect = newValue } }
    }

    /// Drops the link from the radio's side. nil uses CBM's default, `CBMError(.peripheralDisconnected)`.
    public func simulateDisconnect(_ error: (any Error)? = nil) {
        delegate.disconnect(error)
    }

    // MARK: - Without BLE (the tests' emitter)

    /// Feeds one host write through the serial callback and returns the reply bytes, exactly as they would be
    /// notified. State changes as it would over BLE.
    func reply(to write: Data) -> Data {
        delegate.process(write).bytes
    }

    static func packetBytes(_ packet: Data, rssiByte: UInt8?, snrByte: UInt8?) -> Data {
        var out = Data()
        // kiss_indicate_stat_rssi / _snr write their byte escaped (FW/Utilities.h:871-884).
        if let rssiByte { out.append(FirmwareFrames.escaped(RNodeCommand.statRSSI, [rssiByte])) }
        if let snrByte { out.append(FirmwareFrames.escaped(RNodeCommand.statSNR, [snrByte])) }
        // kiss_write_packet escapes every byte (FW/RNode_Firmware.ino:313-331).
        out.append(FirmwareFrames.escaped(RNodeCommand.data, [UInt8](packet)))
        return out
    }

    static func channelStatsBytes(_ payload: Data) -> Data {
        FirmwareFrames.escaped(RNodeCommand.statChannel, [UInt8](payload))
    }

    /// `kiss_indicate_error` writes the code raw (FW/Utilities.h:837-842).
    static func errorBytes(_ code: UInt8) -> Data {
        FirmwareFrames.raw(RNodeCommand.error, [code])
    }

    // MARK: - Spec delegate

    final class Delegate: CBMPeripheralSpecDelegate, @unchecked Sendable {
        struct Identity {
            let name: String
            let firmwareMajor: UInt8
            let firmwareMinor: UInt8
            let platform: UInt8
            let mcu: UInt8
            let maxTXPower: UInt8
            let rxProperties: CBCharacteristicProperties
        }

        struct State {
            var frequencyHz: UInt32 = 0
            var bandwidthHz: UInt32 = 0
            var txPowerDBm: UInt8 = 0xFF
            var spreadingFactor: UInt8 = 0
            var codingRate: UInt8 = 5
            var radioOnline = false

            var frequencyOffsetHz: Int32 = 0
            var radioStartFails = false
            var doubleRadioStateEcho = true
            var silentCommands: Set<UInt8> = []
            var notificationChunk = 512
            var onWrite: (@Sendable (Data) -> Void)?

            var decoder = KISSDecoder()
            var receivedWrites: [Data] = []
            var receivedFrames: [KISSFrame] = []
            var receivedPackets: [Data] = []
            var lastWriteTypes: [CBCharacteristicWriteType] = []

            var setNotifyErrors: [any Error] = []
            var subscribeCount = 0
            var linkDrops = 0
            var disconnectAfterSubscribe: Duration?
            var disconnectAfterDetect = false
        }

        struct Outcome {
            var bytes = Data()
            var disconnect = false
        }

        let identity: Identity
        private let lock = NSLock()
        private var state = State()
        private var storedTX: CBMCharacteristicMock?
        private weak var storedSpec: CBMPeripheralSpec?

        init(identity: Identity) {
            self.identity = identity
        }

        /// Set by `makeSpec`; read from CBM's queue and from test threads, so both go through the lock.
        var txCharacteristic: CBMCharacteristicMock? {
            get { lock.lock(); defer { lock.unlock() }; return storedTX }
            set { lock.lock(); defer { lock.unlock() }; storedTX = newValue }
        }

        /// Weak: the spec holds this delegate.
        var spec: CBMPeripheralSpec? {
            get { lock.lock(); defer { lock.unlock() }; return storedSpec }
            set { lock.lock(); defer { lock.unlock() }; storedSpec = newValue }
        }

        /// Explicit lock/unlock: `NSLock.withLock` is macOS 14+, and this package's floor is macOS 13.
        func withState<T>(_ body: (inout State) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body(&state)
        }

        /// Called outside the lock: CBM may call back into the delegate. Traffic sent before `makeSpec`, or after
        /// the spec is gone, is a test bug: it traps with a reason rather than letting the test time out.
        func notify(_ bytes: Data) {
            guard !bytes.isEmpty else { return }
            guard let tx = txCharacteristic, let spec else {
                preconditionFailure("MockRNodeDevice: \(bytes.count) bytes to notify but no spec; call makeSpec(identifier:) "
                                    + "and keep the simulation alive while injecting")
            }
            let chunk = max(1, withState { $0.notificationChunk })
            var start = bytes.startIndex
            while start < bytes.endIndex {
                let end = bytes.index(start, offsetBy: chunk, limitedBy: bytes.endIndex) ?? bytes.endIndex
                spec.simulateValueUpdate(Data(bytes[start..<end]), for: tx)
                start = end
            }
        }

        func disconnect(_ error: (any Error)?) {
            guard let spec else { return }
            if let error {
                spec.simulateDisconnection(withError: error)
            } else {
                spec.simulateDisconnection()
            }
        }

        // MARK: CBMPeripheralSpecDelegate

        func peripheral(_ peripheral: CBMPeripheralSpec,
                        didReceiveWriteRequestFor characteristic: CBMCharacteristicMock,
                        data: Data) -> Result<Void, any Error> {
            handleWrite(characteristic, data, type: .withResponse)
            return .success(())
        }

        /// CBM routes `.withoutResponse` writes here, not to the request callback, and ignores the
        /// characteristic's properties (CBMCentralManagerMock.swift:1585-1617).
        func peripheral(_ peripheral: CBMPeripheralSpec,
                        didReceiveWriteCommandFor characteristic: CBMCharacteristicMock,
                        data: Data) {
            handleWrite(characteristic, data, type: .withoutResponse)
        }

        func peripheral(_ peripheral: CBMPeripheralSpec,
                        didReceiveSetNotifyRequest enabled: Bool,
                        for characteristic: CBMCharacteristicMock) -> Result<Void, any Error> {
            guard enabled, characteristic.uuid.uuidString == RNodeGATT.txUUID.uuidString else { return .success(()) }
            let (failure, dropAfter) = withState { state -> ((any Error)?, Duration?) in
                state.subscribeCount += 1
                if !state.setNotifyErrors.isEmpty { return (state.setNotifyErrors.removeFirst(), nil) }
                let dropAfter = state.disconnectAfterSubscribe
                state.disconnectAfterSubscribe = nil
                return (nil, dropAfter)
            }
            if let failure { return .failure(failure) }
            if let dropAfter {
                Task { [weak self] in
                    try? await Task.sleep(for: dropAfter)
                    self?.disconnect(nil)
                }
            }
            return .success(())
        }

        func peripheral(_ peripheral: CBMPeripheralSpec, didDisconnect error: (any Error)?) {
            withState {
                $0.linkDrops += 1
                $0.decoder.discardPartialFrame()
            }
        }

        private func handleWrite(_ characteristic: CBMCharacteristicMock, _ data: Data,
                                 type: CBCharacteristicWriteType) {
            guard characteristic.uuid.uuidString == RNodeGATT.rxUUID.uuidString, !data.isEmpty else { return }
            let onWrite = withState { state -> (@Sendable (Data) -> Void)? in
                state.lastWriteTypes.append(type)
                return state.onWrite
            }
            onWrite?(data)
            let outcome = process(data)
            notify(outcome.bytes)
            if outcome.disconnect { disconnect(nil) }
        }

        // MARK: The serial callback, FW/RNode_Firmware.ino:765-1180

        func process(_ write: Data) -> Outcome {
            withState { state in
                state.receivedWrites.append(write)
                var outcome = Outcome()
                for frame in state.decoder.feed(write) {
                    state.receivedFrames.append(frame)
                    if state.silentCommands.contains(frame.command) { continue }
                    handle(frame, state: &state, outcome: &outcome)
                }
                return outcome
            }
        }

        private func handle(_ frame: KISSFrame, state: inout State, outcome: inout Outcome) {
            let payload = [UInt8](frame.payload)
            switch frame.command {
            case RNodeCommand.data:
                // Queued on the closing FEND when at least MIN_L bytes arrived (:766-783).
                if !payload.isEmpty { state.receivedPackets.append(frame.payload) }
            case RNodeCommand.frequency:
                // Acts once 4 unescaped bytes are in; 0 queries, else set and echo (:811-833).
                guard payload.count >= 4 else { return }
                let requested = Self.bigEndian(payload)
                if requested != 0 {
                    let tuned = Int64(requested) + Int64(state.frequencyOffsetHz)
                    state.frequencyHz = UInt32(truncatingIfNeeded: tuned)
                }
                outcome.bytes.append(FirmwareFrames.escaped(RNodeCommand.frequency, Self.bigEndianBytes(state.frequencyHz)))
            case RNodeCommand.bandwidth:
                // :834-856.
                guard payload.count >= 4 else { return }
                let requested = Self.bigEndian(payload)
                if requested != 0 { state.bandwidthHz = requested }
                outcome.bytes.append(FirmwareFrames.escaped(RNodeCommand.bandwidth, Self.bigEndianBytes(state.bandwidthHz)))
            default:
                // The single-byte commands run on every payload byte, read raw: their handlers never advance
                // frame_len and never unescape (:789-792, 857-1041). A frame with no payload byte never
                // reaches its handler.
                for byte in payload {
                    handleSingleByte(frame.command, byte, state: &state, outcome: &outcome)
                }
            }
        }

        private func handleSingleByte(_ command: UInt8, _ byte: UInt8, state: inout State, outcome: inout Outcome) {
            switch command {
            case RNodeCommand.txPower:
                // FF queries; otherwise clamped to the board's maximum (:857-881), echoed raw (FW/Utilities.h:914-919).
                if byte != 0xFF { state.txPowerDBm = min(byte, identity.maxTXPower) }
                outcome.bytes.append(FirmwareFrames.raw(RNodeCommand.txPower, [state.txPowerDBm]))
            case RNodeCommand.spreadingFactor:
                // Clamped 5-12 (:882-893), echoed raw (FW/Utilities.h:893-898).
                if byte != 0xFF { state.spreadingFactor = min(max(byte, 5), 12) }
                outcome.bytes.append(FirmwareFrames.raw(RNodeCommand.spreadingFactor, [state.spreadingFactor]))
            case RNodeCommand.codingRate:
                // Clamped 5-8 (:894-905), echoed raw (FW/Utilities.h:900-905).
                if byte != 0xFF { state.codingRate = min(max(byte, 5), 8) }
                outcome.bytes.append(FirmwareFrames.raw(RNodeCommand.codingRate, [state.codingRate]))
            case RNodeCommand.radioState:
                handleRadioState(byte, state: &state, outcome: &outcome)
            case RNodeCommand.leaveCommand:
                // LEAVE FF resets the cable state and stats and sends nothing (:909-917).
                break
            case RNodeCommand.detect:
                // Only DETECT_REQ is answered (:991-995), `C0 08 46 C0` (FW/Utilities.h:1182-1187).
                guard byte == RNodeCommand.detectRequest else { return }
                outcome.bytes.append(FirmwareFrames.raw(RNodeCommand.detect, [RNodeCommand.detectResponse]))
                if state.disconnectAfterDetect {
                    state.disconnectAfterDetect = false
                    outcome.disconnect = true
                }
            case RNodeCommand.firmwareVersion:
                // Any byte; major then minor, raw (:1036-1037, FW/Utilities.h:1189-1195).
                outcome.bytes.append(FirmwareFrames.raw(RNodeCommand.firmwareVersion,
                                                        [identity.firmwareMajor, identity.firmwareMinor]))
            case RNodeCommand.platform:
                // :1038-1039, FW/Utilities.h:1197-1202.
                outcome.bytes.append(FirmwareFrames.raw(RNodeCommand.platform, [identity.platform]))
            case RNodeCommand.mcu:
                // :1040-1041, FW/Utilities.h:1211-1216.
                outcome.bytes.append(FirmwareFrames.raw(RNodeCommand.mcu, [identity.mcu]))
            default:
                break
            }
        }

        /// :918-931. FF reports; 00 stops and reports; 01 runs `startRadio()` (:508-557), which itself reports
        /// on success (:537) or when already on (:554) but not on failure (:512-518), then the handler reports again.
        private func handleRadioState(_ byte: UInt8, state: inout State, outcome: inout Outcome) {
            let report = { (online: Bool) in FirmwareFrames.raw(RNodeCommand.radioState, [online ? 0x01 : 0x00]) }
            switch byte {
            case 0xFF:
                outcome.bytes.append(report(state.radioOnline))
            case 0x00:
                state.radioOnline = false
                outcome.bytes.append(report(false))
            case 0x01:
                if state.radioStartFails && !state.radioOnline {
                    outcome.bytes.append(FirmwareFrames.raw(RNodeCommand.error, [FirmwareFrames.errorInitRadio]))
                } else {
                    state.radioOnline = true
                    if state.doubleRadioStateEcho { outcome.bytes.append(report(true)) }
                }
                outcome.bytes.append(report(state.radioOnline))
            default:
                break
            }
        }

        private static func bigEndian(_ bytes: [UInt8]) -> UInt32 {
            UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])
        }

        private static func bigEndianBytes(_ value: UInt32) -> [UInt8] {
            [UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
             UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
        }
    }
}

// MARK: - Frame writers, transcribed from FW/Utilities.h

enum FirmwareFrames {
    /// ERROR_INITRADIO (FW/Framing.h:111).
    static let errorInitRadio: UInt8 = 0x01

    /// `serial_write` for every byte between the FENDs: the single-byte reports (FW/Utilities.h:801-822).
    static func raw(_ command: UInt8, _ bytes: [UInt8]) -> Data {
        var out = Data([KISS.fend, command])
        out.append(contentsOf: bytes)
        out.append(KISS.fend)
        return out
    }

    /// `escaped_serial_write` for every byte (FW/Utilities.h:824-828): FEND becomes FESC TFEND, FESC becomes
    /// FESC TFESC. Written out here rather than reusing `KISS.escape`, so a codec bug can't hide in the mock.
    static func escaped(_ command: UInt8, _ bytes: [UInt8]) -> Data {
        var out = Data([KISS.fend, command])
        for byte in bytes {
            if byte == KISS.fend {
                out.append(contentsOf: [KISS.fesc, KISS.tfend])
            } else if byte == KISS.fesc {
                out.append(contentsOf: [KISS.fesc, KISS.tfesc])
            } else {
                out.append(byte)
            }
        }
        out.append(KISS.fend)
        return out
    }
}
