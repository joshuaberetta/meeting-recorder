// Meeting Recorder.app: a window for record-meeting, for people who'd rather not use the terminal.
// Runs record-meeting with MEETING_CONTROL=1, so the capture helper skips the TUI. Instead it
// writes its state to <session>/status.json and takes commands on stdin (see UI.command in
// capture.swift). The app reads the subtitles, topics and answers from the session dir, the
// same files the TUI reads.
// Built by `record-meeting --app` (or --build-app) into ~/Applications/Meeting Recorder.app.
// Design: kobo.ngo's design language (../kobo.ngo/DESIGN.md) on a standard macOS window.
import AppKit
import AVFoundation
import Combine
import CoreAudio
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

// MARK: - Entry

@main
enum Entry {
    static func main() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--write-iconset"), i + 1 < args.count {
            exit(AppIcon.writeIconset(to: URL(fileURLWithPath: args[i + 1])) ? 0 : 1)
        }
        signal(SIGPIPE, SIG_IGN)   // a command sent just as the capture exits must not kill the app
        MeetingRecorderApp.main()
    }
}

struct MeetingRecorderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ObservedObject private var model = AppModel.shared
    @ObservedObject private var rec = AppModel.shared.rec

    var body: some Scene {
        Window("Meeting Recorder", id: "main") {
            RootView()
                .environmentObject(model)
                .environmentObject(rec)
                .environmentObject(model.library)
                .environmentObject(model.env)
                .environmentObject(model.bus)
                .frame(minWidth: 960, minHeight: 640)
        }
        .defaultSize(width: 1240, height: 820)
        .commands { RecordingCommands(model: model, rec: rec) }

        Settings {
            SettingsView().environmentObject(model.env)
        }

        MenuBarExtra(isInserted: Binding(get: { rec.isActive }, set: { _ in })) {
            MenuBarContent(meters: rec.meters).environmentObject(model).environmentObject(rec)
        } label: {
            MenuBarLabel(meters: rec.meters, saving: rec.phase == .saving)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let rec = AppModel.shared.rec
        guard rec.isCapturing else { return .terminateNow }
        let a = NSAlert()
        a.messageText = "Stop and save the recording?"
        a.informativeText = "Saving carries on in the background after Meeting Recorder quits. The recording shows up in the list next time."
        a.addButton(withTitle: "Stop and Quit")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        rec.stop()
        return .terminateNow
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

// MARK: - Design tokens (kobo.ngo: ../kobo.ngo/DESIGN.md and src/theme/theme.ts)

extension NSColor {
    convenience init(hex: UInt32) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

extension Color {
    init(hex: UInt32) { self.init(nsColor: NSColor(hex: hex)) }
    /// Light-mode value from the kobo palette; dark-mode value is a shade of the same hue.
    static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { ap in
            NSColor(hex: ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light)
        })
    }
}

enum K {
    static let text = Color.adaptive(0x333847, 0xE7E9EE)        // gray-24
    static let secondary = Color.adaptive(0x565E76, 0xA3AABD)   // gray-40
    static let accent = Color.adaptive(0x00599D, 0x64C0FF)      // kobo-8: links, accents
    static let fill = Color(hex: 0x1077C8)                       // kobo-7: filled buttons (AA with white)
    static let fillHover = Color(hex: 0x00599D)
    static let lightFill = Color.adaptive(0xE8F4FF, 0x16304A)   // kobo-0: light buttons, selection
    static let lightFillHover = Color.adaptive(0xD4EAFC, 0x1D3D5E)
    static let lightText = Color.adaptive(0x00599D, 0xC0E3FF)
    static let panel = Color.adaptive(0xF1F8FE, 0x1B2433)       // alice blue: tinted panels
    static let tile = Color.adaptive(0xF7F7FB, 0x262A35)        // white lilac: tiles on white
    static let canvas = Color.adaptive(0xFFFFFF, 0x1E2129)
    static let rule = Color.adaptive(0xE7E9EE, 0x343947)
    static let navy = Color(hex: 0x003870)                       // yale blue: the one dark band
    static let onNavy = Color(hex: 0xC0E3FF)                     // kobo-2: labels on dark
    static let teal = Color(hex: 0x52C5D0)                       // decorative only
    static let tealText = Color.adaptive(0x1C6D74, 0x78D6DF)
    static let storm = Color.adaptive(0x5A6CA3, 0x9FB0DD)       // eyebrows
    static let rec = Color(hex: 0xE5484D)
    static let amber = Color(hex: 0xF5A524)
    static let warnText = Color.adaptive(0x803F00, 0xF0B46A)    // cinnamon
    static let warnBg = Color.adaptive(0xFFF9F0, 0x3A2B17)      // bg amber
    static let dangerBg = Color.adaptive(0xFDECEC, 0x3D1F22)
    static let highlight = Color.adaptive(0xFFE8CC, 0x5C4214)   // light amber

    // Tile accents, in kobotoolbox.org's order.
    static let sky = Color.adaptive(0x1077C8, 0x64C0FF)
    static let violet = Color.adaptive(0x9B55AA, 0xD39BE0)
    static let cinnamon = Color.adaptive(0x803F00, 0xE8A15C)
    static let slate = Color.adaptive(0x4F608D, 0xA3B3DD)
    static let tealAccent = Color.adaptive(0x1B5E64, 0x5FCAD4)
    static let blue = Color.adaptive(0x135991, 0x7FB8E6)
    static let speakers = [violet, cinnamon, tealAccent, slate, sky, blue]
}

/// Lora for voice, Inter for everything else; New York and SF when they aren't installed.
enum KFont {
    private static let families = Set(NSFontManager.shared.availableFontFamilies)
    private static let lora = families.contains("Lora")
    private static let inter = families.contains("Inter") ? "Inter" : families.contains("Inter Variable") ? "Inter Variable" : nil

    static func title(_ size: CGFloat) -> Font {
        lora ? .custom("Lora", size: size).weight(.semibold) : .system(size: size, weight: .semibold, design: .serif)
    }
    static func body(_ size: CGFloat = 13, _ weight: Font.Weight = .regular) -> Font {
        inter.map { .custom($0, size: size).weight(weight) } ?? .system(size: size, weight: weight)
    }
    static func mono(_ size: CGFloat = 12) -> Font { .system(size: size, design: .monospaced) }
    static func digits(_ size: CGFloat, _ weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .rounded).monospacedDigit()
    }
}

struct Eyebrow: View {
    let text: String
    var color = K.storm
    init(_ text: String, color: Color = K.storm) { self.text = text; self.color = color }
    var body: some View { Text(text.uppercased()).font(KFont.body(11, .semibold)).foregroundStyle(color) }
}

struct Kicker: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text.uppercased()).font(KFont.body(10.5, .bold)).foregroundStyle(K.secondary) }
}

/// 32px chip: the accent at 18% behind the icon in the accent.
struct IconChip: View {
    let icon: String
    var accent = K.sky
    var size: CGFloat = 32
    var body: some View {
        Image(systemName: icon)
            .font(.system(size: size * 0.45, weight: .semibold))
            .foregroundStyle(accent)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(accent.opacity(0.18)))
    }
}

extension View {
    /// Borderless, flat tile with a 16px radius (kobo list card).
    func tile(_ fill: Color = K.tile, padding: CGFloat = 20) -> some View {
        self.padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(fill))
    }
}

struct KButton: ButtonStyle {
    enum Kind { case filled, light, onDark, danger, white }
    var kind = Kind.filled
    var large = false
    init(_ kind: Kind = .filled, large: Bool = false) { self.kind = kind; self.large = large }
    func makeBody(configuration: Configuration) -> some View {
        KButtonBody(configuration: configuration, kind: kind, large: large)
    }
}

private struct KButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let kind: KButton.Kind
    let large: Bool
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        configuration.label
            .font(KFont.body(large ? 15 : 13, .medium))
            .lineLimit(1)
            .padding(.horizontal, large ? 20 : 12)
            .frame(height: large ? 44 : 30)
            .foregroundStyle(fg)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(bg))
            .opacity(enabled ? 1 : 0.45)
            .offset(y: configuration.isPressed ? 1 : 0)
            .contentShape(Rectangle())
            .onHover { hover = $0 && enabled }
            .animation(.easeOut(duration: 0.2), value: hover)
    }

    private var fg: Color {
        switch kind {
        case .filled, .onDark, .danger: .white
        case .light: K.lightText
        case .white: K.navy
        }
    }
    private var bg: Color {
        switch kind {
        case .filled: hover ? K.fillHover : K.fill
        case .light: hover ? K.lightFillHover : K.lightFill
        case .onDark: .white.opacity(hover ? 0.22 : 0.13)
        case .danger: hover ? Color(hex: 0xC93C41) : K.rec
        case .white: .white.opacity(hover ? 0.88 : 1)
        }
    }
}

/// Wraps its children onto as many rows as needed (theme chips).
struct Flow: Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, widest: CGFloat = 0
        for v in subviews {
            var s = v.sizeThatFits(.unspecified)
            s.width = min(s.width, maxW)
            if x > 0 && x + s.width > maxW { y += rowH + spacing; x = 0; rowH = 0 }
            x += s.width + spacing
            rowH = max(rowH, s.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: min(widest, maxW), height: y + rowH)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for v in subviews {
            var s = v.sizeThatFits(.unspecified)
            s.width = min(s.width, bounds.width)
            if x > bounds.minX && x + s.width > bounds.maxX { y += rowH + spacing; x = bounds.minX; rowH = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: s.width, height: nil))
            x += s.width + spacing
            rowH = max(rowH, s.height)
        }
    }
}

func hms(_ secs: Int) -> String { String(format: "%02d:%02d:%02d", secs / 3600, secs / 60 % 60, secs % 60) }

func duration(_ secs: Int) -> String { secs < 120 ? "\(secs) s" : "\(secs / 60) min" }

func speakerColor(_ who: String) -> Color {
    if who == "You" { return K.accent }
    if who.hasPrefix("★") { return K.warnText }
    if let n = Int(who.split(separator: " ").last ?? "") { return K.speakers[(max(n, 1) - 1) % K.speakers.count] }
    return who == "Room" ? K.slate : K.violet
}

func stripANSI(_ s: String) -> String {
    s.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
}

func openSettingsPane(_ pane: String) {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(url) }
}

// MARK: - Shell environment and paths

/// The environment of the user's login shell, so PATH (Homebrew, uv), AWS_PROFILE and the
/// TOPICS_* / ASK_* settings are the same as when they run `rec` in a terminal.
@MainActor
final class ShellEnv: ObservableObject {
    @Published private(set) var ready = false
    /// Tools record-meeting needs that aren't installed (Homebrew names), checked at launch.
    @Published private(set) var missing: [String] = []
    @Published private(set) var hasBrew = false
    private(set) var vars = ProcessInfo.processInfo.environment
    let repo: URL

    init() {
        // A development build points at the git checkout (MRRepoDir). A release build carries
        // the scripts in Resources/engine and runs a copy in Application Support, where the
        // capture helper can be compiled.
        if let dev = Bundle.main.object(forInfoDictionaryKey: "MRRepoDir") as? String {
            repo = URL(fileURLWithPath: dev)
        } else if let bundled = Bundle.main.resourceURL?.appendingPathComponent("engine"),
                  FileManager.default.fileExists(atPath: bundled.appendingPathComponent("record-meeting").path) {
            repo = Self.install(engine: bundled)
        } else {
            repo = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MEETING_RECORDER_DIR"] ?? NSHomeDirectory() + "/code/meeting-recorder")
        }
    }

    /// Copies the bundled scripts to ~/Library/Application Support/Meeting Recorder/engine when
    /// they've changed (a new version of the app), keeping the compiled helpers in .build.
    private static func install(engine src: URL) -> URL {
        let fm = FileManager.default
        let dest = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Meeting Recorder/engine")
        let version = { (u: URL) in try? String(contentsOf: u.appendingPathComponent("VERSION"), encoding: .utf8) }
        guard version(src) != version(dest) || version(dest) == nil else { return dest }
        try? fm.createDirectory(at: dest, withIntermediateDirectories: true)
        for name in (try? fm.contentsOfDirectory(atPath: src.path)) ?? [] {
            let to = dest.appendingPathComponent(name)
            try? fm.removeItem(at: to)
            try? fm.copyItem(at: src.appendingPathComponent(name), to: to)
        }
        return dest
    }

    var script: URL { repo.appendingPathComponent("record-meeting") }
    var scriptExists: Bool { FileManager.default.isExecutableFile(atPath: script.path) }

    func load() async {
        let loaded = await Task.detached { Self.loginShellEnv() }.value
        if let loaded { vars.merge(loaded) { _, new in new } }
        var path = vars["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        for p in ["/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/.local/bin"]
        where !path.split(separator: ":").contains(Substring(p)) { path += ":" + p }
        vars["PATH"] = path
        if let demo = Demo.dir {
            vars["MEETING_RECORDINGS_DIR"] = demo.path
            vars["MEETING_NOTES_DIR"] = demo.appendingPathComponent("Notes").path
        }
        checkTools()
        ready = true
    }

    func which(_ tool: String) -> String? {
        for dir in (vars["PATH"] ?? "").split(separator: ":") {
            let p = "\(dir)/\(tool)"
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    /// What record-meeting needs: ffmpeg, whisper.cpp, uv (for Claude), and the Xcode command
    /// line tools to compile the capture helper (Homebrew installs those too).
    func checkTools() {
        hasBrew = which("brew") != nil
        var m: [String] = []
        if which("ffmpeg") == nil { m.append("ffmpeg") }
        if which("whisper-cli") == nil { m.append("whisper.cpp") }
        if which("uv") == nil { m.append("uv") }
        let clt = Process()
        clt.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        clt.arguments = ["-p"]
        clt.standardOutput = FileHandle.nullDevice
        clt.standardError = FileHandle.nullDevice
        if (try? clt.run()) != nil { clt.waitUntilExit() }
        if clt.terminationStatus != 0 { m.insert("command line tools", at: 0) }
        missing = Demo.active ? [] : m
    }

    /// Claude for topics / Ask: an API key saved in the app, ANTHROPIC_API_KEY, or an AWS setup.
    var hasClaudeAccess: Bool {
        if Demo.active || Keychain.apiKey != nil { return true }
        if let k = vars["ANTHROPIC_API_KEY"], !k.isEmpty { return true }
        if vars["TOPICS_ENGINE"] == "local" { return true }
        let aws = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".aws")
        return vars["AWS_PROFILE"] != nil || vars["AWS_ACCESS_KEY_ID"] != nil || FileManager.default.fileExists(atPath: aws.path)
    }

    nonisolated static func loginShellEnv() -> [String: String]? {
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: shell)
        p.arguments = ["-ilc", "printf '\\n__MR_ENV__\\n'; /usr/bin/env -0"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { if p.isRunning { p.terminate() } }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let r = data.range(of: Data("__MR_ENV__\n".utf8)) else { return nil }
        var env: [String: String] = [:]
        for item in data[r.upperBound...].split(separator: 0) {
            let s = String(decoding: item, as: UTF8.self)
            guard let eq = s.firstIndex(of: "=") else { continue }
            env[String(s[..<eq])] = String(s[s.index(after: eq)...])
        }
        for k in ["PWD", "OLDPWD", "SHLVL", "_", "TERM_PROGRAM", "TERM_PROGRAM_VERSION", "TERM_SESSION_ID"] { env[k] = nil }
        return env.isEmpty ? nil : env
    }

    private func dir(_ key: String, _ fallback: String) -> URL {
        URL(fileURLWithPath: ((vars[key].flatMap { $0.isEmpty ? nil : $0 } ?? fallback) as NSString).expandingTildeInPath)
    }
    var recordingsDir: URL { dir("MEETING_RECORDINGS_DIR", "~/Recordings/Meetings") }
    var notesDir: URL { dir("MEETING_NOTES_DIR", "~/Recordings/Notes") }
    var vocabFile: URL { URL(fileURLWithPath: NSHomeDirectory() + "/.config/meeting-recorder/vocab.txt") }
    var diarizationInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: NSHomeDirectory() + "/.local/share/meeting-recorder/venv/bin/python")
    }

