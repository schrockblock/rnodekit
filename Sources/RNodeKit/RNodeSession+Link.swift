@preconcurrency import CoreBluetooth
import FCBComposable
import Foundation

/// Spec §5.5: pairing, reconnect and the post-pairing drop. The disconnect watch, backoff and never-scan rule are
/// MeshCoreKit's (`MeshCoreSession.swift:769-863`), with RNode's 0 s first retry, one pairing-class retry and the
/// 60 s `setNotify` bound.
extension RNodeSession {
    /// How a link or attempt failure is treated (spec §5.5).
    enum LinkFailureClass: Equatable {
        /// Pairing did not complete: one automatic retry, then terminal `pairingRequiredReason`.
        case pairing
        /// The radio forgot this device's bond: terminal `pairingRemovedReason` at once.
        case pairingRemoved
        /// Everything else: retryable.
        case other
    }

    /// A pairing-class failure gets this many automatic retries before the session gives up.
    static let pairingRetries = 1

    /// `setNotify` did not return within `notifyTimeout`: the user did not finish the PIN prompt.
    struct SetNotifyTimedOut: Error {}

    /// ATT codes pairing produces when the link is not (sufficiently) encrypted.
    static let pairingATTCodes: Set<CBATTError.Code> = [
        .insufficientAuthentication, .insufficientEncryption, .insufficientEncryptionKeySize,
    ]

    /// `CBError.encryptionTimedOut`.
    static let encryptionTimedOutCode = 15
    /// `CBError.peerRemovedPairingInformation`.
    static let peerRemovedPairingCode = 14

    /// FCB maps `CBATTErrorDomain` to `.att(code)` and other `CBErrorDomain` codes to `.underlying`; a disconnect
    /// carries `.disconnected(underlying:)` and a failed connect `.connectionFailed(underlying:)`
    /// (FCB `BluetoothError.swift:22-41`, `BluetoothCentralClient+Live.swift:648-676`). All three are unwrapped.
    static func classify(_ error: any Error) -> LinkFailureClass {
        if error is SetNotifyTimedOut { return .pairing }
        let mapped = error as? BluetoothError ?? BluetoothError(error)
        switch mapped {
        case .att(let code):
            return pairingATTCodes.contains(code) ? .pairing : .other
        case .underlying(let nsError):
            return classify(nsError: nsError)
        case .disconnected(_, let nsError?), .connectionFailed(_, let nsError?):
            return classify(nsError: nsError)
        default:
            return .other
        }
    }

    private static func classify(nsError: NSError) -> LinkFailureClass {
        guard nsError.domain == CBErrorDomain else { return .other }
        switch nsError.code {
        case peerRemovedPairingCode: return .pairingRemoved
        case encryptionTimedOutCode: return .pairing
        default: return .other
        }
    }

    /// Maps a non-terminal failure to its outcome, counting pairing-class failures. The count resets when a
    /// handshake completes and with each `connect`.
    func linkFailureOutcome(_ error: any Error) -> AttemptOutcome {
        switch Self.classify(error) {
        case .pairingRemoved:
            return .terminal(Self.pairingRemovedReason)
        case .pairing:
            pairingFailures += 1
            if pairingFailures > Self.pairingRetries { return .terminal(Self.pairingRequiredReason) }
            return .retryable("pairing failed: \(error)")
        case .other:
            return .retryable(String(describing: error))
        }
    }

    // MARK: - setNotify bound

    /// iOS pairs inside `setNotify` (spec §5.5): bounded at `notifyTimeout` on the injected clock, which fails the
    /// attempt as pairing-class, abandoning the `setNotify` (FCB ignores cancellation). Returns the timer's token.
    func startNotifyTimeout(epoch myEpoch: UInt64, attempt: UInt64) -> UInt64 {
        cancelNotifyTimeout()
        notifyTimerSeq &+= 1
        let seq = notifyTimerSeq
        activeNotifyTimer = seq
        notifyTimerTask = startTimer(Self.notifyTimeout) { session in
            await session.notifyTimedOut(seq: seq, epoch: myEpoch, attempt: attempt)
        }
        return seq
    }

    /// With a token, only if that timer is still the running one.
    func cancelNotifyTimeout(_ seq: UInt64? = nil) {
        guard let active = activeNotifyTimer, seq == nil || seq == active else { return }
        notifyTimerTask?.cancel()
        notifyTimerTask = nil
        activeNotifyTimer = nil
    }

    func notifyTimedOut(seq: UInt64, epoch myEpoch: UInt64, attempt: UInt64) {
        guard activeNotifyTimer == seq, myEpoch == epoch else { return }
        activeNotifyTimer = nil
        notifyTimerTask = nil
        logger.error("setNotify did not return within \(Self.notifyTimeout)")
        abortAttempt(attempt, SetNotifyTimedOut())
    }

