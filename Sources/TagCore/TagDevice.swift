import Foundation

/// Finds the tag, keeps the connection alive, and makes the tag match the wanted `Look`.
///
/// All serial work happens on one private queue. Callbacks arrive on the main queue.
public final class TagDevice: @unchecked Sendable {
    public struct Info: Equatable {
        public let name: String
        public let firmware: String
        public let port: String
    }

    /// Connection changes: info when connected, otherwise the reason it isn't.
    public var onStatus: ((Info?, String?) -> Void)?

    private let q = DispatchQueue(label: "tagbar.device")
    private var link: TagLink?
    private var info: Info?
    private var timer: DispatchSourceTimer?

    // What we want vs. what the tag shows (queue-owned).
    private var wanted: Look?
    private var wantedBrightness: Int?
    private var shownLEDs: String?
    private var shownScreen: String?
    private var shownBrightness: Int?
    private var lastFlash: Int?
    private var flashUntil = Date.distantPast
    /// Pictures this app put on the tag (tbXXXXXX.png/gif), oldest first.
    private var ours: [String] = []
    private let keep = 16
    private var prepared: (key: String, value: Renderer.Prepared)?
    /// Firmware 1.x shows up as a USB drive too. Files go through the drive, as the vendor app
    /// does: writing over serial behind the Mac's back confuses the mounted volume.
    private var drive: URL?

    public init() {}

    public func start() {
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now(), repeating: 4)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    // MARK: wanted state

    public func present(_ look: Look) {
        q.async { self.wanted = look; self.sync() }
    }

    public func setBrightness(_ percent: Int) {
        q.async { self.wantedBrightness = percent; self.sync() }
    }

    /// Run something against the tag and get the result on the main queue.
    public func run<T>(_ body: @escaping (TagLink) throws -> T, done: @escaping (Result<T, Error>) -> Void) {
        q.async {
            let r: Result<T, Error>
            if let link = self.link {
                do { r = .success(try body(link)) } catch { r = .failure(error); self.checkAlive() }
            } else {
                r = .failure(TagError.notFound)
            }
            DispatchQueue.main.async { done(r) }
        }
    }

    /// Copy a picture onto the tag under a readable name and return that name.
    public func copy(imageAt url: URL, done: @escaping (Result<String, Error>) -> Void) {
        run({ link in
            let p = try Renderer.prepare(imageAt: url)
            let name = Self.deviceName(for: url, ext: p.ext)
            if (try? link.currentImage()) == name, let other = self.ours.last { try link.show(other) }
            try self.put(link, name, p.data)
            return name
        }, done: done)
    }

    public func forgetShown() { q.async { self.shownScreen = nil } }

    /// Delete a picture from the tag (refuses the one on screen).
    public func delete(_ name: String, done: @escaping (Result<Void, Error>) -> Void) {
        run({ link in
            if (try? link.currentImage()) == name { throw TagError.device("that picture is on screen; show something else first") }
            try self.remove(link, name)
            self.ours.removeAll { $0 == name }
        }, done: done)
    }

    // MARK: storage

