import ComposableArchitecture
@preconcurrency import CoreBluetooth
@preconcurrency import CoreBluetoothMock
import FCBComposable
import Foundation
import RNodeMock
import Testing

@testable import RNodeKit

// Spec §5.5 errors, constructed as CoreBluetooth reports them.
private let insufficientAuthentication: any Error = CBATTError(.insufficientAuthentication)
private let insufficientEncryption: any Error = CBATTError(.insufficientEncryption)
private let insufficientEncryptionKeySize: any Error = CBATTError(.insufficientEncryptionKeySize)
private let encryptionTimedOut: any Error = NSError(domain: CBErrorDomain, code: 15)
private let peerRemovedPairing = NSError(domain: CBErrorDomain, code: 14)

private let pairingRequired = RNodeEvent.connection(.disconnected(reason: RNodeSession.pairingRequiredReason))
private let pairingRemoved = RNodeEvent.connection(.disconnected(reason: RNodeSession.pairingRemovedReason))

/// Classification, backoff timing and adapter authorization: no CoreBluetoothMock, no handshake.
struct SessionLinkClassifyTests {
    @Test(arguments: [insufficientAuthentication, insufficientEncryption, insufficientEncryptionKeySize,
                      encryptionTimedOut])
    func classifiesPairingErrors(_ error: any Error) {
        #expect(RNodeSession.classify(BluetoothError(error)) == .pairing)
    }

    /// Spec §5.5: on connect, `setNotify`, a write or a disconnect (ruling #33 adds `.connectionFailed`).
    @Test func classifiesPeerRemovedPairing() {
        let id = UUID()
        #expect(RNodeSession.classify(BluetoothError(peerRemovedPairing)) == .pairingRemoved)
        #expect(RNodeSession.classify(BluetoothError.disconnected(peripheralID: id, underlying: peerRemovedPairing))
                == .pairingRemoved)
        #expect(RNodeSession.classify(BluetoothError.connectionFailed(peripheralID: id, underlying: peerRemovedPairing))
                == .pairingRemoved)
    }

    @Test func classifiesOtherErrorsAsOther() {
        let peripheralDisconnected = NSError(domain: CBErrorDomain, code: 7)
        #expect(RNodeSession.classify(BluetoothError.att(.readNotPermitted)) == .other)
        #expect(RNodeSession.classify(BluetoothError(peripheralDisconnected)) == .other)
        #expect(RNodeSession.classify(BluetoothError.disconnected(peripheralID: UUID(), underlying: peripheralDisconnected))
                == .other)
    }

    /// Ruling #35: a connect that always fails, so no handshake is ever reached on the recording clock. The first
    /// retry does not sleep at all (ruling #29): the second connect happens before the first recorded sleep.
    @Test func laterRetriesBackOffFrom1To30Seconds() async {
        let id = UUID()
        let log = LockIsolated<[String]>([])
        let clock = SleepRecordingClock()
        let sleepsAtConnect = LockIsolated<[Int]>([])
        let central = fakeCentral(radio: id, log: log, connect: {
            sleepsAtConnect.withValue { $0.append(clock.sleeps.value.count) }
            throw BluetoothError.connectionFailed(peripheralID: id, underlying: nil)
        })
        let session = RNodeSession(central: central, clock: clock)
        await session.connect(radio: id, config: sidebandConfig)
        let reached = await waitUntil { clock.sleeps.value.count >= 7 }
        await session.disconnect()
        #expect(reached)
        #expect(Array(clock.sleeps.value.prefix(7)) == [1, 2, 4, 8, 16, 30, 30].map { Duration.seconds($0) })
        #expect(Array(sleepsAtConnect.value.prefix(3)) == [0, 0, 1])
    }

    @Test func unauthorizedIsTerminal() async {
        let id = UUID()
        let log = LockIsolated<[String]>([])
        let session = RNodeSession(central: fakeCentral(radio: id, state: .unauthorized, log: log, connect: {}),
                                   clock: TestClock())
        let events = session.events()
        await session.connect(radio: id, config: sidebandConfig)
        let (seen, matched) = await collect(events, timeout: .seconds(2)) { $0.isTerminal }
        #expect(matched)
        #expect(seen.contains(.adapterUnavailable(.unauthorized)))
        #expect(seen.last == .connection(.disconnected(reason: "unauthorized")))
        #expect(!seen.contains { $0.isReconnecting })
        #expect(!log.value.contains("connect"))
        await session.disconnect()
    }
}

