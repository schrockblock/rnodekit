@preconcurrency import CoreBluetooth
import FCBComposable
import Foundation

/// Spec §5.2: detect, firmware, configure, validate, radio on. Response-driven: each step writes one frame and
/// waits up to `replyTimeout` for THAT command's reply before the next write.
extension RNodeSession {
    /// `(major, minor) < (1, 52)` is terminal.
    static let firmwareFloor: (major: UInt8, minor: UInt8) = (1, 52)
    /// The frequency echo may differ from the request by this much; every other echo must be exact.
    static let frequencyToleranceHz: Int64 = 100

    /// One handshake step's pending replies, by command, each with the payload it accepts.
    struct ReplyWaiter {
        let id: UInt64
        /// The step's own command, for logs and tests.
        let step: UInt8
        var needed: [UInt8: @Sendable (Data) -> Bool]
        var frames: [UInt8: KISSFrame] = [:]
        let continuation: CheckedContinuation<[UInt8: KISSFrame], any Error>
        var timer: Task<Void, Never>?
    }

    /// The configuration was checked and refused: terminal, and the radio is never left on.
    struct ConfigurationRejected: Error {
        let mismatches: [RNodeParameterMismatch]
        /// Validation failures write radio-off before LEAVE; a radio that would not start needs only LEAVE.
        let turnRadioOff: Bool
    }

    /// A required reply never came. Retryable.
    struct HandshakeFailed: Error, CustomStringConvertible {
        let description: String
    }

    /// The echoes, nil where the radio never answered.
    struct Echoes: Equatable {
        var frequency: UInt32?
        var bandwidth: UInt32?
        var txPower: UInt8?
        var spreadingFactor: UInt8?
        var codingRate: UInt8?
    }

    // MARK: - Attempt

