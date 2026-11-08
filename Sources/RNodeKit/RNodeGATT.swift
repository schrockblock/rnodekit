@preconcurrency import CoreBluetooth
import Foundation

/// RNode BLE GATT: the Nordic UART Service (NUS) profile.
/// FW/BLESerial.h:128-130 (UUIDs), FW/BLESerial.cpp:153-160 (RX write, TX notify), FW/Bluetooth.h:139 (name).
public enum RNodeGATT {
    public static let serviceUUID = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    /// RX: host to radio (write).
    public static let rxUUID = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    /// TX: radio to host (notify).
    public static let txUUID = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")
    /// Advertised-name prefix. MeshCore radios share the service UUID but not this prefix.
    public static let namePrefix = "RNode "
}
