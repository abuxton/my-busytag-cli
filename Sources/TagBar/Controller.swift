import AppKit
import Foundation
import ServiceManagement
import TagCore

struct Preset: Identifiable, Hashable {
    let id: String
    let label: String
    let symbol: String
    let color: String
    let title: String

    var look: Look {
        id == "off" ? .off : Look(leds: color, screen: .card(Card(symbol: symbol, title: title, background: color)))
    }

    static let all: [Preset] = [
        Preset(id: "free", label: "Free", symbol: "👋", color: "16A34A", title: "Come on in"),
        Preset(id: "busy", label: "Busy", symbol: "⛔️", color: "DC2626", title: "Busy"),
        Preset(id: "focus", label: "Focus", symbol: "🎧", color: "7C3AED", title: "Deep focus"),
        Preset(id: "call", label: "On a call", symbol: "🎙️", color: "B91C1C", title: "On a call"),
        Preset(id: "away", label: "Away", symbol: "☕️", color: "D97706", title: "Back soon"),
        Preset(id: "lunch", label: "Lunch", symbol: "🥪", color: "EA580C", title: "At lunch"),
        Preset(id: "home", label: "Gone home", symbol: "🏡", color: "0284C7", title: "Gone for the day"),
        Preset(id: "off", label: "Off", symbol: "⏻", color: "000000", title: ""),
    ]
}

let swatches = ["DC2626", "EA580C", "D97706", "FACC15", "16A34A", "0D9488", "0284C7", "2563EB", "7C3AED", "DB2777", "FFFFFF", "000000"]

@MainActor
final class Controller: ObservableObject {
    static let shared = Controller()

    let device = TagDevice()
    let calendar = CalendarSensor()

    @Published private(set) var info: TagDevice.Info?
    @Published private(set) var problem: String?
    @Published private(set) var layers: Layers
    @Published private(set) var timer: Pomodoro?
    @Published private(set) var calendarAuthorized = false
    @Published var lastError: String?

    @Published var useCalendar: Bool { didSet { save("useCalendar", useCalendar); if useCalendar { askCalendar() }; refresh() } }
    @Published var warnBefore: Bool { didSet { save("warnBefore", warnBefore); refresh() } }
    @Published var useCalls: Bool { didSet { save("useCalls", useCalls); refresh() } }
    @Published var showTitles: Bool { didSet { save("showTitles", showTitles); refresh() } }
    @Published var brightness: Double { didSet { save("brightness", brightness); device.setBrightness(Int(brightness)) } }
    @Published var draftText: String = ""
    @Published var draftColor: String

    private var ticker: Timer?
    private var alertClear: DispatchWorkItem?
    private var flashCounter = 0
    let server = LocalServer()

    struct Pomodoro: Equatable {
        enum Phase: String { case focus, rest }
        var phase: Phase
        var start: Date
        var minutes: Int
        var end: Date { start.addingTimeInterval(Double(minutes) * 60) }
    }

    private init() {
        let d = UserDefaults.standard
        d.register(defaults: ["useCalendar": true, "warnBefore": true, "useCalls": true, "showTitles": false,
                              "brightness": 80.0, "draftColor": "2563EB"])
        useCalendar = d.bool(forKey: "useCalendar")
        warnBefore = d.bool(forKey: "warnBefore")
        useCalls = d.bool(forKey: "useCalls")
        showTitles = d.bool(forKey: "showTitles")
        brightness = d.double(forKey: "brightness")
        draftColor = d.string(forKey: "draftColor") ?? "2563EB"
        var base = Preset.all[0].look
        if let data = d.data(forKey: "base"), let saved = try? JSONDecoder().decode(Look.self, from: data) { base = saved }
        layers = Layers(base: base)
    }

    func start() {
        device.onStored = { [weak self] name, data in self?.storePreview(name, data) }
        device.onStatus = { [weak self] info, problem in
            guard let self else { return }
            let reconnected = info != nil && self.info == nil
            self.info = info
            self.problem = problem
            if reconnected { self.device.setBrightness(Int(self.brightness)); self.present() }
        }
        device.setBrightness(Int(brightness))
        device.start()
        calendarAuthorized = calendar.authorized
        if useCalendar { askCalendar() }
        ticker = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { _ in
            Task { @MainActor in Controller.shared.refresh() }
        }
        server.start(handler: { req in await Controller.shared.handle(req) })
        refresh()
    }

    // MARK: what you choose

    func choose(_ p: Preset) { userChose(p.look) }