    /// The environment for record-meeting: the shell's, plus the app's settings.
    /// `claude`: whether this run talks to Claude (live topics or questions). Only then does it
    /// get the API key saved in Settings, so ffmpeg, the recognizer, brew and the rest never see it.
    func launchEnvironment(control: Bool = true, claude: Bool = false) -> [String: String] {
        var e = vars
        if control { e["MEETING_CONTROL"] = "1" }
        e["TERM"] = "dumb"
        e["NO_COLOR"] = "1"
        let d = UserDefaults.standard
        for (key, name) in [("topicsEngine", "TOPICS_ENGINE"), ("topicsModel", "TOPICS_MODEL"), ("askModel", "ASK_MODEL"),
                            ("transcribeEngine", "TRANSCRIBE_ENGINE"), ("awsProfile", "AWS_PROFILE")] {
            if let v = d.string(forKey: key)?.trimmingCharacters(in: .whitespaces), !v.isEmpty { e[name] = v }
        }
        if d.bool(forKey: "keepFillers") { e["KEEP_FILLERS"] = "1" }
        // An API key saved in Settings: use the Claude API unless an engine was picked.
        if claude, let key = Keychain.apiKey {
            e["ANTHROPIC_API_KEY"] = key
            if (d.string(forKey: "topicsEngine") ?? "").isEmpty && vars["TOPICS_ENGINE"] == nil { e["TOPICS_ENGINE"] = "anthropic" }
        }
        return e
    }
}

/// The Claude API key, kept in the login keychain rather than in the app's preferences.
enum Keychain {
    private static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                               kSecAttrService as String: "Meeting Recorder",
                                               kSecAttrAccount as String: "anthropic-api-key"]
    static var apiKey: String? {
        get {
            var q = query
            q[kSecReturnData as String] = true
            var out: AnyObject?
            guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
            let s = String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? nil : s
        }
        set {
            SecItemDelete(query as CFDictionary)
            guard let v = newValue?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return }
            var q = query
            q[kSecValueData as String] = Data(v.utf8)
            SecItemAdd(q as CFDictionary, nil)
        }
    }
}

/// First-run checklist: what's missing, and a button to install it.
struct SetupNeeded: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var env: ShellEnv
    private let brewCommand = #"/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)""#

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                IconChip(icon: "shippingbox.fill", accent: K.cinnamon, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text("One-time setup").font(KFont.body(15, .semibold)).foregroundStyle(K.text)
                    Text("Meeting Recorder needs a few free tools to record and transcribe: \(env.missing.joined(separator: ", ")).")
                        .font(KFont.body(12)).foregroundStyle(K.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if env.hasBrew {
                HStack(spacing: 12) {
                    Button { install() } label: { Label("Install them", systemImage: "arrow.down.circle.fill") }
                        .buttonStyle(KButton(.filled))
                    Text("Takes a few minutes. Nothing else to do.").font(KFont.body(12)).foregroundStyle(K.secondary)
                    Spacer()
                    Button("Check again") { env.checkTools() }.buttonStyle(KButton(.light))
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("**1.** Open the Terminal app, paste this line, press Return and follow what it says (it asks for your Mac password):")
                        .font(KFont.body(12)).foregroundStyle(K.text).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Text(brewCommand).font(KFont.mono(11)).foregroundStyle(K.accent).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                        Button("Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(brewCommand, forType: .string)
                        }
                        .buttonStyle(KButton(.light))
                        Button("Open Terminal") { NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")) }
                            .buttonStyle(KButton(.light))
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(K.canvas))
                    Text("**2.** When it says “Installation successful”, come back here and click Check again.")
                        .font(KFont.body(12)).foregroundStyle(K.text)
                    Button("Check again") { env.checkTools() }.buttonStyle(KButton(.filled))
                }
            }
        }
        .tile(K.warnBg)
    }

    private func install() {
        guard let brew = env.which("brew") else { return }
        let formulas = env.missing.filter { $0 != "command line tools" }
        if env.missing.contains("command line tools") {
            // Opens Apple's installer window; brew would ask for it anyway.
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
            p.arguments = ["--install"]
            try? p.run()
        }
        guard !formulas.isEmpty else { return }
        model.runTool("Installing \(formulas.joined(separator: ", "))", ["install"] + formulas, executable: URL(fileURLWithPath: brew))
    }
}

// MARK: - Recording options (the rec flags)

enum Mode: String, Codable, CaseIterable, Identifiable {
    case call, inPerson, notes
    var id: String { rawValue }
    var title: String { switch self { case .call: "Online call"; case .inPerson: "In person"; case .notes: "Notes" } }
    var detail: String {
        switch self {
        case .call: "Zoom, Teams, Meet or any app. Records what you hear and what you say."
        case .inPerson: "Everyone around one mic. The transcript tells the voices apart."
        case .notes: "Just you, talking to your Mac. Always transcribed, saved to Notes."
        }
    }
    var icon: String { switch self { case .call: "video.fill"; case .inPerson: "person.3.fill"; case .notes: "mic.fill" } }
    var accent: Color { switch self { case .call: K.sky; case .inPerson: K.violet; case .notes: K.cinnamon } }
}

struct Options: Codable, Equatable {
    var mode = Mode.call
    var subtitles = true
    var topics = true
    var ask = true
    var transcribe = true
    var speakers = false
    var speakerCount = 0      // 0 = work it out
    var keepTracks = false
    var startMuted = false
    var muteSync = true
    var denoise = true

    /// Topics and Ask work from the subtitles, so they switch subtitles on, and off with them.
    func normalized(from old: Options) -> Options {
        var o = self
        if old.subtitles && !o.subtitles { o.topics = false; o.ask = false }
        if (o.topics && !old.topics) || (o.ask && !old.ask) { o.subtitles = true }
        return o
    }

    var wantsSpeakers: Bool { mode == .inPerson || (mode == .call && speakers) }

    /// record-meeting's arguments, in the order people type them (rec -Tat standup).
    func arguments(name: String) -> [String] {
        var f = ""
        if mode == .notes { f += "n" }
        if mode == .inPerson { f += "p" }
        if topics { f += "T" }
        if ask { f += "a" }
        if subtitles && !topics && !ask { f += "l" }
        if mode == .call && transcribe { f += "t" }
        if mode == .call && keepTracks { f += "k" }
        if mode == .call && speakers && speakerCount == 0 { f += "S" }
        if mode != .notes && startMuted { f += "m" }
        if mode == .call && !muteSync { f += "M" }
        if !denoise { f += "N" }
        var args = f.isEmpty ? [] : ["-" + f]
        if wantsSpeakers && speakerCount > 0 { args += ["-s", "\(speakerCount)"] }
        if !name.isEmpty { args.append(name) }
        return args
    }
}

// MARK: - App model

enum SidebarItem: Hashable { case record, recording(String) }

@MainActor
final class Bus: ObservableObject {
    @Published var focusAsk = 0
    @Published var focusSearch = 0
    @Published var bookmark = 0
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()
    let env = ShellEnv()
    let rec = Recorder()
    let library = Library()
    let bus = Bus()
    let calls = CallWatcher()
    /// Reopens the window after it was closed (set by RootView, used when a notification is clicked).
    var showWindow: (() -> Void)?
    @Published var selection: SidebarItem? = .record
    @Published var tool: ToolRun?
    /// Audio files waiting for the import sheet (Import Audio Files… or dropped on the window).
    @Published var importing: [URL]?
    @Published var draftName = ""
    @Published var options: Options {
        didSet {
            let n = options.normalized(from: oldValue)
            if n != options { options = n; return }
            if !Demo.active, let data = try? JSONEncoder().encode(options) { UserDefaults.standard.set(data, forKey: "options") }
        }
    }

    init() {
        options = UserDefaults.standard.data(forKey: "options").flatMap { try? JSONDecoder().decode(Options.self, from: $0) } ?? Options()
        rec.onFinish = { [weak self] in self.map { $0.library.refresh($0.env) } }
        if Demo.active { options = Options() }
        Task {
            await env.load()
            library.refresh(env)
            if Demo.active { Demo.stage(self) } else { calls.start(self) }
        }
    }

    func start() {
        guard !rec.isActive, env.ready, env.scriptExists, env.missing.isEmpty, !Demo.active else { return }
        var name = draftName.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "/", with: "-")
        while name.hasPrefix("-") { name.removeFirst() }
        rec.start(options: options, name: name, env: env)
        draftName = ""
        selection = .record
    }

    /// Record the call an app just started (from the notification or the tile on the New
    /// recording screen): the usual options, as an online call, named after the app unless a
    /// name was typed.
    func startCall(app: String) {
        guard !rec.isActive else { return }
        if draftName.trimmingCharacters(in: .whitespaces).isEmpty { draftName = "\(app) call" }
        if options.mode != .call {
            let saved = options
            options.mode = .call
            start()
            options = saved     // keep the mode they chose for next time
        } else {
            start()
        }
    }

    /// The command that's running. Held here as well as in `tool`, so that hiding its sheet
    /// (which clears `tool`) doesn't drop it before it finishes.
    private var activeTool: ToolRun?

    func runTool(_ title: String, _ args: [String], executable: URL? = nil, showResult: Bool = false) {
        if showRunningTool() { return }   // one at a time
        let t = ToolRun(title: title)
        t.onFinish = { [weak self, weak t] in
            guard let self else { return }
            if self.activeTool === t { self.activeTool = nil }
            self.library.refresh(self.env)
            self.env.checkTools()
            if showResult, let base = t?.done.last { self.selection = .recording(base.path) }
        }
        activeTool = t
        tool = t
        t.start(script: executable ?? env.script, args: args, env: env.launchEnvironment())
    }

    var toolBusy: Bool { tool?.running == true }

    /// If a command is still running behind a hidden sheet, show it again. True if there was one.
    private func showRunningTool() -> Bool {
        guard let current = activeTool, current.running else { return false }
        tool = current
        return true
    }

    /// Files record-meeting --import can read: audio, or video with a soundtrack (Zoom's .mp4).
    static func importable(_ url: URL) -> Bool {
        guard url.isFileURL, let t = UTType(filenameExtension: url.pathExtension) else { return false }
        return t.conforms(to: .audio) || t.conforms(to: .movie)
    }

    func pickImport() {
        guard !toolBusy, !showRunningTool() else { return }
        let panel = NSOpenPanel()
        panel.title = "Import audio files"
        panel.prompt = "Choose"
        panel.message = "Pick recordings to transcribe: Voice Memos, a Zoom or phone recording, any audio or video file."
        panel.allowedContentTypes = [.audio, .movie]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, !panel.urls.isEmpty { importing = panel.urls }
    }

    /// Files dropped on the window. True if any of them can be imported.
    func offerImport(_ urls: [URL]) -> Bool {
        let ok = urls.filter(Self.importable)
        guard !ok.isEmpty, !toolBusy, importing == nil, !showRunningTool() else { return false }
        importing = ok
        return true
    }

    func runImport(_ files: [URL], _ o: ImportOptions, name: String) {
        importing = nil
        var args = ["--import"]
        if o.notes { args.append("-n") }
        if !o.notes && o.speakers { args += o.speakerCount > 0 ? ["-s", "\(o.speakerCount)"] : ["-S"] }
        if o.denoise { args.append("-r") }
        if files.count == 1, !name.isEmpty { args += ["-o", name] }
        args.append("--")
        args += files.map(\.path)
        let what = files.count == 1 ? files[0].lastPathComponent : "\(files.count) files"
        runTool("Transcribing \(what)", args, showResult: true)
    }

    func show(_ base: URL) {
        library.refresh(env)
        selection = .recording(base.path)
    }
}

// MARK: - Noticing calls (idea and approach from Wemmick, MIT: github.com/JonathanGarro/wemmick)

