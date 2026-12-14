import SwiftUI
import AppKit
import ServiceManagement

@main
enum Entry {
    static func main() {
        if CommandLine.arguments.contains("--cli") {
            CLI.run()
        } else {
            TrueShuffleApp.main()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        LoginItem.offerOnFirstLaunch()
    }

    /// Reopening the app (Spotlight, Finder, Launchpad) while it runs shows the Up Next window.
    /// Handy when the menu bar icon is hidden behind the MacBook notch.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated { SuiteWindow.show() }
        return true
    }
}

/// The Up Next window, managed by hand so it can be opened from anywhere.
@MainActor
enum SuiteWindow {
    static var engine: Engine?
    private static var window: NSWindow?

    static func show() {
        guard let engine else { return }
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 620),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            w.title = "True Shuffle · Up Next"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: UpcomingView(engine: engine))
            w.setFrameAutosaveName("UpNextWindow")
            if !w.setFrameUsingName("UpNextWindow") { w.center() }
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

/// Starts tracking once: refresh at launch, a 30 s timer, and a refresh when the Mac wakes up.
@MainActor
enum Starter {
    private static var started = false
    private static var timer: Timer?

    static func start(_ engine: Engine) {
        guard !started else { return }
        started = true
        Task { await engine.refreshAll(fullLibrary: false) }
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            Task { @MainActor in await engine.tick() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                await engine.refreshAll(fullLibrary: false)
            }
        }
    }
}

struct TrueShuffleApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var engine: Engine

    init() {
        let e = Engine()
        _engine = StateObject(wrappedValue: e)
        DispatchQueue.main.async { [e] in
            MainActor.assumeIsolated {
                SuiteWindow.engine = e
                Starter.start(e)
            }
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContent(engine: engine)
        } label: {
            Image(systemName: engine.busy ? "dice.fill" : "dice")
        }
        .menuBarExtraStyle(.menu)
    }
}

struct MenuContent: View {
    @ObservedObject var engine: Engine
    @State private var launchAtLogin = LoginItem.isEnabled

    private static let fr: NumberFormatter = {
        let f = NumberFormatter()
        f.locale = .current
        f.numberStyle = .decimal
        return f
    }()
    private func n(_ v: Int) -> String { Self.fr.string(from: NSNumber(value: v)) ?? "\(v)" }

    var body: some View {
        if !engine.connected {
            if engine.loggingIn {
                Text("Signing in, check your browser…")
            } else {
                Button("Connect to Spotify") { Task { await engine.login() } }
            }
            if let m = engine.message { Text(m) }
        } else {
            Text(clip(engine.nowPlaying ?? "Nothing playing"))
            Divider()
            Button("Play True Shuffle") { Task { await engine.playNow() } }
            Button("Next Track") { Task { await engine.skip() } }
            Divider()
            let next = engine.upcoming(3)
            if !next.isEmpty {
                Section("Up Next") {
                    ForEach(next, id: \.uri) { t in
                        Button(clip("\(t.name) · \(t.artists)")) { Task { await engine.playTrackNow(t.uri) } }
                    }
                }
                Button("View and Reorder…") { SuiteWindow.show() }
                Divider()
            }
            if engine.state.total == 0 {
                Text(engine.busy ? "Loading your Liked Songs…" : "No Liked Songs loaded yet")
            } else {
                Text("\(n(engine.state.remaining)) of \(n(engine.state.total)) songs left")
            }
            if let m = engine.message { Text(clip(m, 80)) }
            Button("Open in Spotify") { engine.openInSpotify() }
            Divider()
            Menu("Settings") {
                Toggle("Open at Login", isOn: Binding(
                    get: { launchAtLogin },
                    set: { launchAtLogin = LoginItem.set($0) }
                ))
                Button("Start a New Shuffle…") { confirmReset() }
                Button("Reload Liked Songs") { Task { await engine.refreshAll(fullLibrary: true) } }
                Divider()
                Button("Disconnect Spotify") { engine.logout() }
                Button("Quit True Shuffle") { NSApp.terminate(nil) }
            }
        }
    }

    private func clip(_ s: String, _ max: Int = 60) -> String {
        s.count > max ? String(s.prefix(max - 1)) + "…" : s
    }

    private func confirmReset() {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Start a new shuffle?"
        a.informativeText = "All your Liked Songs go back into the bag and get shuffled again. The songs you heard most recently are placed far down the order."
        a.addButton(withTitle: "Start Over")
        a.addButton(withTitle: "Cancel")
        if a.runModal() == .alertFirstButtonReturn {
            Task { await engine.resetDraw() }
        }
    }
}

