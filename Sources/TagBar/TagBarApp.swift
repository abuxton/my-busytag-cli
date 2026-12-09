import AppKit
import SwiftUI
import TagCore
import UniformTypeIdentifiers

@main
struct TagBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var c = Controller.shared

    var body: some Scene {
        MenuBarExtra {
            Panel().environmentObject(c)
        } label: {
            Image(systemName: c.info == nil ? "tag.slash" : (c.layers.resolved.leds == "000000" ? "tag" : "tag.fill"))
        }
        .menuBarExtraStyle(.window)
    }
}

/// Keeps TagBar to one copy, and shows the panel in a window whenever you open the app,
/// so it can't get lost when the menu bar icon is hidden (notch, or Menu Bar settings).
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let showNote = Notification.Name("io.github.abuxton.tagbar.show")
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ note: Notification) {
        let me = NSRunningApplication.current
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != me.processIdentifier }
        if !others.isEmpty {
            // Another copy owns the tag: ask it to show itself, then leave.
            DistributedNotificationCenter.default().postNotificationName(Self.showNote, object: nil, deliverImmediately: true)
            NSApp.terminate(nil)
            return
        }
        DistributedNotificationCenter.default().addObserver(forName: Self.showNote, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.showWindow() }
        }
        Controller.shared.start()
        // Launched at login: stay quiet in the menu bar. Opened by you: show the panel.
        let atLogin = (NSAppleEventManager.shared().currentAppleEvent?.paramDescriptor(forKeyword: keyAEPropData)?
            .enumCodeValue == keyAELaunchedAsLogInItem)
        if !atLogin { showWindow() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showWindow()
        return true
    }

    func showWindow() {
        if window == nil {
            let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            w.title = "TagBar"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: Panel().environmentObject(Controller.shared))
            w.setContentSize(w.contentView!.fittingSize)
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

struct Panel: View {
    @EnvironmentObject var c: Controller
    @State private var files: [TagLink.DeviceFile] = []
    @State private var showFiles = false
    @State private var dropping = false
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Divider()
            presets
            sayBox
            colours
            pictures
            timerRow
            Divider()
            automation
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 340)
    }

    // MARK: sections

    private var header: some View {
        HStack(spacing: 10) {
            preview
            VStack(alignment: .leading, spacing: 2) {
                if let i = c.info {
                    Text(i.name).font(.headline)
                    Text("firmware \(i.firmware)").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Not connected").font(.headline)
                    Text(c.problem ?? "Looking for the tag…").font(.caption).foregroundStyle(.secondary).lineLimit(3)
                }
                HStack(spacing: 4) {
                    Text(c.nowShowing).font(.caption).foregroundStyle(.secondary)
                    if c.layers.pinnedKey != nil || c.layers.alert != nil {
                        Button("Resume auto") { c.clearAlert(); c.resumeAuto() }
                            .buttonStyle(.link).font(.caption)
                    }
                }
            }
            Spacer()
        }
    }

    /// A small copy of what the tag is showing.
    private var preview: some View {
        let look = c.layers.resolved
        return ZStack {
            RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: Renderer.color(look.leds))).frame(width: 52, height: 60)
                .blur(radius: 5).opacity(look.leds == "000000" ? 0 : 0.9)
            Group {
                switch look.screen {
                case .card(let card):
                    Image(nsImage: NSImage(data: Renderer.png(for: card)) ?? NSImage()).resizable()
                case .image(let url):
                    Image(nsImage: NSImage(contentsOf: url) ?? NSImage()).resizable().scaledToFill()
                case .file(let name):
                    ZStack { Color.black; Text(name).font(.system(size: 7)).foregroundStyle(.white).padding(2) }
                }
            }
            .frame(width: 42, height: 49)
            .clipShape(RoundedRectangle(cornerRadius: 5))
        }
        .frame(width: 56, height: 64)
    }

    private var presets: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
            ForEach(Preset.all) { p in
                Button { c.choose(p) } label: {
                    VStack(spacing: 2) {
                        Text(p.symbol).font(.system(size: 18))
                        Text(p.label).font(.caption2).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(RoundedRectangle(cornerRadius: 8)
                        .fill(Color(nsColor: Renderer.color(p.color)).opacity(p.id == "off" ? 0.08 : 0.22)))
                }
                .buttonStyle(.plain)
                .help(p.title)
            }
        }
    }

    private var sayBox: some View {
        HStack {
            TextField("Say something on the tag…", text: $c.draftText)
                .textFieldStyle(.roundedBorder)
                .focused($typing)
                .onSubmit(send)
            Button("Show", action: send).disabled(c.draftText.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private func send() {
        let t = c.draftText.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        // A leading emoji becomes the big symbol: "🍕 Pizza's here".
        if let first = t.first, first.unicodeScalars.first?.properties.isEmojiPresentation == true || first.unicodeScalars.count > 1 {
            let rest = t.dropFirst().trimmingCharacters(in: .whitespaces)
            c.say(rest.isEmpty ? "" : rest, symbol: String(first))
        } else {
            c.say(t)
        }
    }

    private var colours: some View {
        HStack(spacing: 5) {
            ForEach(swatches, id: \.self) { h in
                Circle()
                    .fill(Color(nsColor: Renderer.color(h)))
                    .overlay(Circle().stroke(Color.primary.opacity(c.draftColor == h ? 0.9 : 0.15), lineWidth: c.draftColor == h ? 2 : 1))
                    .frame(width: 20, height: 20)
                    .onTapGesture { c.setColor(h) }
                    .help("#\(h)")
            }
            Spacer(minLength: 0)
            Image(systemName: "sun.max").foregroundStyle(.secondary).font(.caption)
            Slider(value: $c.brightness, in: 5...100).frame(width: 60).help("Screen brightness")
        }
    }

    private var pictures: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button { pickImage() } label: { Label("Picture…", systemImage: "photo") }
                Text("or drop one here").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { showFiles.toggle(); if showFiles { loadFiles() } } label: {
                    Label("On tag", systemImage: showFiles ? "chevron.down" : "chevron.right")
                }
                .buttonStyle(.borderless)
            }
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 8).strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4]))
                .foregroundStyle(dropping ? Color.accentColor : Color.secondary.opacity(0.3)))
            .dropDestination(for: URL.self) { urls, _ in
                guard let u = urls.first else { return false }
                c.showImage(u)
                return true
            } isTargeted: { dropping = $0 }

            if showFiles {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(files.filter { $0.name.hasSuffix(".png") || $0.name.hasSuffix(".gif") }, id: \.name) { f in
                            HStack {
                                Button(f.name) { c.showFile(f.name) }.buttonStyle(.link)
                                Spacer()
                                Text("\(f.size / 1024) KB").font(.caption2).foregroundStyle(.secondary)
                                Button { delete(f.name) } label: { Image(systemName: "trash") }
                                    .buttonStyle(.borderless).help("Delete from tag")
                            }
                        }
                        Button { copyImage() } label: { Label("Copy a picture onto the tag…", systemImage: "square.and.arrow.down") }
                            .buttonStyle(.borderless).font(.caption).padding(.top, 4)
                    }
                }
                .frame(maxHeight: 140)
            }
        }
    }

    private var timerRow: some View {
        HStack {
            if let t = c.timer {
                Text(t.phase == .focus ? "🍅 Focus" : "☕️ Break")
                Text(t.end, style: .timer).monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                Button("Stop") { c.stopTimer() }
            } else {
                Text("🍅 Focus timer")
                Spacer()
                ForEach([15, 25, 50], id: \.self) { m in Button("\(m)m") { c.startTimer(minutes: m) } }
            }
        }
    }

    private var automation: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Red during calendar meetings", isOn: $c.useCalendar)
            if c.useCalendar && !c.calendarAuthorized {
                Text("Calendar access is off. Turn it on in System Settings › Privacy & Security › Calendars.")
                    .font(.caption).foregroundStyle(.orange)
            }
            Toggle("Warn 5 minutes before a meeting", isOn: $c.warnBefore).disabled(!c.useCalendar)
            Toggle("Show meeting titles", isOn: $c.showTitles).disabled(!c.useCalendar)
            Toggle("Red when mic or camera is in use", isOn: $c.useCalls)
        }
        .toggleStyle(.checkbox)
    }

    private var footer: some View {
        HStack {
            Toggle("Open at login", isOn: Binding(get: { c.openAtLogin }, set: { c.openAtLogin = $0 })).toggleStyle(.checkbox)
            Spacer()
            Button("Test alert") { c.notify("Hello!", subtitle: "from TagBar", symbol: "✨", seconds: 6) }
            Button("Quit") { NSApp.terminate(nil) }
        }
        .font(.caption)
        .overlay(alignment: .top) {
            if let e = c.lastError { Text(e).font(.caption2).foregroundStyle(.red).offset(y: -16) }
        }
    }

    // MARK: actions

    private func openPanel() -> URL? {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.image]
        p.allowsMultipleSelection = false
        NSApp.activate(ignoringOtherApps: true)
        return p.runModal() == .OK ? p.url : nil
    }

    private func pickImage() { if let u = openPanel() { c.showImage(u) } }

    private func copyImage() {
        guard let u = openPanel() else { return }
        c.device.copy(imageAt: u) { r in
            switch r {
            case .success(let name): c.showFile(name); loadFiles()
            case .failure(let e): c.lastError = "\(e)"
            }
        }
    }

    private func loadFiles() {
        c.device.run({ try $0.files() }) { r in
            if case .success(let f) = r { files = f.sorted { $0.name < $1.name } }
        }
    }

    private func delete(_ name: String) {
        c.device.delete(name) { r in
            if case .failure(let e) = r { c.lastError = "\(e)" }
            loadFiles()
        }
    }
}
