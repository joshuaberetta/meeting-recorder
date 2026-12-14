// Captures system audio output + a microphone via ScreenCaptureKit (macOS 15+).
// Writes <outdir>/system.caf, <outdir>/mic.caf and <outdir>/offsets (start offsets in ms).
// With --live <url>, posts speech chunks to whisper-server and shows subtitles (log: <outdir>/live.txt).
// Stop with Ctrl-C / SIGINT / SIGTERM.
import AVFoundation
import CoreAudio
import CoreMedia
import Foundation
import ScreenCaptureKit

final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate {
    let outDir: URL
    private var stream: SCStream?
    private var files: [SCStreamOutputType: AVAudioFile] = [:]
    private var firstPTS: [SCStreamOutputType: Double] = [:]
    private let queue = DispatchQueue(label: "capture.audio")
    private var peaks: [SCStreamOutputType: Float] = [:]  // peak since last takeLevels()

    let micUID: String?

    init(outDir: URL, micUID: String?) {
        self.outDir = outDir
        self.micUID = micUID
    }

    func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw NSError(domain: "capture", code: 1, userInfo: [NSLocalizedDescriptionKey: "No display found"])
        }
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.capturesAudio = true
        cfg.captureMicrophone = true
        cfg.microphoneCaptureDeviceID = micUID  // nil = system default input
        cfg.excludesCurrentProcessAudio = true
        cfg.sampleRate = 48_000
        cfg.channelCount = 2
        // We don't want video; keep it as cheap as possible.
        cfg.width = 2
        cfg.height = 2
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)

        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        try s.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type != .screen, sb.isValid else { return }
        let n = CMSampleBufferGetNumSamples(sb)
        guard n > 0,
              let fd = CMSampleBufferGetFormatDescription(sb),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd),
              let format = AVAudioFormat(streamDescription: asbd),
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))
        else { return }
        buf.frameLength = AVAudioFrameCount(n)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sb, at: 0, frameCount: Int32(n), into: buf.mutableAudioBufferList) == noErr
        else { return }

        do {
            if files[type] == nil {
                let name = type == .audio ? "system.caf" : "mic.caf"
                files[type] = try AVAudioFile(
                    forWriting: outDir.appendingPathComponent(name),
                    settings: format.settings,
                    commonFormat: format.commonFormat,
                    interleaved: format.isInterleaved)
                firstPTS[type] = CMTimeGetSeconds(sb.presentationTimeStamp)
            }
            try files[type]?.write(from: buf)
            peaks[type] = max(peaks[type] ?? 0, Self.peak(of: buf))
            live?.feed(buf, from: type)
        } catch {
            fputs("write error (\(type == .audio ? "system" : "mic")): \(error)\n", stderr)
        }
    }

    private static func peak(of buf: AVAudioPCMBuffer) -> Float {
        guard let ch = buf.floatChannelData else { return 0 }
        let frames = Int(buf.frameLength)
        let stride = buf.stride
        var p: Float = 0
        for c in 0..<Int(buf.format.channelCount) {
            // stride handles interleaved data (one pointer, step = channels)
            for i in 0..<frames { p = max(p, abs(ch[c][i * stride])) }
            if buf.format.isInterleaved { break }
        }
        return p
    }

    /// Peak levels since the previous call; nil means no audio buffers arrived.
    func takeLevels() -> (sys: Float?, mic: Float?) {
        queue.sync {
            defer { peaks.removeAll() }
            return (peaks[.audio], peaks[.microphone])
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        meter.stop()
        fputs("capture stopped: \(error.localizedDescription)\n", stderr)
        finish()
        exit(1)
    }

    func stop() async {
        try? await stream?.stopCapture()
        finish()
    }

    private func finish() {
        queue.sync {
            let base = firstPTS.values.min() ?? 0
            let ms = { (t: SCStreamOutputType) in Int(((self.firstPTS[t] ?? base) - base) * 1000) }
            let text = "sys_ms=\(ms(.audio))\nmic_ms=\(ms(.microphone))\n"
            try? text.write(to: outDir.appendingPathComponent("offsets"), atomically: true, encoding: .utf8)
            files.removeAll()  // closes/flushes files
        }
    }
}

// MARK: - Live subtitles (via a running whisper-server)

/// Cuts one source into speech chunks (16 kHz mono) at pauses and posts them to whisper-server.
final class Chunker {
    let speaker: String
    private let owner: LiveTranscriber
    private let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?
    private var samples: [Float] = []
    private var voiced = 0.0, silentRun = 0.0
    private var chunkStart = Date()