/// Every 2 s, asks Core Audio which apps are taking microphone input. When a call app starts,
/// it offers to record (a notification with a Record button, and a tile on the New recording
/// screen). When that app stops while we're recording it, it offers to stop. It records nothing
/// itself, and our own capture helper doesn't count (it has no bundle id).
@MainActor
final class CallWatcher: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    /// The call app using the mic right now, by display name (for the tile).
    @Published private(set) var activeApp: String?
    private weak var model: AppModel?
    private var timer: Timer?
    private var inCall: Set<String> = []      // bundle id prefixes using the mic at the last check
    private var recordingFor: String?         // the call being recorded, to offer stopping when it ends
    private var dismissed: Set<String> = []   // apps whose offer was closed in this call

    static let enabledKey = "offerToRecordCalls"
    private static let recordAction = "record", stopAction = "stop"
    private static let offerCategory = "call-started", endedCategory = "call-ended"

    /// Bundle id prefixes, so an app's helper processes count as the app.
    private static let apps: [(prefix: String, name: String)] = [
        ("us.zoom", "Zoom"), ("com.microsoft.teams", "Teams"), ("com.cisco.webex", "Webex"), ("Cisco-Systems.Spark", "Webex"),
        ("com.tinyspeck.slackmacgap", "Slack"), ("com.apple.FaceTime", "FaceTime"), ("com.apple.avconferenced", "FaceTime"),
        ("com.hnc.Discord", "Discord"), ("net.whatsapp.WhatsApp", "WhatsApp"), ("com.google.Chrome", "Chrome"),
        ("com.apple.Safari", "Safari"), ("com.apple.WebKit", "Safari"), ("company.thebrowser", "Arc"),
        ("org.mozilla.firefox", "Firefox"), ("com.microsoft.edgemac", "Edge"), ("com.brave.Browser", "Brave"),
        ("com.vivaldi.Vivaldi", "Vivaldi"), ("com.operasoftware.Opera", "Opera"),
    ]
    private static let browsers: Set<String> = ["Chrome", "Safari", "Arc", "Firefox", "Edge", "Brave", "Vivaldi", "Opera"]

    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    func start(_ model: AppModel) {
        guard timer == nil, Bundle.main.bundleIdentifier != nil else { return }   // notifications need a bundle
        self.model = model
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.offerCategory,
                                   actions: [UNNotificationAction(identifier: Self.recordAction, title: "Record", options: [.foreground])],
                                   intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.endedCategory,
                                   actions: [UNNotificationAction(identifier: Self.stopAction, title: "Stop and save")],
                                   intentIdentifiers: []),
        ])
        if Self.enabled { center.requestAuthorization(options: [.alert, .sound]) { _, _ in } }
        inCall = Self.appsUsingMic()      // a call already going when the app opens: shown, not announced
        activeApp = inCall.first.map(Self.name)
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
    }

    /// Called when the setting is switched on, so macOS asks for notification permission then.
    func enabledChanged() {
        if Self.enabled { UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in } }
        else { clearNotifications() }
    }

    func dismissTile() {
        if let a = inCall.first { dismissed.insert(a) }
        activeApp = nil
    }

    private func check() {
        guard let model else { return }
        let now = Self.appsUsingMic()
        let started = now.subtracting(inCall), ended = inCall.subtracting(now)
        inCall = now
        dismissed.formIntersection(now)
        let recording = model.rec.isCapturing
        // A recording started by hand during a call can be offered a stop when that call ends too.
        if recording, recordingFor == nil { recordingFor = now.first }
        activeApp = recording || !Self.enabled ? nil : now.subtracting(dismissed).first.map(Self.name)
        guard Self.enabled else { return }
        if let app = started.first, !recording, !model.rec.isActive {
            recordingFor = app
            notify(Self.offerCategory, title: Self.offerTitle(app),
                   body: "Record it with Meeting Recorder? It uses your usual settings, as an online call.")
        }
        if let app = recordingFor, ended.contains(app) {
            if recording {
                notify(Self.endedCategory, title: "\(Self.name(app)) stopped using the microphone",
                       body: "Has the call ended? Stop recording and save it.")
            } else {
                clearNotifications()     // the call ended without being recorded: the offer is stale
            }
            recordingFor = nil
        }
    }

    static func offerTitle(_ prefix: String) -> String {
        let n = name(prefix)
        return browsers.contains(n) ? "A call is using the microphone in \(n)" : "\(n) is using the microphone"
    }

    private func notify(_ category: String, title: String, body: String) {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.categoryIdentifier = category
        // One at a time: a newer offer replaces the last one instead of stacking up.
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "meeting-recorder.call", content: c, trigger: nil))
    }

    private func clearNotifications() {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["meeting-recorder.call"])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions { [.banner, .sound] }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let action = response.actionIdentifier
        let category = response.notification.request.content.categoryIdentifier
        await MainActor.run {
            guard let model else { return }
            switch (action, category) {
            case (Self.recordAction, _), (UNNotificationDefaultActionIdentifier, Self.offerCategory):
                // The button, or a click on the offer itself.
                model.startCall(app: recordingFor.map(Self.name) ?? "call")
                model.showWindow?()
                NSApp.activate(ignoringOtherApps: true)
            case (Self.stopAction, _):
                model.rec.stop()
            default:
                model.showWindow?()
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    // MARK: Core Audio's process list (macOS 14.2+)

    static func name(_ prefix: String) -> String { apps.first { prefix.hasPrefix($0.prefix) }?.name ?? prefix }

    private static func appsUsingMic() -> Set<String> {
        var found: Set<String> = []
        for p in processObjects() where runningInput(p) {
            guard let id = bundleID(p), let app = apps.first(where: { id.hasPrefix($0.prefix) }) else { continue }
            found.insert(app.prefix)
        }
        return found
    }

    private static func address(_ sel: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private static func processObjects() -> [AudioObjectID] {
        var a = address(kAudioHardwarePropertyProcessObjectList)
        var size = UInt32(0)
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &a, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func runningInput(_ p: AudioObjectID) -> Bool {
        var a = address(kAudioProcessPropertyIsRunningInput)
        var v = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(p, &a, 0, nil, &size, &v) == noErr && v != 0
    }

    private static func bundleID(_ p: AudioObjectID) -> String? {
        var a = address(kAudioProcessPropertyBundleID)
        var v: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(p, &a, 0, nil, &size, &v) == noErr, let v else { return nil }
        return v.takeRetainedValue() as String
    }
}

/// On the New recording screen while a call app is using the mic.
struct CallTile: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var calls: CallWatcher
    var body: some View {
        if let app = calls.activeApp {
            HStack(spacing: 14) {
                IconChip(icon: "phone.fill", accent: K.tealAccent, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(["Chrome", "Safari", "Arc", "Firefox", "Edge", "Brave", "Vivaldi", "Opera"].contains(app)
                         ? "A call seems to be going on in \(app)" : "\(app) is using the microphone")
                        .font(KFont.body(13, .semibold)).foregroundStyle(K.text)
                    Text("Record it as an online call, with the options below.").font(KFont.body(12)).foregroundStyle(K.secondary)
                }
                Spacer()
                Button { model.startCall(app: app) } label: { Label("Record this call", systemImage: "record.circle.fill") }
                    .buttonStyle(KButton(.filled))
                Button { calls.dismissTile() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).foregroundStyle(K.secondary).help("Not this call")
            }
            .tile(K.panel, padding: 16)
            .transition(.opacity)
        }
    }
}

// MARK: - The running recording

struct CaptureStatus: Decodable, Equatable {
    struct Device: Decodable, Hashable, Identifiable {
        var uid: String
        var name: String
        var active: Bool
        var id: String { uid }
    }
    var elapsed: Double
    var muted: Bool
    var sync: Bool
    var syncLabel: String
    var meetingApp: String
    var meetingMuted: Bool
    var mic: String
    var output: String
    var inputs: [Device]
    var outputs: [Device]
    var watch: String
    var restarting: Bool
    var message: String
    var messageWarn: Bool
    var talkingMuted: Bool
    var micQuiet: Int
    var outQuiet: Int
    var liveStatus: String
    var bookmarks: Int
    var micOnly: Bool
    var inPerson: Bool
    var sysLevels: [Double?]
    var micLevels: [Double?]
}

struct Subtitle: Identifiable, Equatable {
    let id: Int
    let secs: Int
    let stamp: String
    let speaker: String
    var text: String
}

struct Topics: Decodable, Equatable {
    var currentTopic: String?
    var themes: [String]?
    var decisions: [String]?
    var status: String?
    var updated: Double?
}

struct AskItem: Identifiable, Equatable {
    let id: Int
    let question: String
    var answer = ""
    var status = ""
    var done = false
}

private struct AskState: Decodable {
    var id: Int?
    var question: String?
    var answer: String?
    var status: String?
    var done: Bool?
    var model: String?
}

struct Bookmark: Identifiable, Equatable {
    let id = UUID()
    let ms: Int
    let note: String
}

struct SavedFile: Identifiable, Equatable {
    let label: String
    let url: URL
    var id: String { url.path }
}

/// Levels and device state, ten times a second. Kept apart from Recorder so only the views
/// that draw them redraw that often.
@MainActor
final class Meters: ObservableObject {
    @Published var status: CaptureStatus?
}

/// Parses "[00:01:02] rest" (subtitles, transcripts).
func parseStamped(_ line: String) -> (secs: Int, stamp: String, rest: String)? {
    let c = Array(line.utf8.prefix(11))
    guard c.count >= 10, c[0] == UInt8(ascii: "["), c[9] == UInt8(ascii: "]") else { return nil }
    let stamp = String(line.dropFirst().prefix(8))
    let p = stamp.split(separator: ":").compactMap { Int($0) }
    guard p.count == 3 else { return nil }
    return (p[0] * 3600 + p[1] * 60 + p[2], stamp, String(line.dropFirst(10)).trimmingCharacters(in: .whitespaces))
}

@MainActor
final class Recorder: ObservableObject {
    enum Phase: Equatable { case idle, starting, recording, saving, done, failed }
    @Published private(set) var phase = Phase.idle
    @Published private(set) var name = ""
    @Published private(set) var options = Options()
    @Published private(set) var subtitles: [Subtitle] = []
    @Published private(set) var topics: Topics?
    @Published private(set) var asks: [AskItem] = []
    @Published private(set) var askNotice = ""
    @Published private(set) var askModel = "Claude"
    @Published private(set) var bookmarks: [Bookmark] = []
    @Published private(set) var steps: [String] = []
    @Published private(set) var saved: [SavedFile] = []
    @Published private(set) var savedBase: URL?
    @Published private(set) var output: [String] = []
    @Published private(set) var sessionDir: URL?
    let meters = Meters()
    var onFinish: (() -> Void)?

    private var proc: Process?
    private var helperStarted = false   // the script said it's launching the capture helper
    private var cancelled = false       // Cancel was pressed while it was still setting up
    private var input: FileHandle?
    private var logReader: FileHandle?
    private var logBuf = Data()
    private var liveReader: FileHandle?
    private var liveBuf = Data()
    private var mtimes: [String: Date] = [:]
    private var timer: Timer?
    private var nextAskID = 1
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    var isActive: Bool { phase == .starting || phase == .recording || phase == .saving }
    var isCapturing: Bool { phase == .starting || phase == .recording }
    var elapsedMs: Int { Int((meters.status?.elapsed ?? 0) * 1000) }

    func start(options: Options, name: String, env: ShellEnv) {
        guard !isActive else { return }
        reset()
        self.options = options
        self.name = name.isEmpty ? (options.mode == .notes ? "notes" : "meeting") : name
        phase = .starting

        let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Meeting Recorder")
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HHmmss"
        let logURL = logs.appendingPathComponent("\(f.string(from: Date())).log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        guard let writer = try? FileHandle(forWritingTo: logURL), let reader = try? FileHandle(forReadingFrom: logURL) else {
            fail("Couldn't create a log file in \(logs.path)."); return
        }
        // Output goes to a file rather than a pipe, so saving still works if the app quits.
        let p = Process()
        p.executableURL = env.script
        p.arguments = options.arguments(name: name)
        p.environment = env.launchEnvironment(claude: options.topics || options.ask)
        p.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        let pipe = Pipe()
        p.standardInput = pipe
        p.standardOutput = writer
        p.standardError = writer
        p.terminationHandler = { [weak self] proc in
            let code = proc.terminationStatus
            Task { @MainActor in self?.finished(code) }
        }
        do { try p.run() } catch {
            fail("Couldn't run \(env.script.path): \(error.localizedDescription)"); return
        }
        try? writer.close()
        proc = p
        input = pipe.fileHandleForWriting
        logReader = reader
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    /// One command for the capture helper (see UI.command in capture.swift).
    func send(_ command: String) {
        try? input?.write(contentsOf: Data((command + "\n").utf8))
    }

    func stop() {
        send("stop")
        guard phase == .starting, let p = proc else { return }
        readLog()   // so helperStarted is current
        guard !helperStarted else { return }   // the helper reads "stop" and saves what it has
        // Still setting up (a model download, a compile): nothing is recorded yet, so end the
        // script and whatever it's waiting on. In control mode record-meeting runs in its own
        // process group; it removes its empty session folder on the way out.
        cancelled = true
        if kill(-p.processIdentifier, SIGINT) != 0 { p.interrupt() }
    }

    func bookmark(at ms: Int, note: String) {
        let clean = note.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        send("bookmark \(ms) \(clean)")
        bookmarks.append(Bookmark(ms: ms, note: clean))
    }

    func ask(_ question: String) {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, let dir = sessionDir else { return }
        let url = dir.appendingPathComponent("ask-q.jsonl")
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        guard let data = try? JSONSerialization.data(withJSONObject: ["id": nextAskID, "q": q]),
              let h = try? FileHandle(forWritingTo: url) else { return }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: data + Data("\n".utf8))
        try? h.close()
        asks.append(AskItem(id: nextAskID, question: q))
        nextAskID += 1
    }

    func reset() {
        guard !isActive else { return }
        phase = .idle
        subtitles = []; topics = nil; asks = []; askNotice = ""; bookmarks = []
        steps = []; saved = []; savedBase = nil; output = []; sessionDir = nil
        meters.status = nil
        logBuf = Data(); liveBuf = Data(); liveReader = nil; logReader = nil; mtimes = [:]; nextAskID = 1
        helperStarted = false; cancelled = false
    }

    private func fail(_ message: String) {
        output.append(message)
        phase = .failed
    }

    // MARK: polling the session

    private func poll() {
        readLog()
        guard let dir = sessionDir else { return }
        if isCapturing { readStatus(dir) }
        readSubtitles(dir)
        if options.topics { readTopics(dir) }
        if options.ask { readAsk(dir) }
    }

    private func changed(_ url: URL) -> Bool {
        guard let m = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
              m != mtimes[url.lastPathComponent] else { return false }
        mtimes[url.lastPathComponent] = m
        return true
    }

    private func readLog() {
        guard let h = logReader, let data = try? h.readToEnd(), !data.isEmpty else { return }
        logBuf.append(data)
        while let nl = logBuf.firstIndex(of: 10) {
            let line = String(decoding: logBuf[logBuf.startIndex..<nl], as: UTF8.self)
            logBuf.removeSubrange(logBuf.startIndex...nl)
            handle(line)
        }
    }

    private func handle(_ line: String) {
        let parts = line.components(separatedBy: "\t")
        switch parts[0] {
        case "@session" where parts.count > 1: sessionDir = URL(fileURLWithPath: parts[1])
        case "@capture": helperStarted = true
        case "@saving": phase = .saving
        case "@step" where parts.count > 1: steps.append(parts[1])
        case "@saved" where parts.count > 2: saved.append(SavedFile(label: parts[1], url: URL(fileURLWithPath: parts[2])))
        case "@done" where parts.count > 1: savedBase = URL(fileURLWithPath: parts[1])
        default:
            let clean = stripANSI(line).trimmingCharacters(in: .whitespaces)
            guard !clean.isEmpty else { return }
            output.append(clean)
            if output.count > 300 { output.removeFirst(output.count - 300) }
        }
    }

    private func readStatus(_ dir: URL) {
        let url = dir.appendingPathComponent("status.json")
        guard changed(url), let data = try? Data(contentsOf: url),
              let s = try? decoder.decode(CaptureStatus.self, from: data) else { return }
        meters.status = s
        if phase == .starting { phase = .recording }
    }

    private func readSubtitles(_ dir: URL) {
        if liveReader == nil { liveReader = try? FileHandle(forReadingFrom: dir.appendingPathComponent("live.txt")) }
        guard let h = liveReader, let data = try? h.readToEnd(), !data.isEmpty else { return }
        liveBuf.append(data)
        var subs = subtitles
        while let nl = liveBuf.firstIndex(of: 10) {
            let line = String(decoding: liveBuf[liveBuf.startIndex..<nl], as: UTF8.self)
            liveBuf.removeSubrange(liveBuf.startIndex...nl)
            if let (secs, stamp, rest) = parseStamped(line), let colon = rest.range(of: ": ") {
                subs.append(Subtitle(id: subs.count, secs: secs, stamp: stamp, speaker: String(rest[..<colon.lowerBound]),
                                     text: String(rest[colon.upperBound...])))
            } else if !subs.isEmpty {   // the model put a line break in the middle of a chunk
                let more = line.trimmingCharacters(in: .whitespaces)
                if !more.isEmpty { subs[subs.count - 1].text += " " + more }
            }
        }
        if subs != subtitles { subtitles = subs }
    }

    private func readTopics(_ dir: URL) {
        let url = dir.appendingPathComponent("topics.json")
        guard changed(url), let data = try? Data(contentsOf: url),
              let t = try? decoder.decode(Topics.self, from: data) else { return }
        topics = t
    }

    private func readAsk(_ dir: URL) {
        let url = dir.appendingPathComponent("ask.json")
        guard changed(url), let data = try? Data(contentsOf: url),
              let st = try? decoder.decode(AskState.self, from: data) else { return }
        if let m = st.model, !m.isEmpty { askModel = m }
        let id = st.id ?? 0
        if id == 0 { askNotice = st.status ?? ""; return }   // problems starting up
        askNotice = ""
        guard let i = asks.firstIndex(where: { $0.id == id }) else { return }
        asks[i].answer = st.answer ?? ""
        asks[i].status = st.status ?? ""
        asks[i].done = st.done ?? true
    }

    private func finished(_ code: Int32) {
        poll()
        timer?.invalidate(); timer = nil
        try? input?.close(); input = nil
        proc = nil
        logReader = nil
        if cancelled && saved.isEmpty {
            phase = .idle   // cancelled before anything was recorded: back to the start screen
            reset()
        } else {
            phase = code == 0 && !saved.isEmpty ? .done : .failed
            if phase == .done, !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        }
        onFinish?()
    }
}

// MARK: - Recordings on disk

enum FileKind: String, CaseIterable, Identifiable {
    case transcript, subtitles, topics, questions, bookmarks, audio, system, mic, log
    var id: String { rawValue }
    var suffix: String {
        switch self {
        case .transcript: ".txt"
        case .subtitles: ".live.txt"
        case .topics: ".topics.txt"
        case .questions: ".ask.txt"
        case .bookmarks: ".bookmarks.txt"
        case .audio: ".m4a"
        case .system: ".system.m4a"
        case .mic: ".mic.m4a"
        case .log: ".capture.log"
        }
    }
    var label: String {
        switch self {
        case .transcript: "Transcript"
        case .subtitles: "Live subtitles"
        case .topics: "Topics"
        case .questions: "Questions"
        case .bookmarks: "Bookmarks"
        case .audio: "Audio"
        case .system: "Meeting audio"
        case .mic: "Mic audio"
        case .log: "Capture log"
        }
    }
    /// Longest suffixes first, so "x.live.txt" isn't taken for a transcript.
    static let matchOrder: [FileKind] = [.system, .mic, .subtitles, .topics, .questions, .bookmarks, .log, .audio, .transcript]
    static let readable: [FileKind] = [.transcript, .subtitles, .topics, .questions, .bookmarks]
}

func icon(forSaved label: String) -> String {
    switch label {
    case "audio": "waveform"
    case "transcript": "doc.text"
    case "subtitles": "captions.bubble"
    case "topics": "list.bullet.rectangle"
    case "questions": "sparkles"
    case "bookmarks": "bookmark"
    case "capture log": "exclamationmark.triangle"
    default: "doc"
    }
}

struct RecordingItem: Identifiable, Hashable {
    let id: String          // the base path, without extension
    let base: URL
    let title: String
    let date: Date?
    let isNote: Bool
    var files: [FileKind: URL] = [:]

    init(base: URL, isNote: Bool) {
        self.base = base
        id = base.path
        self.isNote = isNote
        // 2026-01-14_0930_standup (or _093012_ for two in the same minute)
        let parts = base.lastPathComponent.split(separator: "_", maxSplits: 2).map(String.init)
        if parts.count == 3, parts[1].count == 4 || parts[1].count == 6 {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = parts[1].count == 4 ? "yyyy-MM-dd HHmm" : "yyyy-MM-dd HHmmss"
            date = f.date(from: "\(parts[0]) \(parts[1])")
            title = parts[2].replacingOccurrences(of: "-", with: " ")
        } else {
            date = nil
            title = base.lastPathComponent
        }
    }
}

@MainActor
final class Library: ObservableObject {
    @Published private(set) var items: [RecordingItem] = []
    @Published private(set) var incomplete = 0

    func refresh(_ env: ShellEnv) {
        let fm = FileManager.default
        var map: [String: RecordingItem] = [:]
        for (dir, isNote) in [(env.recordingsDir, false), (env.notesDir, true)] {
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for n in names where !n.hasPrefix(".") {
                guard let kind = FileKind.matchOrder.first(where: { n.hasSuffix($0.suffix) }) else { continue }
                let base = dir.appendingPathComponent(String(n.dropLast(kind.suffix.count)))
                var item = map[base.path] ?? RecordingItem(base: base, isNote: isNote)
                item.files[kind] = dir.appendingPathComponent(n)
                map[base.path] = item
            }
        }
        let list = map.values.filter { $0.files[.audio] != nil || $0.files[.transcript] != nil }
            .sorted { ($0.date ?? .distantPast, $0.id) > ($1.date ?? .distantPast, $1.id) }
        if list != items { items = list }

        // Interrupted sessions that aren't still recording.
        let sessions = env.recordingsDir.appendingPathComponent(".incomplete")
        var n = 0
        for s in (try? fm.contentsOfDirectory(at: sessions, includingPropertiesForKeys: nil)) ?? [] {
            guard fm.fileExists(atPath: s.appendingPathComponent("session.env").path) else { continue }
            if let pid = (try? String(contentsOf: s.appendingPathComponent("pid"), encoding: .utf8))
                .flatMap({ Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }), kill(pid, 0) == 0 { continue }
            n += 1
        }
        incomplete = n
    }
}

// MARK: - One-off commands (--recover, --setup-diarization)

@MainActor
final class ToolRun: ObservableObject, Identifiable {
    let id = UUID()
    let title: String
    @Published private(set) var lines: [String] = []
    @Published private(set) var running = true
    @Published private(set) var code: Int32?
    /// Recordings it finished ("@done" lines), e.g. one per imported file.
    private(set) var done: [URL] = []
    var onFinish: (() -> Void)?
    private var partial = ""

    init(title: String) { self.title = title }

    private var reader: FileHandle?
    private var timer: Timer?
    private var buf = Data()

    func start(script: URL, args: [String], env: [String: String]) {
        // Output goes to a file rather than a pipe, so an import or install carries on if the
        // app quits (with a pipe its next line of output would have nowhere to go).
        let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Meeting Recorder")
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HHmmss"
        let logURL = logs.appendingPathComponent("\(f.string(from: Date()))_tool.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        guard let writer = try? FileHandle(forWritingTo: logURL), let reader = try? FileHandle(forReadingFrom: logURL) else {
            lines.append("Couldn't create a log file in \(logs.path).")
            running = false
            return
        }
        let p = Process()
        p.executableURL = script
        p.arguments = args
        p.environment = env
        p.standardOutput = writer
        p.standardError = writer
        p.standardInput = FileHandle.nullDevice
        p.terminationHandler = { [weak self] proc in
            let code = proc.terminationStatus
            Task { @MainActor in
                guard let self else { return }
                self.timer?.invalidate(); self.timer = nil
                self.read()
                if !self.buf.isEmpty { self.append(String(decoding: self.buf, as: UTF8.self)); self.buf = Data() }
                if !self.partial.isEmpty { self.addLine(self.partial, progress: false); self.partial = "" }
                self.reader = nil
                self.running = false
                self.code = code
                self.onFinish?()
            }
        }
        do { try p.run() } catch {
            lines.append("Couldn't run \(script.path): \(error.localizedDescription)")
            running = false
            return
        }
        try? writer.close()
        self.reader = reader
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.read() }
        }
    }

    private func read() {
        guard let h = reader, let data = try? h.readToEnd(), !data.isEmpty else { return }
        buf.append(data)
        // Only whole lines, so a character split across two reads isn't garbled.
        guard let end = buf.lastIndex(where: { $0 == 10 || $0 == 13 }) else { return }
        append(String(decoding: buf[buf.startIndex...end], as: UTF8.self))
        buf.removeSubrange(buf.startIndex...end)
    }

    /// "\n" ends a line; "\r" (a progress bar redrawing itself) ends one that the next replaces.
    private func append(_ s: String) {
        for ch in s {
            if ch == "\n" || ch == "\r\n" {
                addLine(partial, progress: false); partial = ""
            } else if ch == "\r" {
                addLine(partial, progress: true); partial = ""
            } else {
                partial.append(ch)
            }
        }
    }

    private var overwrite = false   // the last line shown is a progress line: the next one replaces it

    private func addLine(_ line: String, progress: Bool) {
        if line.hasPrefix("@done\t") { done.append(URL(fileURLWithPath: String(line.dropFirst(6)))) }
        let p = Self.pretty(line)
        guard !p.trimmingCharacters(in: .whitespaces).isEmpty else {
            if !progress { overwrite = false }
            return
        }
        if overwrite, !lines.isEmpty { lines[lines.count - 1] = p } else { lines.append(p) }
        overwrite = progress
        if lines.count > 500 { lines.removeFirst(lines.count - 500) }
    }

    private static func pretty(_ raw: String) -> String {
        let parts = stripANSI(raw).components(separatedBy: "\t")
        switch parts[0] {
        case "@saved" where parts.count > 2: return "✓ \(parts[1]): \(parts[2])"
        case "@step" where parts.count > 1: return "… \(parts[1])"
        case "@saving" where parts.count > 1: return "Saving \(parts[1])"
        case "@done" where parts.count > 1: return "Done: \(parts[1])"
        case "@session": return ""
        default: return parts.joined(separator: " ")
        }
    }
}

