import Foundation

/// The AT command protocol of the Busy Tag (firmware 1.x, 2.x and 3.x share this subset).
///
/// Every command ends with CR LF. Replies are `+XX:value` lines and then `OK`, or `ERROR:<code>`.
/// Some single-value queries (AT+GDN) send no OK, so a reply is also complete when the line goes
/// quiet after a value. `+evn:` and `+log:` lines can arrive at any time and are skipped.
public final class TagLink {
    public let channel: ByteChannel
    private var buf = Data()
    /// Firmware 1.x: a 64-byte USB buffer, slow flash writes. Uploads go in small paced pieces.
    public var legacy = false

    public init(_ channel: ByteChannel) { self.channel = channel }

    // MARK: low level

    private func nextLine(until deadline: Date) throws -> String? {
        while true {
            if let nl = buf.firstIndex(of: 0x0A) {
                let line = String(decoding: buf[buf.startIndex..<nl], as: UTF8.self)
                buf = Data(buf[(nl + 1)...])
                return line.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let left = deadline.timeIntervalSinceNow
            if left <= 0 { return nil }
            buf.append(try channel.read(timeout: min(left, 0.1)))
        }
    }

    /// Throw away anything already waiting (late events, stray OKs).
    func drain() throws {
        while true {
            let d = try channel.read(timeout: 0)
            if d.isEmpty { break }
        }
        buf.removeAll()
    }

    func readReply(_ cmd: String, timeout: TimeInterval) throws -> [String] {
        let deadline = Date().addingTimeInterval(timeout)
        var lines: [String] = []
        while true {
            let until = lines.isEmpty ? deadline : min(deadline, Date().addingTimeInterval(0.3))
            guard let line = try nextLine(until: until) else {
                if !lines.isEmpty { return lines }
                throw TagError.noReply(cmd)
            }
            if line.isEmpty || line.hasPrefix("+evn:") || line.hasPrefix("+log:") || line == cmd || line == ">" { continue }
            if line == "OK" { return lines }
            if line.hasPrefix("ERROR") { throw TagError.device("\(cmd) → \(line)") }
            lines.append(line)
        }
    }

    private func waitPrompt(_ cmd: String, timeout: TimeInterval = 5) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let gt = buf.firstIndex(of: UInt8(ascii: ">")) {
                var rest = Data(buf[(gt + 1)...])
                while let f = rest.first, f == 0x0D || f == 0x0A { rest.removeFirst() }
                buf = rest
                return
            }
            if let s = String(data: buf, encoding: .utf8), s.contains("ERROR") {
                throw TagError.device("\(cmd) → \(s.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
            buf.append(try channel.read(timeout: 0.1))
        }
        throw TagError.noReply(cmd)
    }

    // MARK: commands

    @discardableResult
    public func command(_ cmd: String, timeout: TimeInterval = 2) throws -> [String] {
        try drain()
        try channel.write(Data((cmd + "\r\n").utf8))
        return try readReply(cmd, timeout: timeout)
    }

    /// The value of a `+XX:value` reply.
    public func query(_ cmd: String) throws -> String {
        for line in try command(cmd) where line.hasPrefix("+") {
            if let c = line.firstIndex(of: ":") { return String(line[line.index(after: c)...]) }
        }
        throw TagError.noReply(cmd)
    }

    public func name() throws -> String { try query("AT+GDN") }
    public func firmware() throws -> String { try query("AT+GFV") }
    public func currentImage() throws -> String { try query("AT+SP?") }

    public func setColor(_ hex: String, leds: Int = 127) throws {
        try command("AT+SC=\(leds),\(Hex.normalize(hex) ?? "000000")")
    }

    public func setBrightness(_ percent: Int) throws {
        try command("AT+DB=\(max(1, min(100, percent)))")
    }

    public func show(_ file: String) throws { try command("AT+SP=\(file)", timeout: 3) }
    public func delete(_ file: String) throws { try command("AT+DF=\(file)", timeout: 3) }

    public struct DeviceFile: Equatable, Hashable { public let name: String; public let size: Int }

    public func files() throws -> [DeviceFile] {
        try command("AT+GFL", timeout: 4).compactMap { line in
            guard line.hasPrefix("+FL:") else { return nil }
            let parts = line.dropFirst(4).split(separator: ",", omittingEmptySubsequences: false)
            guard parts.count >= 3, let size = Int(parts[parts.count - 1]) else { return nil }
            return DeviceFile(name: parts[0..<(parts.count - 2)].joined(separator: ","), size: size)
        }
    }

    public func freeSpace() throws -> Int { Int(try query("AT+GFSS")) ?? 0 }

    /// Read a file back from the tag. Reply: `+GF:<name>,<size>`, CR LF, the raw bytes, then OK.
    public func download(_ name: String) throws -> Data {
        let cmd = "AT+GF=\(name)"
        try drain()
        try channel.write(Data((cmd + "\r\n").utf8))
        let deadline = Date().addingTimeInterval(5)
        var size = -1
        while size < 0 {
            guard let line = try nextLine(until: deadline) else { throw TagError.noReply(cmd) }
            if line.hasPrefix("ERROR") { throw TagError.device("\(cmd) → \(line)") }
            if line.hasPrefix("+GF:"), let comma = line.lastIndex(of: ",") {
                size = Int(line[line.index(after: comma)...]) ?? -1
                if size < 0 { throw TagError.device("\(cmd) → \(line)") }
            }
        }
        // One CR LF separates the header from the bytes.
        let gapDeadline = Date().addingTimeInterval(2)
        while buf.count < 2 && Date() < gapDeadline { buf.append(try channel.read(timeout: 0.1)) }
        if buf.starts(with: [0x0D, 0x0A]) { buf = Data(buf.dropFirst(2)) }
        let end = Date().addingTimeInterval(5 + Double(size) / 50_000)
        while buf.count < size {
            if Date() > end { throw TagError.noReply(cmd) }
            buf.append(try channel.read(timeout: 0.1))
        }
        let data = Data(buf.prefix(size))
        buf = Data(buf.dropFirst(size))
        _ = try? readReply(cmd, timeout: 1)
        return data
    }

    /// Names the tag accepts: anything printable except commas (they separate AT arguments)
    /// and slashes, up to 64 characters.
    public static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 64 && !name.hasPrefix(".") &&
            !name.contains(where: { $0 == "," || $0 == "/" || $0 == "\\" || $0.isNewline || ($0.asciiValue.map { $0 < 32 } ?? false) })
    }