    // MARK: - Disconnect watch and reconnect

    /// FCB's `events()` is process-global: only THIS radio's didDisconnect counts. A non-poweredOn state counts
    /// too: iOS sends no didDisconnect on power-off.
    func startDisconnectWatch(radio: UUID, config: RNodeRadioConfig, epoch myEpoch: UInt64,
                              events: AsyncStream<CentralEvent>) {
        disconnectWatchTask?.cancel()
        disconnectWatchTask = Task { [weak self] in
            for await event in events {
                switch event {
                case .didDisconnect(let peripheral, let error) where peripheral.id == radio:
                    await self?.handleLinkLost(radio: radio, config: config, epoch: myEpoch, error: error)
                    return
                case .didUpdateState(let state) where state != .poweredOn:
                    await self?.handleLinkLost(radio: radio, config: config, epoch: myEpoch, error: nil)
                    return
                default:
                    continue
                }
            }
        }
    }

    /// The configured link is gone. Its notification loop and write slot belong to it: a power-off fails no FCB
    /// op and sends no didDisconnect, so a write in flight now may never return and must not hold the slot. A
    /// disconnect carrying pairing-removed (14) is terminal (spec §5.5).
    func handleLinkLost(radio: UUID, config: RNodeRadioConfig, epoch myEpoch: UInt64, error: BluetoothError?) {
        guard myEpoch == epoch, connectionState == .connected else { return }
        disconnectWatchTask = nil
        resetLink()
        if let error, case .terminal(let reason) = linkFailureOutcome(error) {
            logger.error("link lost for good: \(reason, privacy: .public)")
            radioID = nil
            setState(.disconnected(reason: reason))
            return
        }
        logger.error("link lost, reconnecting")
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

    /// `droppingLink`: the BLE link is still up and is disconnected before the first retry.
    /// Backoff and the attempt number carry over from earlier losses of this `connect` (controller ruling, T7 fix
    /// I1), so a link that keeps configuring and dropping backs off; only the loss of a link that stayed configured
    /// for `stableLinkInterval` starts again at a 0 s retry and attempt 1.
    func scheduleReconnect(radio: UUID, config: RNodeRadioConfig, epoch myEpoch: UInt64, droppingLink: Bool = false) {
        if let configuredFor, configuredFor() >= Self.stableLinkInterval {
            nextRetryDelay = .zero
            nextReconnectAttempt = 1
        }
        configuredFor = nil
        setState(.reconnecting(attempt: nextReconnectAttempt))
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
    /// the first attempt subscribes to `central.events()` (the first retry is immediate), so its didDisconnect
    /// can't reach the new link's watch.
    func dropLinkForRetry(radio: UUID, epoch myEpoch: UInt64) async {
        guard myEpoch == epoch, !Task.isCancelled else { return }
        try? await central.disconnect(radio)
    }

    /// A link just configured: from now on, the injected clock measures how long it stays up. No timer, so a test's
    /// TestClock has no extra pending sleep.
    func markLinkConfigured() {
        configuredFor = clock.elapsedProbe()
    }

    /// Retry delays: 0 s first (spec §5.5: the firmware drops the link right after pairing, and the bond now
    /// exists), then 1 s, 2 s, 4 s … capped at `maxBackoff`.
    static func nextDelay(after delay: Duration) -> Duration {
        delay == .zero ? .seconds(1) : min(delay * 2, maxBackoff)
    }

    /// Retries on the injected clock until an attempt connects, a terminal cause appears, or connect/disconnect
    /// bumps the epoch. Never scans: attempts retrieve.
    func reconnectLoop(radio: UUID, config: RNodeRadioConfig, epoch myEpoch: UInt64) async {
        guard myEpoch == epoch else { return }
        var delay = nextRetryDelay
        var attempt = nextReconnectAttempt
        while myEpoch == epoch {
            // No sleep at all for the 0 s retry: TestClock suspends even a zero sleep until advanced (ruling #29).
            if delay > .zero {
                let sleep = clock.sleeper(for: delay)
                pendingRetryDelay = delay
                do {
                    try await sleep()
                } catch {
                    pendingRetryDelay = nil
                    return
                }
                guard myEpoch == epoch else { return }
                pendingRetryDelay = nil
            }
            // This retry is spent: whether it connects or not, the next one (in this loop, or after the next
            // loss of a link that does not prove stable) waits longer.
            nextRetryDelay = Self.nextDelay(after: delay)
            nextReconnectAttempt = attempt + 1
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
                delay = nextRetryDelay
                attempt = nextReconnectAttempt
                setState(.reconnecting(attempt: attempt))
            }
        }
    }
}