    func say(_ text: String, color: String? = nil, symbol: String? = nil, subtitle: String? = nil) {
        let c = Hex.normalize(color ?? draftColor) ?? draftColor
        userChose(Look(leds: c, screen: .card(Card(symbol: symbol, title: text, subtitle: subtitle, background: c))))
    }

    /// LEDs to this colour; a card on screen takes the colour too, a picture stays.
    func setColor(_ hex: String) {
        guard let c = Hex.normalize(hex) else { return }
        draftColor = c
        save("draftColor", c)
        var look = layers.base
        look.leds = c
        if case .card(var card) = look.screen, layers.base != .off {
            card.background = c
            card.foreground = nil
            look.screen = .card(card)
        } else if layers.base == .off {
            look.screen = .card(Card(title: "", background: c))
        }
        userChose(look)
    }

    /// Bumped whenever pictures on the tag change, so the list reloads.
    @Published var filesVersion = 0
    @Published private(set) var copying: String?

    /// Copy a picture onto the tag (under its own name, or `name`) and show it.
    func showImage(_ url: URL, name: String? = nil, done: ((Result<String, Error>) -> Void)? = nil) {
        copying = name ?? url.lastPathComponent
        device.copy(imageAt: url, as: name) { [weak self] r in
            guard let self else { return }
            self.copying = nil
            switch r {
            case .success(let n): self.lastError = nil; self.showFile(n)
            case .failure(let e): self.lastError = "\(e)"
            }
            self.filesVersion += 1
            done?(r)
        }
    }

    func renameFile(_ old: String, to new: String, done: ((Result<String, Error>) -> Void)? = nil) {
        device.rename(old, to: new) { [weak self] r in
            guard let self else { return }
            switch r {
            case .success(let n):
                self.lastError = nil
                self.movePreview(old, to: n)
                if self.layers.base.screen == .file(old) { var l = self.layers.base; l.screen = .file(n); self.userChose(l) }
            case .failure(let e): self.lastError = "\(e)"
            }
            self.filesVersion += 1
            done?(r)
        }
    }

    func deleteFile(_ name: String) {
        device.delete(name) { [weak self] r in
            switch r {
            case .success: self?.dropPreview(name)
            case .failure(let e): self?.lastError = "\(e)"
            }
            self?.filesVersion += 1
        }
    }

    // MARK: previews of pictures on the tag

    /// Copies of the tag's pictures on this Mac, so the panel can show them.
    @Published private(set) var previews: [String: NSImage] = [:]
    private var fetching: Set<String> = []

    private lazy var previewDir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("io.github.abuxton.tagbar/Previews", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    private func previewFile(_ name: String) -> URL {
        previewDir.appendingPathComponent(name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? name)
    }

    /// The picture called `name` on the tag, if we have it; otherwise it's fetched from the tag
    /// once and the view updates when it arrives.
    func preview(_ name: String) -> NSImage? {
        if let img = previews[name] { return img }
        if let img = NSImage(contentsOf: previewFile(name)) {
            DispatchQueue.main.async { self.previews[name] = img }
            return img
        }
        DispatchQueue.main.async { self.fetchPreview(name) }
        return nil
    }

    private func fetchPreview(_ name: String) {
        guard info != nil, !fetching.contains(name), previews[name] == nil else { return }
        fetching.insert(name)
        device.run({ try $0.download(name) }) { [weak self] r in
            guard let self else { return }
            self.fetching.remove(name)
            if case .success(let data) = r { self.storePreview(name, data) }
        }
    }

    private func storePreview(_ name: String, _ data: Data) {
        try? data.write(to: previewFile(name))
        previews[name] = NSImage(data: data)
    }

    private func movePreview(_ old: String, to new: String) {
        try? FileManager.default.removeItem(at: previewFile(new))
        try? FileManager.default.moveItem(at: previewFile(old), to: previewFile(new))
        previews[new] = previews.removeValue(forKey: old)
    }

    private func dropPreview(_ name: String) {
        try? FileManager.default.removeItem(at: previewFile(name))
        previews[name] = nil
    }

    func showFile(_ name: String) {
        var look = layers.base
        look.screen = .file(name)
        userChose(look)
    }

    private func userChose(_ look: Look) {
        timer = nil
        layers.timer = nil
        layers.userChose(base: look)
        if let data = try? JSONEncoder().encode(look) { UserDefaults.standard.set(data, forKey: "base") }
        present()
    }

    /// Let the calendar / call detection take over again.
    func resumeAuto() {
        layers.pinnedKey = nil
        present()
    }

    // MARK: alerts

    func notify(_ title: String, subtitle: String? = nil, color: String = "FACC15", symbol: String? = "🔔", seconds: Double = 12) {
        flashCounter += 1
        let c = Hex.normalize(color) ?? "FACC15"
        layers.alert = Look(leds: c, screen: .card(Card(symbol: symbol, title: title, subtitle: subtitle, background: c)),
                            flashID: flashCounter)
        present()
        alertClear?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.clearAlert() }
        alertClear = w
        DispatchQueue.main.asyncAfter(deadline: .now() + max(3, min(3600, seconds)), execute: w)
    }