    init(speaker: String, owner: LiveTranscriber) { self.speaker = speaker; self.owner = owner }

    func feed(_ buf: AVAudioPCMBuffer) {
        if converter == nil || converter!.inputFormat != buf.format {
            converter = AVAudioConverter(from: buf.format, to: outFmt)
            converter?.downmix = true
        }
        guard let converter else { return }
        let cap = AVAudioFrameCount(Double(buf.frameLength) * 16_000 / buf.format.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: cap) else { return }
        var fed = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buf
        }
        guard err == nil, out.frameLength > 0, let p = out.floatChannelData?[0] else { return }
        let n = Int(out.frameLength)
        if samples.isEmpty { chunkStart = Date() }
        var sum: Float = 0
        for i in 0..<n { samples.append(p[i]); sum += p[i] * p[i] }
        let rmsDB = 10 * log10(max(sum / Float(n), 1e-12))
        let dur = Double(n) / 16_000
        if rmsDB > -45 { voiced += dur; silentRun = 0 } else { silentRun += dur }

        let total = Double(samples.count) / 16_000
        if voiced == 0 && total > 1 {          // pure silence: discard
            reset()
        } else if (total >= 1.5 && silentRun >= 0.5) || total >= 12 {
            if voiced >= 0.3 { owner.submit(samples, speaker: speaker, at: chunkStart) }
            reset()
        }
    }

    private func reset() { samples.removeAll(keepingCapacity: true); voiced = 0; silentRun = 0 }
}

final class LiveTranscriber {
    let url: URL
    let logURL: URL
    let start = Date()
    private let http = DispatchQueue(label: "live.http")
    private var pending = 0                     // touched on main only
    private var chunkers: [SCStreamOutputType: Chunker] = [:]
    // Read by the meter on main:
    private(set) var lines: [(speaker: String, text: String)] = []
    private(set) var status = "subtitles: waiting for speech…"

    init(url: URL, logURL: URL) {
        self.url = url
        self.logURL = logURL
        chunkers[.audio] = Chunker(speaker: "Them", owner: self)
        chunkers[.microphone] = Chunker(speaker: "You", owner: self)
    }

    /// Called on the capture queue.
    func feed(_ buf: AVAudioPCMBuffer, from type: SCStreamOutputType) { chunkers[type]?.feed(buf) }

    func submit(_ samples: [Float], speaker: String, at time: Date) {
        DispatchQueue.main.async {
            if self.pending >= 4 { self.status = "subtitles: lagging, skipped a chunk"; return }
            self.pending += 1
            let wav = Self.wav(samples)
            self.http.async { self.post(wav, speaker: speaker, at: time) }
        }
    }

    private func post(_ wav: Data, speaker: String, at time: Date) {
        let boundary = "b\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
        }
        field("response_format", "json")
        field("temperature", "0.0")
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"c.wav\"\r\nContent-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(wav)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let sem = DispatchSemaphore(value: 0)
        var text: String?
        var failure: String?
        URLSession.shared.uploadTask(with: req, from: body) { data, _, error in
            defer { sem.signal() }
            if let error { failure = error.localizedDescription; return }
            guard let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let t = obj["text"] as? String else { failure = "bad response from whisper-server"; return }
            text = t.trimmingCharacters(in: .whitespacesAndNewlines)
        }.resume()
        sem.wait()

        DispatchQueue.main.async {
            self.pending -= 1
            if let failure { self.status = "subtitles: \(failure)"; return }
            self.status = ""
            guard let text, Self.isSpeech(text) else { return }
            self.lines.append((speaker, text))
            if self.lines.count > 50 { self.lines.removeFirst() }
            let el = Int(time.timeIntervalSince(self.start))
            let stamp = String(format: "[%02d:%02d:%02d]", el / 3600, el / 60 % 60, el % 60)
            if let h = try? FileHandle(forWritingTo: self.logURL) {
                h.seekToEndOfFile()
                h.write("\(stamp) \(speaker): \(text)\n".data(using: .utf8)!)
                try? h.close()
            }
        }
    }

    /// Drop empty output and whisper's non-speech tags like [BLANK_AUDIO] or (music).
    private static func isSpeech(_ t: String) -> Bool {
        let stripped = t.replacingOccurrences(of: #"\[[^\]]*\]|\([^)]*\)|\*[^*]*\*"#, with: "", options: .regularExpression)
        return stripped.rangeOfCharacter(from: .letters) != nil
    }

    private static func wav(_ samples: [Float]) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2)
        d.append("RIFF".data(using: .ascii)!); u32(36 + bytes); d.append("WAVEfmt ".data(using: .ascii)!)
        u32(16); u16(1); u16(1); u32(16_000); u32(32_000); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(bytes)
        for s in samples { u16(UInt16(bitPattern: Int16(max(-1, min(1, s)) * 32767))) }
        return d
    }
}