/// Up Next window: the next songs in the bag, drag to reorder.
struct UpcomingView: View {
    @ObservedObject var engine: Engine
    @State private var hovered: String?
    private let count = 50

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(engine.nowPlaying ?? "Nothing playing")
                        .font(.headline)
                        .lineLimit(1)
                    Text("\(engine.state.remaining) of \(engine.state.total) songs left")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task { await engine.playNow() }
                } label: {
                    Label("Play True Shuffle", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 0.11, green: 0.73, blue: 0.33))
                .disabled(engine.busy)
            }
            .padding(16)

            Divider()

            List {
                ForEach(Array(engine.upcoming(count).enumerated()), id: \.element.uri) { i, t in
                    row(i, t)
                }
                .onMove { from, to in
                    Task { await engine.moveUpcoming(from: from, to: to) }
                }
            }
            .listStyle(.inset)

            Divider()
            Text("Drag a song to reorder. Your “True Shuffle” playlist on Spotify follows this order. Song data from Spotify.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            if let m = engine.message {
                Text(m).font(.caption).foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.bottom, 10)
            }
        }
        .frame(minWidth: 380, minHeight: 420)
    }

    private func row(_ i: Int, _ t: TrackInfo) -> some View {
        HStack(spacing: 10) {
            Text("\(i + 1)")
                .font(.system(.body, design: .rounded).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 26, alignment: .trailing)
            VStack(alignment: .leading, spacing: 1) {
                Text(t.name).lineLimit(1)
                Text(t.artists).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            HStack(spacing: 4) {
                Button { Task { await engine.playTrackNow(t.uri) } } label: { Image(systemName: "play.circle") }
                    .help("Play Now")
                Button { Task { await engine.skipTrack(t.uri) } } label: { Image(systemName: "forward.end.circle") }
                    .help("Skip for This Round")
            }
            .buttonStyle(.borderless)
            .font(.title3)
            .opacity(hovered == t.uri ? 1 : 0.35)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onHover { hovered = $0 ? t.uri : (hovered == t.uri ? nil : hovered) }
    }
}

enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    @discardableResult
    static func set(_ on: Bool) -> Bool {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            Log.write("Open at Login: \(error.localizedDescription)")
        }
        return isEnabled
    }

    /// On the very first launch from /Applications, the app turns on Open at Login (can be switched off in Settings).
    static func offerOnFirstLaunch() {
        let key = "openAtLoginOffered"
        guard !UserDefaults.standard.bool(forKey: key), Bundle.main.bundlePath.hasPrefix("/Applications") else { return }
        UserDefaults.standard.set(true, forKey: key)
        set(true)
    }
}

/// Command line for testing: `True Shuffle --cli status|login|sync|sync-full|tick|play|next|reset|playlist|recent|player|move A B|skiptrack I`.
enum CLI {
    static func run() {
        let args = CommandLine.arguments.filter { $0 != "--cli" }.dropFirst()
        let cmd = args.first ?? "status"
        Task { @MainActor in
            let e = Engine()
            switch cmd {
            case "login":
                await e.login(open: { print("OPEN \($0.absoluteString)"); fflush(stdout) })
            case "sync": await e.refreshAll(fullLibrary: false)
            case "sync-full": await e.refreshAll(fullLibrary: true)
            case "tick": await e.tick()
            case "play": await e.playNow()
            case "next": await e.skip()
            case "reset": await e.resetDraw()
            case "move":
                // Test: `move 0 3` moves the next song to position 4.
                let a = args.dropFirst().compactMap { Int($0) }
                if a.count == 2 { await e.moveUpcoming(from: IndexSet(integer: a[0]), to: a[1]) }
            case "skiptrack":
                if let i = args.dropFirst().first.flatMap({ Int($0) }), i < Store.load().order.count {
                    await e.skipTrack(Store.load().order[i])
                }
            case "recent":
                let lib = Store.load().library
                if let page = try? await e.api.recentlyPlayed(after: nil) {
                    for it in page.items {
                        let t = it.track
                        let inLib = [t?.linked_from?.uri, t?.uri].compactMap { $0 }.contains { lib[$0] != nil }
                        print("\(it.played_at ?? "?") \(inLib ? "LIKED" : "     ") \(t?.name ?? "?") · \(t?.artistLine ?? "") \(t?.uri ?? "")")
                    }
                }
            case "player":
                let (data, _) = (try? await e.api.call("GET", "/me/player")) ?? (Data(), 0)
                if let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    let item = o["item"] as? [String: Any]
                    print("is_playing", o["is_playing"] ?? "-", "shuffle", o["shuffle_state"] ?? "-", "context", (o["context"] as? [String: Any])?["uri"] ?? "-")
                    print("item.uri", item?["uri"] ?? "-", "type", item?["type"] ?? "-", "linked_from", item?["linked_from"] ?? "-", "keys", item?.keys.sorted() ?? [])
                    print("in library:", Store.load().library[(item?["uri"] as? String) ?? ""] != nil)
                }
            case "playlist":
                if let id = Store.load().playlistID {
                    let uris = (try? await e.api.playlistURIs(id)) ?? []
                    let lib = Store.load().library
                    print("playlist \(id): \(uris.count) songs")
                    for u in uris.prefix(10) { print("  \(lib[u].map { "\($0.name) · \($0.artists)" } ?? u)") }
                }
            default: break
            }
            if let m = e.message { print("MESSAGE \(m)") }
            if let np = e.nowPlaying { print("NOW \(np)") }
            let data = try! JSONSerialization.data(withJSONObject: e.summary(), options: [.prettyPrinted, .sortedKeys])
            print(String(data: data, encoding: .utf8)!)
            exit(0)
        }
        dispatchMain()
    }
}
