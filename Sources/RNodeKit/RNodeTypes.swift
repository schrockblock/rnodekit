import Foundation

public struct RNodeRadioConfig: Equatable, Sendable {
    public var frequencyHz: UInt32
    public var bandwidthHz: UInt32
    public var txPowerDBm: UInt8
    public var spreadingFactor: UInt8
    public var codingRate: UInt8

    public init(frequencyHz: UInt32, bandwidthHz: UInt32, txPowerDBm: UInt8, spreadingFactor: UInt8, codingRate: UInt8) {
        self.frequencyHz = frequencyHz
        self.bandwidthHz = bandwidthHz
        self.txPowerDBm = txPowerDBm
        self.spreadingFactor = spreadingFactor
        self.codingRate = codingRate
    }
}

public struct RNodeRadioInfo: Equatable, Sendable {
    /// The peripheral's name, unauthenticated.
    public var name: String?
    public var firmwareMajor: UInt8
    public var firmwareMinor: UInt8
    /// 0x80 ESP32, 0x70 nRF52.
    public var platform: UInt8
    public var mcu: UInt8?
    /// The echoes.
    public var reported: RNodeRadioConfig

    public init(
        name: String?, firmwareMajor: UInt8, firmwareMinor: UInt8, platform: UInt8, mcu: UInt8?,
        reported: RNodeRadioConfig
    ) {
        self.name = name
        self.firmwareMajor = firmwareMajor
        self.firmwareMinor = firmwareMinor
        self.platform = platform
        self.mcu = mcu
        self.reported = reported
    }
}

public struct RNodeChannelStats: Equatable, Sendable {
    /// Percent.
    public var airtimeShort: Double
    public var airtimeLong: Double
    /// Percent.
    public var channelLoadShort: Double
    public var channelLoadLong: Double
    /// dBm.
    public var currentRSSI: Int
    public var noiseFloor: Int
    /// nil when the radio reports 0xFF.
    public var interferenceRSSI: Int?

    public init(
        airtimeShort: Double, airtimeLong: Double, channelLoadShort: Double, channelLoadLong: Double,
        currentRSSI: Int, noiseFloor: Int, interferenceRSSI: Int?
    ) {
        self.airtimeShort = airtimeShort
        self.airtimeLong = airtimeLong
        self.channelLoadShort = channelLoadShort
        self.channelLoadLong = channelLoadLong
        self.currentRSSI = currentRSSI
        self.noiseFloor = noiseFloor
        self.interferenceRSSI = interferenceRSSI
    }
}

public struct RNodeParameterMismatch: Equatable, Sendable {
    public enum Field: String, Sendable {
        case frequency, bandwidth, txPower, spreadingFactor, codingRate, radioState
    }

    public var field: Field
    public var requested: UInt32
    /// nil: the radio never echoed it.
    public var reported: UInt32?

    public init(field: Field, requested: UInt32, reported: UInt32?) {
        self.field = field
        self.requested = requested
        self.reported = reported
    }
}

public enum RNodeConnectionState: Equatable, Sendable {
    case disconnected(reason: String?)
    case connecting
    case configuring
    case connected
    case reconnecting(attempt: Int)
}

public enum RNodeAdapterUnavailable: Equatable, Sendable {
    case poweredOff
    case unauthorized
    case unsupported
    case other(String?)

    /// unauthorized and unsupported can't recover by waiting.
    public var isTerminal: Bool {
        switch self {
        case .unauthorized, .unsupported: true
        case .poweredOff, .other: false
        }
    }
}

public enum RNodeSessionError: Error, Equatable, Sendable {
    case notConnected
    case packetTooLarge
    case emptyPacket
}

public enum RNodeEvent: Equatable, Sendable {
    case connection(RNodeConnectionState)
    /// Once per completed handshake, so again after every reconnect.
    case configured(RNodeRadioInfo)
    /// A received packet with the RSSI/SNR frames that preceded it, if any.
    case packet(Data, rssi: Int?, snr: Double?)
    case channelStats(RNodeChannelStats)
    case radioError(code: UInt8)
    /// Emitted just before `.disconnected(reason: configurationRejectedReason)`.
    case configurationRejected([RNodeParameterMismatch])
    case adapterUnavailable(RNodeAdapterUnavailable)
}

public struct DiscoveredRNode: Equatable, Sendable, Identifiable {
    public var id: UUID
    public var name: String?
    public var rssi: Int

    public init(id: UUID, name: String?, rssi: Int) {
        self.id = id
        self.name = name
        self.rssi = rssi
    }
}
