import AppKit
import XCTest
@testable import TagCore

/// Replays scripted replies: each write pops the next canned reply into the read buffer.
final class FakeChannel: ByteChannel {
    var replies: [String]
    var written: [String] = []
    private var pending = Data()

    init(_ replies: [String]) { self.replies = replies }

    func write(_ data: Data) throws {
        written.append(String(decoding: data, as: UTF8.self))
        if !replies.isEmpty { pending.append(Data(replies.removeFirst().utf8)) }
    }

    func read(timeout: TimeInterval) throws -> Data {
        defer { pending.removeAll() }
        return pending
    }

    func close() {}
}

final class TagLinkTests: XCTestCase {
    func testValueQueryWithoutOK() throws {
        let link = TagLink(FakeChannel(["+DN:busytag-EDA940\r\n"]))
        XCTAssertEqual(try link.name(), "busytag-EDA940")
    }

    func testSkipsEventsAndReturnsValues() throws {
        let link = TagLink(FakeChannel(["+evn:PP,0\r\n+SC:127,990000\r\nOK\r\n"]))
        XCTAssertEqual(try link.command("AT+SC?"), ["+SC:127,990000"])
    }

    func testErrorThrows() {
        let link = TagLink(FakeChannel(["ERROR:3\r\n"]))
        XCTAssertThrowsError(try link.show("nope.png")) { e in
            XCTAssertEqual(e as? TagError, .device("AT+SP=nope.png → ERROR:3"))
        }
    }

    func testFileList() throws {
        let link = TagLink(FakeChannel(["+FL:readme.txt,file,120\r\n+FL:def.png,file,16224\r\nOK\r\n"]))
        XCTAssertEqual(try link.files(), [.init(name: "readme.txt", size: 120), .init(name: "def.png", size: 16224)])
    }

    func testUploadSendsPromptedBytesAndSplitsPacketBoundary() throws {
        let ch = FakeChannel([">\r\n", "", "\r\nOK\r\n"])
        let link = TagLink(ch)
        let data = Data(repeating: 7, count: 128)   // exactly two USB packets
        try link.upload("a.png", data)
        XCTAssertEqual(ch.written[0], "AT+UF=a.png,128\r\n")
        XCTAssertEqual(ch.written[1].utf8.count, 127)
        XCTAssertEqual(ch.written[2].utf8.count, 1)
    }

    func testDownloadReadsExactBytes() throws {
        let payload = "\u{89}PNG-bytes-with\r\nOK-inside"
        let link = TagLink(FakeChannel(["+GF:a.png,\(payload.utf8.count)\r\n\r\n\(payload)\r\nOK\r\n"]))
        XCTAssertEqual(try link.download("a.png"), Data(payload.utf8))
    }

    func testNoReplyThrows() {
        let link = TagLink(FakeChannel([]))
        XCTAssertThrowsError(try link.command("AT", timeout: 0.2))
    }
}

final class HexTests: XCTestCase {
    func testNormalize() {
        XCTAssertEqual(Hex.normalize("#ff8800"), "FF8800")
        XCTAssertEqual(Hex.normalize("f80"), "FF8800")
        XCTAssertNil(Hex.normalize("red"))
        XCTAssertEqual(Hex.contrasting("FFFFFF"), "111111")
        XCTAssertEqual(Hex.contrasting("7C3AED"), "FFFFFF")
    }
}

final class LayersTests: XCTestCase {
    let free = Look(leds: "00FF00", screen: .file("free.png"))
    let busy = Look(leds: "FF0000", screen: .file("busy.png"))
    let call = Layers.Auto(key: "call", look: Look(leds: "FF0000", screen: .file("call.png")))

    func testPriority() {
        var l = Layers(base: free)
        XCTAssertEqual(l.resolved, free)
        l.timer = busy
        XCTAssertEqual(l.winner, .timer)
        l.setAuto(call)
        XCTAssertEqual(l.winner, .auto)
        l.alert = busy
        XCTAssertEqual(l.winner, .alert)
    }

    func testYourChoiceBeatsAutoUntilItEnds() {
        var l = Layers(base: free)
        l.setAuto(call)
        l.userChose(base: busy)
        XCTAssertEqual(l.resolved, busy, "your choice wins during this call")
        l.setAuto(call)
        XCTAssertEqual(l.resolved, busy, "still the same call")
        l.setAuto(nil)
        XCTAssertNil(l.pinnedKey)
        l.setAuto(call)
        XCTAssertEqual(l.winner, .auto, "a new call takes over again")
    }
}

final class RendererTests: XCTestCase {
    func testCardIs240x280PNG() throws {
        let png = Renderer.png(for: Card(symbol: "🍕", title: "Pizza's here, come and get it", subtitle: "kitchen", background: "DC2626"))
        let rep = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertEqual(rep.pixelsWide, 240)
        XCTAssertEqual(rep.pixelsHigh, 280)
    }

    func testPictureIsCroppedToScreen() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tagbar-test.png")
        let wide = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 800, pixelsHigh: 300, bitsPerSample: 8,
                                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                    bytesPerRow: 0, bitsPerPixel: 0)!
        try wide.representation(using: .png, properties: [:])!.write(to: url)
        let p = try Renderer.prepare(imageAt: url)
        XCTAssertEqual(p.ext, "png")
        let rep = try XCTUnwrap(NSBitmapImageRep(data: p.data))
        XCTAssertEqual([rep.pixelsWide, rep.pixelsHigh], [240, 280])
    }
}

final class NamingTests: XCTestCase {
    func testDeviceNames() {
        XCTAssertEqual(TagDevice.deviceName("My Cat (1).JPG", ext: "png"), "My Cat (1).png")
        XCTAssertEqual(TagDevice.deviceName("party parrot.gif", ext: "gif"), "party parrot.gif")
        XCTAssertEqual(TagDevice.deviceName("v1.2 final", ext: "png"), "v1.2 final.png")
        XCTAssertEqual(TagDevice.deviceName("a,b/c", ext: "png"), "a b c.png")
        XCTAssertEqual(TagDevice.deviceName("Office wall, v2", ext: "png"), "Office wall v2.png")
        XCTAssertEqual(TagDevice.deviceName("  ", ext: "png"), "picture.png")
        XCTAssertEqual(TagDevice.deviceName(String(repeating: "x", count: 100), ext: "png").count, 64)
        XCTAssertTrue(TagLink.isValidName("émoji😀 name.png"))
        XCTAssertFalse(TagLink.isValidName("comma,name.png"))
        XCTAssertTrue(TagDevice.isOurs("tb0a1b2c.png"))
        XCTAssertFalse(TagDevice.isOurs("def.png"))
        XCTAssertEqual(TagDevice.hash6("x"), TagDevice.hash6("x"))
    }
}
