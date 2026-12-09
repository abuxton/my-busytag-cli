import Foundation

/// What the tag should look like: LED colour plus what's on the screen.
public struct Look: Equatable, Codable {
    public var leds: String
    public var screen: Screen
    /// Set on alerts: when it changes, the LEDs flash once in `leds` before staying solid.
    public var flashID: Int?

    public init(leds: String, screen: Screen, flashID: Int? = nil) {
        self.leds = Hex.normalize(leds) ?? "000000"
        self.screen = screen
        self.flashID = flashID
    }

    public static let off = Look(leds: "000000", screen: .card(Card(title: "", background: "000000")))
}

public enum Screen: Equatable, Codable {
    case card(Card)
    /// A picture already on the tag, by file name.
    case file(String)
    /// A picture on this Mac (PNG, JPEG, HEIC, GIF…).
    case image(URL)
}

/// A rendered status card: big symbol, a title and a smaller line under it.
public struct Card: Equatable, Codable, Hashable {
    public var symbol: String?
    public var title: String
    public var subtitle: String?
    public var background: String
    public var foreground: String?
    /// 0…1 draws a progress ring (timers).
    public var progress: Double?

    public init(symbol: String? = nil, title: String, subtitle: String? = nil,
                background: String, foreground: String? = nil, progress: Double? = nil) {
        self.symbol = symbol
        self.title = title
        self.subtitle = subtitle
        self.background = Hex.normalize(background) ?? "000000"
        self.foreground = foreground.flatMap(Hex.normalize)
        self.progress = progress
    }
}

/// The layers that compete for the tag, highest priority first:
/// alert → automatic (call / meeting) → timer → your own status.
///
/// When you set your own status while an automatic one is showing, yours wins until that
/// automatic state ends (the call hangs up, the meeting finishes). That's `pinnedKey`.
public struct Layers: Equatable {
    public struct Auto: Equatable {
        public var key: String
        public var look: Look
        public init(key: String, look: Look) { self.key = key; self.look = look }
    }

    public var base: Look
    public var auto: Auto?
    public var timer: Look?
    public var alert: Look?
    public var pinnedKey: String?

    public init(base: Look, auto: Auto? = nil, timer: Look? = nil, alert: Look? = nil, pinnedKey: String? = nil) {
        self.base = base; self.auto = auto; self.timer = timer; self.alert = alert; self.pinnedKey = pinnedKey
    }

    public enum Source: String { case alert, auto, timer, base }

    public var winner: Source {
        if alert != nil { return .alert }
        if let a = auto, a.key != pinnedKey { return .auto }
        if timer != nil { return .timer }
        return .base
    }

    public var resolved: Look {
        switch winner {
        case .alert: return alert!
        case .auto: return auto!.look
        case .timer: return timer!
        case .base: return base
        }
    }

    /// Call when the automatic layer is recomputed: a pin only lasts as long as its state.
    public mutating func setAuto(_ new: Auto?) {
        auto = new
        if let p = pinnedKey, new?.key != p { pinnedKey = nil }
    }

    /// Call when you choose something yourself: it beats whatever automatic state is showing.
    public mutating func userChose(base newBase: Look) {
        base = newBase
        pinnedKey = auto?.key
    }
}
