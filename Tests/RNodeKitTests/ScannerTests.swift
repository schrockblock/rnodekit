import ComposableArchitecture
@preconcurrency import CoreBluetooth
@preconcurrency import CoreBluetoothMock
import FCBComposable
import Foundation
import RNodeMock
import Testing

@testable import RNodeKit

private func firstRNode(
    _ stream: AsyncStream<DiscoveredRNode>, timeout: Duration = .seconds(5)
) async -> DiscoveredRNode? {
    await withTaskGroup(of: DiscoveredRNode?.self) { group in
        group.addTask {
            var iterator = stream.makeAsyncIterator()
            return await iterator.next()
        }
        group.addTask {
            try? await Task.sleep(for: timeout)
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
}

/// A non-connectable advertiser on the Nordic UART service with an arbitrary advertised name, standing in for a
/// MeshCore radio (or a malformed RNode name). Built inline: no MeshCoreKit dependency.
private func nusAdvertiser(name: String?, id: UUID = UUID()) -> CBMPeripheralSpec {
    var data: [String: Any] = [
        CBMAdvertisementDataServiceUUIDsKey: [CBMUUID(string: RNodeGATT.serviceUUID.uuidString)],
        CBMAdvertisementDataIsConnectable: true as NSNumber,
    ]
    if let name { data[CBMAdvertisementDataLocalNameKey] = name }
    return CBMPeripheralSpec
        .simulatePeripheral(identifier: id, proximity: .near)
        .advertising(advertisementData: data, withInterval: 0.05)
        .build()
}

/// A powered-on closure central whose scan emits exactly `results`, then stays open.
private func scanningCentral(_ results: [DiscoveredPeripheral]) -> BluetoothCentralClient {
    var central = BluetoothCentralClient.testValue
    central.state = { AsyncStream { $0.yield(.poweredOn) } }
    central.scan = { _, _ in
        AsyncStream { continuation in
            for result in results { continuation.yield(result) }
        }
    }
    return central
}

private func discovered(name: String?, advertised: String?, rssi: Int = -50) -> DiscoveredPeripheral {
    DiscoveredPeripheral(
        peripheral: Peripheral(id: UUID(), name: name, state: .disconnected),
        advertisementData: AdvertisementData(localName: advertised),
        rssi: rssi
    )
}

/// Closure centrals: no CoreBluetoothMock, so no serialization needed.
struct ScannerClosureTests {
    @Test func scanUsesTheNUSServiceUUID() async {
        let captured = LockIsolated<[String]?>(nil)
        let called = LockIsolated(false)
        var central = BluetoothCentralClient.testValue
        central.state = { AsyncStream { $0.yield(.poweredOn) } }
        central.scan = { services, _ in
            captured.setValue(services?.map(\.uuidString))
            called.setValue(true)
            return AsyncStream { _ in }
        }
        let consumer = Task { for await _ in RNodeScanner.scan(central: central) {} }
        let scanned = await waitUntil { called.value }
        consumer.cancel()
        #expect(scanned)
        #expect(captured.value == [RNodeGATT.serviceUUID.uuidString])
    }

    @Test func cancellingTheConsumerEndsTheFCBScan() async {
        let started = LockIsolated(false)
        let terminated = LockIsolated(false)
        var central = BluetoothCentralClient.testValue
        central.state = { AsyncStream { $0.yield(.poweredOn) } }
        central.scan = { _, _ in
            started.setValue(true)
            return AsyncStream { continuation in
                continuation.onTermination = { _ in terminated.setValue(true) }
            }
        }
        let consumer = Task { for await _ in RNodeScanner.scan(central: central) {} }
        let didStart = await waitUntil { started.value }
        #expect(didStart)
        consumer.cancel()
        let ended = await waitUntil(timeout: .seconds(2)) { terminated.value }
        #expect(ended)
    }

    @Test func nameFallsBackToThePeripheralName() async {
        let radio = discovered(name: "RNode Periph", advertised: nil, rssi: -33)
        let found = await firstRNode(RNodeScanner.scan(central: scanningCentral([radio])))
        #expect(found == DiscoveredRNode(id: radio.peripheral.id, name: "RNode Periph", rssi: -33))
    }

    /// Final review M3: an off→on bounce that is over before the scanner looks must rescan, not read as a
    /// superseding scan. Deterministic: both state changes are yielded before the scan ends, in FCB's order
    /// (state first, then the scan retired).
    @Test func quickPowerBounceRescans() async {
        let adapter = FakeAdapter()
        let finished = LockIsolated(false)
        let consumer = Task {
            for await _ in RNodeScanner.scan(central: adapter.central) {}
            finished.setValue(true)
        }
        #expect(await waitUntil { adapter.scans.value.count == 1 })
        adapter.set(.poweredOff)
        adapter.set(.poweredOn)
        adapter.scans.value[0].finish()
        let rescanned = await waitUntil { adapter.scans.value.count == 2 }
        #expect(rescanned)
        #expect(!finished.value)
        consumer.cancel()
    }

    /// The other side: the scan ends with no state change (another owner's scan took the radio): finish.
    @Test func scanEndingWhileOnFinishes() async {
        let adapter = FakeAdapter()
        let finished = LockIsolated(false)
        let consumer = Task {
            for await _ in RNodeScanner.scan(central: adapter.central) {}
            finished.setValue(true)
        }
        #expect(await waitUntil { adapter.scans.value.count == 1 })
        adapter.scans.value[0].finish()
        #expect(await waitUntil { finished.value })
        #expect(adapter.scans.value.count == 1)
        consumer.cancel()
    }
}

/// A closure central with a settable adapter state. Like FCB, each state stream replays the current state and
/// then receives every change; each scan's continuation is kept so the test can end it.
private final class FakeAdapter: Sendable {
    let state = LockIsolated<CBManagerState>(.poweredOn)
    let subscribers = LockIsolated<[AsyncStream<CBManagerState>.Continuation]>([])
    let scans = LockIsolated<[AsyncStream<DiscoveredPeripheral>.Continuation]>([])

    func set(_ new: CBManagerState) {
        state.setValue(new)
        for subscriber in subscribers.value { subscriber.yield(new) }
    }

    var central: BluetoothCentralClient {
        var central = BluetoothCentralClient.testValue
        central.state = {
            AsyncStream { continuation in
                self.subscribers.withValue { $0.append(continuation) }
                continuation.yield(self.state.value)
            }
        }
        central.scan = { _, _ in
            AsyncStream { continuation in self.scans.withValue { $0.append(continuation) } }
        }
        return central
    }
}

extension CBMBackedTests {
    @Suite @MainActor
    struct ScannerTests {
        @Test func scanFindsAnRNode() async {
            let radio = await makeMockRadio()
            let found = await firstRNode(RNodeScanner.scan(central: radio.central))
            #expect(found?.id == radio.id)
            #expect(found?.name == "RNode 1A2B")
            if let rssi = found?.rssi {
                #expect((-100 ... -10).contains(rssi))
            } else {
                Issue.record("no radio found")
            }
        }

        @Test func scanDropsAMeshCoreRadioOnTheSameService() async {
            let meshcore = nusAdvertiser(name: "MeshCore-ABCD")
            let radio = await makeMockRadio(extra: [meshcore])
            // Both advertise every 50 ms. Collect until the RNode shows up; the MeshCore radio must never appear.
            let seen = LockIsolated<[DiscoveredRNode]>([])
            let stream = RNodeScanner.scan(central: radio.central)
            let consumer = Task {
                for await found in stream { seen.withValue { $0.append(found) } }
            }
            let gotRNode = await waitUntil { !seen.value.isEmpty }
            // Let several more advertisement rounds pass for both radios.
            let moreRounds = await waitUntil(timeout: .seconds(1)) { seen.value.count >= 4 }
            consumer.cancel()
            #expect(gotRNode)
            _ = moreRounds
            #expect(!seen.value.isEmpty)
            #expect(seen.value.allSatisfy { $0.id == radio.id && $0.name == "RNode 1A2B" })
            #expect(!seen.value.contains { $0.id == meshcore.identifier })
        }

        @Test func scanDropsAnUnnamedRadio() async {
            let unnamed = nusAdvertiser(name: nil)
            let radio = await makeMockRadio(extra: [unnamed])
            let seen = LockIsolated<[DiscoveredRNode]>([])
            let stream = RNodeScanner.scan(central: radio.central)
            let consumer = Task {
                for await found in stream { seen.withValue { $0.append(found) } }
            }
            let gotRNode = await waitUntil { !seen.value.isEmpty }
            _ = await waitUntil(timeout: .seconds(1)) { seen.value.count >= 4 }
            consumer.cancel()
            #expect(gotRNode)
            #expect(!seen.value.contains { $0.id == unnamed.identifier })
            #expect(seen.value.allSatisfy { $0.id == radio.id })
        }

        @Test func scanDropsANameWithoutTheTrailingSpace() async {
            let near = nusAdvertiser(name: "RNodeX")
            let radio = await makeMockRadio(extra: [near])
            let seen = LockIsolated<[DiscoveredRNode]>([])
            let stream = RNodeScanner.scan(central: radio.central)
            let consumer = Task {
                for await found in stream { seen.withValue { $0.append(found) } }
            }
            let gotRNode = await waitUntil { !seen.value.isEmpty }
            _ = await waitUntil(timeout: .seconds(1)) { seen.value.count >= 4 }
            consumer.cancel()
            #expect(gotRNode)
            #expect(!seen.value.contains { $0.id == near.identifier })
            #expect(seen.value.allSatisfy { $0.id == radio.id })
        }

        /// A scan issued while powered off must wait (CoreBluetooth silently drops it), and must not spin.
        @Test func scanWaitsForPoweredOn() async {
            let radio = await makeMockRadio(initialState: .poweredOff)
            let log = LockIsolated<[String]>([])
            let stream = RNodeScanner.scan(central: recording(radio.central, into: log))
            let consumer = Task { await firstRNode(stream, timeout: .seconds(5)) }
            // Negative check: nothing may scan while the adapter is off.
            try? await Task.sleep(for: .milliseconds(200))
            #expect(log.value.filter { $0 == "scan" }.isEmpty)
            CBMCentralManagerMock.simulatePowerOn()
            let found = await consumer.value
            #expect(found?.id == radio.id)
            #expect(log.value.filter { $0 == "scan" }.count == 1)
        }

        @Test func scanFinishesWhenSupersededWhileOn() async {
            let radio = await makeMockRadio()
            let gotFirst = LockIsolated(false)
            let finished = LockIsolated(false)
            let first = RNodeScanner.scan(central: radio.central)
            let firstConsumer = Task {
                for await _ in first { gotFirst.setValue(true) }
                finished.setValue(true)
            }
            let scanning = await waitUntil { gotFirst.value }
            #expect(scanning)
            // A second scan on the same central supersedes the first while Bluetooth stays on.
            let second = RNodeScanner.scan(central: radio.central)
            let secondConsumer = Task { for await _ in second {} }
            let ended = await waitUntil(timeout: .seconds(5)) { finished.value }
            #expect(ended)
            secondConsumer.cancel()
            firstConsumer.cancel()
        }
    }
}