// MARK: - Audio player for saved recordings

@MainActor
final class Player: ObservableObject {
    @Published private(set) var playing = false
    @Published var time: Double = 0
    @Published private(set) var duration: Double = 0
    private var player: AVAudioPlayer?
    private var timer: Timer?

    func load(_ url: URL?) {
        stop()
        player = url.flatMap { try? AVAudioPlayer(contentsOf: $0) }
        player?.prepareToPlay()
        duration = player?.duration ?? 0
        time = 0
    }

    func toggle() {
        guard let p = player else { return }
        if p.isPlaying { p.pause(); playing = false; timer?.invalidate() } else { play() }
    }

    func seek(_ t: Double, play start: Bool) {
        guard let p = player else { return }
        p.currentTime = max(0, min(t, duration))
        time = p.currentTime
        if start && !p.isPlaying { play() }
    }

    private func play() {
        guard let p = player else { return }
        p.play()
        playing = true
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let p = self.player else { return }
                self.time = p.currentTime
                if !p.isPlaying { self.playing = false; self.timer?.invalidate() }
            }
        }
    }

    func stop() {
        player?.stop()
        timer?.invalidate()
        playing = false
    }
}

// MARK: - Root and sidebar

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var env: ShellEnv
    @Environment(\.openWindow) private var openWindow
    @State private var filter = ""

    var body: some View {
        NavigationSplitView {
            Sidebar(filter: $filter)
                .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 340)
        } detail: {
            Group {
                if case .recording(let id) = model.selection, let item = library.items.first(where: { $0.id == id }) {
                    RecordingDetail(item: item)
                } else {
                    RecordPane()
                }
            }
            .background(K.canvas)
        }
        // One sheet for both, so Import can hand straight over to the progress view.
        .sheet(isPresented: Binding(get: { model.tool != nil || model.importing != nil },
                                    set: { if !$0 { model.tool = nil; model.importing = nil } })) {
            if let run = model.tool { ToolSheet(run: run) }
            else if let files = model.importing { ImportSheet(files: files) }
        }
        .dropDestination(for: URL.self) { urls, _ -> Bool in model.offerImport(urls) }
        .onAppear { model.showWindow = { [openWindow] in openWindow(id: "main") } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            library.refresh(env)
        }
    }
}

struct Sidebar: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var rec: Recorder
    @EnvironmentObject private var library: Library
    @Binding var filter: String

    private var groups: [(title: String, items: [RecordingItem])] {
        let cal = Calendar.current
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("EEE d MMM yyyy")
        let shown = filter.isEmpty ? library.items : library.items.filter { $0.title.localizedCaseInsensitiveContains(filter) }
        var out: [(String, [RecordingItem])] = []
        for item in shown {
            let title: String
            if let d = item.date {
                title = cal.isDateInToday(d) ? "Today" : cal.isDateInYesterday(d) ? "Yesterday" : f.string(from: d)
            } else { title = "Other" }
            if out.last?.0 == title { out[out.count - 1].1.append(item) } else { out.append((title, [item])) }
        }
        return out
    }

    var body: some View {
        List(selection: $model.selection) {
            Section {
                RecordRow(meters: rec.meters).tag(SidebarItem.record)
            }
            if library.incomplete > 0 {
                Section {
                    HStack {
                        Label(library.incomplete == 1 ? "1 interrupted recording" : "\(library.incomplete) interrupted recordings",
                              systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                            .foregroundStyle(K.warnText)
                        Spacer()
                        Button("Recover") { model.runTool("Recovering interrupted recordings", ["--recover"]) }
                            .buttonStyle(KButton(.light))
                    }
                }
            }
            ForEach(groups, id: \.title) { g in
                Section(g.title) {
                    ForEach(g.items) { item in
                        ItemRow(item: item).tag(SidebarItem.recording(item.id))
                    }
                }
            }
            if library.items.isEmpty {
                Section("Recordings") {
                    Text("Your recordings will show up here.").font(KFont.body(12)).foregroundStyle(K.secondary)
                }
            }
        }
        .searchable(text: $filter, placement: .sidebar, prompt: "Search recordings")
    }
}

private struct RecordRow: View {
    @EnvironmentObject private var rec: Recorder
    @ObservedObject var meters: Meters
    var body: some View {
        if rec.isActive {
            HStack(spacing: 8) {
                Circle().fill(K.rec).frame(width: 8, height: 8)
                Text(rec.phase == .saving ? "Saving…" : rec.phase == .starting ? "Starting…" : "Recording")
                Spacer()
                if rec.phase == .recording {
                    Text(hms(Int(meters.status?.elapsed ?? 0))).font(KFont.digits(12, .regular)).foregroundStyle(.secondary)
                }
            }
        } else {
            Label("New recording", systemImage: "record.circle")
        }
    }
}

private struct ItemRow: View {
    let item: RecordingItem
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: item.isNote ? "note.text" : "waveform").foregroundStyle(item.isNote ? K.cinnamon : K.sky)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title).lineLimit(1)
                HStack(spacing: 4) {
                    if let d = item.date { Text(d, format: .dateTime.hour().minute()) }
                    if item.files[.transcript] != nil { Text("· transcript") }
                }
                .font(KFont.body(11)).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Record pane: setup → recording → saved

struct RecordPane: View {
    @EnvironmentObject private var rec: Recorder
    var body: some View {
        switch rec.phase {
        case .idle: SetupView().navigationTitle("New recording")
        case .starting, .recording: RecordingView().navigationTitle("")   // the navy band shows the name
        case .saving, .done, .failed: SavingView().navigationTitle(rec.name)
        }
    }
}