extension CBMBackedTests {
    @Suite @MainActor
    struct SessionLinkTests {
        // MARK: Pairing-class failures

        /// The second subscribe happens with the TestClock never advanced, and the session counted the failure.
        @Test func aFirstPairingFailureRetriesAtOnce() async {
            let clock = TestClock<Duration>()
            let device = MockRNodeDevice()
            device.setNotifyErrors = [insufficientEncryption]
            let box = LockIsolated<RNodeSession?>(nil)
            let countsAtSubscribe = LockIsolated<[Int]>([])
            let rig = await makeRadio(device, clock: clock, wrap: { base in
                var client = base
                client.setNotify = { enabled, id, characteristic in
                    if let session = box.value {
                        let count = await session.pairingFailures
                        countsAtSubscribe.withValue { $0.append(count) }
                    }
                    try await base.setNotify(enabled, id, characteristic)
                }
                return client
            })
            box.setValue(rig.session)
            let events = rig.session.events()
            let connecting = Task { await rig.session.connect(radio: rig.radio.id, config: sidebandConfig) }
            let (seen, matched) = await collect(events, timeout: .seconds(10)) { $0.isConfigured || $0.isTerminal }
            #expect(matched)
            #expect(seen.compactMap(\.connectionState) == [
                .disconnected(reason: nil), .connecting, .reconnecting(attempt: 1), .connecting, .configuring, .connected,
            ])
            #expect(seen.last?.isConfigured == true)
            #expect(device.subscribeCount == 2)
            #expect(countsAtSubscribe.value == [0, 1])
            await rig.session.disconnect()
            await connecting.value
        }

        @Test func aSecondPairingFailureIsTerminal() async {
            let clock = TestClock<Duration>()
            let device = MockRNodeDevice()
            device.setNotifyErrors = [insufficientEncryption, insufficientEncryption]
            let rig = await makeRadio(device, clock: clock)
            let events = rig.session.events()
            let connecting = Task { await rig.session.connect(radio: rig.radio.id, config: sidebandConfig) }
            let (seen, matched) = await collect(events, timeout: .seconds(10)) { $0.isTerminal || $0.isConfigured }
            #expect(matched)
            #expect(seen.last == pairingRequired)
            #expect(!seen.contains(.connection(.connected)))
            #expect(device.subscribeCount == 2)
            await rig.session.disconnect()
            await connecting.value
        }

        /// Ruling #34: two minutes on the TestClock after the terminal end, still two subscribes.
        @Test func pairingFailuresNeverSubscribeAThirdTime() async {
            let clock = TestClock<Duration>()
            let device = MockRNodeDevice()
            device.setNotifyErrors = [insufficientEncryption, insufficientEncryption, insufficientEncryption]
            let rig = await makeRadio(device, clock: clock)
            let events = rig.session.events()
            let connecting = Task { await rig.session.connect(radio: rig.radio.id, config: sidebandConfig) }
            let (_, matched) = await collect(events, timeout: .seconds(10)) { $0.isTerminal }
            #expect(matched)
            let later = rig.session.events()
            await clock.advance(by: .seconds(120))
            let (after, _) = await collect(later, timeout: .milliseconds(500)) { $0.isReconnecting }
            #expect(!after.contains { $0.isReconnecting })
            #expect(device.subscribeCount == 2)
            await rig.session.disconnect()
            await connecting.value
        }

        /// Fail, connect, drop, fail: the first failure after a completed handshake is a first failure again.
        @Test func aCompletedHandshakeResetsThePairingCount() async {
            let clock = TestClock<Duration>()
            let device = MockRNodeDevice()
            device.setNotifyErrors = [insufficientEncryption]
            let rig = await makeRadio(device, clock: clock)
            let events = rig.session.events()
            let connecting = Task { await rig.session.connect(radio: rig.radio.id, config: sidebandConfig) }
            let (_, configured) = await collect(events, timeout: .seconds(10)) { $0.isConfigured || $0.isTerminal }
            #expect(configured)
            #expect(device.subscribeCount == 2)   // precondition: the first connect already had its pairing failure
            device.setNotifyErrors = [insufficientEncryption]
            device.simulateDisconnect()
            let (seen, matched) = await collect(events, timeout: .seconds(10)) {
                $0 == .connection(.reconnecting(attempt: 2)) || $0.isTerminal
            }
            #expect(matched)
            #expect(seen.last == .connection(.reconnecting(attempt: 2)))
            #expect(device.subscribeCount == 3)
            #expect(await waitForSleep(clock))   // the 1 s backoff
            await clock.advance(by: .seconds(1))
            let (_, reconfigured) = await collect(events, timeout: .seconds(10)) { $0.isConfigured || $0.isTerminal }
            #expect(reconfigured)
            await rig.session.disconnect()
            await connecting.value
        }

        // MARK: Pairing removed

        @Test func peerRemovedPairingIsTerminalAtOnce() async {
            let clock = TestClock<Duration>()
            let device = MockRNodeDevice()
            device.setNotifyErrors = [peerRemovedPairing]
            let rig = await makeRadio(device, clock: clock)
            let events = rig.session.events()
            let connecting = Task { await rig.session.connect(radio: rig.radio.id, config: sidebandConfig) }
            let (seen, matched) = await collect(events, timeout: .seconds(10)) {
                $0.isTerminal || $0.isReconnecting || $0.isConfigured
            }
            #expect(matched)
            #expect(seen.last == pairingRemoved)
            #expect(device.subscribeCount == 1)
            await rig.session.disconnect()
            await connecting.value
        }

        @Test func peerRemovedOnADisconnectIsTerminal() async {
            let clock = TestClock<Duration>()
            let rig = await makeConnectedRig(clock: clock)
            #expect(rig.info != nil)
            rig.device.simulateDisconnect(peerRemovedPairing)
            let (seen, matched) = await collect(rig.events) { $0.isTerminal || $0.isReconnecting }
            #expect(matched)
            #expect(seen.last == pairingRemoved)
            // A reconnect would be immediate (0 s first retry); none comes.
            let (after, _) = await collect(rig.events, timeout: .milliseconds(500)) { $0.connectionState != nil }
            #expect(after.isEmpty)
            #expect(rig.rig.connects == 1)
            await rig.session.disconnect()
        }

        // MARK: The 60 s setNotify bound

        /// Ruling #32: the live central, wrapped so `setNotify` never returns. 60 s and 1 ms is past the deadline
        /// whether or not the timer's sleep has reached the clock (its deadline is fixed when it is armed).
        @Test func setNotifyThatNeverReturnsIsAPairingFailure() async {
            let clock = TestClock<Duration>()
            let gate = AsyncGate()
            let calls = LockIsolated(0)
            let rig = await makeRadio(clock: clock, wrap: { neverReturningSetNotify($0, gate: gate, calls: calls) })
            let events = rig.session.events()
            let connecting = Task { await rig.session.connect(radio: rig.radio.id, config: sidebandConfig) }
            #expect(await sessionWaitUntil { await rig.session.notifyTimerArmed })
            await clock.advance(by: .milliseconds(60_001))
            let (first, retried) = await collect(events) { $0.isReconnecting || $0.isTerminal }
            #expect(retried)
            #expect(first.last == .connection(.reconnecting(attempt: 1)))
            // The first bound cleared itself when it fired, so this is the retry's.
            #expect(await sessionWaitUntil { await rig.session.notifyTimerArmed })
            #expect(await waitUntil { calls.value == 2 })
            await clock.advance(by: .milliseconds(60_001))
            let (second, ended) = await collect(events) { $0.isReconnecting || $0.isTerminal }
            #expect(ended)
            #expect(second.last == pairingRequired)
            #expect(calls.value == 2)
            await gate.open()
            await rig.session.disconnect()
            await connecting.value
        }

        @Test func setNotifyAt59SecondsIsStillWaiting() async {
            let clock = TestClock<Duration>()
            let gate = AsyncGate()
            let calls = LockIsolated(0)
            let rig = await makeRadio(clock: clock, wrap: { neverReturningSetNotify($0, gate: gate, calls: calls) })
            let connecting = Task { await rig.session.connect(radio: rig.radio.id, config: sidebandConfig) }
            #expect(await sessionWaitUntil { await rig.session.notifyTimerArmed })
            let probe = rig.session.events()   // replays .connecting
            await clock.advance(by: .milliseconds(59_999))
            let (seen, changed) = await collect(probe, timeout: .milliseconds(500)) {
                $0.connectionState != nil && $0.connectionState != .connecting
            }
            #expect(!changed)
            #expect(seen.compactMap(\.connectionState) == [.connecting])
            #expect(await rig.session.notifyTimerArmed)
            #expect(calls.value == 1)
            await rig.session.disconnect()
            await gate.open()
            await connecting.value
        }

        // MARK: The post-pairing drop

        /// Ruling #30: the drop ends the notification stream, which fails the attempt at once; the retry is
        /// immediate, with the TestClock never advanced.
        @Test func firstLinkLossMidHandshakeRetriesAtOnce() async {
            let clock = TestClock<Duration>()
            let device = MockRNodeDevice()
            device.disconnectAfterDetect = true
            let rig = await makeRadio(device, clock: clock)
            let events = rig.session.events()
            let connecting = Task { await rig.session.connect(radio: rig.radio.id, config: sidebandConfig) }
            let (seen, matched) = await collect(events, timeout: .seconds(10)) { $0.isConfigured || $0.isTerminal }
            #expect(matched)
            #expect(seen.last?.isConfigured == true)
            #expect(seen.contains(.connection(.reconnecting(attempt: 1))))
            #expect(device.linkDrops >= 1)
            #expect(rig.connects == 2)
            await rig.session.disconnect()
            await connecting.value
        }

        /// Ruling #30 alone: the frequency write has returned and its echo never comes, so no write can fail and
        /// the TestClock never ends the reply or handshake timer. Only the notification stream ending can end the
        /// attempt, and it does so at once.
        @Test func linkLossWhileAwaitingAnEchoFailsTheAttemptAtOnce() async {
            let clock = TestClock<Duration>()
            let device = MockRNodeDevice()
            device.silentCommands = [RNodeCommand.frequency]
            let rig = await makeRadio(device, clock: clock)
            let events = rig.session.events()
            let connecting = Task { await rig.session.connect(radio: rig.radio.id, config: sidebandConfig) }
            #expect(await waitForReplyTimer(rig.session, step: RNodeCommand.frequency))
            rig.device.simulateDisconnect()
            let (seen, matched) = await collect(events) { $0.isReconnecting || $0.isTerminal }
            #expect(matched)
            #expect(seen.last == .connection(.reconnecting(attempt: 1)))
            #expect(await waitUntil { rig.connects == 2 })   // the retry is immediate
            await rig.session.disconnect()
            await connecting.value
        }

        /// Ruling #31: the drop comes after `.configured`, from the radio's side.
        @Test func firstLinkLossAfterConnectedRetriesAtOnce() async {
            let clock = TestClock<Duration>()
            let rig = await makeConnectedRig(clock: clock)
            #expect(rig.info != nil)
            rig.device.simulateDisconnect()
            let (seen, matched) = await collect(rig.events, timeout: .seconds(10)) { $0.isConfigured || $0.isTerminal }
            #expect(matched)
            #expect(seen.last?.isConfigured == true)
            #expect(seen.compactMap(\.connectionState) == [
                .reconnecting(attempt: 1), .connecting, .configuring, .connected,
            ])
            #expect(rig.rig.connects == 2)
            await rig.session.disconnect()
        }

        // MARK: Reconnect

        @Test func reconnectNeverScans() async {
            let rig = await makeConnectedRig()
            #expect(rig.info != nil)
            for _ in 0..<3 {
                rig.device.simulateDisconnect()
                let (_, configured) = await collect(rig.events, timeout: .seconds(10)) { $0.isConfigured }
                #expect(configured)
            }
            let log = rig.rig.log.value
            #expect(log.filter { $0 == "retrievePeripherals" }.count == 4)
            #expect(!log.contains("scan"))
            await rig.session.disconnect()
        }

        @Test func reconnectWritesTheConfigAgain() async {
            let rig = await makeConnectedRig()
            #expect(rig.info != nil)
            let isSetter: (KISSFrame) -> Bool = { (0x01...0x05).contains($0.command) }
            let first = rig.device.receivedFrames.filter(isSetter)
            #expect(first.count == 5)
            rig.device.simulateDisconnect()
            let (_, configured) = await collect(rig.events, timeout: .seconds(10)) { $0.isConfigured }
            #expect(configured)
            let all = rig.device.receivedFrames.filter(isSetter)
            #expect(all.count == 10)
            #expect(Array(all.suffix(5)) == first)
            await rig.session.disconnect()
        }

        /// iOS reports a power cycle as a state change only.
        @Test func powerCycleWhileConnectedReconnects() async {
            let rig = await makeConnectedRig()
            #expect(rig.info != nil)
            CBMCentralManagerMock.simulatePowerOff()
            let (off, unavailable) = await collect(rig.events) { $0.isAdapterUnavailable }
            #expect(unavailable)
            #expect(off.filter(\.isAdapterUnavailable) == [.adapterUnavailable(.poweredOff)])
            let reconnecting = off.firstIndex(of: .connection(.reconnecting(attempt: 1)))
            #expect(reconnecting != nil)
            if let reconnecting { #expect(reconnecting < off.count - 1) }
            CBMCentralManagerMock.simulatePowerOn()
            let (on, configured) = await collect(rig.events, timeout: .seconds(10)) { $0.isConfigured }
            #expect(configured)
            #expect(!on.contains { $0.isAdapterUnavailable })
            await rig.session.disconnect()
        }

        @Test func anotherPeripheralsDisconnectIsIgnored() async throws {
            let otherID = UUID()
            let other = MockRNodeDevice(name: "RNode CCCC")
            let otherSpec = other.makeSpec(identifier: otherID)
            let rig = await makeConnectedRig(extra: [otherSpec])
            #expect(rig.info != nil)
            let central = rig.rig.radio.central
            _ = await central.retrievePeripherals([otherID])
            _ = try await central.connect(otherID, ConnectOptions?.none)
            other.simulateDisconnect()
            #expect(await waitUntil { other.linkDrops == 1 })   // precondition: the other link did end
            // A timed-out collect ends its stream: the next check takes a fresh one (which replays .connected).
            let (quiet, _) = await collect(rig.events, timeout: .seconds(1)) { $0.connectionState != nil }
            #expect(quiet.isEmpty)
            // The watch is alive: this radio's own drop is seen.
            let loudEvents = rig.session.events()
            rig.device.simulateDisconnect()
            let (_, loud) = await collect(loudEvents) { $0 == .connection(.reconnecting(attempt: 1)) }
            #expect(loud)
            await rig.session.disconnect()
        }

        // MARK: Epoch

        /// The radio-on echo arrives while `disconnect()` is writing LEAVE (both writes held by gates; the TestClock
        /// never ends LEAVE's 1 s bound): the abandoned attempt must not emit `.connected`.
        @Test func disconnectDuringHandshakeStaysDisconnected() async {
            let clock = TestClock<Duration>()
            let radioOn = RNodeCommand.setRadioState(on: true)
            let radioOnGate = AsyncGate()
            let leaveGate = AsyncGate()
            let radioOnReached = LockIsolated(false)
            let leaveReached = LockIsolated(false)
            let rig = await makeRadio(clock: clock, wrap: {
                gatedWrites(gatedWrites($0, matching: { $0 == radioOn }, gate: radioOnGate, reached: radioOnReached),
                            matching: { $0 == RNodeCommand.leave }, gate: leaveGate, reached: leaveReached)
            })
            let session = rig.session
            let device = rig.device
            let connecting = Task { await session.connect(radio: rig.radio.id, config: sidebandConfig) }
            #expect(await waitUntil { radioOnReached.value })
            #expect(await session.awaitingReply == RNodeCommand.radioState)
            let epochBefore = await session.epoch
            let watching = session.events()   // replays .configuring
            let disconnecting = Task { await session.disconnect() }
            #expect(await sessionWaitUntil { await session.epoch != epochBefore })
            await radioOnGate.open()
            #expect(await waitUntil { device.radioOnline })                            // the radio turned on
            #expect(await sessionWaitUntil { await session.awaitingReply == nil })   // its echo reached the step
            #expect(await waitUntil { leaveReached.value })
            await leaveGate.open()
            await disconnecting.value
            await connecting.value
            let (seen, _) = await collect(watching, timeout: .milliseconds(500)) { _ in false }
            #expect(seen.compactMap(\.connectionState) == [.configuring, .disconnected(reason: nil)])
            #expect(!seen.contains { $0.isConfigured })
            #expect(await session.connectionState == .disconnected(reason: nil))
        }

        /// Radio A's BLE connect is held; connecting to B supersedes it. When A's connect finally returns, its
        /// abandoned attempt must not touch A or the session.
        @Test func connectSupersedesAnInFlightConnect() async {
            let aID = UUID()
            let bID = UUID()
            let b = MockRNodeDevice(name: "RNode BBBB")
            let bSpec = b.makeSpec(identifier: bID)
            let gate = AsyncGate()
            let reached = LockIsolated(false)
            let rig = await makeRadio(id: aID, extra: [bSpec], wrap: { base in
                var client = base
                client.connect = { id, options in
                    if id == aID {
                        reached.setValue(true)
                        await gate.wait()
                    }
                    return try await base.connect(id, options)
                }
                return client
            })
            let a = rig.device
            let events = rig.session.events()
            let first = Task { await rig.session.connect(radio: aID, config: sidebandConfig) }
            #expect(await waitUntil { reached.value })
            await rig.session.connect(radio: bID, config: sidebandConfig)
            await first.value
            await gate.open()
            // A stale attempt would go on to discover, subscribe and write DETECT to A; this ends when it does.
            let aTouched = await waitUntil(timeout: .seconds(1)) { !a.receivedFrames.isEmpty }
            #expect(!aTouched)
            let (seen, _) = await collect(events, timeout: .milliseconds(500)) { _ in false }
            #expect(seen.compactMap(\.configuredInfo).map(\.name) == ["RNode BBBB"])
            #expect(b.radioOnline)
            #expect(await rig.session.connectionState == .connected)
            await rig.session.disconnect()
        }
    }
}

/// Wraps a LIVE central so `setNotify` never returns until `gate` opens, ignoring cancellation as FCB does
/// (ruling #32). An opened gate returns without subscribing.
private func neverReturningSetNotify(_ base: BluetoothCentralClient, gate: AsyncGate,
                                     calls: LockIsolated<Int>) -> BluetoothCentralClient {
    var client = base
    client.setNotify = { _, _, _ in
        calls.withValue { $0 += 1 }
        await gate.wait()
    }
    return client
}
