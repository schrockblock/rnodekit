@preconcurrency import CoreBluetooth
import FCBComposable
import Foundation
import os

/// One RNode over BLE (Nordic UART): detect, configure and validate (spec §5.2), reconnect. MeshCoreKit's
/// `MeshCoreSession` shape: epoch guard after every await, one write slot, powered-on gate, retrieve-only
/// reconnect, `EventHub`. Connects ONLY via `retrievePeripherals`; it never scans (FCB has one scan per process,
/// and scanning belongs to `RNodeScanner`).
public actor RNodeSession {
    public static let firmwareTooOldReason = "firmware too old"
    public static let pairingRequiredReason = "pairing required"
    public static let pairingRemovedReason = "pairing removed"
    public static let configurationRejectedReason = "configuration rejected"

    /// Each handshake step's bound, from its write returning.
    static let replyTimeout: Duration = .seconds(5)
    /// From `setNotify` returning to `.configured`.
    static let handshakeTimeout: Duration = .seconds(30)
    /// LEAVE (and the radio-off before it on a rejection) is best effort within this.
    static let leaveTimeout: Duration = .seconds(1)
    static let maxBackoff: Duration = .seconds(30)
    /// A partial frame that receives no bytes for this long is discarded (spec §5.1; PY:388, 1139).
    static let partialFrameTimeout: Duration = .milliseconds(1250)
    /// Chunks are `min(maximumWriteValueLength(.withoutResponse), maxChunk)`, but at least `minChunk` (spec §5.3).
    static let maxChunk = 512
    static let minChunk = 20
    /// RSSI bytes (STAT_RSSI and CHTM's three) are dBm + 157 (FW/Utilities.h:871-877, 959-983; PY:115, 882, 951-974).
    static let rssiOffset = 157
    /// ERROR codes that end a configured link as retryable: ERROR_INITRADIO and ERROR_TXFAILED (FW/Framing.h:111-112;
    /// RNS reconnects on both, PY:1077-1083).
    static let linkEndingErrors: Set<UInt8> = [0x01, 0x02]

    /// Held strongly: FCB's notification streams do not keep the client alive.
    let central: BluetoothCentralClient
    let clock: any Clock<Duration>
    let logger = Logger(subsystem: "RNodeKit", category: "RNodeSession")
    nonisolated let hub = EventHub()

    /// Bumped by every `connect`/`disconnect`. Attempts and the reconnect loop re-check it after every await (FCB
    /// continuations ignore task cancellation), so work begun for a superseded link can never emit state or touch
    /// BLE for the current one.
    var epoch: UInt64 = 0
    var radioID: UUID?
    var attemptTask: Task<Void, any Error>?
    /// The attempt `runAttempt` is waiting on. Its outcome is SESSION-owned: the attempt task, the handshake
    /// timeout, the adapter leaving `.poweredOn`, the notification stream ending, or teardown, whichever comes
    /// first, resolves it. An attempt that lost the race is abandoned: its id no longer matches, so every `check`
    /// in it throws and it can never emit state or touch BLE again.
    var attemptSeq: UInt64 = 0
    var currentAttempt: UInt64 = 0
    /// The last attempt whose `waitForPoweredOn` returned (see `adapterLeftPoweredOn`).
    var attemptPassedPowerGate: UInt64 = 0
    var attemptOutcome: CheckedContinuation<Result<Void, any Error>, Never>?
    var notificationTask: Task<Void, Never>?
    /// Bumped whenever a notification loop starts or stops, so a notification a cancelled loop already handed to
    /// the actor is dropped.
    var notificationLink: UInt64 = 0
    var decoder = KISSDecoder()
    var reconnectTask: Task<Void, Never>?
    /// Watches a configured link for its loss (see `startDisconnectWatch`).
    var disconnectWatchTask: Task<Void, Never>?
    /// TX is subscribed on the current link, so LEAVE can be written.
    var linkSubscribed = false
    /// Read from the discovered RX characteristic at each handshake (spec §5.3).
    var writeType: CBCharacteristicWriteType = .withResponse

    /// FIFO write slot. FCB holds one pending write per characteristic and a second write fails the first, so
    /// every write goes through here.
    var slotInUse = false
    /// Each waiter is resumed with the generation the slot was handed over in.
    var slotWaiters: [CheckedContinuation<UInt64, any Error>] = []
    /// Bumped by `resetSlot()` on every link teardown. A holder whose write never returns must not hold the slot
    /// for the next link; a stale holder that does return releases nothing.
    var slotGeneration: UInt64 = 0

    /// The handshake step waiting for its replies (one at a time).
    var waiter: ReplyWaiter?
    var waiterSeq: UInt64 = 0
    /// Tests only: the step whose reply timer is armed. Its deadline is already fixed on the clock.
    var armedReplyTimer: UInt8? { waiter?.timer != nil ? waiter?.step : nil }
    /// The running handshake timer; a timer that was cancelled (or replaced) as it fired does nothing.
    var handshakeTimerSeq: UInt64 = 0
    var activeHandshakeTimer: UInt64?
    var handshakeTimerTask: Task<Void, Never>?
    /// Tests only: the handshake timer's deadline is fixed on the clock.
    var handshakeTimerArmed: Bool { activeHandshakeTimer != nil }
    /// MCU, recorded whenever it arrives during an attempt (spec §5.2 step 1).
    var handshakeMCU: UInt8?
    /// The attempt that has rejected the configuration. However it ends from then on (a drop or power-off while
    /// radio-off and LEAVE are written included), it ends terminal: a rejection never turns into a retry.
    var rejectingAttempt: UInt64?

    /// The config of the link being made or held, for ending a configured link as retryable from a frame.
    var linkConfig: RNodeRadioConfig?
    /// STAT_RSSI / STAT_SNR held for the next DATA frame (spec §5.4). Cleared after each packet and with each link.
    var heldRSSI: Int?
    var heldSNR: Double?
    /// The partial-frame timer (spec §5.1); a timer replaced or cancelled as it fired does nothing.
    var partialTimerSeq: UInt64 = 0
    var partialTimerTask: Task<Void, Never>?
    /// Tests only: a partial frame's discard deadline is fixed on the clock.
    var partialFrameTimerArmed: Bool { partialTimerTask != nil }

    public init(central: BluetoothCentralClient, clock: any Clock<Duration> = ContinuousClock()) {
        self.central = central
        self.clock = clock
    }

    // MARK: - Events

    /// Multi-subscriber. Registration is synchronous, so a stream created before `connect` sees every event of
    /// that connect. The current connection state is replayed first; nothing else is buffered for late subscribers.
    public nonisolated func events() -> AsyncStream<RNodeEvent> { hub.subscribe() }

    var connectionState: RNodeConnectionState { hub.connection }
    func setState(_ state: RNodeConnectionState) { hub.setConnection(state) }
    func emit(_ event: RNodeEvent) { hub.emit(event) }

    // MARK: - Connect / disconnect

    /// Connects via `retrievePeripherals` (never scans, including on reconnect), superseding any current link, and
    /// writes `config` at every handshake. Always emits `.connecting` first. Returns once the first attempt
    /// resolves: `.connected` + `.configured` emitted, or a failure state emitted. CoreBluetooth connects do not
    /// time out, so for an out-of-range radio this suspends until it appears or `disconnect()` is called.
    public func connect(radio: UUID, config: RNodeRadioConfig) async {
        epoch &+= 1
        let myEpoch = epoch
        // Before any await: even a connect superseded at once has emitted it.
        setState(.connecting)
        await tearDownLink()
        guard myEpoch == epoch else { return }
        radioID = radio
        let outcome = await runAttempt(radio: radio, config: config, epoch: myEpoch)
        guard myEpoch == epoch else { return }
        switch outcome {
        case .connected, .superseded:
            return
        case .terminal(let reason):
            logger.error("connect attempt failed for good: \(reason, privacy: .public)")
            radioID = nil
            setState(.disconnected(reason: reason))
        case .retryable(let reason):
            logger.error("connect attempt failed: \(reason, privacy: .public)")
            scheduleReconnect(radio: radio, config: config, epoch: myEpoch)
        }
    }

    /// Writes LEAVE (best effort, at most `leaveTimeout` on the injected clock), then drops the link.
    public func disconnect() async {
        epoch &+= 1
        let myEpoch = epoch
        stopLinkTasks()
        if let radio = radioID, linkSubscribed {
            await writeBestEffort(RNodeCommand.leave, radio: radio)
            guard myEpoch == epoch else { return }
        }
        await tearDownLink()
        guard myEpoch == epoch else { return }
        setState(.disconnected(reason: nil))
    }

    // MARK: - Send

    /// One whole packet, 1–508 bytes, as one DATA frame (spec §5.3). The size checks come before anything touches
    /// BLE. The frame is written in chunks of `min(maximumWriteValueLength(.withoutResponse), 512)` bytes (at
    /// least 20), in order, all under ONE hold of the write slot, so chunks of two frames never interleave and no
    /// handshake command lands inside a data frame. Returns when the last chunk's write returns: "handed to the
    /// radio", not "transmitted". Throws `notConnected` unless `.connected`, or if the link is torn down mid-frame.
    public func send(_ packet: Data) async throws {
        guard !packet.isEmpty else { throw RNodeSessionError.emptyPacket }
        guard packet.count <= KISSDecoder.maxPayload else { throw RNodeSessionError.packetTooLarge }
        guard connectionState == .connected, let radio = radioID else { throw RNodeSessionError.notConnected }
        let frame = RNodeCommand.data(packet)
        let generation = try await acquireSlot()
        defer { releaseSlot(generation) }
        // Chunks use the without-response length even for acknowledged writes, so no write needs a long
        // (prepared) write.
        let maximum = await central.maximumWriteValueLength(radio, .withoutResponse)
        guard generation == slotGeneration else { throw RNodeSessionError.notConnected }
        let chunk = Self.chunkSize(maximum)
        // Read from RX at the handshake. No `canSendWriteWithoutResponse` gate in v1 (ruling #28): ESP32 and nRF52
        // RX advertise `.write`, so real boards take the acknowledged path.
        let type = writeType
        var start = frame.startIndex
        while start < frame.endIndex {
            let end = min(start + chunk, frame.endIndex)
            try await central.writeValue(frame.subdata(in: start..<end), radio, RNodeGATT.rxUUID, type)
            guard generation == slotGeneration else { throw RNodeSessionError.notConnected }
            start = end
        }
    }

    static func chunkSize(_ maximumWithoutResponse: Int) -> Int {
        max(minChunk, min(maximumWithoutResponse, maxChunk))
    }

    /// Cancels the current link's reconnect loop, disconnect watch and attempt. Callers bump `epoch` first.
    func stopLinkTasks() {
        reconnectTask?.cancel()
        reconnectTask = nil
        disconnectWatchTask?.cancel()
        disconnectWatchTask = nil
        // A stuck attempt (an FCB op that never resolves) would otherwise keep connect() suspended forever:
        // resolve it as superseded.
        abortAttempt(nil, CancellationError())
        attemptTask?.cancel()
        attemptTask = nil
    }

    /// Cancels the current link's tasks and drops its BLE connection. Callers bump `epoch` first, so nothing
    /// cancelled here can emit afterwards.
    func tearDownLink() async {
        stopLinkTasks()
        resetLink()
        let old = radioID
        radioID = nil
        if let old { try? await central.disconnect(old) }
    }

    /// Everything that belongs to one BLE link: its notification loop, write slot and pending step.
    func resetLink() {
        stopNotificationLoop()
        resetSlot()
        finishWaiter(.failure(RNodeSessionError.notConnected))
        cancelHandshakeTimeout()
        linkSubscribed = false
        linkConfig = nil
        clearHeldSignal()
    }

    enum AttemptOutcome {
        case connected, superseded, terminal(String), retryable(String)
    }

    /// A cause retrying cannot fix: the session ends `.disconnected(reason:)`.
    struct TerminalFailure: Error {
        let reason: String
    }

    /// The handshake did not finish within `handshakeTimeout`.
    struct HandshakeTimedOut: Error {}
    /// The adapter left `.poweredOn` mid-attempt (iOS reports a power-off as a state change only).
    struct AdapterLeftPoweredOn: Error {}
    /// The TX notification stream ended while an attempt was in progress (the link dropped).
    struct NotificationsEnded: Error {}

    /// Runs one attempt in its own task, so `disconnect()` can cancel the parts that do honor cancellation (the
    /// powered-on wait), and waits on the session-owned outcome rather than on the task itself.
    func runAttempt(radio: UUID, config: RNodeRadioConfig, epoch myEpoch: UInt64) async -> AttemptOutcome {
        attemptSeq &+= 1
        let id = attemptSeq
        currentAttempt = id
        rejectingAttempt = nil
        let task = Task { try await self.attemptConnect(radio: radio, config: config, epoch: myEpoch, attempt: id) }
        attemptTask = task
        let powerWatch = startAttemptPowerWatch(attempt: id)
        let result: Result<Void, any Error> = await withCheckedContinuation { outcome in
            attemptOutcome = outcome
            Task {   // actor-isolated: resolves on the session
                let finished = await task.result
                self.resolveAttempt(id, finished)
            }
        }
        powerWatch.cancel()
        if attemptTask == task { attemptTask = nil }
        switch result {
        case .success:
            return .connected
        case .failure(let error):
            guard myEpoch == epoch, !(error is CancellationError) else { return .superseded }
            // Terminal or not, drop whatever link the attempt got: a radio whose firmware is too old is connected
            // and subscribed by then.
            resetLink()
            try? await central.disconnect(radio)
            guard myEpoch == epoch else { return .superseded }
            if rejectingAttempt == id { return .terminal(Self.configurationRejectedReason) }
            if let terminal = error as? TerminalFailure { return .terminal(terminal.reason) }
            return .retryable(String(describing: error))
        }
    }

    /// The attempt task finished (either way). Ignored if the attempt was already resolved by a timeout, a
    /// power-off or teardown.
    func resolveAttempt(_ id: UInt64, _ result: Result<Void, any Error>) {
        guard id == currentAttempt, let outcome = attemptOutcome else { return }
        attemptOutcome = nil
        outcome.resume(returning: result)
    }

    /// Fails attempt `id` (any current attempt when nil) now, abandoning whatever FCB call it is suspended in.
    func abortAttempt(_ id: UInt64?, _ error: any Error) {
        guard let outcome = attemptOutcome, id == nil || id == currentAttempt else { return }
        attemptOutcome = nil
        currentAttempt = 0
        attemptTask?.cancel()
        cancelHandshakeTimeout()
        outcome.resume(returning: .failure(error))
    }

    /// Watches the adapter for the whole attempt: once it has been `.poweredOn`, leaving that state while still
    /// `.connecting`/`.configuring` fails the attempt (retryably). After `.configured` the disconnect watch takes over.
    func startAttemptPowerWatch(attempt id: UInt64) -> Task<Void, Never> {
        let states = central.state()
        return Task { [weak self] in
            var sawPoweredOn = false
            for await state in states {
                if state == .poweredOn {
                    sawPoweredOn = true
                } else if await self?.adapterLeftPoweredOn(attempt: id, watchSawPoweredOn: sawPoweredOn) ?? true {
                    return
                }
            }
        }
    }

    /// FCB registers the watch's state stream asynchronously, so a power-off just after `waitForPoweredOn`
    /// returned can arrive as the stream's REPLAY: the attempt having passed its powered-on gate counts as "was
    /// powered on". Returns whether the watch is done.
    func adapterLeftPoweredOn(attempt id: UInt64, watchSawPoweredOn: Bool) -> Bool {
        guard watchSawPoweredOn || attemptPassedPowerGate == id else { return false }
        guard connectionState == .connecting || connectionState == .configuring else { return true }
        logger.error("adapter left poweredOn during a connect attempt")
        abortAttempt(id, AdapterLeftPoweredOn())
        return true
    }

    func check(_ myEpoch: UInt64, attempt: UInt64) throws {
        if myEpoch != epoch || attempt != currentAttempt || Task.isCancelled { throw CancellationError() }
    }

    /// CoreBluetooth silently drops commands issued before `.poweredOn`, and `retrievePeripherals` returns []
    /// until then, so wait. FCB's state stream replays the current state, so this returns at once when already on.
    func waitForPoweredOn(epoch myEpoch: UInt64, attempt: UInt64) async throws {
        var reportedOff = false
        for await state in central.state() {
            try check(myEpoch, attempt: attempt)
            switch state {
            case .poweredOn:
                return
            case .poweredOff:
                if !reportedOff {
                    reportedOff = true
                    emit(.adapterUnavailable(.poweredOff))
                }
            case .unauthorized:
                emit(.adapterUnavailable(.unauthorized))
                throw TerminalFailure(reason: "unauthorized")
            case .unsupported:
                emit(.adapterUnavailable(.unsupported))
                throw TerminalFailure(reason: "unsupported")
            default:
                continue   // .unknown / .resetting: CoreBluetooth is still settling
            }
        }
        throw CancellationError()   // the stream only ends when this task is cancelled
    }

    // MARK: - Timers

    /// Runs `fire` on the session after `duration` on the injected clock, unless cancelled first.
    func startTimer(_ duration: Duration,
                    fire: @escaping @Sendable (RNodeSession) async -> Void) -> Task<Void, Never> {
        let sleep = clock.sleeper(for: duration)
        return Task { [weak self] in
            do {
                try await sleep()
            } catch {
                return
            }
            guard let self else { return }
            await fire(self)
        }
    }

    // MARK: - Write slot

    /// One frame, one write, under the slot.
    func writeFrame(_ frame: Data, radio: UUID) async throws {
        let generation = try await acquireSlot()
        defer { releaseSlot(generation) }
        try await central.writeValue(frame, radio, RNodeGATT.rxUUID, writeType)
    }

    /// Writes `frame` and returns when its write returns or after `leaveTimeout` on the injected clock, whichever
    /// comes first. A write that never returns is abandoned (FCB ignores cancellation); teardown frees its slot.
    func writeBestEffort(_ frame: Data, radio: UUID) async {
        let wait = BoundedWait()
        let sleep = clock.sleeper(for: Self.leaveTimeout)
        let timer = Task {
            do {
                try await sleep()
            } catch {
                return
            }
            wait.resolve()
        }
        Task {
            try? await self.writeFrame(frame, radio: radio)
            wait.resolve()
        }
        await wait.wait()
        timer.cancel()
    }

    /// Returns the generation the slot was acquired in. A queued waiter is either thrown `notConnected` by
    /// teardown, or handed the slot with the generation it was handed in; if a teardown lands between that
    /// hand-off and the waiter resuming, the generations differ and it throws `notConnected` too.
    func acquireSlot() async throws -> UInt64 {
        guard slotInUse else {
            slotInUse = true
            return slotGeneration
        }
        let handedIn = try await withCheckedThrowingContinuation { slotWaiters.append($0) }
        guard handedIn == slotGeneration else { throw RNodeSessionError.notConnected }
        return handedIn
    }

    /// Hands the slot straight to the next waiter (it stays in use). A holder from an older generation releases nothing.
    func releaseSlot(_ generation: UInt64) {
        guard generation == slotGeneration else { return }
        if slotWaiters.isEmpty {
            slotInUse = false
        } else {
            slotWaiters.removeFirst().resume(returning: slotGeneration)
        }
    }

    /// Link teardown: free the slot and fail every waiter.
    func resetSlot() {
        slotGeneration &+= 1
        slotInUse = false
        let waiters = slotWaiters
        slotWaiters = []
        for waiter in waiters { waiter.resume(throwing: RNodeSessionError.notConnected) }
    }

    // MARK: - Notifications

    func startNotificationLoop(_ notifications: AsyncThrowingStream<Data, any Error>, attempt: UInt64) {
        stopNotificationLoop()
        decoder = KISSDecoder()
        clearHeldSignal()
        let link = notificationLink
        notificationTask = Task { [weak self] in
            do {
                for try await data in notifications {
                    await self?.deliver(data, link: link)
                }
                await self?.notificationsEnded(nil, link: link, attempt: attempt)
            } catch {
                await self?.notificationsEnded(error, link: link, attempt: attempt)
            }
        }
    }

    func stopNotificationLoop() {
        notificationTask?.cancel()
        notificationTask = nil
        notificationLink &+= 1
        cancelPartialFrameTimer()
    }

    func deliver(_ data: Data, link: UInt64) {
        guard link == notificationLink else { return }
        let droppedBefore = decoder.oversizeDropped
        let frames = decoder.feed(data)
        if decoder.oversizeDropped > droppedBefore {
            logger.error("dropped an oversize frame (over \(KISSDecoder.maxPayload) bytes)")
        }
        for frame in frames {
            // A frame can end the link (ERROR 01/02, RESET): the rest belong to it and are dropped.
            guard link == notificationLink else { return }
            handleFrame(frame)
        }
        guard link == notificationLink else { return }
        armPartialFrameTimer()
    }

    /// Restarts the 1250 ms partial-frame timer on the injected clock whenever bytes arrive and a frame is still
    /// open (spec §5.1); cancels it once no frame is open.
    func armPartialFrameTimer() {
        cancelPartialFrameTimer()
        guard decoder.hasPartialFrame else { return }
        partialTimerSeq &+= 1
        let seq = partialTimerSeq
        let link = notificationLink
        partialTimerTask = startTimer(Self.partialFrameTimeout) { session in
            await session.partialFrameTimedOut(seq, link: link)
        }
    }

    func cancelPartialFrameTimer() {
        partialTimerTask?.cancel()
        partialTimerTask = nil
    }

    /// The decoder's `oversizeDropped` counts only frames reaching a closing FEND, so a stalled oversize frame
    /// discarded here is not counted there.
    func partialFrameTimedOut(_ seq: UInt64, link: UInt64) {
        guard seq == partialTimerSeq, partialTimerTask != nil, link == notificationLink else { return }
        partialTimerTask = nil
        logger.notice("discarded a partial frame after \(Self.partialFrameTimeout) without bytes")
        decoder.discardPartialFrame()
    }

    func clearHeldSignal() {
        heldRSSI = nil
        heldSNR = nil
    }

    /// While attempt `attempt` is in progress, the stream ending means the link dropped: fail the attempt
    /// (retryably) now rather than wait for a reply or handshake timer. Once configured, the disconnect watch owns
    /// link loss.
    func notificationsEnded(_ error: (any Error)?, link: UInt64, attempt: UInt64) {
        guard link == notificationLink else { return }
        logger.error("TX notification stream ended: \(String(describing: error), privacy: .public)")
        guard attemptOutcome != nil, attempt == currentAttempt else { return }
        abortAttempt(attempt, NotificationsEnded())
    }

    /// The awaited reply goes to the handshake step; everything else is an event or ignored, and never fails a step
    /// (spec §5.2, §5.4).
    func handleFrame(_ frame: KISSFrame) {
        if offerToWaiter(frame) { return }
        switch frame.command {
        case RNodeCommand.data:
            // The held stats belong to this frame (spec §5.4) and clear with it, even when it is empty and dropped
            // (spec §5.1), so they never ride on a later packet.
            let (rssi, snr) = (heldRSSI, heldSNR)
            heldRSSI = nil
            heldSNR = nil
            guard !frame.payload.isEmpty else { return }
            emit(.packet(frame.payload, rssi: rssi, snr: snr))
        case RNodeCommand.statRSSI:
            if let byte = frame.payload.first { heldRSSI = Int(byte) - Self.rssiOffset }
        case RNodeCommand.statSNR:
            // A signed byte in quarter dB (FW/Utilities.h:879-884, PY:884).
            if let byte = frame.payload.first { heldSNR = Double(Int8(bitPattern: byte)) * 0.25 }
        case RNodeCommand.mcu:
            if let mcu = frame.payload.first { handshakeMCU = mcu }
        case RNodeCommand.statChannel:
            if let stats = Self.channelStats(frame.payload) { emit(.channelStats(stats)) }
        case RNodeCommand.error:
            guard let code = frame.payload.first else { return }
            emit(.radioError(code: code))
            if Self.linkEndingErrors.contains(code) { endConfiguredLink("radio error \(code)") }
        case RNodeCommand.reset:
            // `C0 55 F8 C0`: the radio rebooted (FW/Utilities.h:830-835).
            if frame.payload.first == RNodeCommand.resetByte { endConfiguredLink("radio reset") }
        default:
            // A duplicate RADIO_STATE echo (FW/RNode_Firmware.ino:537 or :554, then :929-930), a late echo, or a
            // command this session does not read.
            break
        }
    }

    /// CHTM: four u16 BE percentages ×100, then current RSSI, noise floor and interference as byte − 157, 0xFF
    /// interference meaning none (FW/Utilities.h:959-983, PY:938-952). Any other length is ignored.
    static func channelStats(_ payload: Data) -> RNodeChannelStats? {
        let b = [UInt8](payload)
        guard b.count == 11 else { return nil }
        func percent(_ i: Int) -> Double { Double(UInt16(b[i]) << 8 | UInt16(b[i + 1])) / 100 }
        func dBm(_ byte: UInt8) -> Int { Int(byte) - rssiOffset }
        return RNodeChannelStats(
            airtimeShort: percent(0), airtimeLong: percent(2), channelLoadShort: percent(4),
            channelLoadLong: percent(6), currentRSSI: dBm(b[8]), noiseFloor: dBm(b[9]),
            interferenceRSSI: b[10] == 0xFF ? nil : dBm(b[10]))
    }

    // MARK: - Reconnect

    /// FCB's `events()` is process-global: only THIS radio's didDisconnect counts. A non-poweredOn state counts
    /// too: iOS sends no didDisconnect on power-off.
    func startDisconnectWatch(radio: UUID, config: RNodeRadioConfig, epoch myEpoch: UInt64,
                              events: AsyncStream<CentralEvent>) {
        disconnectWatchTask?.cancel()
        disconnectWatchTask = Task { [weak self] in
            for await event in events {
                switch event {
                case .didDisconnect(let peripheral, _) where peripheral.id == radio:
                    await self?.handleLinkLost(radio: radio, config: config, epoch: myEpoch)
                    return
                case .didUpdateState(let state) where state != .poweredOn:
                    await self?.handleLinkLost(radio: radio, config: config, epoch: myEpoch)
                    return
                default:
                    continue
                }
            }
        }
    }

    /// The configured link is gone. Its notification loop and write slot belong to it: a power-off fails no FCB
    /// op and sends no didDisconnect, so a write in flight now may never return and must not hold the slot.
    func handleLinkLost(radio: UUID, config: RNodeRadioConfig, epoch myEpoch: UInt64) {
        guard myEpoch == epoch, connectionState == .connected else { return }
        logger.error("link lost, reconnecting")
        disconnectWatchTask = nil
        resetLink()
        scheduleReconnect(radio: radio, config: config, epoch: myEpoch)
    }

    /// Spec §5.4: ERROR 01/02 and RESET end a CONFIGURED link as retryable. Only while `.connected` (ruling #25):
    /// during the handshake an ERROR is an event only and step 5 decides from the RADIO_STATE echo. The BLE link
    /// is still up, so it is dropped before the first retry.
    func endConfiguredLink(_ why: String) {
        guard connectionState == .connected, let radio = radioID, let config = linkConfig else { return }
        logger.error("\(why, privacy: .public) while connected, reconnecting")
        let myEpoch = epoch
        disconnectWatchTask?.cancel()
        disconnectWatchTask = nil
        resetLink()
        scheduleReconnect(radio: radio, config: config, epoch: myEpoch, droppingLink: true)
    }

    /// `droppingLink`: the BLE link is still up and is disconnected before the first retry's delay.
    func scheduleReconnect(radio: UUID, config: RNodeRadioConfig, epoch myEpoch: UInt64, droppingLink: Bool = false) {
        setState(.reconnecting(attempt: 1))
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            if droppingLink {
                await self?.dropLinkForRetry(radio: radio, epoch: myEpoch)
            }
            await self?.reconnectLoop(radio: radio, config: config, epoch: myEpoch)
        }
    }

    /// Disconnects the still-up link before a retry, unless `connect`/`disconnect` has superseded it (bumping
    /// the epoch, which also cancels this task): a stale task must never disconnect a newer link. Awaited before
    /// the first attempt subscribes to `central.events()`, so its didDisconnect can't reach the new link's watch.
    func dropLinkForRetry(radio: UUID, epoch myEpoch: UInt64) async {
        guard myEpoch == epoch, !Task.isCancelled else { return }
        try? await central.disconnect(radio)
    }

    /// Capped exponential backoff (1 s, 2 s, 4 s, 8 s, 16 s, then 30 s forever) on the injected clock, until an
    /// attempt connects, a terminal cause appears, or connect/disconnect bumps the epoch. Never scans: attempts
    /// retrieve.
    func reconnectLoop(radio: UUID, config: RNodeRadioConfig, epoch myEpoch: UInt64) async {
        var delay: Duration = .seconds(1)
        var attempt = 1
        while myEpoch == epoch {
            do {
                try await clock.sleep(for: delay)
            } catch {
                return
            }
            guard myEpoch == epoch else { return }
            switch await runAttempt(radio: radio, config: config, epoch: myEpoch) {
            case .connected, .superseded:
                return
            case .terminal(let reason):
                logger.error("reconnect attempt \(attempt) failed for good: \(reason, privacy: .public)")
                radioID = nil
                setState(.disconnected(reason: reason))
                return
            case .retryable(let reason):
                logger.error("reconnect attempt \(attempt) failed: \(reason, privacy: .public)")
                delay = min(delay * 2, Self.maxBackoff)
                attempt += 1
                setState(.reconnecting(attempt: attempt))
            }
        }
    }

    /// No completed handshake within `handshakeTimeout` of `setNotify` returning, on the injected clock: the
    /// session fails the attempt itself (retryably), abandoning the step in flight; `runAttempt`'s failure path
    /// then drops the BLE link and the caller enters backoff.
    /// Returns the timer's token, for `cancelHandshakeTimeout(_:)`.
    func startHandshakeTimeout(epoch myEpoch: UInt64, attempt: UInt64) -> UInt64 {
        cancelHandshakeTimeout()
        handshakeTimerSeq &+= 1
        let seq = handshakeTimerSeq
        activeHandshakeTimer = seq
        handshakeTimerTask = startTimer(Self.handshakeTimeout) { session in
            await session.handshakeTimedOut(seq: seq, epoch: myEpoch, attempt: attempt)
        }
        return seq
    }

    /// Cancels the running handshake timer; with a token, only if that timer is still the running one (an
    /// abandoned attempt finishing late must not cancel a newer attempt's timer).
    func cancelHandshakeTimeout(_ seq: UInt64? = nil) {
        guard let active = activeHandshakeTimer, seq == nil || seq == active else { return }
        handshakeTimerTask?.cancel()
        handshakeTimerTask = nil
        activeHandshakeTimer = nil
    }

    func handshakeTimedOut(seq: UInt64, epoch myEpoch: UInt64, attempt: UInt64) {
        guard activeHandshakeTimer == seq, myEpoch == epoch,
              connectionState == .connecting || connectionState == .configuring else { return }
        activeHandshakeTimer = nil
        handshakeTimerTask = nil
        logger.error("handshake timed out")
        abortAttempt(attempt, HandshakeTimedOut())
    }
}

extension Clock where Duration == Swift.Duration {
    /// Fixes the deadline now, in the caller, so whoever saw the timer armed knows its deadline is set even if
    /// the sleeping task has not reached the clock yet.
    func sleeper(for duration: Duration) -> @Sendable () async throws -> Void {
        let deadline = now.advanced(by: duration)
        return { try await self.sleep(until: deadline, tolerance: nil) }
    }
}

/// A one-shot wait that the first `resolve()` ends, whichever side calls it.
final class BoundedWait: Sendable {
    private struct State {
        var resolved = false
        var continuation: CheckedContinuation<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = state.withLock { s -> Bool in
                if s.resolved { return true }
                s.continuation = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func resolve() {
        let continuation = state.withLock { s -> CheckedContinuation<Void, Never>? in
            s.resolved = true
            defer { s.continuation = nil }
            return s.continuation
        }
        continuation?.resume()
    }
}
