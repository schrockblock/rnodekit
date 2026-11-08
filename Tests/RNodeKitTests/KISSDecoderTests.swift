import Foundation
import Testing

@testable import RNodeKit

@Suite struct KISSDecoderTests {
    static let dataPayload: Data = Data([0xDB, 0xC0, 0x01]) + Data((0..<197).map { UInt8(truncatingIfNeeded: $0 &* 7) })

    static let seq: Data =
        KISS.frame(command: 0x23, payload: Data([0x5A]))
        + KISS.frame(command: 0x24, payload: Data([0x18]))
        + KISS.frame(command: 0x00, payload: dataPayload)
        + KISS.frame(command: 0x06, payload: Data([0x01]))

    static let seqFrames: [KISSFrame] = [
        KISSFrame(command: 0x23, payload: Data([0x5A])),
        KISSFrame(command: 0x24, payload: Data([0x18])),
        KISSFrame(command: 0x00, payload: dataPayload),
        KISSFrame(command: 0x06, payload: Data([0x01])),
    ]

    static func data(_ count: Int) -> Data {
        KISS.frame(command: 0x00, payload: Data(repeating: 0x41, count: count))
    }

    @Test func decodesOneFrame() {
        var decoder = KISSDecoder()
        #expect(decoder.feed(hex("C0 06 01 C0")) == [KISSFrame(command: 0x06, payload: hex("01"))])
    }

