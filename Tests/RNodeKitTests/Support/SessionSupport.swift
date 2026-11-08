import ComposableArchitecture
@preconcurrency import CoreBluetooth
@preconcurrency import CoreBluetoothMock
import FCBComposable
import Foundation
import RNodeMock
import Testing

@testable import RNodeKit

/// Sideband's EU default: 868.1 MHz, 62.5 kHz, 0 dBm, SF8, CR 4/6.
let sidebandConfig = RNodeRadioConfig(frequencyHz: 868_100_000, bandwidthHz: 62_500, txPowerDBm: 0,
                                      spreadingFactor: 8, codingRate: 6)

// MARK: Event predicates (RNodeEvent is Equatable: assert with `==`; these only pick events out of a stream)

extension RNodeEvent {
    var connectionState: RNodeConnectionState? {
        if case .connection(let state) = self { return state }
        return nil
    }
    var isConfigured: Bool {
        if case .configured = self { return true }
        return false
    }
    var configuredInfo: RNodeRadioInfo? {
        if case .configured(let info) = self { return info }
        return nil
    }
    var rejection: [RNodeParameterMismatch]? {
        if case .configurationRejected(let list) = self { return list }
        return nil
    }
    var isReconnecting: Bool {
        if case .connection(.reconnecting) = self { return true }
        return false
    }
    var isTerminal: Bool {
        if case .connection(.disconnected(let reason)) = self { return reason != nil }
        return false
    }
    var isAdapterUnavailable: Bool {
        if case .adapterUnavailable = self { return true }
        return false
    }
}

// MARK: Collection and waiting

/// Iterates `stream` until `stop` matches (inclusive) or `timeout` (real time) passes. Returns everything seen and
/// whether `stop` matched. CONSUMES the stream: a later collect needs a fresh `session.events()` created BEFORE
/// the action whose events it should see, or the same stream collected again.
func collect(_ stream: AsyncStream<RNodeEvent>, timeout: Duration = .seconds(5),
             until stop: @escaping @Sendable (RNodeEvent) -> Bool) async -> (events: [RNodeEvent], matched: Bool) {
    let box = LockIsolated<[RNodeEvent]>([])
    let matched = await withTaskGroup(of: Bool.self) { group in
        group.addTask {
            for await event in stream {
                box.withValue { $0.append(event) }
                if stop(event) { return true }
            }
            return false
        }
        group.addTask {
            try? await Task.sleep(for: timeout)
            return false
        }
        let first = await group.next() ?? false
        group.cancelAll()
        return first
    }
    return (box.value, matched)
}