    /// Store a file on the tag. A file that is on screen cannot be overwritten.
    public func upload(_ name: String, _ data: Data) throws {
        let cmd = "AT+UF=\(name),\(data.count)"
        try drain()
        try channel.write(Data((cmd + "\r\n").utf8))
        try waitPrompt(cmd)
        // A transfer that ends exactly on a 64-byte USB packet boundary leaves the tag waiting
        // for more, so the last byte goes separately.
        let splitTail = data.count % 64 == 0 && data.count > 0
        let body = splitTail ? data.prefix(data.count - 1) : data
        let chunk = legacy ? 128 : 16 * 1024
        var i = body.startIndex
        while i < body.endIndex {
            let j = min(i + chunk, body.endIndex)
            try channel.write(Data(body[i..<j]))
            if legacy { usleep(8_000) }
            i = j
        }
        if splitTail {
            usleep(20_000)
            try channel.write(Data(data.suffix(1)))
        }
        _ = try readReply(cmd, timeout: legacy ? 10 + Double(data.count) / 1024 * 0.1 : 10)
    }

    /// Flash the LEDs `times` times in `color`, then leave them dark (caller sets the colour after).
    public func flash(_ color: String, times: Int = 3, on: Int = 180, off: Int = 140) throws {
        let hex = Hex.normalize(color) ?? "FFFFFF"
        let cmd = "AT+CP=2"
        try drain()
        try channel.write(Data((cmd + "\r\n").utf8))
        try waitPrompt(cmd)
        try channel.write(Data("+CP:127,\(hex),40,\(on)\r\n+CP:127,000000,40,\(off)\r\n".utf8))
        _ = try readReply(cmd, timeout: 3)
        try command("AT+PP=1,\(max(1, min(254, times)))")
    }
}

public enum Hex {
    /// "#ff8800", "ff8800", "f80" → "FF8800"; nil when it isn't a colour.
    public static func normalize(_ s: String) -> String? {
        var h = s.trimmingCharacters(in: .whitespaces).uppercased()
        if h.hasPrefix("#") { h.removeFirst() }
        if h.count == 3 { h = h.map { "\($0)\($0)" }.joined() }
        guard h.count == 6, h.allSatisfy({ $0.isHexDigit }) else { return nil }
        return h
    }

    public static func rgb(_ s: String) -> (Double, Double, Double) {
        let v = Int(normalize(s) ?? "000000", radix: 16) ?? 0
        return (Double((v >> 16) & 0xFF) / 255, Double((v >> 8) & 0xFF) / 255, Double(v & 0xFF) / 255)
    }

    /// Black or white, whichever reads better on `background`.
    public static func contrasting(_ background: String) -> String {
        let (r, g, b) = rgb(background)
        return (0.299 * r + 0.587 * g + 0.114 * b) > 0.6 ? "111111" : "FFFFFF"
    }

    /// The colour darkened toward black, for screen backgrounds behind bright LED colours.
    public static func shade(_ s: String, _ f: Double) -> String {
        let (r, g, b) = rgb(s)
        return String(format: "%02X%02X%02X", Int(r * f * 255), Int(g * f * 255), Int(b * f * 255))
    }
}
