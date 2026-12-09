import Darwin
import Foundation

/// Something bytes go in and out of. The real one is `SerialPort`; tests use a fake.
public protocol ByteChannel: AnyObject {
    func write(_ data: Data) throws
    /// Bytes that arrived within `timeout` seconds; empty when none did.
    func read(timeout: TimeInterval) throws -> Data
    func close()
}

public enum TagError: Error, CustomStringConvertible, Equatable {
    case notFound
    case io(String)
    case noReply(String)
    case device(String)

    public var description: String {
        switch self {
        case .notFound: return "No Busy Tag found. Is it plugged in, and is the Busy Tag app closed?"
        case .io(let s): return "Serial error: \(s)"
        case .noReply(let c): return "\(c): no reply from the tag"
        case .device(let s): return "Tag said: \(s)"
        }
    }
}

/// A raw (non-canonical) USB CDC serial port. The baud rate is irrelevant over USB.
public final class SerialPort: ByteChannel {
    public let path: String
    private var fd: Int32

    public init(path: String) throws {
        self.path = path
        fd = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { throw TagError.io("open \(path): \(String(cString: strerror(errno)))") }
        var t = termios()
        tcgetattr(fd, &t)
        cfmakeraw(&t)
        t.c_cflag |= tcflag_t(CLOCAL | CREAD)
        cfsetspeed(&t, speed_t(B115200))
        tcsetattr(fd, TCSANOW, &t)
        tcflush(fd, TCIOFLUSH)
    }

    deinit { close() }

    public func close() {
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }

    public func write(_ data: Data) throws {
        guard fd >= 0 else { throw TagError.io("port closed") }
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, base + off, raw.count - off)
                if n > 0 { off += n; continue }
                if n < 0 && (errno == EAGAIN || errno == EINTR) {
                    var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    if poll(&p, 1, 2000) <= 0 { throw TagError.io("write timed out") }
                    continue
                }
                throw TagError.io("write: \(String(cString: strerror(errno)))")
            }
        }
    }

    public func read(timeout: TimeInterval) throws -> Data {
        guard fd >= 0 else { throw TagError.io("port closed") }
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let r = poll(&p, 1, Int32(max(0, timeout) * 1000))
        if r < 0 && errno != EINTR { throw TagError.io("poll: \(String(cString: strerror(errno)))") }
        if p.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 { throw TagError.io("device went away") }
        guard r > 0 else { return Data() }
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.read(fd, &buf, buf.count)
        if n > 0 { return Data(buf[0..<n]) }
        if n == 0 { throw TagError.io("device went away") }
        if errno == EAGAIN || errno == EINTR { return Data() }
        throw TagError.io("read: \(String(cString: strerror(errno)))")
    }

    /// USB modem ports that could be a tag.
    public static func candidatePaths() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
        return names.filter { $0.hasPrefix("cu.usbmodem") }.sorted().map { "/dev/" + $0 }
    }
}