    func attemptConnect(radio: UUID, config: RNodeRadioConfig, epoch myEpoch: UInt64, attempt: UInt64) async throws {
        try check(myEpoch, attempt: attempt)
        // connect() already emitted it for its first attempt; reconnect attempts emit it here.
        if connectionState != .connecting { setState(.connecting) }
        try await waitForPoweredOn(epoch: myEpoch, attempt: attempt)
        attemptPassedPowerGate = attempt
        linkConfig = config
        // Subscribe now, so FCB's (asynchronous) registration is done long before the handshake ends; a later
        // subscription could miss an immediate drop.
        let linkEvents = central.events()
        // retrievePeripherals (not scan) is the only way this session finds a radio. It also re-stores the live
        // peripheral object in FCB, replacing one CoreBluetooth invalidated in a power cycle.
        let known = await central.retrievePeripherals([radio])
        try check(myEpoch, attempt: attempt)
        guard let retrieved = known.first(where: { $0.id == radio }) else {
            throw TerminalFailure(reason: "radio not found")
        }
        logger.notice("attempt \(attempt): connecting")
        let connected = try await central.connect(radio, ConnectOptions?.none)
        try check(myEpoch, attempt: attempt)
        // A radio iOS never scanned has no name at retrieval (CBM: CBMCentralManagerMock.swift:975-977); the
        // connect result has it (ruling #16).
        let name = connected.name ?? retrieved.name
        logger.notice("attempt \(attempt): connected, discovering services")
        _ = try await central.discoverServices(radio, [RNodeGATT.serviceUUID])
        try check(myEpoch, attempt: attempt)
        let characteristics = try await central.discoverCharacteristics(
            radio, RNodeGATT.serviceUUID, [RNodeGATT.rxUUID, RNodeGATT.txUUID]
        )
        try check(myEpoch, attempt: attempt)
        guard let rx = characteristics.first(where: { $0.id == RNodeGATT.rxUUID }),
              characteristics.contains(where: { $0.id == RNodeGATT.txUUID }) else {
            throw HandshakeFailed(description: "NUS RX/TX characteristics missing")
        }
        writeType = Self.writeType(for: rx.properties)
        // Take the stream BEFORE enabling notify: FCB registers it before `notifications(...)` returns, so no
        // reply is lost.
        let notifications = central.notifications(radio, RNodeGATT.txUUID)
        logger.notice("attempt \(attempt): subscribing to TX")
        // iOS pairs here: bounded at `notifyTimeout`, a pairing-class failure (spec §5.5).
        let notifyTimer = startNotifyTimeout(epoch: myEpoch, attempt: attempt)
        do {
            try await central.setNotify(true, radio, RNodeGATT.txUUID)
        } catch {
            cancelNotifyTimeout(notifyTimer)
            throw error
        }
        cancelNotifyTimeout(notifyTimer)
        try check(myEpoch, attempt: attempt)
        linkSubscribed = true
        handshakeMCU = nil
        startNotificationLoop(notifications, attempt: attempt)

        setState(.configuring)
        // From setNotify returning: pairing happens inside setNotify (spec §5.5) and must not eat the handshake's time.
        let timer = startHandshakeTimeout(epoch: myEpoch, attempt: attempt)
        defer { cancelHandshakeTimeout(timer) }
        let info: RNodeRadioInfo
        do {
            info = try await handshake(radio: radio, name: name, config: config, epoch: myEpoch, attempt: attempt)
            try check(myEpoch, attempt: attempt)
        } catch let rejected as ConfigurationRejected {
            // Terminal from here on, however the attempt ends: the handshake timer must not fire, and a drop or
            // power-off while radio-off and LEAVE are written is mapped to the rejection by `runAttempt`.
            cancelHandshakeTimeout(timer)
            try check(myEpoch, attempt: attempt)
            rejectingAttempt = attempt
            emit(.configurationRejected(rejected.mismatches))
            if rejected.turnRadioOff {
                await writeBestEffort(RNodeCommand.setRadioState(on: false), radio: radio)
                try check(myEpoch, attempt: attempt)
            }
            await writeBestEffort(RNodeCommand.leave, radio: radio)
            try check(myEpoch, attempt: attempt)
            throw TerminalFailure(reason: Self.configurationRejectedReason)
        }
        logger.notice("attempt \(attempt): configured")
        // A completed handshake ends any pairing trouble (spec §5.5).
        pairingFailures = 0
        setState(.connected)
        emit(.configured(info))
        // Resolve the attempt NOW, on the actor, not later from the resolver task: in that hop the attempt would
        // still look in progress while the link is `.connected`, so a TX stream ending then would fail an attempt
        // that succeeded, and the disconnect watch would handle the same drop again (final review I2).
        resolveAttempt(attempt, .success(()))
        markLinkConfigured()
        startDisconnectWatch(radio: radio, config: config, epoch: myEpoch, events: linkEvents)
    }

    /// Spec §5.3: acknowledged writes whenever RX allows them (ESP32 builds advertise `.write` only);
    /// without-response only when RX has `.writeWithoutResponse` and not `.write`.
    static func writeType(for properties: CBCharacteristicProperties) -> CBCharacteristicWriteType {
        properties.contains(.write) || !properties.contains(.writeWithoutResponse) ? .withResponse : .withoutResponse
    }

    // MARK: - Handshake