    func clearAlert() {
        alertClear?.cancel()
        layers.alert = nil
        present()
    }

    // MARK: focus timer

    func startTimer(minutes: Int = 25, phase: Pomodoro.Phase = .focus) {
        timer = Pomodoro(phase: phase, start: Date(), minutes: minutes)
        layers.pinnedKey = layers.auto?.key   // you started it: it beats what's showing now
        refresh()
    }

    func stopTimer() {
        timer = nil
        layers.timer = nil
        present()
    }

    private func timerLook(now: Date) -> Look? {
        guard let t = timer else { return nil }
        if now >= t.end {
            if t.phase == .focus {
                notify("Break time", subtitle: "\(t.minutes) minutes done", color: "16A34A", symbol: "🎉", seconds: 15)
                timer = Pomodoro(phase: .rest, start: now, minutes: 5)
            } else {
                notify("Back to it", color: "7C3AED", symbol: "💪", seconds: 15)
                timer = nil
                return nil
            }
        }
        guard let t = timer else { return nil }
        let left = max(1, Int(ceil(t.end.timeIntervalSince(now) / 60)))
        let focus = t.phase == .focus
        let color = focus ? "7C3AED" : "16A34A"
        return Look(leds: color, screen: .card(Card(
            symbol: focus ? "🍅" : "☕️", title: "\(left) min", subtitle: focus ? "Focusing" : "Break",
            background: Hex.shade(color, 0.45), progress: 1 - Double(left) / Double(t.minutes))))
    }

    // MARK: automatic

    func refresh() {
        let now = Date()
        layers.setAuto(autoLayer(now: now))
        layers.timer = timerLook(now: now)
        present()
    }

    private func autoLayer(now: Date) -> Layers.Auto? {
        if useCalls {
            let cam = CallSensor.cameraInUse()
            if cam || CallSensor.micInUse() {
                return .init(key: "call", look: Look(leds: "DC2626", screen: .card(Card(
                    symbol: cam ? "📹" : "🎙️", title: "On a call", subtitle: cam ? "Camera on" : "Mic on", background: "B91C1C"))))
            }
        }
        guard useCalendar, calendar.authorized else { return nil }
        let meetings = calendar.meetings(within: 10 * 60, now: now)
        let hm = DateFormatter()
        hm.timeStyle = .short
        if let m = meetings.first(where: { $0.start <= now }) {
            let until = "until \(hm.string(from: m.end))"
            return .init(key: "mtg:\(m.id):\(m.start.timeIntervalSince1970)", look: Look(leds: "DC2626", screen: .card(Card(
                symbol: "📅", title: showTitles ? m.title : "In a meeting",
                subtitle: showTitles ? "In a meeting · \(until)" : until, background: "991B1B"))))
        }
        if warnBefore, let m = meetings.first(where: { $0.start > now && $0.start.timeIntervalSince(now) <= 5 * 60 }) {
            let mins = max(1, Int(ceil(m.start.timeIntervalSince(now) / 60)))
            return .init(key: "soon:\(m.id):\(m.start.timeIntervalSince1970)", look: Look(leds: "F59E0B", screen: .card(Card(
                symbol: "⏰", title: "Meeting in \(mins) min", subtitle: showTitles ? m.title : nil, background: "B45309"))))
        }
        return nil
    }

    private func askCalendar() {
        Task {
            calendarAuthorized = await calendar.requestAccess()
            refresh()
        }
    }

    private func present() { device.present(layers.resolved) }

    // MARK: description for the panel

    var nowShowing: String {
        switch layers.winner {
        case .alert: return "Alert"
        case .auto: return layers.auto!.key == "call" ? "Call detected" : layers.auto!.key.hasPrefix("soon") ? "Meeting soon" : "Meeting (calendar)"
        case .timer: return "Focus timer"
        case .base: return layers.pinnedKey != nil ? "Your status (overriding auto)" : "Your status"
        }
    }

    var openAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do { if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
            catch { lastError = "Open at login: \(error.localizedDescription)" }
            objectWillChange.send()
        }
    }

    private func save(_ key: String, _ value: Any) { UserDefaults.standard.set(value, forKey: key) }
}