/// Polls `condition` every 10 ms until true or `timeout` (real time).
func waitUntil(timeout: Duration = .seconds(5), _ condition: @Sendable () -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

/// Polls an async `condition` (typically the session's internal state) every 10 ms until true or `timeout`.
func sessionWaitUntil(timeout: Duration = .seconds(5), _ condition: @Sendable () async -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

/// Whether `body` returns within `limit` of real time. A body that never returns is abandoned.
func returnsWithin(_ limit: Duration, _ body: @escaping @Sendable () async -> Void) async -> Bool {
    let done = LockIsolated(false)
    Task {
        await body()
        done.setValue(true)
    }
    return await waitUntil(timeout: limit) { done.value }
}

/// Polls until `clock` has a pending sleep (or `timeout`, real time, passes).
func waitForSleep(_ clock: TestClock<Duration>, timeout: Duration = .seconds(5)) async -> Bool {
    let real = ContinuousClock()
    let deadline = real.now.advanced(by: timeout)
    while real.now < deadline {
        do {
            try await clock.checkSuspension()
        } catch {
            return true
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

/// Waits until the session has armed the reply timer of `step` (its deadline is then fixed on the clock).
func waitForReplyTimer(_ session: RNodeSession, step: UInt8) async -> Bool {
    await sessionWaitUntil { await session.armedReplyTimer == step }
}

// MARK: Centrals

/// Wraps a LIVE central, logging "scan", "retrievePeripherals", "connect", "setNotify", "write:<cmd>" (the
/// command byte after a leading FEND, hex) and "disconnect" in order; every call still reaches the real FCB actor.
func recording(_ base: BluetoothCentralClient, into log: LockIsolated<[String]>) -> BluetoothCentralClient {
    var client = base
    client.scan = { services, options in
        log.withValue { $0.append("scan") }
        return base.scan(services, options)
    }
    client.retrievePeripherals = { ids in
        log.withValue { $0.append("retrievePeripherals") }
        return await base.retrievePeripherals(ids)
    }
    client.connect = { id, options in
        log.withValue { $0.append("connect") }
        return try await base.connect(id, options)
    }
    client.setNotify = { enabled, id, characteristic in
        log.withValue { $0.append("setNotify") }
        try await base.setNotify(enabled, id, characteristic)
    }
    client.writeValue = { data, id, characteristic, type in
        log.withValue { $0.append("write:" + writeLabel(data)) }
        try await base.writeValue(data, id, characteristic, type)
    }
    client.disconnect = { id in
        log.withValue { $0.append("disconnect") }
        try await base.disconnect(id)
    }
    return client
}

private func writeLabel(_ data: Data) -> String {
    guard data.count >= 2, data[data.startIndex] == KISS.fend else { return "-" }
    return String(format: "%02X", data[data.startIndex + 1])
}

/// Wraps a central: a write `matching` waits on `gate` BEFORE it reaches the base (so nothing answers it yet);
/// `reached` is set when it starts waiting. A gate that never opens models a write that never returns.
func gatedWrites(_ base: BluetoothCentralClient, matching: @escaping @Sendable (Data) -> Bool,
                 gate: AsyncGate, reached: LockIsolated<Bool>) -> BluetoothCentralClient {
    var client = base
    client.writeValue = { data, id, characteristic, type in
        if matching(data) {
            reached.setValue(true)
            await gate.wait()
        }
        try await base.writeValue(data, id, characteristic, type)
    }
    return client
}

/// Wraps a central: `setNotify` waits on `gate` before calling the base; `reached` is set when it starts waiting.
func gatedSetNotify(_ base: BluetoothCentralClient, gate: AsyncGate, reached: LockIsolated<Bool>) -> BluetoothCentralClient {
    var client = base
    client.setNotify = { enabled, id, characteristic in
        reached.setValue(true)
        await gate.wait()
        try await base.setNotify(enabled, id, characteristic)
    }
    return client
}

/// Wraps a central: every notification is also appended to `log`, raw, before the session sees it.
func teeNotifications(_ base: BluetoothCentralClient, into log: LockIsolated<[Data]>) -> BluetoothCentralClient {
    var client = base
    client.notifications = { id, characteristic in
        let upstream = base.notifications(id, characteristic)
        return AsyncThrowingStream { continuation in
            let pump = Task {
                do {
                    for try await data in upstream {
                        log.withValue { $0.append(data) }
                        continuation.yield(data)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in pump.cancel() }
        }
    }
    return client
}

/// A closure-backed central for paths CoreBluetoothMock cannot drive deterministically (adapter authorization,
/// failing connects, backoff timing). It NEVER completes a handshake (no characteristics are discovered), so use
/// it only for paths that end before `.configuring`.
func fakeCentral(radio: UUID, state: CBManagerState = .poweredOn, log: LockIsolated<[String]>,
                 connect: @escaping @Sendable () async throws -> Void) -> BluetoothCentralClient {
    BluetoothCentralClient(
        state: { AsyncStream { $0.yield(state) } },
        authorization: { .allowedAlways },
        scan: { _, _ in
            log.withValue { $0.append("scan") }
            return .never
        },
        stopScan: {},
        connect: { id, _ in
            log.withValue { $0.append("connect") }
            try await connect()
            return Peripheral(id: id, name: "RNode Fake", state: .connected)
        },
        disconnect: { _ in log.withValue { $0.append("disconnect") } },
        retrievePeripherals: { ids in
            log.withValue { $0.append("retrievePeripherals") }
            return ids.filter { $0 == radio }.map { Peripheral(id: $0, name: "RNode Fake", state: .disconnected) }
        },
        retrieveConnected: { _ in [] },
        discoverServices: { _, _ in [] },
        discoverCharacteristics: { _, _, _ in [] },
        readValue: { _, _ in Data() },
        writeValue: { _, _, _, _ in },
        setNotify: { _, _, _ in },
        maximumWriteValueLength: { _, _ in 512 },
        notifications: { _, _ in AsyncThrowingStream { _ in } },
        openL2CAPChannel: { _, _ in throw BluetoothError.l2capNotSupported },
        events: { AsyncStream { _ in } },
        canSendWriteWithoutResponse: { _ in true }
    )
}

// MARK: Harness

/// A mock radio plus an RNodeSession over the LIVE FCB mocked client, with call logging.
struct SessionRig {
    let radio: MockRadio
    let session: RNodeSession
    let log: LockIsolated<[String]>
    var device: MockRNodeDevice { radio.device }

    var connects: Int { log.value.filter { $0 == "connect" }.count }
}

/// Default clock is the REAL `ContinuousClock`, never `ImmediateClock` (it would fire the 30 s handshake timeout
/// at once). Pass a `TestClock` to step time explicitly. `wrap` applies outside `recording`.
@MainActor
func makeRadio(
    _ device: MockRNodeDevice = MockRNodeDevice(),
    id: UUID = UUID(),
    clock: any Clock<Duration> = ContinuousClock(),
    initialState: CBMManagerState = .poweredOn,
    extra: [CBMPeripheralSpec] = [],
    wrap: (BluetoothCentralClient) -> BluetoothCentralClient = { $0 }
) async -> SessionRig {
    let radio = await makeMockRadio(id: id, device: device, initialState: initialState, extra: extra)
    let log = LockIsolated<[String]>([])
    let session = RNodeSession(central: wrap(recording(radio.central, into: log)), clock: clock)
    return SessionRig(radio: radio, session: session, log: log)
}

/// A session that has completed its handshake. `events` was subscribed before connect and has been read up to
/// and including `.configured`; collect it again for what follows.
struct ConnectedRig {
    let session: RNodeSession
    let device: MockRNodeDevice
    let events: AsyncStream<RNodeEvent>
    let rig: SessionRig
    let info: RNodeRadioInfo?
}

@MainActor
func makeConnectedRig(
    _ device: MockRNodeDevice = MockRNodeDevice(),
    config: RNodeRadioConfig = sidebandConfig,
    clock: any Clock<Duration> = ContinuousClock(),
    extra: [CBMPeripheralSpec] = [],
    wrap: (BluetoothCentralClient) -> BluetoothCentralClient = { $0 }
) async -> ConnectedRig {
    let rig = await makeRadio(device, clock: clock, extra: extra, wrap: wrap)
    let events = rig.session.events()
    await rig.session.connect(radio: rig.radio.id, config: config)
    let (seen, _) = await collect(events) { $0.isConfigured }
    return ConnectedRig(session: rig.session, device: device, events: events, rig: rig,
                        info: seen.last?.configuredInfo)
}

// MARK: Clocks and gates

/// Records every requested sleep and returns at once. NEVER use it with a session that can reach a handshake:
/// like `ImmediateClock`, it fires the 30 s handshake timeout at once.
struct SleepRecordingClock: Clock {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    let sleeps = LockIsolated<[Duration]>([])
    var now: Instant { Instant(offset: .zero) }
    var minimumResolution: Duration { .zero }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        try Task.checkCancellation()
        sleeps.withValue { $0.append(deadline.offset) }
        await Task.yield()
    }
}

/// Suspends `wait()` callers until `open()`.
actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}