    func handshake(radio: UUID, name: String?, config: RNodeRadioConfig,
                   epoch myEpoch: UInt64, attempt: UInt64) async throws -> RNodeRadioInfo {
        // 1. Detect, firmware version, platform (and MCU) in one write (PY:491-492).
        let detected = try await exchange(RNodeCommand.detectQuery, radio: radio, step: RNodeCommand.detect, expecting: [
            RNodeCommand.detect: { $0 == Data([RNodeCommand.detectResponse]) },
            RNodeCommand.firmwareVersion: { $0.count >= 2 },
            RNodeCommand.platform: { !$0.isEmpty },
        ])
        try check(myEpoch, attempt: attempt)
        guard detected[RNodeCommand.detect] != nil,
              let firmware = detected[RNodeCommand.firmwareVersion].map({ [UInt8]($0.payload) }),
              let platform = detected[RNodeCommand.platform]?.payload.first else {
            let missing = [RNodeCommand.detect, RNodeCommand.firmwareVersion, RNodeCommand.platform]
                .filter { detected[$0] == nil }
                .map { String(format: "%02X", $0) }
            throw HandshakeFailed(description: "detect: no reply to \(missing.joined(separator: ", "))")
        }

        // 2. Firmware floor.
        let (major, minor) = (firmware[0], firmware[1])
        guard (major, minor) >= (Self.firmwareFloor.major, Self.firmwareFloor.minor) else {
            throw TerminalFailure(reason: Self.firmwareTooOldReason)
        }

        // 3. Configure, in RNS order (PY:575-647), each after the previous echo.
        let echoes = try await configure(config, radio: radio, epoch: myEpoch, attempt: attempt)

        // 4. Validate before the radio is ever turned on.
        let mismatches = Self.mismatches(requested: config, echoes: echoes)
        guard mismatches.isEmpty,
              let frequency = echoes.frequency, let bandwidth = echoes.bandwidth, let txPower = echoes.txPower,
              let spreadingFactor = echoes.spreadingFactor, let codingRate = echoes.codingRate else {
            throw ConfigurationRejected(mismatches: mismatches, turnRadioOff: true)
        }
        let info = RNodeRadioInfo(
            name: name, firmwareMajor: major, firmwareMinor: minor, platform: platform, mcu: handshakeMCU,
            reported: RNodeRadioConfig(frequencyHz: frequency, bandwidthHz: bandwidth, txPowerDBm: txPower,
                                       spreadingFactor: spreadingFactor, codingRate: codingRate))

        // 5. Radio on: the FIRST echo decides; the firmware's second one is ignored (FW/RNode_Firmware.ino:929-930).
        let state = try await exchange(RNodeCommand.setRadioState(on: true), radio: radio,
                                       step: RNodeCommand.radioState,
                                       expecting: [RNodeCommand.radioState: { !$0.isEmpty }])
        try check(myEpoch, attempt: attempt)
        let reported = state[RNodeCommand.radioState]?.payload.first
        guard reported == 0x01 else {
            throw ConfigurationRejected(
                mismatches: [RNodeParameterMismatch(field: .radioState, requested: 1, reported: reported.map(UInt32.init))],
                turnRadioOff: false)
        }
        return info
    }

    /// Frequency, bandwidth, TX power, SF, CR: each written only after the previous echo or its timeout.
    /// A missing echo is recorded as nil, not a failure.
    func configure(_ config: RNodeRadioConfig, radio: UUID,
                   epoch myEpoch: UInt64, attempt: UInt64) async throws -> Echoes {
        var echoes = Echoes()
        echoes.frequency = try await echo32(RNodeCommand.setFrequency(config.frequencyHz),
                                            command: RNodeCommand.frequency, radio: radio)
        try check(myEpoch, attempt: attempt)
        echoes.bandwidth = try await echo32(RNodeCommand.setBandwidth(config.bandwidthHz),
                                            command: RNodeCommand.bandwidth, radio: radio)
        try check(myEpoch, attempt: attempt)
        echoes.txPower = try await echo8(RNodeCommand.setTXPower(config.txPowerDBm),
                                         command: RNodeCommand.txPower, radio: radio)
        try check(myEpoch, attempt: attempt)
        echoes.spreadingFactor = try await echo8(RNodeCommand.setSpreadingFactor(config.spreadingFactor),
                                                 command: RNodeCommand.spreadingFactor, radio: radio)
        try check(myEpoch, attempt: attempt)
        echoes.codingRate = try await echo8(RNodeCommand.setCodingRate(config.codingRate),
                                            command: RNodeCommand.codingRate, radio: radio)
        try check(myEpoch, attempt: attempt)
        return echoes
    }

    /// Frequency and bandwidth echo 4 bytes, big-endian, escaped (FW/Utilities.h:907-912, 886-891).
    private func echo32(_ frame: Data, command: UInt8, radio: UUID) async throws -> UInt32? {
        let replies = try await exchange(frame, radio: radio, step: command, expecting: [command: { $0.count == 4 }])
        guard let payload = replies[command].map({ [UInt8]($0.payload) }) else { return nil }
        return UInt32(payload[0]) << 24 | UInt32(payload[1]) << 16 | UInt32(payload[2]) << 8 | UInt32(payload[3])
    }