struct SetupView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var env: ShellEnv

    var body: some View {
        let o = model.options
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 8) {
                    Eyebrow("New recording")
                    Text("What are you recording?").font(KFont.title(30)).foregroundStyle(K.text)
                    Text("Everything is recorded and transcribed on this Mac. Only the subtitle text goes to Claude, and only for topics and questions.")
                        .font(KFont.body(14)).foregroundStyle(K.secondary).fixedSize(horizontal: false, vertical: true)
                }

                if env.ready && !env.missing.isEmpty { SetupNeeded() }
                CallTile(calls: model.calls)

                HStack(alignment: .top, spacing: 12) {
                    ForEach(Mode.allCases) { m in
                        ModeCard(mode: m, selected: o.mode == m) { model.options.mode = m }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 8) {
                    Kicker("Name")
                    TextField("", text: $model.draftName, prompt: Text(o.mode == .notes ? "notes" : "e.g. standup"))
                        .textFieldStyle(.plain)
                        .font(KFont.body(15))
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(K.tile))
                        .frame(maxWidth: 420)
                }

                section("During the meeting") {
                    ToggleTile(icon: "captions.bubble.fill", accent: K.sky, title: "Live subtitles",
                               detail: "See what's said as it's said, and search it.", isOn: $model.options.subtitles)
                    ToggleTile(icon: "list.bullet.rectangle.fill", accent: K.tealAccent, title: "Topics and decisions",
                               detail: "What's being discussed now, decisions made and key themes, from Claude.", isOn: $model.options.topics)
                    ToggleTile(icon: "sparkles", accent: K.violet, title: "Ask Claude",
                               detail: "Ask about the meeting so far, like “what are the action items?”", isOn: $model.options.ask)
                }

                section("Afterwards") {
                    ToggleTile(icon: "doc.text.fill", accent: K.slate, title: "Transcript",
                               detail: o.mode == .call ? "A full transcript of who said what." : "Always made for \(o.mode == .notes ? "notes" : "in-person meetings").",
                               isOn: o.mode == .call ? $model.options.transcribe : .constant(true), locked: o.mode != .call)
                    ToggleTile(icon: "person.2.wave.2.fill", accent: K.cinnamon, title: "Tell speakers apart",
                               detail: o.mode == .notes ? "Not used for notes."
                                   : o.mode == .inPerson ? "Always on in person: Speaker 1, Speaker 2, …"
                                   : "Label remote voices Them 1, Them 2, … Saving takes longer.",
                               isOn: o.mode == .call ? $model.options.speakers : .constant(o.mode == .inPerson),
                               locked: o.mode != .call) {
                        if o.wantsSpeakers {
                            Picker("People", selection: $model.options.speakerCount) {
                                Text("Work it out").tag(0)
                                ForEach(2...10, id: \.self) { Text("\($0) people").tag($0) }
                            }
                            .labelsHidden().fixedSize()
                        }
                    }
                    ToggleTile(icon: "rectangle.split.2x1.fill", accent: K.blue, title: "Keep separate tracks",
                               detail: o.mode == .call ? "Also save the meeting audio and your mic as their own files." : "Only for online calls.",
                               isOn: o.mode == .call ? $model.options.keepTracks : .constant(false), locked: o.mode != .call)
                }

                section("Microphone") {
                    ToggleTile(icon: "mic.slash.fill", accent: K.slate, title: "Start muted",
                               detail: o.mode == .notes ? "Not used for notes." : "Your track records silence until you unmute.",
                               isOn: o.mode == .notes ? .constant(false) : $model.options.startMuted, locked: o.mode == .notes)
                    ToggleTile(icon: "arrow.triangle.2.circlepath", accent: K.tealAccent, title: "Follow my call's mute",
                               detail: o.mode == .call ? "Mute and unmute along with Zoom, Teams or Google Meet." : "Only for online calls.",
                               isOn: o.mode == .call ? $model.options.muteSync : .constant(false), locked: o.mode != .call)
                    ToggleTile(icon: "wand.and.stars", accent: K.sky, title: "Noise reduction",
                               detail: "Cleans up background noise on the mic track.", isOn: $model.options.denoise)
                }

                if o.wantsSpeakers && !env.diarizationInstalled && env.ready {
                    HStack(spacing: 14) {
                        IconChip(icon: "arrow.down.circle.fill", accent: K.cinnamon)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Telling speakers apart needs an add-on").font(KFont.body(13, .semibold)).foregroundStyle(K.text)
                            Text("A one-time download. Without it, the transcript won't say who spoke.")
                                .font(KFont.body(12)).foregroundStyle(K.secondary)
                        }
                        Spacer()
                        Button("Install add-on") { model.runTool("Installing speaker separation", ["--setup-diarization"]) }
                            .buttonStyle(KButton(.light))
                    }
                    .tile(K.warnBg, padding: 16)
                }

                if (o.topics || o.ask) && env.ready && !env.hasClaudeAccess {
                    HStack(spacing: 14) {
                        IconChip(icon: "key.fill", accent: K.violet)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Topics and Ask Claude need a Claude account").font(KFont.body(13, .semibold)).foregroundStyle(K.text)
                            Text("Add a Claude API key in Settings, or switch these two off. Everything else works without it.")
                                .font(KFont.body(12)).foregroundStyle(K.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        SettingsLink { Text("Open Settings") }.buttonStyle(KButton(.light))
                    }
                    .tile(K.panel, padding: 16)
                }

                HStack(alignment: .center, spacing: 20) {
                    Button { model.start() } label: {
                        Label("Start recording", systemImage: "record.circle.fill")
                    }
                    .buttonStyle(KButton(.filled, large: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(!env.ready || !env.scriptExists || !env.missing.isEmpty)

                    Button { model.pickImport() } label: {
                        Label("Import a file…", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(KButton(.light, large: true))
                    .help("Transcribe a recording you already have. You can also drop audio files on this window.")
                    .disabled(!env.ready || !env.scriptExists || !env.missing.isEmpty || model.toolBusy)

                    if !env.ready {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Loading your shell settings…").font(KFont.body(12)).foregroundStyle(K.secondary)
                        }
                    } else if !env.scriptExists {
                        Text("Can't find record-meeting in \(env.repo.path).").font(KFont.body(12)).foregroundStyle(K.warnText)
                    } else {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("The same as typing this in Terminal:").font(KFont.body(11)).foregroundStyle(K.secondary)
                            Text((["rec"] + o.arguments(name: model.draftName.replacingOccurrences(of: " ", with: "-"))).joined(separator: " "))
                                .font(KFont.mono(12)).foregroundStyle(K.accent).textSelection(.enabled)
                        }
                    }
                }
            }
            .padding(.horizontal, 40)
            .padding(.vertical, 32)
            .frame(maxWidth: 860, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Kicker(title)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], alignment: .leading, spacing: 12) {
                content()
            }
        }
    }
}

private struct ModeCard: View {
    let mode: Mode
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    IconChip(icon: mode.icon, accent: mode.accent, size: 36)
                    Spacer()
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 17))
                        .foregroundStyle(selected ? K.fill : K.secondary.opacity(0.4))
                }
                Text(mode.title).font(KFont.body(15, .semibold)).foregroundStyle(K.text)
                Text(mode.detail).font(KFont.body(12)).foregroundStyle(K.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 140, maxHeight: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(selected ? K.lightFill : K.tile))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(selected ? K.fill : .clear, lineWidth: 1.5))
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.2), value: selected)
    }
}

struct ToggleTile<Accessory: View>: View {
    let icon: String
    let accent: Color
    let title: String
    let detail: String
    @Binding var isOn: Bool
    var locked = false
    @ViewBuilder var accessory: () -> Accessory

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            IconChip(icon: icon, accent: accent)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(KFont.body(13, .semibold)).foregroundStyle(K.text)
                Text(detail).font(KFont.body(12)).foregroundStyle(K.secondary).fixedSize(horizontal: false, vertical: true)
                accessory().padding(.top, 4)
            }
            Spacer(minLength: 8)
            Toggle("", isOn: $isOn).toggleStyle(.switch).labelsHidden().controlSize(.small).disabled(locked)
        }
        .tile(padding: 14)
        .frame(maxHeight: .infinity, alignment: .top)
        .opacity(locked && !isOn ? 0.6 : 1)
        .contentShape(Rectangle())
        .onTapGesture { if !locked { isOn.toggle() } }
    }
}

extension ToggleTile where Accessory == EmptyView {
    init(icon: String, accent: Color, title: String, detail: String, isOn: Binding<Bool>, locked: Bool = false) {
        self.init(icon: icon, accent: accent, title: title, detail: detail, isOn: isOn, locked: locked) { EmptyView() }
    }
}

// MARK: - While recording

struct RecordingView: View {
    @EnvironmentObject private var rec: Recorder

