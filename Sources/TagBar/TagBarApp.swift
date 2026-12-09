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
            Panel().frame(width: 400).environmentObject(c)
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
        // Layout check for development: TagBar --snapshot out.png [width] draws the panel and exits.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            let width = args.count > i + 2 ? Double(args[i + 2]) ?? 460 : 460
            let host = NSHostingView(rootView: Panel().environmentObject(Controller.shared).frame(width: width))
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1]))
            }
            exit(0)
        }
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
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 600),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            w.title = "TagBar"
            w.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: Panel().environmentObject(Controller.shared))
            host.sizingOptions = [.minSize]
            w.contentView = host
            w.contentMinSize = NSSize(width: 400, height: 560)
            w.setContentSize(NSSize(width: 460, height: max(600, host.fittingSize.height)))
            w.setFrameAutosaveName("TagBarPanel")   // remembers the size and place you leave it
            if !w.setFrameUsingName("TagBarPanel") { w.center() }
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
    @State private var pendingCopy: URL?
    @State private var copyName = ""
    @State private var renaming: String?
    @State private var newName = ""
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
        .padding(16)
        .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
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
                    if let img = c.preview(name) {
                        Image(nsImage: img).resizable().scaledToFill()
                    } else {
                        ZStack { Color.black; ProgressView().controlSize(.small) }.help(name)
                    }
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
        VStack(spacing: 8) {
            // Swatches share the width, so the row never pushes the panel wider.
            HStack(spacing: 0) {
                ForEach(swatches, id: \.self) { h in
                    Circle()
                        .fill(Color(nsColor: Renderer.color(h)))
                        .overlay(Circle().stroke(Color.primary.opacity(c.draftColor == h ? 0.9 : 0.15), lineWidth: c.draftColor == h ? 2.5 : 1))
                        .frame(width: 22, height: 22)
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                        .onTapGesture { c.setColor(h) }
                        .help("#\(h)")
                }
            }
            HStack(spacing: 8) {
                Image(systemName: "sun.min").foregroundStyle(.secondary)
                Slider(value: $c.brightness, in: 5...100).help("Screen brightness")
                Image(systemName: "sun.max").foregroundStyle(.secondary)
            }
        }
    }

    private var pictures: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button { pickImage() } label: { Label("Picture…", systemImage: "photo") }
                Text(c.copying.map { "Copying “\($0)”…" } ?? "or drop one here").font(.caption).foregroundStyle(.secondary).lineLimit(1)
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

            if let u = pendingCopy {
                HStack(spacing: 6) {
                    Text("Name on tag").font(.caption).foregroundStyle(.secondary)
                    TextField("name", text: $copyName).textFieldStyle(.roundedBorder).onSubmit { commitCopy(u) }
                    Button("Copy") { commitCopy(u) }.keyboardShortcut(.defaultAction)
                    Button("Cancel") { pendingCopy = nil }
                }
                if files.contains(where: { stem($0.name) == copyName.trimmingCharacters(in: .whitespaces) }) {
                    Text("Replaces the picture already called “\(copyName)”.").font(.caption).foregroundStyle(.orange)
                }
            }

            if showFiles {
                let mine = files.filter { !TagDevice.isCacheFile($0.name) && [".png", ".gif"].contains(where: $0.name.lowercased().hasSuffix) }
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        if mine.isEmpty { Text("No pictures on the tag yet.").font(.caption).foregroundStyle(.secondary) }
                        ForEach(mine, id: \.name) { f in fileRow(f) }
                        Button { copyImage() } label: { Label("Copy a picture onto the tag…", systemImage: "square.and.arrow.down") }
                            .buttonStyle(.borderless).font(.caption).padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 60, maxHeight: 220)
            }
        }
        .onChange(of: c.filesVersion) { if showFiles { loadFiles() } }
    }

    @ViewBuilder
    private func fileRow(_ f: TagLink.DeviceFile) -> some View {
        HStack(spacing: 6) {
            if renaming == f.name {
                TextField("new name", text: $newName).textFieldStyle(.roundedBorder)
                    .onSubmit { commitRename(f.name) }
                Text("." + (f.name as NSString).pathExtension).font(.caption).foregroundStyle(.secondary)
                Button("Rename") { commitRename(f.name) }
                Button("Cancel") { renaming = nil }
            } else {
                Group {
                    if let img = c.preview(f.name) { Image(nsImage: img).resizable().scaledToFill() }
                    else { Color.secondary.opacity(0.15) }
                }
                .frame(width: 24, height: 28)
                .clipShape(RoundedRectangle(cornerRadius: 3))
                .onTapGesture { c.showFile(f.name) }
                Button(f.name) { c.showFile(f.name) }.buttonStyle(.link).lineLimit(1).truncationMode(.middle)
                    .help("Show on the tag")
                Spacer()
                Text("\(max(1, f.size / 1024)) KB").font(.caption2).foregroundStyle(.secondary)
                Button { renaming = f.name; newName = stem(f.name) } label: { Image(systemName: "pencil") }
                    .buttonStyle(.borderless).help("Rename")
                Button { c.deleteFile(f.name) } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless).help("Delete from tag")
            }
        }
    }

    private func stem(_ name: String) -> String { (name as NSString).deletingPathExtension }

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

    /// Pick a picture, then name it before it's copied.
    private func copyImage() {
        guard let u = openPanel() else { return }
        pendingCopy = u
        copyName = stem(u.lastPathComponent)
        if files.isEmpty { loadFiles() }
    }

    private func commitCopy(_ u: URL) {
        let name = copyName.trimmingCharacters(in: .whitespaces)
        pendingCopy = nil
        c.showImage(u, name: name.isEmpty ? nil : name)
    }

    private func commitRename(_ old: String) {
        let name = newName.trimmingCharacters(in: .whitespaces)
        renaming = nil
        guard !name.isEmpty, name != stem(old) else { return }
        c.renameFile(old, to: name)
    }

    private func loadFiles() {
        c.device.run({ try $0.files() }) { r in
            if case .success(let f) = r { files = f.sorted { $0.name < $1.name } }
        }
    }

}