    /// TX power, SF and CR echo one raw byte (FW/Utilities.h:893-919).
    private func echo8(_ frame: Data, command: UInt8, radio: UUID) async throws -> UInt8? {
        let replies = try await exchange(frame, radio: radio, step: command, expecting: [command: { !$0.isEmpty }])
        return replies[command]?.payload.first
    }

    /// Every mismatch, in configure order. Frequency within ±100 Hz; the rest exact. (RNS skips CR; the firmware
    /// echoes it, so checking it costs nothing.)
    static func mismatches(requested config: RNodeRadioConfig, echoes: Echoes) -> [RNodeParameterMismatch] {
        var list: [RNodeParameterMismatch] = []
        if let frequency = echoes.frequency,
           abs(Int64(frequency) - Int64(config.frequencyHz)) <= frequencyToleranceHz {
        } else {
            list.append(RNodeParameterMismatch(field: .frequency, requested: config.frequencyHz,
                                               reported: echoes.frequency))
        }
        func exact(_ field: RNodeParameterMismatch.Field, _ requested: UInt32, _ reported: UInt32?) {
            if reported != requested {
                list.append(RNodeParameterMismatch(field: field, requested: requested, reported: reported))
            }
        }
        exact(.bandwidth, config.bandwidthHz, echoes.bandwidth)
        exact(.txPower, UInt32(config.txPowerDBm), echoes.txPower.map(UInt32.init))
        exact(.spreadingFactor, UInt32(config.spreadingFactor), echoes.spreadingFactor.map(UInt32.init))
        exact(.codingRate, UInt32(config.codingRate), echoes.codingRate.map(UInt32.init))
        return list
    }

    // MARK: - Reply waiter

    /// Registers the step's waiter BEFORE writing, so a reply that beats FCB's write completion is still caught.
    /// The reply timer starts once the write returns. Returns the accepted replies by command: all of them, or
    /// fewer if `replyTimeout` passes first. Throws if the write fails or the link is torn down.
    func exchange(_ frame: Data, radio: UUID, step: UInt8,
                  expecting: [UInt8: @Sendable (Data) -> Bool]) async throws -> [UInt8: KISSFrame] {
        waiterSeq &+= 1
        let id = waiterSeq
        return try await withCheckedThrowingContinuation { continuation in
            finishWaiter(.failure(RNodeSessionError.notConnected))
            waiter = ReplyWaiter(id: id, step: step, needed: expecting, continuation: continuation)
            Task {   // actor-isolated: reports back on the session
                let result: Result<Void, any Error>
                do {
                    try await self.writeFrame(frame, radio: radio)
                    result = .success(())
                } catch {
                    result = .failure(error)
                }
                self.stepWriteReturned(id, result)
            }
        }
    }

    /// The step's write returned: fail the step on a write error, else start its reply timer if replies are
    /// still due. Ignored if the step already ended.
    func stepWriteReturned(_ id: UInt64, _ result: Result<Void, any Error>) {
        guard var current = waiter, current.id == id else { return }
        if case .failure(let error) = result {
            finishWaiter(.failure(error))
            return
        }
        current.timer = startTimer(Self.replyTimeout) { session in
            await session.replyTimedOut(id)
        }
        waiter = current
    }

    /// Ends the step with whatever arrived; the caller records the rest as missing.
    func replyTimedOut(_ id: UInt64) {
        guard let current = waiter, current.id == id else { return }
        finishWaiter(.success(current.frames))
    }

    /// Takes `frame` if the current step is waiting for it. The step ends when its last reply arrives.
    func offerToWaiter(_ frame: KISSFrame) -> Bool {
        guard var current = waiter, let accepts = current.needed[frame.command], accepts(frame.payload) else {
            return false
        }
        current.needed[frame.command] = nil
        current.frames[frame.command] = frame
        waiter = current
        if current.needed.isEmpty { finishWaiter(.success(current.frames)) }
        return true
    }

    func finishWaiter(_ result: Result<[UInt8: KISSFrame], any Error>) {
        guard let current = waiter else { return }
        waiter = nil
        current.timer?.cancel()
        current.continuation.resume(with: result)
    }
}