    var body: some View {
        let side = rec.options.topics || rec.options.ask
        VStack(spacing: 0) {
            StatusBand(meters: rec.meters)
            Alerts(meters: rec.meters)
            if rec.phase == .starting {
                StartingView()
            } else {
                HStack(alignment: .top, spacing: 16) {
                    VStack(spacing: 16) {
                        AudioTile(meters: rec.meters)
                        if rec.options.subtitles { SubtitlesTile(meters: rec.meters) }
                        if !side { BookmarksTile(meters: rec.meters, grows: !rec.options.subtitles) }
                    }
                    if side {
                        VStack(spacing: 16) {
                            if rec.options.topics { TopicsTile() }
                            if rec.options.ask { AskTile() }
                            BookmarksTile(meters: rec.meters, grows: !rec.options.ask)
                        }
                        .frame(width: 360)
                    }
                }
                .padding(16)
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
        .overlay(alignment: .bottom) { Toast(meters: rec.meters) }
    }
}

private struct StartingView: View {
    @EnvironmentObject private var rec: Recorder
    var body: some View {
        VStack(spacing: 14) {
            ProgressView()
            Text("Getting ready…").font(KFont.title(20)).foregroundStyle(K.text)
            Text(rec.output.last ?? "Starting the capture")
                .font(KFont.body(12)).foregroundStyle(K.secondary).lineLimit(2).multilineTextAlignment(.center)
            Text("If macOS asks for access to the microphone or to screen and system audio recording, allow it.")
                .font(KFont.body(12)).foregroundStyle(K.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct RecDot: View {
    let active: Bool
    @State private var pulse = false
    var body: some View {
        Circle()
            .fill(K.rec)
            .frame(width: 12, height: 12)
            .opacity(active && pulse ? 0.35 : 1)
            .animation(active ? .easeInOut(duration: 0.9).repeatForever(autoreverses: true) : .default, value: pulse)
            .onAppear { pulse = true }
    }
}

/// The navy band: time, name, and the main controls.
private struct StatusBand: View {
    @EnvironmentObject private var rec: Recorder
    @EnvironmentObject private var bus: Bus
    @ObservedObject var meters: Meters

    var body: some View {
        let s = meters.status
        let muted = s?.muted ?? rec.options.startMuted
        HStack(spacing: 18) {
            RecDot(active: rec.phase == .recording)
            VStack(alignment: .leading, spacing: 1) {
                Eyebrow(rec.phase == .starting ? "Starting" : muted ? "Recording · mic muted" : "Recording", color: K.onNavy)
                Text(hms(Int(s?.elapsed ?? 0))).font(KFont.digits(26)).foregroundStyle(.white)
            }
            Rectangle().fill(.white.opacity(0.18)).frame(width: 1, height: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text(rec.name).font(KFont.title(18)).foregroundStyle(.white).lineLimit(1)
                Text(features).font(KFont.body(12)).foregroundStyle(K.onNavy).lineLimit(1)
            }
            Spacer(minLength: 12)
            if rec.phase == .recording {
                Button { rec.send("mute toggle") } label: {
                    Label(muted ? "Unmute" : "Mute", systemImage: muted ? "mic.slash.fill" : "mic.fill")
                }
                .buttonStyle(KButton(muted ? .danger : .onDark))
                .help("Mute or unmute your mic in the recording (⇧⌘M)")
                Button { bus.bookmark += 1 } label: { Label("Bookmark", systemImage: "bookmark.fill") }
                    .buttonStyle(KButton(.onDark))
                    .help("Mark this moment (⌘B)")
            }
            Button { rec.stop() } label: {
                Label(rec.phase == .starting ? "Cancel" : "Stop and save", systemImage: rec.phase == .starting ? "xmark" : "stop.fill")
            }
            .buttonStyle(KButton(.white))
            .help("Stop recording and save (⌘.)")
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
        // Not under the toolbar: there the navy would tint the glass sidebar too.
        .background(K.navy, ignoresSafeAreaEdges: [])
    }

    private var features: String {
        let o = rec.options
        var f = [o.mode.title]
        if o.topics { f.append("topics") }
        if o.ask { f.append("ask Claude") }
        if o.subtitles && !o.topics && !o.ask { f.append("subtitles") }
        if o.transcribe || o.mode != .call { f.append("transcript") }
        return f.joined(separator: " · ")
    }
}

private struct Banner<Actions: View>: View {
    enum Tone { case danger, warn, info }
    let tone: Tone
    let icon: String
    let text: String
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 14, weight: .semibold)).foregroundStyle(fg)
            Text(text).font(KFont.body(13, .medium)).foregroundStyle(fg).fixedSize(horizontal: false, vertical: true)
            Spacer()
            actions()
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 10)
        .background(bg)
    }
    private var fg: Color { tone == .danger ? K.rec : tone == .warn ? K.warnText : K.accent }
    private var bg: Color { tone == .danger ? K.dangerBg : tone == .warn ? K.warnBg : K.panel }
}

private struct Alerts: View {
    @EnvironmentObject private var rec: Recorder
    @ObservedObject var meters: Meters
    @State private var hideAccessibility = false

    var body: some View {
        if let s = meters.status {
            VStack(spacing: 0) {
                if s.talkingMuted {
                    let inApp = s.sync && s.meetingMuted && !s.meetingApp.isEmpty
                    Banner(tone: .danger, icon: "mic.slash.fill",
                           text: inApp ? "You're talking, but you're muted in \(s.meetingApp). Unmute there and the recorder follows."
                                       : "You're talking, but your mic is muted in the recording.") {
                        if !inApp { Button("Unmute") { rec.send("mute off") }.buttonStyle(KButton(.danger)) }
                    }
                }
                if s.micQuiet >= 60 && !s.muted {
                    Banner(tone: .warn, icon: "exclamationmark.triangle.fill",
                           text: "Your mic has been silent for \(duration(s.micQuiet)). Wrong mic, a hardware mute switch, or disconnected?") {
                        DeviceMenu(title: "Change mic", devices: s.inputs, command: "mic")
                    }
                }
                if s.outQuiet >= 60 && !s.micOnly {
                    Banner(tone: .warn, icon: "speaker.slash.fill",
                           text: "No meeting audio for \(duration(s.outQuiet)). Is the call playing on this Mac?") {
                        Button("Restart capture") { rec.send("restart") }.buttonStyle(KButton(.light))
                    }
                }
                if s.syncLabel.contains("Accessibility") && !hideAccessibility {
                    Banner(tone: .info, icon: "hand.raised.fill",
                           text: "To follow your mute in Zoom, Teams or Meet, allow Meeting Recorder under Accessibility.") {
                        Button("Open Settings") { openSettingsPane("Privacy_Accessibility") }.buttonStyle(KButton(.light))
                        Button { hideAccessibility = true } label: { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(K.secondary)
                    }
                }
            }
            .animation(.easeOut(duration: 0.2), value: s.talkingMuted)
        }
    }
}

private struct Toast: View {
    @ObservedObject var meters: Meters
    var body: some View {
        let m = meters.status?.message ?? ""
        let warn = meters.status?.messageWarn ?? false
        ZStack {
            if !m.isEmpty {
                Text(m)
                    .font(KFont.body(13, .medium))
                    .foregroundStyle(warn ? K.warnText : .white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(warn ? K.warnBg : K.navy))
                    .shadow(color: .black.opacity(0.15), radius: 12, y: 4)   // floating UI: the one place for a shadow
                    .padding(.bottom, 22)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.25), value: m)
    }
}

private struct DeviceMenu: View {
    @EnvironmentObject private var rec: Recorder
    let title: String
    let devices: [CaptureStatus.Device]
    let command: String
    var body: some View {
        Menu {
            ForEach(devices) { d in
                Button { rec.send("\(command) \(d.uid)") } label: {
                    if d.active { Label(d.name, systemImage: "checkmark") } else { Text(d.name) }
                }
            }
        } label: {
            Text(title).font(KFont.body(12, .medium))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(devices.isEmpty)
    }
}

/// Level history as a centred waveform, newest on the right (-60…0 dB).
struct Meter: View {
    let levels: [Double?]
    let color: Color
    var dimmed = false
    var body: some View {
        Canvas { ctx, size in
            let w: CGFloat = 3, gap: CGFloat = 2
            let n = max(1, Int(size.width / (w + gap)))
            let vals = Array(levels.suffix(n))
            var x = size.width - CGFloat(vals.count) * (w + gap)
            for v in vals {
                defer { x += w + gap }
                guard let v else {
                    ctx.fill(Path(ellipseIn: CGRect(x: x + 0.5, y: size.height / 2 - 1, width: 2, height: 2)), with: .color(K.secondary.opacity(0.4)))
                    continue
                }
                let norm = CGFloat(max(0, min(1, (v + 60) / 60)))
                let h = max(2, norm * size.height)
                let c: Color = dimmed ? K.secondary.opacity(0.3) : v >= -1 ? K.rec : v >= -6 ? K.amber : color
                ctx.fill(Path(roundedRect: CGRect(x: x, y: (size.height - h) / 2, width: w, height: h), cornerRadius: 1.5), with: .color(c))
            }
        }
    }
}

private struct AudioTile: View {
    @EnvironmentObject private var rec: Recorder
    @ObservedObject var meters: Meters

    var body: some View {
        if let s = meters.status {
            HStack(alignment: .top, spacing: 28) {
                if !s.micOnly {
                    MeterColumn(title: "Meeting audio", icon: "speaker.wave.2.fill", color: K.teal, levels: s.sysLevels,
                                device: s.output, devices: s.outputs, command: "output",
                                footnote: s.restarting ? "Restarting capture…" : watchText(s.watch), dimmed: false)
                }
                MeterColumn(title: s.inPerson ? "Room mic" : "Your mic", icon: s.muted ? "mic.slash.fill" : "mic.fill", color: K.sky,
                            levels: s.micLevels, device: s.mic, devices: s.inputs, command: "mic",
                            footnote: micText(s), dimmed: s.muted)
                Menu {
                    Button("Restart audio capture") { rec.send("restart") }
                    if !s.micOnly {
                        Toggle("Follow my call's mute", isOn: Binding(get: { s.sync }, set: { rec.send("sync \($0 ? "on" : "off")") }))
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.system(size: 15))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Restart capture, mute sync")
            }
            .tile()
        }
    }

    private func watchText(_ w: String) -> String {
        w.hasSuffix("✓") ? "All sound on this Mac · checked ✓" : "All sound on this Mac is recorded"
    }

    private func micText(_ s: CaptureStatus) -> String {
        if s.inPerson { return "Picks up everyone in the room" }
        if s.micOnly { return "Just you" }
        if s.syncLabel.contains("Accessibility") { return "Mute sync needs Accessibility access" }
        if !s.sync { return "Mute sync is off" }
        return s.meetingApp.isEmpty ? "Follows Zoom, Teams or Meet once a call is found" : "Follows your mute in \(s.meetingApp)"
    }
}

private struct MeterColumn: View {
    let title: String
    let icon: String
    let color: Color
    let levels: [Double?]
    let device: String
    let devices: [CaptureStatus.Device]
    let command: String
    let footnote: String
    let dimmed: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: icon).foregroundStyle(dimmed ? K.rec : color).frame(width: 18)
                Text(title).font(KFont.body(13, .semibold)).foregroundStyle(K.text)
                Spacer()
                if dimmed {
                    Text("MUTED").font(KFont.body(10, .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(K.rec))
                } else {
                    Text(levels.last.flatMap { $0 }.map { String(format: "%.0f dB", $0) } ?? "—")
                        .font(KFont.digits(11, .regular)).foregroundStyle(K.secondary)
                }
            }
            Meter(levels: levels, color: color, dimmed: dimmed).frame(height: 34)
            HStack(spacing: 6) {
                DeviceMenu(title: device.isEmpty ? "Choose…" : device, devices: devices, command: command)
                Spacer(minLength: 0)
            }
            Text(footnote).font(KFont.body(11)).foregroundStyle(K.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct LiveStatusText: View {
    @ObservedObject var meters: Meters
    var body: some View {
        let s = meters.status?.liveStatus ?? ""
        if !s.isEmpty {
            Text(s.replacingOccurrences(of: "subtitles: ", with: "")).font(KFont.body(11)).foregroundStyle(K.secondary).lineLimit(1)
        }
    }
}

func highlighted(_ text: String, _ query: String) -> AttributedString {
    var a = AttributedString(text)
    guard !query.isEmpty else { return a }
    var from = a.startIndex
    while from < a.endIndex, let r = a[from...].range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) {
        a[r].backgroundColor = K.highlight
        from = r.upperBound
    }
    return a
}

private struct SubtitlesTile: View {
    @EnvironmentObject private var rec: Recorder
    @EnvironmentObject private var bus: Bus
    let meters: Meters   // only passed on to LiveStatusText: observing it here would redraw every subtitle 10x a second
    @State private var query = ""
    @State private var match = 0          // index into matches
    @State private var following = true
    @FocusState private var searching: Bool

    private var matches: [Int] {
        query.isEmpty ? [] : rec.subtitles.filter { $0.text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }.map(\.id)
    }

    var body: some View {
        let hits = matches
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Eyebrow("Live subtitles")
                LiveStatusText(meters: meters)
                Spacer()
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(K.secondary)
                    TextField("Search", text: $query)
                        .textFieldStyle(.plain)
                        .frame(width: 150)
                        .focused($searching)
                        .onSubmit { step(-1, hits) }
                        .onExitCommand { query = ""; searching = false }
                    if !query.isEmpty {
                        Text(hits.isEmpty ? "none" : "\(match + 1) of \(hits.count)")
                            .font(KFont.body(11)).foregroundStyle(K.secondary).fixedSize()
                        Button { step(-1, hits) } label: { Image(systemName: "chevron.up") }.buttonStyle(.plain).help("Older match")
                        Button { step(1, hits) } label: { Image(systemName: "chevron.down") }.buttonStyle(.plain).help("Newer match")
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(K.canvas))
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            Rectangle().fill(K.rule).frame(height: 1)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if rec.subtitles.isEmpty {
                            Text("Subtitles show up here a moment after someone speaks.")
                                .font(KFont.body(13)).foregroundStyle(K.secondary).padding(.vertical, 20)
                        }
                        ForEach(rec.subtitles) { s in
                            let prev = s.id > 0 ? rec.subtitles[s.id - 1] : nil
                            SubtitleRow(sub: s, header: prev == nil || prev!.speaker != s.speaker || s.secs - prev!.secs > 60,
                                        query: query, current: !hits.isEmpty && hits[min(match, hits.count - 1)] == s.id)
                                .id(s.id)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 12)
                }
                .onScrollGeometryChange(for: Bool.self) { g in
                    g.contentOffset.y + g.containerSize.height >= g.contentSize.height - 40
                } action: { _, atEnd in
                    following = atEnd
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: rec.subtitles.count) {
                    if following && query.isEmpty { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("end", anchor: .bottom) } }
                }
                .onChange(of: query) {
                    match = max(0, matches.count - 1)
                    if let id = matches.last { proxy.scrollTo(id, anchor: .center) }
                }
                .onChange(of: match) {
                    let h = matches
                    if !h.isEmpty { withAnimation { proxy.scrollTo(h[min(match, h.count - 1)], anchor: .center) } }
                }
                .overlay(alignment: .bottom) {
                    if !following && !rec.subtitles.isEmpty {
                        Button {
                            query = ""
                            withAnimation { proxy.scrollTo("end", anchor: .bottom) }
                        } label: {
                            Label("Back to live", systemImage: "arrow.down")
                        }
                        .buttonStyle(KButton(.filled))
                        .padding(.bottom, 14)
                        .transition(.opacity)
                    }
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(K.tile))
        .frame(maxHeight: .infinity)
        .onChange(of: bus.focusSearch) { searching = true }
    }

    private func step(_ by: Int, _ hits: [Int]) {
        guard !hits.isEmpty else { return }
        match = min(max(0, match + by), hits.count - 1)
    }
}

private struct SubtitleRow: View {
    let sub: Subtitle
    let header: Bool
    let query: String
    let current: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if header {
                HStack(spacing: 8) {
                    Text(sub.speaker).font(KFont.body(12, .semibold)).foregroundStyle(speakerColor(sub.speaker))
                    Text(sub.stamp).font(KFont.digits(11, .regular)).foregroundStyle(K.secondary)
                }
                .padding(.top, 10)
            }
            Text(highlighted(sub.text, query))
                .font(KFont.body(14))
                .foregroundStyle(K.text)
                .lineSpacing(3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 6).fill(current ? K.highlight.opacity(0.45) : .clear))
    }
}

private struct TopicsTile: View {
    @EnvironmentObject private var rec: Recorder
    @State private var collapsed = false

    var body: some View {
        let t = rec.topics
        let has = !(t?.currentTopic ?? "").isEmpty || !(t?.themes ?? []).isEmpty
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Eyebrow("Now")
                if let u = t?.updated, u > 0 {
                    TimelineView(.periodic(from: .now, by: 5)) { _ in
                        Text("updated \(duration(max(0, Int(Date().timeIntervalSince1970 - u)))) ago")
                            .font(KFont.body(11)).foregroundStyle(K.secondary)
                    }
                }
                Spacer()
                Button { withAnimation(.easeOut(duration: 0.2)) { collapsed.toggle() } } label: {
                    Image(systemName: collapsed ? "chevron.down" : "chevron.up").foregroundStyle(K.secondary)
                }
                .buttonStyle(.plain)
            }
            if has, let t {
                Text(t.currentTopic.flatMap { $0.isEmpty ? nil : $0 } ?? "—")
                    .font(KFont.title(19)).foregroundStyle(K.text).fixedSize(horizontal: false, vertical: true)
                if !collapsed {
                    let decisions = t.decisions ?? []
                    if !decisions.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Kicker("Decided")
                            ForEach(Array(decisions.suffix(4).enumerated()), id: \.offset) { _, d in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(K.tealText)
                                    Text(d).font(KFont.body(13)).foregroundStyle(K.text).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            if decisions.count > 4 {
                                Text("and \(decisions.count - 4) earlier, saved with the topics")
                                    .font(KFont.body(11)).foregroundStyle(K.secondary)
                            }
                        }
                    }
                    let themes = t.themes ?? []
                    if !themes.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Kicker("Themes")
                            Flow(spacing: 6) {
                                ForEach(Array(themes.enumerated()), id: \.offset) { _, th in
                                    Text(th).font(KFont.body(12, .medium)).foregroundStyle(K.lightText)
                                        .padding(.horizontal, 8).padding(.vertical, 4)
                                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(K.lightFill))
                                }
                            }
                        }
                    }
                }
                if let st = t.status, !st.isEmpty {
                    Text(st).font(KFont.body(11)).foregroundStyle(K.warnText).lineLimit(2)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(t?.status.flatMap { $0.isEmpty ? nil : $0 } ?? "Listening… the first topics come after a little talk.")
                        .font(KFont.body(12)).foregroundStyle(K.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .tile(K.panel)
    }
}

private struct AskTile: View {
    @EnvironmentObject private var rec: Recorder
    @EnvironmentObject private var bus: Bus
    @State private var draft = ""
    @FocusState private var focused: Bool

    private let suggestions = ["What are the action items so far?", "Sum up the last ten minutes", "What has been decided?", "Who is responsible for what?"]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Eyebrow("Ask Claude")
                Spacer()
                Text(rec.askModel).font(KFont.body(11)).foregroundStyle(K.secondary)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if rec.asks.isEmpty {
                            Text("Answers come from the subtitles so far. Try:")
                                .font(KFont.body(12)).foregroundStyle(K.secondary)
                            ForEach(suggestions, id: \.self) { s in
                                Button { rec.ask(s) } label: {
                                    Text(s).font(KFont.body(12, .medium)).multilineTextAlignment(.leading)
                                }
                                .buttonStyle(KButton(.light))
                            }
                        }
                        ForEach(rec.asks) { a in AskRow(item: a).id(a.id) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: rec.asks) {
                    if let id = rec.asks.last?.id { proxy.scrollTo(id, anchor: .bottom) }
                }
            }
            if !rec.askNotice.isEmpty {
                Text(rec.askNotice).font(KFont.body(11)).foregroundStyle(K.warnText).lineLimit(3)
            }
            HStack(spacing: 8) {
                TextField("Ask about the meeting…", text: $draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(KFont.body(13))
                    .lineLimit(1...4)
                    .focused($focused)
                    .onSubmit(send)
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 22)).foregroundStyle(draft.isEmpty ? K.secondary.opacity(0.4) : K.fill)
                }
                .buttonStyle(.plain)
                .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                .help("Ask (Return)")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(K.canvas))
        }
        .tile()
        .frame(maxHeight: .infinity)
        .onChange(of: bus.focusAsk) { focused = true }
    }

    private func send() {
        let q = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        rec.ask(q)
        draft = ""
    }
}

private struct AskRow: View {
    let item: AskItem
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.question).font(KFont.body(13, .semibold)).foregroundStyle(K.accent).fixedSize(horizontal: false, vertical: true)
            if item.answer.isEmpty && !item.done {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Thinking…").font(KFont.body(12)).foregroundStyle(K.secondary)
                }
            } else if !item.answer.isEmpty {
                let answer = item.answer.replacingOccurrences(of: "(?m)^(\\s*)[-*] ", with: "$1• ", options: .regularExpression)
                Text((try? AttributedString(markdown: answer, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                     ?? AttributedString(answer))
                    .font(KFont.body(13))
                    .foregroundStyle(K.text)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !item.status.isEmpty && !item.status.hasPrefix("asking") {
                Text(item.status).font(KFont.body(11)).foregroundStyle(K.warnText)
            }
        }
    }
}

private struct BookmarksTile: View {
    @EnvironmentObject private var rec: Recorder
    @EnvironmentObject private var bus: Bus
    let meters: Meters
    var grows = false
    @State private var draftMs: Int?
    @State private var note = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Eyebrow("Bookmarks")
                Spacer()
                Button { begin() } label: { Label("Add", systemImage: "bookmark") }
                    .buttonStyle(KButton(.light))
                    .disabled(rec.phase != .recording)
            }
            if let ms = draftMs {
                HStack(spacing: 8) {
                    Text(hms(ms / 1000)).font(KFont.digits(12, .medium)).foregroundStyle(K.warnText)
                    TextField("Note (optional), then Return", text: $note)
                        .textFieldStyle(.plain)
                        .focused($focused)
                        .onSubmit(save)
                        .onExitCommand { draftMs = nil }
                    Button("Save", action: save).buttonStyle(KButton(.filled))
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(K.canvas))
            }
            if rec.bookmarks.isEmpty && draftMs == nil {
                Text("Mark a moment (⌘B) to find it later in the transcript.").font(KFont.body(12)).foregroundStyle(K.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(rec.bookmarks.reversed()) { b in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: "bookmark.fill").font(.system(size: 10)).foregroundStyle(K.warnText)
                            Text(hms(b.ms / 1000)).font(KFont.digits(12, .regular)).foregroundStyle(K.secondary)
                            Text(b.note.isEmpty ? "—" : b.note).font(KFont.body(13)).foregroundStyle(K.text)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: grows ? .infinity : 120)
            .fixedSize(horizontal: false, vertical: !grows)
        }
        .tile()
        .frame(maxHeight: grows ? .infinity : nil, alignment: .top)
        .onChange(of: bus.bookmark) { begin() }
    }

    private func begin() {
        guard rec.phase == .recording else { return }
        if draftMs == nil { draftMs = rec.elapsedMs; note = "" }
        focused = true
    }

    private func save() {
        guard let ms = draftMs else { return }
        rec.bookmark(at: ms, note: note)
        draftMs = nil
        note = ""
    }
}

// MARK: - Saving, saved, failed

