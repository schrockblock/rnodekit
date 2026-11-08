@preconcurrency import CoreBluetooth
@preconcurrency import CoreBluetoothMock
import FCBComposable
import Foundation
import RNodeKit
import RNodeMock
import Testing

/// Parent suite for ALL tests touching CoreBluetoothMock's process-global simulation. `.serialized` is
/// inherited by nested suites, so no two CBM-backed tests run concurrently. Nest via `extension CBMBackedTests`.
@Suite(.serialized) struct CBMBackedTests {}

/// One simulated RNode plus the LIVE FCB client (`mocked()`), which drives it through CoreBluetoothMock.
struct MockRadio {
    let id: UUID
    let device: MockRNodeDevice
    let spec: CBMPeripheralSpec
    let central: BluetoothCentralClient
}

/// Resets the CBM simulation and stands up one mock radio (plus `extra` specs).
/// With `initialState: .poweredOn` it waits until the central reports power-on.
@MainActor
func makeMockRadio(
    id: UUID = UUID(),
    device: MockRNodeDevice = MockRNodeDevice(),
    initialState: CBMManagerState = .poweredOn,
    extra: [CBMPeripheralSpec] = []
) async -> MockRadio {
    CBMCentralManagerMock.tearDownSimulation()
    CBMCentralManagerMock.simulateInitialState(initialState)
    let spec = device.makeSpec(identifier: id)
    CBMCentralManagerMock.simulatePeripherals([spec] + extra)
    let central = BluetoothCentralClient.mocked()
    if initialState == .poweredOn { await waitUntilPoweredOn(central) }
    return MockRadio(id: id, device: device, spec: spec, central: central)
}

/// Polls FCB's replaying state stream until the mock manager reports power-on.
func waitUntilPoweredOn(_ central: BluetoothCentralClient) async {
    for _ in 0..<200 {
        var iterator = central.state().makeAsyncIterator()
        if await iterator.next() == .poweredOn { return }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
}

/// Connects and discovers RX/TX by hand (no session), without subscribing.
func rawConnectWithoutSubscribing(_ radio: MockRadio) async throws {
    _ = await radio.central.retrievePeripherals([radio.id])
    _ = try await radio.central.connect(radio.id, ConnectOptions?.none)
    _ = try await radio.central.discoverServices(radio.id, [RNodeGATT.serviceUUID])
    _ = try await radio.central.discoverCharacteristics(
        radio.id, RNodeGATT.serviceUUID, [RNodeGATT.rxUUID, RNodeGATT.txUUID]
    )
}

/// Connects, discovers and subscribes TX by hand so the mock is tested alone. Returns the TX notification
/// stream, subscribed before notify is enabled so nothing is missed.
func rawConnect(_ radio: MockRadio) async throws -> AsyncThrowingStream<Data, any Error> {
    try await rawConnectWithoutSubscribing(radio)
    let notifications = radio.central.notifications(radio.id, RNodeGATT.txUUID)
    try await radio.central.setNotify(true, radio.id, RNodeGATT.txUUID)
    return notifications
}

func rawWrite(_ bytes: Data, _ radio: MockRadio,
              type: CBCharacteristicWriteType = .withResponse) async throws {
    try await radio.central.writeValue(bytes, radio.id, RNodeGATT.rxUUID, type)
}

/// The next `count` notifications as raw bytes, or fewer if `timeout` passes first.
/// A timeout cancels the iteration, which ends the stream: only time out once per stream.
func rawCollect(_ notifications: AsyncThrowingStream<Data, any Error>, count: Int,
                timeout: Duration = .seconds(5)) async -> [Data] {
    await withTaskGroup(of: [Data]?.self) { group in
        group.addTask {
            var chunks: [Data] = []
            do {
                for try await data in notifications {
                    chunks.append(data)
                    if chunks.count >= count { break }
                }
            } catch {}
            return chunks
        }
        group.addTask {
            try? await Task.sleep(for: timeout)
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first ?? []
    }
}

/// Notifications until `count` KISS frames have decoded, or fewer frames if `timeout` passes first.
/// Same single-timeout rule as `rawCollect`.
func rawCollectFrames(_ notifications: AsyncThrowingStream<Data, any Error>, count: Int,
                      timeout: Duration = .seconds(5)) async -> [KISSFrame] {
    await withTaskGroup(of: [KISSFrame]?.self) { group in
        let collected = LockedFrames()
        group.addTask {
            var decoder = KISSDecoder()
            do {
                for try await data in notifications {
                    collected.append(decoder.feed(data))
                    if collected.count >= count { break }
                }
            } catch {}
            return collected.frames
        }
        group.addTask {
            try? await Task.sleep(for: timeout)
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first ?? collected.frames
    }
}

/// Frames decoded so far, readable after a timeout.
private final class LockedFrames: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [KISSFrame] = []

    func append(_ frames: [KISSFrame]) {
        lock.lock()
        defer { lock.unlock() }
        storage.append(contentsOf: frames)
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage.count
    }

    var frames: [KISSFrame] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