    @Test func decodesTwoFramesFromOneFeed() {
        var decoder = KISSDecoder()
        let frames = decoder.feed(hex("C0 06 01 C0 C0 23 5A C0"))
        #expect(frames == [
            KISSFrame(command: 0x06, payload: hex("01")),
            KISSFrame(command: 0x23, payload: hex("5A")),
        ])
    }

    @Test(arguments: 1...(KISSDecoderTests.seq.count - 1))
    func everySplitOfAFrameSequenceDecodesTheSame(split: Int) {
        var decoder = KISSDecoder()
        var frames = decoder.feed(Self.seq.prefix(split))
        frames += decoder.feed(Self.seq.dropFirst(split))
        #expect(frames == Self.seqFrames)
    }

    @Test func byteAtATimeDecodesTheSame() {
        var decoder = KISSDecoder()
        var frames: [KISSFrame] = []
        for byte in Self.seq {
            frames += decoder.feed(Data([byte]))
        }
        #expect(frames == Self.seqFrames)
    }

    @Test func escapeSplitAcrossFeedsDecodes() {
        var decoder = KISSDecoder()
        #expect(decoder.feed(hex("C0 00 DB")) == [])
        #expect(decoder.feed(hex("DC 01 C0")) == [KISSFrame(command: 0x00, payload: hex("C0 01"))])
    }

    @Test func unescapesEveryCommandsPayload() {
        for command: UInt8 in [0x00, 0x01, 0x23, 0x46, 0x90] {
            var decoder = KISSDecoder()
            let wire = KISS.frame(command: command, payload: hex("C0 DB 00 01"))
            #expect(decoder.feed(wire) == [KISSFrame(command: command, payload: hex("C0 DB 00 01"))])
        }
    }

    @Test func backToBackFENDsYieldNothing() {
        var decoder = KISSDecoder()
        #expect(decoder.feed(hex("C0 C0 C0 06 01 C0")) == [KISSFrame(command: 0x06, payload: hex("01"))])
    }

    @Test func leadingNoiseBeforeTheFirstFENDIsIgnored() {
        var decoder = KISSDecoder()
        #expect(decoder.feed(hex("11 22 C0 06 01 C0")) == [KISSFrame(command: 0x06, payload: hex("01"))])
    }

    @Test func fescFollowedByAnotherByteKeepsThatByte() {
        var decoder = KISSDecoder()
        #expect(decoder.feed(hex("C0 00 DB 41 C0")) == [KISSFrame(command: 0x00, payload: hex("41"))])
    }

    @Test func aPayloadOf508BytesIsDelivered() {
        var decoder = KISSDecoder()
        let frames = decoder.feed(Self.data(508))
        #expect(frames.count == 1)
        #expect(frames.first?.payload.count == 508)
        #expect(decoder.oversizeDropped == 0)
    }

    @Test func aPayloadOver508BytesIsDroppedWhole() {
        var decoder = KISSDecoder()
        #expect(decoder.feed(Self.data(509)) == [])
        #expect(decoder.oversizeDropped == 1)
    }

    @Test func theFrameAfterAnOversizeOneDecodes() {
        var decoder = KISSDecoder()
        let frames = decoder.feed(Self.data(509) + hex("C0 06 01 C0"))
        #expect(frames == [KISSFrame(command: 0x06, payload: hex("01"))])
        #expect(decoder.oversizeDropped == 1)
    }

    @Test func partialFrameIsReported() {
        var decoder = KISSDecoder()
        _ = decoder.feed(hex("C0 00 01"))
        #expect(decoder.hasPartialFrame)
    }

    @Test func discardingAPartialFrameDropsItsBytes() {
        var decoder = KISSDecoder()
        _ = decoder.feed(hex("C0 00 01"))
        decoder.discardPartialFrame()
        #expect(!decoder.hasPartialFrame)
        #expect(decoder.feed(hex("02 C0")) == [])
        #expect(decoder.feed(hex("C0 06 01 C0")) == [KISSFrame(command: 0x06, payload: hex("01"))])
    }

    @Test func completedFramesLeaveNoPartial() {
        var decoder = KISSDecoder()
        _ = decoder.feed(Self.seq)
        #expect(!decoder.hasPartialFrame)
    }

    /// RNS's detect query shares FENDs between frames (PY:491-492); RNS and firmware both parse all four.
    @Test func sharedFENDsDecodeEveryFrameOfTheDetectQuery() {
        var decoder = KISSDecoder()
        #expect(decoder.feed(hex("C0 08 73 C0 50 00 C0 48 00 C0 49 00 C0")) == [
            KISSFrame(command: 0x08, payload: hex("73")),
            KISSFrame(command: 0x50, payload: hex("00")),
            KISSFrame(command: 0x48, payload: hex("00")),
            KISSFrame(command: 0x49, payload: hex("00")),
        ])
    }

    /// Only a DATA frame's closing FEND leaves the frame (PY:761-765): bytes up to the next FEND are noise.
    @Test func noiseAfterADataFramesClosingFENDIsIgnored() {
        var decoder = KISSDecoder()
        #expect(decoder.feed(hex("C0 00 41 C0 06 01 C0 23 5A C0")) == [
            KISSFrame(command: 0x00, payload: hex("41")),
            KISSFrame(command: 0x23, payload: hex("5A")),
        ])
    }

    @Test func the508LimitIsCountedAfterUnescaping() {
        var decoder = KISSDecoder()
        let fits = decoder.feed(KISS.frame(command: 0x00, payload: Data(repeating: 0xC0, count: 508)))
        #expect(fits.map(\.payload) == [Data(repeating: 0xC0, count: 508)])
        #expect(decoder.feed(KISS.frame(command: 0x00, payload: Data(repeating: 0xC0, count: 509))) == [])
        #expect(decoder.oversizeDropped == 1)
    }

    @Test func hasPartialFrameIsFalseAfterABareFENDAndTrueMidOversize() {
        var decoder = KISSDecoder()
        _ = decoder.feed(hex("C0"))
        #expect(!decoder.hasPartialFrame)
        _ = decoder.feed(hex("00") + Data(repeating: 0x41, count: 509))
        #expect(decoder.hasPartialFrame)
    }

    @Test func emptyDataFrameIsReturned() {
        var decoder = KISSDecoder()
        #expect(decoder.feed(hex("C0 00 C0")) == [KISSFrame(command: 0x00, payload: Data())])
    }
}