struct SavingView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var rec: Recorder

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                switch rec.phase {
                case .saving: saving
                case .done: done
                default: failed
                }
            }
            .padding(.horizontal, 40)
            .padding(.vertical, 36)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private func header(_ eyebrow: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Eyebrow(eyebrow)
            Text(rec.name).font(KFont.title(30)).foregroundStyle(K.text)
            Text(text).font(KFont.body(14)).foregroundStyle(K.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var saving: some View {
        header("Saving", "This takes a minute or two, longer with speakers told apart. You can close the window: saving carries on.")
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(rec.steps.enumerated()), id: \.offset) { i, s in
                HStack(spacing: 10) {
                    if i == rec.steps.count - 1 { ProgressView().controlSize(.small).frame(width: 16) }
                    else { Image(systemName: "checkmark").foregroundStyle(K.tealText).frame(width: 16) }
                    Text(s.prefix(1).uppercased() + s.dropFirst()).font(KFont.body(13)).foregroundStyle(K.text)
                }
            }
            if rec.steps.isEmpty {
                HStack(spacing: 10) { ProgressView().controlSize(.small); Text("Finishing the recording").font(KFont.body(13)) }
            }
        }
        .tile(K.panel)
        if !rec.saved.isEmpty { files }
    }

    @ViewBuilder private var done: some View {
        let folder = Demo.active ? "~/Recordings/Meetings" : (rec.savedBase?.deletingLastPathComponent().path ?? "").replacingOccurrences(of: NSHomeDirectory(), with: "~")
        header("Saved", "Saved to \(folder).")
        files
        HStack(spacing: 12) {
            if let base = rec.savedBase {
                Button {
                    rec.reset()
                    model.show(base)
                } label: { Label("Open recording", systemImage: "doc.text.magnifyingglass") }
                    .buttonStyle(KButton(.filled, large: true))
            }
            Button { rec.reset() } label: { Label("New recording", systemImage: "plus") }
                .buttonStyle(KButton(.light, large: true))
            Button { NSWorkspace.shared.activateFileViewerSelecting(rec.saved.map(\.url)) } label: { Label("Show in Finder", systemImage: "folder") }
                .buttonStyle(KButton(.light, large: true))
        }
    }

    private var files: some View {
        VStack(spacing: 8) {
            ForEach(rec.saved) { f in
                Button { NSWorkspace.shared.open(f.url) } label: {
                    HStack(spacing: 12) {
                        IconChip(icon: icon(forSaved: f.label), accent: f.label == "capture log" ? K.cinnamon : K.sky)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(f.label.prefix(1).uppercased() + f.label.dropFirst()).font(KFont.body(13, .semibold)).foregroundStyle(K.text)
                            Text(f.url.lastPathComponent).font(KFont.mono(11)).foregroundStyle(K.secondary).lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "arrow.up.right").foregroundStyle(K.accent)
                    }
                    .tile(padding: 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder private var failed: some View {
        let log = rec.output.joined(separator: "\n")
        let permissions = log.contains("Failed to start capture")
        let nothing = rec.saved.isEmpty && log.contains("Nothing was recorded")
        header(permissions ? "Needs permission" : nothing ? "Nothing recorded" : "Something went wrong",
               permissions ? "macOS hasn't let Meeting Recorder record yet. Allow it under Screen & System Audio Recording and Microphone in System Settings, then quit and reopen the app."
               : nothing ? "No audio came through, so there's nothing to save."
               : log.contains("Raw audio is safe") ? "The audio is safe. Fix the problem below, then recover the recording." : "Here's what record-meeting said:")
        if permissions {
            HStack(spacing: 12) {
                Button("Screen & System Audio Recording…") { openSettingsPane("Privacy_ScreenCapture") }.buttonStyle(KButton(.light))
                Button("Microphone…") { openSettingsPane("Privacy_Microphone") }.buttonStyle(KButton(.light))
            }
        }
        if !log.isEmpty {
            ScrollView {
                Text(log).font(KFont.mono(11)).foregroundStyle(K.text).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 280)
            .tile(padding: 16)
        }
        if !rec.saved.isEmpty { files }
        HStack(spacing: 12) {
            Button { rec.reset() } label: { Label("Back", systemImage: "chevron.left") }.buttonStyle(KButton(.filled, large: true))
            if log.contains("--recover") {
                Button { rec.reset(); model.runTool("Recovering interrupted recordings", ["--recover"]) } label: {
                    Label("Recover", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(KButton(.light, large: true))
            }
        }
    }
}

// MARK: - A saved recording

struct RecordingDetail: View {
    let item: RecordingItem
    @StateObject private var player = Player()
    @State private var tab = FileKind.transcript
    @State private var text = ""
    @State private var rows: [StampedText.Row] = []   // parsed once per file, not on every playback tick

    private var tabs: [FileKind] { FileKind.readable.filter { item.files[$0] != nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Eyebrow((item.date.map { $0.formatted(date: .complete, time: .shortened) } ?? "Recording") + (item.isNote ? " · Note" : ""))
                Text(item.title).font(KFont.title(28)).foregroundStyle(K.text).lineLimit(2)
            }
            if item.files[.audio] != nil {
                PlayerBar(player: player).tile(K.panel, padding: 14)
            }
            HStack {
                if tabs.count > 1 {
                    Picker("", selection: $tab) {
                        ForEach(tabs) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                Spacer()
                Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .buttonStyle(KButton(.light)).disabled(text.isEmpty)
                Button { NSWorkspace.shared.activateFileViewerSelecting(Array(item.files.values)) } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
                .buttonStyle(KButton(.light))
            }
            if tabs.isEmpty {
                Text("There's no transcript for this recording. Turn on Transcript or Live subtitles next time.")
                    .font(KFont.body(13)).foregroundStyle(K.secondary).tile()
            } else {
                ScrollView {
                    if tab == .transcript || tab == .subtitles || tab == .bookmarks {
                        StampedText(rows: rows) { player.seek(Double($0), play: true) }
                    } else {
                        Text(text).font(KFont.body(14)).foregroundStyle(K.text).lineSpacing(4).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .tile()
                .frame(maxHeight: .infinity)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .navigationTitle(item.title)
        .task(id: item.id) {
            player.load(item.files[.audio])
            tab = tabs.first ?? .transcript
            load()
        }
        .onChange(of: tab) { load() }
        .onDisappear { player.stop() }
    }

    private func load() {
        text = item.files[tab].flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        rows = tab == .transcript || tab == .subtitles || tab == .bookmarks ? StampedText.parse(text) : []
    }
}

private struct PlayerBar: View {
    @ObservedObject var player: Player
    var body: some View {
        HStack(spacing: 14) {
            Button { player.toggle() } label: {
                Image(systemName: player.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(K.fill))
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.space, modifiers: [])
            Slider(value: Binding(get: { player.time }, set: { player.seek($0, play: false) }), in: 0...max(player.duration, 1))
                .tint(K.fill)
            Text("\(hms(Int(player.time))) / \(hms(Int(player.duration)))")
                .font(KFont.digits(12, .regular)).foregroundStyle(K.secondary).fixedSize()
        }
    }
}

/// Transcript / subtitle text with "[00:01:02] Speaker: …" lines; click a time to play from there.
private struct StampedText: View {
    struct Row: Identifiable {
        let id: Int
        let secs: Int?
        let stamp: String
        let speaker: String
        var text: String
    }
    let rows: [Row]
    let seek: (Int) -> Void

    private static let labels: Set<String> = ["You", "Them", "Room", "Speaker", "★"]

    static func parse(_ text: String) -> [Row] {
        var out: [Row] = []
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if let (secs, stamp, rest) = parseStamped(line) {
                var speaker = "", body = rest
                if let c = rest.range(of: ": ") {
                    let s = String(rest[..<c.lowerBound])
                    if let first = s.split(separator: " ").first, labels.contains(String(first)), s.split(separator: " ").count <= 2 {
                        speaker = s; body = String(rest[c.upperBound...])
                    }
                }
                out.append(Row(id: out.count, secs: secs, stamp: stamp, speaker: speaker, text: body))
            } else if raw.hasPrefix(" "), let last = out.last, last.secs != nil {
                out[out.count - 1].text = last.text + " " + line   // continuation of the previous line
            } else {
                out.append(Row(id: out.count, secs: nil, stamp: "", speaker: "", text: line))
            }
        }
        return out
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { r in
                let prev = r.id > 0 ? rows[r.id - 1] : nil
                if let secs = r.secs {
                    VStack(alignment: .leading, spacing: 2) {
                        if prev?.speaker != r.speaker || prev?.secs == nil || r.speaker.isEmpty {
                            HStack(spacing: 8) {
                                if !r.speaker.isEmpty {
                                    Text(r.speaker).font(KFont.body(12, .semibold)).foregroundStyle(speakerColor(r.speaker))
                                }
                                Button { seek(secs) } label: {
                                    Label(r.stamp, systemImage: "play.fill").labelStyle(.titleAndIcon)
                                        .font(KFont.digits(11, .regular)).foregroundStyle(K.accent)
                                }
                                .buttonStyle(.plain)
                                .help("Play from here")
                            }
                            .padding(.top, 10)
                        }
                        Text(r.text).font(KFont.body(14)).foregroundStyle(K.text).lineSpacing(3).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    Text(r.text).font(KFont.body(13, .semibold)).foregroundStyle(K.secondary).padding(.top, 10)
                }
            }
        }
    }
}

// MARK: - Sheets, settings, menus

// MARK: - Importing audio files (record-meeting --import)

struct ImportOptions: Codable, Equatable {
    var notes = false
    var speakers = false
    var speakerCount = 0      // 0 = work it out
    var denoise = false
}

struct ImportSheet: View {
    let files: [URL]
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var env: ShellEnv
    @State private var o: ImportOptions = UserDefaults.standard.data(forKey: "importOptions")
        .flatMap { try? JSONDecoder().decode(ImportOptions.self, from: $0) } ?? ImportOptions()
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Eyebrow("Import")
                Text(files.count == 1 ? "Transcribe this recording" : "Transcribe \(files.count) recordings")
                    .font(KFont.title(22)).foregroundStyle(K.text)
                Text("Each file is copied into your recordings and transcribed on this Mac. The original stays where it is.")
                    .font(KFont.body(12)).foregroundStyle(K.secondary).fixedSize(horizontal: false, vertical: true)
            }

            if files.count == 1 {
                VStack(alignment: .leading, spacing: 6) {
                    Kicker("Name")
                    TextField("", text: $name, prompt: Text(files[0].deletingPathExtension().lastPathComponent))
                        .textFieldStyle(.plain).font(KFont.body(14)).padding(10)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(K.tile))
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(files, id: \.self) { f in
                            Label(f.lastPathComponent, systemImage: "waveform").font(KFont.body(12)).foregroundStyle(K.text)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 96)
                .tile(padding: 12)
            }

            Picker("Save as", selection: $o.notes) {
                Text("Meeting").tag(false)
                Text("Note").tag(true)
            }
            .pickerStyle(.segmented).fixedSize()

            VStack(spacing: 10) {
                ToggleTile(icon: "person.2.wave.2.fill", accent: K.cinnamon, title: "Tell speakers apart",
                           detail: o.notes ? "Not used for notes." : "Label the voices Speaker 1, Speaker 2, … Takes about as long as the recording.",
                           isOn: o.notes ? .constant(false) : $o.speakers, locked: o.notes) {
                    if o.speakers && !o.notes {
                        HStack(spacing: 10) {
                            Picker("People", selection: $o.speakerCount) {
                                Text("Work it out").tag(0)
                                ForEach(2...10, id: \.self) { Text("\($0) people").tag($0) }
                            }
                            .labelsHidden().fixedSize()
                            if !env.diarizationInstalled {
                                Text("Needs the speaker add-on").font(KFont.body(11)).foregroundStyle(K.warnText)
                                Button("Install") { model.importing = nil; model.runTool("Installing speaker separation", ["--setup-diarization"]) }
                                    .buttonStyle(KButton(.light))
                            }
                        }
                    }
                }
                ToggleTile(icon: "wand.and.stars", accent: K.sky, title: "Noise reduction",
                           detail: "Clean up background hiss and hum first. Leave off for recordings that already sound clean.",
                           isOn: $o.denoise)
            }

            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button("Cancel") { model.importing = nil }.buttonStyle(KButton(.light)).keyboardShortcut(.cancelAction)
                Button("Transcribe") {
                    if let data = try? JSONEncoder().encode(o) { UserDefaults.standard.set(data, forKey: "importOptions") }
                    var n = name.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "/", with: "-")
                    while n.hasPrefix("-") { n.removeFirst() }
                    model.runImport(files, o, name: n)
                }
                .buttonStyle(KButton(.filled)).keyboardShortcut(.defaultAction)
                .disabled(!env.ready || !env.scriptExists || !env.missing.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 560)
        .frame(minHeight: 440)
    }
}

struct ToolSheet: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var run: ToolRun
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                if run.running { ProgressView().controlSize(.small) }
                else { Image(systemName: run.code == 0 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(run.code == 0 ? K.tealText : K.warnText) }
                Text(run.title).font(KFont.title(20)).foregroundStyle(K.text)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(run.lines.enumerated()), id: \.offset) { i, l in
                            Text(l).font(KFont.mono(11)).foregroundStyle(K.text).textSelection(.enabled).id(i)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: run.lines.count) { proxy.scrollTo(run.lines.count - 1, anchor: .bottom) }
            }
            .tile(padding: 14)
            HStack {
                Spacer()
                Button(run.running ? "Hide" : "Done") { model.tool = nil }.buttonStyle(KButton(.filled)).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 620, height: 420)
    }
}

struct SettingsView: View {
    @EnvironmentObject private var env: ShellEnv
    @AppStorage("topicsEngine") private var topicsEngine = ""
    @AppStorage("topicsModel") private var topicsModel = ""
    @AppStorage("askModel") private var askModel = ""
    @AppStorage("transcribeEngine") private var transcribeEngine = ""
    @AppStorage("awsProfile") private var awsProfile = ""
    @AppStorage("keepFillers") private var keepFillers = false
    @AppStorage(CallWatcher.enabledKey) private var offerToRecord = true
    @State private var openAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError = ""
    @State private var apiKey = ""
    @State private var keyVersion = 0

    var body: some View {
        Form {
            Section {
                HStack {
                    SecureField("Claude API key", text: $apiKey, prompt: Text(Keychain.apiKey == nil ? "sk-ant-…" : "saved"))
                    Button(Keychain.apiKey == nil ? "Save" : "Replace") { Keychain.apiKey = apiKey; apiKey = ""; keyVersion += 1 }
                        .disabled(apiKey.trimmingCharacters(in: .whitespaces).isEmpty)
                    if Keychain.apiKey != nil {
                        Button("Remove") { Keychain.apiKey = nil; keyVersion += 1 }
                    }
                }
                .id(keyVersion)
                Link("Get an API key at console.anthropic.com", destination: URL(string: "https://console.anthropic.com/settings/keys")!)
                    .font(.caption)
                Picker("Claude runs on", selection: $topicsEngine) {
                    Text("Shell default (\(env.vars["TOPICS_ENGINE"] ?? "bedrock"))").tag("")
                    Text("Amazon Bedrock (AWS login)").tag("bedrock")
                    Text("Claude API key").tag("anthropic")
                    Text("This Mac (topics only)").tag("local")
                }
                Picker("Topics model", selection: $topicsModel) {
                    Text("Default (\(env.vars["TOPICS_MODEL"] ?? "haiku"))").tag("")
                    Text("Haiku: fast").tag("haiku")
                    Text("Sonnet: more careful").tag("sonnet")
                }
                Picker("Questions model", selection: $askModel) {
                    Text("Default (\(env.vars["ASK_MODEL"] ?? "sonnet"))").tag("")
                    Text("Sonnet").tag("sonnet")
                    Text("Haiku: faster, cheaper").tag("haiku")
                }
                TextField("AWS profile", text: $awsProfile, prompt: Text(env.vars["AWS_PROFILE"] ?? "default"))
            } header: {
                Text("Claude: topics and questions")
            } footer: {
                Text("Only the subtitle text is sent, never audio. With a key saved here, Claude runs through the Claude API. Without one: Amazon Bedrock with your AWS login, or ANTHROPIC_API_KEY from your shell.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Transcription") {
                Picker("Engine", selection: $transcribeEngine) {
                    Text("Default (\(env.vars["TRANSCRIBE_ENGINE"] ?? "parakeet"))").tag("")
                    Text("Parakeet: fast, 25 European languages").tag("parakeet")
                    Text("Whisper: any language, slower").tag("whisper")
                }
                Toggle("Keep “um” and “uh”", isOn: $keepFillers)
                Button("Edit spelling fixes (names, jargon)…") { openVocab() }
            }
            Section {
                Toggle("Offer to record when a call starts", isOn: $offerToRecord)
                    .onChange(of: offerToRecord) { AppModel.shared.calls.enabledChanged() }
                Toggle("Open at login", isOn: $openAtLogin)
                    .onChange(of: openAtLogin) { setOpenAtLogin(openAtLogin) }
                if !loginError.isEmpty { Text(loginError).font(.caption).foregroundStyle(K.warnText) }
            } header: {
                Text("Calls")
            } footer: {
                Text("When Zoom, Teams, Webex, Slack, FaceTime or a browser starts using the microphone, a notification asks whether to record. Meeting Recorder has to be open to notice, so Open at login helps. Closing the window keeps it running.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Files") {
                LabeledContent("Meetings", value: tilde(env.recordingsDir.path))
                LabeledContent("Notes", value: tilde(env.notesDir.path))
                LabeledContent("Logs", value: "~/Library/Logs/Meeting Recorder")
                LabeledContent("record-meeting", value: tilde(env.script.path))
            }
        }
        .formStyle(.grouped)
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func setOpenAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = ""
        } catch {
            loginError = "Couldn't change this: \(error.localizedDescription). Move Meeting Recorder to Applications and try again."
            openAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    private func tilde(_ p: String) -> String { p.replacingOccurrences(of: NSHomeDirectory(), with: "~") }

    private func openVocab() {
        let url = env.vocabFile
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        NSWorkspace.shared.open(url)
    }
}

struct RecordingCommands: Commands {
    @ObservedObject var model: AppModel
    @ObservedObject var rec: Recorder

    var body: some Commands {
        CommandGroup(replacing: .newItem) {}
        CommandMenu("Recording") {
            Button("Start Recording") { model.start() }
                .keyboardShortcut("r")
                .disabled(rec.isActive)
            Button("Stop and Save") { rec.stop() }
                .keyboardShortcut(".")
                .disabled(!rec.isCapturing)
            Divider()
            Button("Mute or Unmute Mic") { rec.send("mute toggle") }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(rec.phase != .recording)
            Button("Add Bookmark") { model.selection = .record; model.bus.bookmark += 1 }
                .keyboardShortcut("b")
                .disabled(rec.phase != .recording)
            Button("Ask Claude") { model.selection = .record; model.bus.focusAsk += 1 }
                .keyboardShortcut("l")
                .disabled(rec.phase != .recording || !rec.options.ask)
            Button("Search Subtitles") { model.selection = .record; model.bus.focusSearch += 1 }
                .keyboardShortcut("f", modifiers: [.command, .option])
                .disabled(rec.phase != .recording || !rec.options.subtitles)
            Button("Restart Audio Capture") { rec.send("restart") }
                .disabled(rec.phase != .recording)
            Divider()
            Button("Import Audio Files…") { model.pickImport() }
                .keyboardShortcut("i", modifiers: [.command, .shift])
                .disabled(model.toolBusy)
            Button("Recover Interrupted Recordings…") { model.runTool("Recovering interrupted recordings", ["--recover"]) }
            Button("Install Speaker Separation…") { model.runTool("Installing speaker separation", ["--setup-diarization"]) }
            Button("Show Recordings in Finder") { NSWorkspace.shared.open(model.env.recordingsDir) }
        }
    }
}

struct MenuBarLabel: View {
    @ObservedObject var meters: Meters
    let saving: Bool
    var body: some View {
        if saving {
            Image(systemName: "square.and.arrow.down")
        } else {
            Image(systemName: meters.status?.muted == true ? "mic.slash.circle.fill" : "record.circle.fill")
            Text(hms(Int(meters.status?.elapsed ?? 0)))
        }
    }
}

struct MenuBarContent: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var rec: Recorder
    @ObservedObject var meters: Meters
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if rec.phase == .saving {
            Text("Saving \(rec.name)…")
        } else {
            Text("Recording \(rec.name)")
            Button(meters.status?.muted == true ? "Unmute Mic" : "Mute Mic") { rec.send("mute toggle") }
            Button("Add Bookmark") { rec.bookmark(at: rec.elapsedMs, note: "") }
            Divider()
            Button("Stop and Save") { rec.stop() }
        }
        Divider()
        Button("Show Meeting Recorder") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

// MARK: - App icon (drawn, so the build needs no image files)

enum AppIcon {
    static func writeIconset(to dir: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for pt in [16, 32, 128, 256, 512] {
                for scale in [1, 2] {
                    let name = scale == 1 ? "icon_\(pt)x\(pt).png" : "icon_\(pt)x\(pt)@2x.png"
                    try png(pixels: pt * scale).write(to: dir.appendingPathComponent(name))
                }
            }
            return true
        } catch {
            fputs("icon: \(error.localizedDescription)\n", stderr)
            return false
        }
    }

    private static func png(pixels: Int) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        draw(CGFloat(pixels))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:]) ?? Data()
    }

    private static func draw(_ s: CGFloat) {
        // macOS icon grid: an 824/1024 body with a continuous-corner radius.
        let body = CGRect(x: s * 0.098, y: s * 0.098, width: s * 0.804, height: s * 0.804)
        let shape = NSBezierPath(roundedRect: body, xRadius: body.width * 0.225, yRadius: body.width * 0.225)
        NSGradient(starting: NSColor(hex: 0x1077C8), ending: NSColor(hex: 0x003870))?.draw(in: shape, angle: -90)
        // Waveform: white bars, the middle one in Kobo teal.
        let heights: [CGFloat] = [0.22, 0.42, 0.66, 0.86, 0.6, 0.38, 0.2]
        let barW = body.width * 0.068, gap = body.width * 0.042
        let total = CGFloat(heights.count) * barW + CGFloat(heights.count - 1) * gap
        var x = body.midX - total / 2
        for (i, h) in heights.enumerated() {
            let bh = body.height * 0.62 * h
            let r = CGRect(x: x, y: body.midY - bh / 2 - body.height * 0.02, width: barW, height: bh)
            (i == 3 ? NSColor(hex: 0x52C5D0) : NSColor.white).setFill()
            NSBezierPath(roundedRect: r, xRadius: barW / 2, yRadius: barW / 2).fill()
            x += barW + gap
        }
        // Recording dot, top right.
        let d = body.width * 0.15
        let dot = CGRect(x: body.maxX - d - body.width * 0.1, y: body.maxY - d - body.width * 0.1, width: d, height: d)
        NSColor.white.setFill()
        NSBezierPath(ovalIn: dot.insetBy(dx: -d * 0.12, dy: -d * 0.12)).fill()
        NSColor(hex: 0xE5484D).setFill()
        NSBezierPath(ovalIn: dot).fill()
    }
}

// MARK: - Demo mode (screenshots for the README): --demo setup|recording|library|saved [--appearance light|dark]
// Shows made-up data and never starts a recording.

enum Demo {
    static let view: String? = arg("--demo")
    static var active: Bool { view != nil }
    static let dir: URL? = view.map { _ in FileManager.default.temporaryDirectory.appendingPathComponent("meeting-recorder-demo") }

    private static func arg(_ name: String) -> String? {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
        return a[i + 1]
    }

    static let subtitles: [(String, String, String)] = [
        ("00:21:02", "Them", "So the new onboarding flow is in staging now, and the drop-off on step two is down by about a third."),
        ("00:21:11", "Them", "The question is whether we ship it to everyone on Monday or keep it at ten percent for another week."),
        ("00:21:19", "You", "What's the risk if we go to everyone? Is it mostly support load?"),
        ("00:21:24", "Them 2", "Mostly that, yes. The help articles still show the old screens."),
        ("00:21:31", "Them 2", "I can have them updated by Friday if design sends me the final screenshots tomorrow."),
        ("00:21:38", "You", "Okay. Then let's say Monday for everyone, as long as the articles are done."),
        ("00:21:44", "Them", "Agreed. I'll post it in the launch channel after this."),
        ("00:21:52", "Them 2", "One more thing on pricing: the annual plan page still says twelve months free on the trial, which is wrong."),
        ("00:22:01", "You", "Good catch. That should be fourteen days. Can you file that against the website team?"),
        ("00:22:07", "Them 2", "Will do."),
        ("00:22:12", "Them", "Next up is the budget for the conference in March. We have two options for the booth."),
    ]

    @MainActor static func stage(_ m: AppModel) {
        if let a = arg("--appearance") { NSApp.appearance = NSAppearance(named: a == "light" ? .aqua : .darkAqua) }
        guard let dir else { return }
        writeLibrary(dir)
        m.library.refresh(m.env)
        switch view {
        case "recording": m.rec.loadDemo(done: false, dir: dir)
        case "saved": m.rec.loadDemo(done: true, dir: dir)
        case "import":
            m.draftName = "product weekly"
            m.importing = [URL(fileURLWithPath: NSHomeDirectory() + "/Downloads/Zoom recording, client kickoff.mp4")]
        case "library":
            if let item = m.library.items.first(where: { $0.title == "product weekly" }) { m.selection = .recording(item.id) }
        default: m.draftName = "product weekly"
        }
    }

    private static func writeLibrary(_ dir: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: dir)
        try? fm.createDirectory(at: dir.appendingPathComponent("Notes"), withIntermediateDirectories: true)
        let base = dir.appendingPathComponent("2026-12-18_0930_product-weekly")
        writeSilence(to: URL(fileURLWithPath: base.path + ".m4a"), seconds: 1580)
        var transcript = "Bookmarks:\n  [00:21:38] launch decision\n\n"
        transcript += "[00:20:41] Them: Thanks everyone, let's start with the onboarding numbers.\n\n"
        for (t, who, text) in subtitles { transcript += "[\(t)] \(who): \(text)\n\n" }
        transcript.insert(contentsOf: "[00:21:38] ★ Bookmark: launch decision\n\n", at: transcript.range(of: "[00:21:44]")!.lowerBound)
        try? transcript.write(toFile: base.path + ".txt", atomically: true, encoding: .utf8)
        try? subtitles.map { "[\($0.0)] \($0.1): \($0.2)" }.joined(separator: "\n").write(toFile: base.path + ".live.txt", atomically: true, encoding: .utf8)
        try? """
        Themes:
          - New onboarding flow rollout
          - Help articles for the new screens
          - Pricing page errors
          - Conference booth budget

        Decisions:
          [00:21:38] Roll the new onboarding out to everyone on Monday
          [00:22:01] The trial is fourteen days; fix the annual plan page

        Topics:
        [00:20:41] Onboarding drop-off numbers
        [00:21:11] Full rollout or another week at 10%
        [00:21:52] Wrong trial length on the pricing page
        [00:22:12] Conference booth budget
        """.write(toFile: base.path + ".topics.txt", atomically: true, encoding: .utf8)
        for (name, text) in [("2026-12-18_1400_design-review", "[00:00:04] Them: Let's go through the new settings screens.\n"),
                             ("2026-12-17_1100_customer-interview", "[00:00:02] You: Thanks for taking the time to talk to us.\n"),
                             ("2026-12-16_1630_one-to-one", "[00:00:01] Them: How was your week?\n"),
                             ("Notes/2026-12-17_0815_notes", "[00:00:00] Ideas for the quarterly plan.\n")] {
            fm.createFile(atPath: dir.appendingPathComponent(name + ".m4a").path, contents: nil)
            try? text.write(to: dir.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
        }
    }

    private static func writeSilence(to url: URL, seconds: Int) {
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1]
        guard let f = try? AVAudioFile(forWriting: url, settings: settings),
              let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: 16_000 * 10) else { return }
        buf.frameLength = buf.frameCapacity
        for _ in 0..<(seconds / 10) { try? f.write(from: buf) }
    }
}