    private func put(_ link: TagLink, _ name: String, _ data: Data) throws {
        if let d = liveDrive(link) {
            let url = d.appendingPathComponent(name)
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                throw TagError.io("can't write \(name) to the tag's drive")
            }
            let h = try FileHandle(forWritingTo: url)
            try h.write(contentsOf: data)
            try h.synchronize()
            try h.close()
        } else {
            try link.upload(name, data)
        }
    }

    private func remove(_ link: TagLink, _ name: String) throws {
        if let d = liveDrive(link) {
            try FileManager.default.removeItem(at: d.appendingPathComponent(name))
        } else {
            try link.delete(name)
        }
    }

    private func names(_ link: TagLink) -> [String] {
        if let d = liveDrive(link) {
            return (try? FileManager.default.contentsOfDirectory(atPath: d.path)) ?? []
        }
        return ((try? link.files()) ?? []).map(\.name)
    }

    /// The tag's drive if it is mounted (firmware 1.x only).
    private func liveDrive(_ link: TagLink) -> URL? {
        guard link.legacy, let name = info?.name ?? (try? link.name()) else { return nil }
        if let d = drive, FileManager.default.fileExists(atPath: d.appendingPathComponent("readme.txt").path) { return d }
        drive = Self.findDrive(named: name)
        return drive
    }

    static func findDrive(named name: String) -> URL? {
        let vols = (try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? []
        for v in vols {
            let url = URL(fileURLWithPath: "/Volumes").appendingPathComponent(v)
            if let txt = try? String(contentsOf: url.appendingPathComponent("readme.txt"), encoding: .utf8),
               txt.lowercased().contains(name.lowercased()) { return url }
        }
        return nil
    }

    /// Show a picture. Firmware 1.x needs a moment after a drive write before it can open the file.
    private func show(_ link: TagLink, _ name: String) throws {
        var tries = link.legacy ? 6 : 1
        while true {
            do { try link.show(name); return } catch {
                tries -= 1
                if tries <= 0 { throw error }
                usleep(500_000)
            }
        }
    }

    // MARK: connection

    private func tick() {
        if link == nil { connect() } else { checkAlive() }
        sync()
    }

    private func checkAlive() {
        guard let link else { return }
        do { try link.command("AT", timeout: 1.5) } catch { drop(error) }
    }

    private func connect() {
        var lastError: String? = TagError.notFound.description
        for path in SerialPort.candidatePaths() {
            do {
                let port = try SerialPort(path: path)
                let l = TagLink(port)
                let name = try l.name()
                guard name.lowercased().hasPrefix("busytag") else { port.close(); continue }
                let fw = (try? l.firmware()) ?? "?"
                l.legacy = (Double(fw) ?? 3) < 2
                let i = Info(name: name, firmware: fw, port: path)
                info = i
                if l.legacy {
                    // What the vendor app does on 1.x: keep the drive on, don't auto-show dropped
                    // files, don't rescan storage on its own (we tell it what to show).
                    try? l.command("AT+UMSA=1")
                    try? l.command("AT+SAD=0")
                    try? l.command("AT+AASS=0")
                    drive = Self.findDrive(named: name)
                }
                ours = names(l).filter(Self.isOurs)
                shownScreen = try? l.currentImage()
                shownLEDs = nil
                shownBrightness = nil
                link = l
                DispatchQueue.main.async { self.onStatus?(i, nil) }
                return
            } catch {
                lastError = "\(error)"
            }
        }
        if info != nil || lastError != nil {
            info = nil
            let e = lastError
            DispatchQueue.main.async { self.onStatus?(nil, e) }
        }
    }

    private func drop(_ error: Error) {
        link?.channel.close()
        link = nil
        info = nil
        let msg = "\(error)"
        DispatchQueue.main.async { self.onStatus?(nil, msg) }
    }

    // MARK: making the tag match

    private func sync() {
        guard let link else { return }
        do {
            if let b = wantedBrightness, b != shownBrightness {
                try link.setBrightness(b)
                shownBrightness = b
            }
            guard let look = wanted else { return }

            if let f = look.flashID, f != lastFlash {
                lastFlash = f
                try link.flash(look.leds, times: 3)
                shownLEDs = nil
                flashUntil = Date().addingTimeInterval(1.0)
                q.asyncAfter(deadline: .now() + 1.05) { self.sync() }
            }
            if look.leds != shownLEDs && Date() >= flashUntil {
                try link.setColor(look.leds)
                shownLEDs = look.leds
            }

            let (name, make) = try file(for: look.screen)
            if name != shownScreen {
                if let make, !ours.contains(name) {
                    let data = try make()
                    do {
                        try put(link, name, data)
                    } catch {
                        // Most likely full: clear out our old pictures and try once more.
                        prune(link, to: 2)
                        try put(link, name, data)
                    }
                    ours.append(name)
                }
                try show(link, name)
                shownScreen = name
                if let i = ours.firstIndex(of: name) { ours.append(ours.remove(at: i)) }
                prune(link, to: keep)
            }
        } catch {
            // A failed command usually means the tag was unplugged; the next tick reconnects.
            checkAlive()
        }
    }

    private func file(for screen: Screen) throws -> (String, (() throws -> Data)?) {
        switch screen {
        case .file(let n):
            return (n, nil)
        case .card(let c):
            let enc = JSONEncoder()
            enc.outputFormatting = .sortedKeys
            let key = "card1:" + String(decoding: try enc.encode(c), as: UTF8.self)
            return ("tb\(Self.hash6(key)).png", { Renderer.png(for: c) })
        case .image(let url):
            let a = try? FileManager.default.attributesOfItem(atPath: url.path)
            let key = "img1:\(url.path):\(a?[.size] ?? 0):\((a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
            // The extension can change (an oversized GIF becomes a PNG), so prepare once and remember.
            if prepared?.key != key { prepared = (key, try Renderer.prepare(imageAt: url)) }
            let p = prepared!.value
            return ("tb\(Self.hash6(key)).\(p.ext)", { p.data })
        }
    }

    private func prune(_ link: TagLink, to n: Int) {
        while ours.count > n, let victim = ours.first(where: { $0 != shownScreen }) {
            try? remove(link, victim)
            ours.removeAll { $0 == victim }
        }
    }

    // MARK: names

    static func isOurs(_ name: String) -> Bool {
        name.range(of: #"^tb[0-9a-f]{6}\.(png|gif)$"#, options: .regularExpression) != nil
    }

    static func hash6(_ s: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return String(format: "%06x", Int(h & 0xFFFFFF))
    }

    /// "My Cat (1).JPG" → "my_cat_1.png": plain, short, no spaces.
    public static func deviceName(for url: URL, ext: String) -> String {
        let stem = url.deletingPathExtension().lastPathComponent.lowercased()
        var out = ""
        for ch in stem {
            if ch.isASCII && (ch.isLetter || ch.isNumber) { out.append(ch) }
            else if !out.hasSuffix("_") { out.append("_") }
        }
        out = String(out.trimmingCharacters(in: CharacterSet(charactersIn: "_")).prefix(24))
        if out.isEmpty || isOurs("\(out).\(ext)") { out = "img_" + hash6(url.path) }
        return "\(out).\(ext)"
    }
}