// MARK: - Device selection (CoreAudio)

struct AudioDev { let id: AudioDeviceID; let uid: String; let name: String }

private func addr(_ sel: AudioObjectPropertySelector,
                  _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}
private let systemObject = AudioObjectID(kAudioObjectSystemObject)

private func deviceString(_ id: AudioDeviceID, _ sel: AudioObjectPropertySelector) -> String? {
    var a = addr(sel)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr, let value else { return nil }
    return value.takeRetainedValue() as String
}

private func channelCount(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> Int {
    var a = addr(kAudioDevicePropertyStreamConfiguration, scope)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw) == noErr else { return 0 }
    let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
    return list.reduce(0) { $0 + Int($1.mNumberChannels) }
}

func audioDevices(_ scope: AudioObjectPropertyScope) -> [AudioDev] {
    var a = addr(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(systemObject, &a, 0, nil, &size) == noErr else { return [] }
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(systemObject, &a, 0, nil, &size, &ids) == noErr else { return [] }
    return ids.compactMap { id in
        guard channelCount(id, scope) > 0,
              let uid = deviceString(id, kAudioDevicePropertyDeviceUID),
              let name = deviceString(id, kAudioObjectPropertyName) else { return nil }
        return AudioDev(id: id, uid: uid, name: name)
    }
}

func defaultDevice(_ sel: AudioObjectPropertySelector) -> AudioDeviceID {
    var a = addr(sel)
    var id = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    AudioObjectGetPropertyData(systemObject, &a, 0, nil, &size, &id)
    return id
}

func setDefaultOutput(_ id: AudioDeviceID) -> Bool {
    var a = addr(kAudioHardwarePropertyDefaultOutputDevice)
    var dev = id
    return AudioObjectSetPropertyData(systemObject, &a, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &dev) == noErr
}

/// Numbered picker; Enter keeps the current default.
func choose(_ title: String, _ devs: [AudioDev], current: AudioDeviceID) -> AudioDev? {
    guard !devs.isEmpty else { return nil }
    fputs("\n\(title)\n", stderr)
    for (i, d) in devs.enumerated() {
        let mark = d.id == current ? "\u{1B}[32m*\u{1B}[0m" : " "
        fputs(" \(mark) \(i + 1)) \(d.name)\n", stderr)
    }
    while true {
        fputs("Choose [Enter = *]: ", stderr)
        guard let line = readLine()?.trimmingCharacters(in: .whitespaces) else { return nil }
        if line.isEmpty { return devs.first { $0.id == current } }
        if let n = Int(line), (1...devs.count).contains(n) { return devs[n - 1] }
        fputs("  enter a number 1-\(devs.count)\n", stderr)
    }
}

// MARK: - Main

var args = Array(CommandLine.arguments.dropFirst())
let noPrompt = args.contains("--no-prompt")
var liveURL: URL? = nil
if let i = args.firstIndex(of: "--live"), i + 1 < args.count {
    liveURL = URL(string: args[i + 1])
    args.removeSubrange(i...(i + 1))
}
guard let outPath = args.first(where: { !$0.hasPrefix("--") }) else {
    fputs("usage: meeting-capture [--no-prompt] [--live <whisper-server inference url>] <output-dir>\n", stderr)
    exit(2)
}
var live: LiveTranscriber? = nil

var micUID: String? = nil
let curIn = defaultDevice(kAudioHardwarePropertyDefaultInputDevice)
let curOut = defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
var micName = audioDevices(kAudioObjectPropertyScopeInput).first { $0.id == curIn }?.name ?? "default"
var outName = audioDevices(kAudioObjectPropertyScopeOutput).first { $0.id == curOut }?.name ?? "default"

if !noPrompt && isatty(STDIN_FILENO) != 0 {
    if let mic = choose("Microphone:", audioDevices(kAudioObjectPropertyScopeInput), current: curIn) {
        micUID = mic.uid
        micName = mic.name
    }
    if let out = choose("Speaker / output (system default):", audioDevices(kAudioObjectPropertyScopeOutput), current: curOut) {
        if out.id != curOut && !setDefaultOutput(out.id) {
            fputs("  couldn't switch output to \(out.name)\n", stderr)
        } else {
            outName = out.name
        }
    }
    fputs("\n", stderr)
}

let recorder = Recorder(outDir: URL(fileURLWithPath: outPath), micUID: micUID)
if let liveURL {
    let log = URL(fileURLWithPath: outPath).appendingPathComponent("live.txt")
    FileManager.default.createFile(atPath: log.path, contents: nil)
    live = LiveTranscriber(url: liveURL, logURL: log)
}

/// Live scrolling level "waveform" for system output and mic, drawn on stderr.
final class Meter {
    private let blocks = Array("▁▂▃▄▅▆▇█")
    private var sys: [Float?] = []
    private var mic: [Float?] = []
    private var timer: DispatchSourceTimer?
    private var drawnLines = 0
    private let start = Date()
    private let tty = isatty(STDERR_FILENO) != 0

    func run() {
        guard tty else { return }
        fputs("\u{1B}[?25l", stderr)  // hide cursor
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: .milliseconds(100))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    func stop() {
        guard tty else { return }
        timer?.cancel()
        timer = nil
        fputs("\u{1B}[?25h\n", stderr)  // show cursor
    }

    private func columns() -> Int {
        var w = winsize()
        return ioctl(STDERR_FILENO, TIOCGWINSZ, &w) == 0 && w.ws_col > 0 ? Int(w.ws_col) : 80
    }

    private func tick() {
        let (s, m) = recorder.takeLevels()
        let width = max(10, columns() - 16)
        sys.append(s); mic.append(m)
        if sys.count > width { sys.removeFirst(sys.count - width) }
        if mic.count > width { mic.removeFirst(mic.count - width) }

        let el = Int(Date().timeIntervalSince(start))
        let clock = String(format: "%02d:%02d:%02d", el / 3600, el / 60 % 60, el % 60)
        var rows = [line("OUT", sys, width), line("MIC", mic, width),
                    " \u{1B}[31m●\u{1B}[0m REC \(clock)   Ctrl-C to stop"]
        if let live {
            let cols = columns() - 1
            let shown = live.lines.suffix(4)
            rows.append("")
            for _ in 0..<(4 - shown.count) { rows.append("") }
            for l in shown {
                let color = l.speaker == "You" ? "36" : "35"
                let txt = String("\(l.speaker): \(l.text)".suffix(max(10, cols - 1)))
                rows.append(" \u{1B}[\(color)m\(txt)\u{1B}[0m")
            }
            rows.append(" \u{1B}[90m\(live.status)\u{1B}[0m")
        }
        var out = drawnLines > 0 ? "\u{1B}[\(drawnLines)A" : ""
        for r in rows { out += "\r\u{1B}[2K" + r + "\n" }
        fputs(out, stderr)
        drawnLines = rows.count
    }

    private func db(_ p: Float) -> Float { p > 0 ? 20 * log10(p) : -120 }

    private func line(_ label: String, _ hist: [Float?], _ width: Int) -> String {
        var bar = String(repeating: " ", count: width - hist.count)
        for v in hist {
            guard let v else { bar += "\u{1B}[90m·\u{1B}[0m"; continue }  // no data
            let d = db(v)
            let idx = Int(((min(max(d, -60), 0) + 60) / 60) * Float(blocks.count - 1))
            let color = d >= -1 ? "31" : d >= -6 ? "33" : "32"
            bar += "\u{1B}[\(color)m\(blocks[idx])\u{1B}[0m"
        }
        let last = hist.last ?? nil
        let tail = last.map { String(format: "%4.0f dB", max(db($0), -99)) } ?? " no data"
        return " \(label) \(bar) \(tail)"
    }
}
let meter = Meter()

var signalSources: [DispatchSourceSignal] = []
for sig in [SIGINT, SIGTERM] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler {
        Task {
            meter.stop()
            await recorder.stop()
            exit(0)
        }
    }
    src.resume()
    signalSources.append(src)
}

Task {
    do {
        try await recorder.start()
        fputs("OUT: all system audio (playing on \(outName))\nMIC: \(micName)\n\n", stderr)
        await MainActor.run { meter.run() }
    } catch {
        fputs("Failed to start capture: \(error.localizedDescription)\n", stderr)
        fputs("Grant Screen & System Audio Recording + Microphone access to your terminal in System Settings > Privacy & Security.\n", stderr)
        exit(1)
    }
}
dispatchMain()