extension Recorder {
    func loadDemo(done: Bool, dir: URL) {
        name = "product-weekly"
        options = Options()
        if done {
            phase = .done
            let base = dir.appendingPathComponent("2026-12-18_0930_product-weekly")
            savedBase = base
            saved = [("audio", ".m4a"), ("subtitles", ".live.txt"), ("topics", ".topics.txt"), ("transcript", ".txt")]
                .map { SavedFile(label: $0.0, url: URL(fileURLWithPath: base.path + $0.1)) }
            return
        }
        phase = .recording
        subtitles = Demo.subtitles.enumerated().map { i, s in
            let p = s.0.split(separator: ":").compactMap { Int($0) }
            return Subtitle(id: i, secs: p[0] * 3600 + p[1] * 60 + p[2], stamp: s.0, speaker: s.1, text: s.2)
        }
        topics = Topics(currentTopic: "Conference booth budget for March",
                        themes: ["New onboarding rollout", "Help articles", "Pricing page errors", "Conference budget"],
                        decisions: ["Roll the new onboarding out to everyone on Monday", "The trial is fourteen days; fix the annual plan page"],
                        status: "", updated: Date().timeIntervalSince1970 - 8)
        asks = [AskItem(id: 1, question: "What are the action items so far?",
                        answer: "- **Help articles**: update them for the new screens by Friday (needs the final screenshots from design tomorrow).\n- **Launch post**: announce Monday's full rollout in the launch channel.\n- **Pricing page**: file a bug with the website team, the trial is 14 days, not 12 months.",
                        status: "", done: true)]
        askModel = "Claude Sonnet 5.5"
        bookmarks = [Bookmark(ms: 1_298_000, note: "launch decision")]
        var sys: [Double?] = [], mic: [Double?] = []
        var t = 0.0
        func level(_ phase: Double, talking: Bool) -> Double? {
            talking ? -32 + 22 * abs(sin(phase * 1.7)) * (0.6 + 0.4 * sin(phase * 0.31)) : -58 + Double.random(in: 0...4)
        }
        func status() -> CaptureStatus {
            CaptureStatus(elapsed: 1334 + t / 10, muted: false, sync: true, syncLabel: "⇄ synced with Zoom", meetingApp: "Zoom",
                          meetingMuted: false, mic: "MacBook Pro Microphone", output: "AirPods Pro",
                          inputs: [.init(uid: "a", name: "MacBook Pro Microphone", active: true), .init(uid: "b", name: "AirPods Pro", active: false)],
                          outputs: [.init(uid: "c", name: "AirPods Pro", active: true), .init(uid: "d", name: "MacBook Pro Speakers", active: false)],
                          watch: "watchdog ✓", restarting: false, message: "", messageWarn: false, talkingMuted: false,
                          micQuiet: 0, outQuiet: 0, liveStatus: "", bookmarks: 1, micOnly: false, inPerson: false,
                          sysLevels: sys, micLevels: mic)
        }
        for _ in 0..<240 {
            t += 1
            let them = Int(t / 40) % 3 != 1
            sys.append(level(t * 0.9, talking: them))
            mic.append(level(t * 1.1, talking: !them))
        }
        meters.status = status()
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                t += 1
                let them = Int(t / 40) % 3 != 1
                sys.append(level(t * 0.9, talking: them)); sys.removeFirst()
                mic.append(level(t * 1.1, talking: !them)); mic.removeFirst()
                self.meters.status = status()
            }
        }
    }
}
