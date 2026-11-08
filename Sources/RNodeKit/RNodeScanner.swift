@preconcurrency import CoreBluetooth
import FCBComposable
import Foundation

public enum RNodeScanner {
    /// The only scanning entry point. Waits for `.poweredOn` (CoreBluetooth silently drops an earlier scan),
    /// filters on the Nordic UART service UUID, then on the `"RNode "` name prefix. MeshCore radios advertise
    /// the same service UUID, so the name is what tells them apart. The name is the advertised local name,
    /// else the peripheral name. Ends ITS OWN FCB scan when the consumer stops iterating (stream termination is
    /// FCB's only stop; it never calls `stopScan`).
    ///
    /// FCB runs one radio scan per central. When FCB ends this scan, the scanner asks whether Bluetooth left
    /// `.poweredOn` at any point during it. If it did, even for an off→on bounce already over by now, it waits
    /// for power and scans again. If it never did, a newer scan by another owner superseded this one, so the
    /// stream finishes for good.
    public static func scan(central: BluetoothCentralClient) -> AsyncStream<DiscoveredRNode> {
        AsyncStream { continuation in
            let task = Task {
                while true {
                    // One state stream per scan, subscribed BEFORE the scan. Its replayed `.poweredOn` is consumed
                    // here, which also proves FCB has registered it, so every later state change is buffered in it.
                    let states = central.state()
                    guard await waitForPoweredOn(states) else { break }
                    for await found in central.scan([RNodeGATT.serviceUUID], ScanOptions?.none) {
                        let name = found.advertisementData.localName ?? found.peripheral.name
                        guard (name ?? "").hasPrefix(RNodeGATT.namePrefix) else { continue }
                        continuation.yield(DiscoveredRNode(
                            id: found.peripheral.id,
                            name: name,
                            rssi: found.rssi
                        ))
                    }
                    if Task.isCancelled { break }
                    // FCB yields a state change to every state stream BEFORE it ends the scan for it
                    // (FCB `BluetoothCentralClient+Live.swift:577-583, 616`), so a power-off that ended this scan
                    // is already buffered in `states`, even if power is back on by now.
                    let changes = await buffered(states)
                    if changes.contains(where: { $0 != .poweredOn }) { continue }
                    // A scan FCB refused because the adapter was already down (its state change not yet delivered).
                    if await currentState(central) != .poweredOn { continue }
                    // Superseded while Bluetooth stayed on: another owner has the radio now.
                    break
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// `true` once `states` reports `.poweredOn`; `false` if cancelled first or the stream ended. Leaves `states`
    /// open (the stream outlives this iterator), so later changes stay buffered in it.
    private static func waitForPoweredOn(_ states: AsyncStream<CBManagerState>) async -> Bool {
        for await state in states {
            if Task.isCancelled { return false }
            if state == .poweredOn { return true }
        }
        return false
    }

    /// Everything `states` has buffered, without waiting for more: a cancelled iteration still hands over the
    /// buffered elements, then ends. Ends `states`.
    private static func buffered(_ states: AsyncStream<CBManagerState>) async -> [CBManagerState] {
        let drain = Task {
            var seen: [CBManagerState] = []
            for await state in states { seen.append(state) }
            return seen
        }
        drain.cancel()
        return await drain.value
    }

    /// The adapter's current state (FCB's state stream replays it first).
    private static func currentState(_ central: BluetoothCentralClient) async -> CBManagerState? {
        for await state in central.state() { return state }
        return nil
    }
}
