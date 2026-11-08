@preconcurrency import CoreBluetooth
import Foundation
import Testing

@testable import RNodeKit

@Suite struct PublicTypesTests {
    @Test func onlyUnauthorizedAndUnsupportedAreTerminal() {
        #expect(RNodeAdapterUnavailable.unauthorized.isTerminal)
        #expect(RNodeAdapterUnavailable.unsupported.isTerminal)
        #expect(!RNodeAdapterUnavailable.poweredOff.isTerminal)
        #expect(!RNodeAdapterUnavailable.other(nil).isTerminal)
    }

    @Test func gattUUIDsMatchTheFirmware() {
        #expect(RNodeGATT.serviceUUID == CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"))
        #expect(RNodeGATT.rxUUID == CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E"))
        #expect(RNodeGATT.txUUID == CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E"))
        #expect(RNodeGATT.namePrefix == "RNode ")
    }

    @Test func everyValueTypeInitStoresEveryField() {
        let config = RNodeRadioConfig(
            frequencyHz: 868_100_000, bandwidthHz: 125_000, txPowerDBm: 17, spreadingFactor: 8, codingRate: 6)
        #expect(config.frequencyHz == 868_100_000)
        #expect(config.bandwidthHz == 125_000)
        #expect(config.txPowerDBm == 17)
        #expect(config.spreadingFactor == 8)
        #expect(config.codingRate == 6)

        let info = RNodeRadioInfo(
            name: "RNode 1A2B", firmwareMajor: 1, firmwareMinor: 86, platform: 0x80, mcu: 0x81, reported: config)
        #expect(info.name == "RNode 1A2B")
        #expect(info.firmwareMajor == 1)
        #expect(info.firmwareMinor == 86)
        #expect(info.platform == 0x80)
        #expect(info.mcu == 0x81)
        #expect(info.reported == config)

        let stats = RNodeChannelStats(
            airtimeShort: 1.5, airtimeLong: 2.5, channelLoadShort: 3.5, channelLoadLong: 4.5,
            currentRSSI: -90, noiseFloor: -110, interferenceRSSI: -100)
        #expect(stats.airtimeShort == 1.5)
        #expect(stats.airtimeLong == 2.5)
        #expect(stats.channelLoadShort == 3.5)
        #expect(stats.channelLoadLong == 4.5)
        #expect(stats.currentRSSI == -90)
        #expect(stats.noiseFloor == -110)
        #expect(stats.interferenceRSSI == -100)

        let mismatch = RNodeParameterMismatch(field: .txPower, requested: 30, reported: 22)
        #expect(mismatch.field == .txPower)
        #expect(mismatch.requested == 30)
        #expect(mismatch.reported == 22)

        let id = UUID()
        let found = DiscoveredRNode(id: id, name: "RNode 1A2B", rssi: -60)
        #expect(found.id == id)
        #expect(found.name == "RNode 1A2B")
        #expect(found.rssi == -60)
    }

    @Test func reasonConstantsAreTheSpecStrings() {
        #expect(RNodeSession.firmwareTooOldReason == "firmware too old")
        #expect(RNodeSession.pairingRequiredReason == "pairing required")
        #expect(RNodeSession.pairingRemovedReason == "pairing removed")
        #expect(RNodeSession.configurationRejectedReason == "configuration rejected")
    }
}
