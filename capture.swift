// Captures system audio output + a microphone via ScreenCaptureKit (macOS 15+).
// Writes <outdir>/system.caf, <outdir>/mic.caf and <outdir>/offsets (start offsets in ms).
// With --live <url>, posts speech chunks to whisper-server and shows subtitles (log: <outdir>/live.txt).
// Mic mute follows Zoom / Teams / Google Meet (needs Accessibility permission); s toggles sync.
// With --mic-only (personal notes), only the mic is captured and there's no mute sync.
// Keys while recording: m = change mic, x = mute mic, o = change output, b = bookmark,
// r = restart capture (keeps the files; also automatic if system audio stalls), q / Ctrl-C = stop.
// With --ask, a asks Claude a question about the meeting so far (answered by ask.py).
// Subtitles scroll like less: ↑/↓ j/k, PgUp/PgDn space, g/G, / search, n/N next/previous match, Esc = live.
// With --control (used by the Meeting Recorder app) there's no TUI: the state goes to <outdir>/status.json
// ten times a second, and commands come in on stdin, one per line (see UI.command). Closing stdin stops.
import AppKit
import ApplicationServices
import AVFoundation
import CoreAudio
import CoreMedia
import Foundation
import ScreenCaptureKit

final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {  // state is guarded by its own queues (see below)
    let outDir: URL
    private var stream: SCStream?
    private let cfg = SCStreamConfiguration()
    private var files: [SCStreamOutputType: AVAudioFile] = [:]
    private var firstPTS: [SCStreamOutputType: Double] = [:]
    private var written: [SCStreamOutputType: Int64] = [:]       // frames written per file
    private var converters: [SCStreamOutputType: AVAudioConverter] = [:]
    private let queue = DispatchQueue(label: "capture.audio")
    private var peaks: [SCStreamOutputType: Float] = [:]  // peak since last takeLevels()
    private(set) var micUID: String?
    private var _micMuted = false          // guarded by `queue`
    var micMuted: Bool {
        get { queue.sync { _micMuted } }
        set { queue.sync { _micMuted = newValue } }
    }

    // Watchdog state, guarded by `queue`.
    private var lastBuffer: [SCStreamOutputType: Double] = [:]   // host time of the last buffer
    private var streamStarted = 0.0                               // host time the current stream started
    private var finished = false
    private var failedConversions: [SCStreamOutputType: Int] = [:]
    private var lastFormat: [SCStreamOutputType: AVAudioFormat] = [:]
    private var audibleAt: [SCStreamOutputType: Double] = [:]    // last buffer with real (pre-mute) signal
    // Restart state, main thread only.
    private(set) var restarting = false
    // Watchdog: its own queue, so a busy TUI can't delay it.
    private let watchQueue = DispatchQueue(label: "capture.watchdog")
    private var watchdog: DispatchSourceTimer?
    private var probe: SystemAudioProbe?           // independent Core Audio tap of the system output
    private var probeOutput: AudioDeviceID = 0
    private var probeUseful = false                 // the tap has heard something this session
    private var streaks: [String: Int] = [:]        // seconds each stall condition has held
    private var attempts: [String: Int] = [:]       // auto restarts per condition since it last cleared
    private var lastTry: [String: Double] = [:]
    private var lastAutoRestart = 0.0
    private(set) var watchStatus = ""               // for the TUI
    private let log: FileHandle?
    private let logLock = NSLock()

    init(outDir: URL, micUID: String?) {
        self.outDir = outDir
        self.micUID = micUID
        let logURL = outDir.appendingPathComponent("capture.log")
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        log = try? FileHandle(forWritingTo: logURL)
        _ = try? log?.seekToEnd()
    }

    private static func hostNow() -> Double { CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock())) }

    /// Append a timestamped line to <outdir>/capture.log (stderr is the TUI, so it can't go there).
    func note(_ s: String) {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        logLock.lock(); defer { logLock.unlock() }
        log?.write(Data("\(f.string(from: Date())) \(s)\n".utf8))
    }

    func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw NSError(domain: "capture", code: 1, userInfo: [NSLocalizedDescriptionKey: "No display found"])
        }
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        cfg.capturesAudio = !micOnly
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
        if !micOnly { try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue) }
        try s.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
        let now = Self.hostNow()
        queue.sync { streamStarted = now }
        note("capture started (mic: \(micUID ?? "system default"))")
        DispatchQueue.main.async { self.startWatchdog() }
    }

    // MARK: restart (manual r key, watchdog, and stream errors share this path)

    /// Replace the SCStream with a fresh one. The open system.caf / mic.caf stay open and the
    /// gap is padded with silence, so the timeline stays aligned and only a second or two is lost.
    /// Call on main.
    func restart(_ why: String, streamDied: Bool = false) {
        guard !stopping, !restarting else { return }
        restarting = true
        note("restarting capture: \(why)")
        ui.flash("\(why) — restarting capture…", warn: true)
        let old = stream
        stream = nil
        Task {
            if !streamDied { try? await old?.stopCapture() }
            var lastError: Error?
            for attempt in 1...3 {
                guard !stopping else { break }
                // If the chosen mic is gone, fall back to the system default.
                if let uid = self.micUID,
                   !audioDevices(kAudioObjectPropertyScopeInput).contains(where: { $0.uid == uid }) {
                    self.micUID = nil
                    self.cfg.microphoneCaptureDeviceID = nil
                }
                do {
                    try await self.start()
                    lastError = nil
                    break
                } catch {
                    lastError = error
                    self.note("restart attempt \(attempt) failed: \(error.localizedDescription)")
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
            let failure = lastError
            await MainActor.run {
                self.restarting = false
                guard !stopping else { return }
                if let lastError = failure {
                    ui.stop()
                    fputs("capture stopped and could not restart: \(lastError.localizedDescription)\n", stderr)
                    self.finish()
                    exit(1)
                }
                ui.flash("Capture restarted")
            }
        }
    }

    /// Runs every second on its own queue and restarts capture when it isn't really capturing:
    /// - no buffers from a source for 3 s (the stream stalled without telling us);
    /// - system audio digitally silent while a Core Audio tap of the same output hears sound
    ///   (ScreenCaptureKit keeps delivering zeros after some output changes; seen 17 Dec);
    /// - without a working tap: system audio exactly zero for 45 s while you're talking;
    /// - the mic delivering exact zeros (real mics never do) for 5 s while not muted.
    /// Each condition is retried with backoff and resets once it clears.
    private func startWatchdog() {
        guard watchdog == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: watchQueue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.checkStall() }
        t.resume()
        watchdog = t
    }

    private func checkStall() {
        let now = Self.hostNow()
        // Keep the tap on the current default output (rebuilt when it changes).
        if !micOnly {
            let out = defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
            if out != probeOutput {   // (a failed tap isn't retried until the output changes)
                probe?.stop()
                probeOutput = out
                probe = SystemAudioProbe(output: out)
                if let e = probe?.error { note("system audio check (Core Audio tap) unavailable: \(e)"); probe = nil }
            }
        }
        // Plain reads of main-thread flags (no main.sync: shutdown may be waiting on this queue).
        let busy = stopping || restarting || stream == nil
        if busy { streaks.removeAll(); return }
        let (started, last, heard, muted) = queue.sync { (streamStarted, lastBuffer, audibleAt, _micMuted) }
        guard now - started > 3 else { return }   // give a fresh stream a moment
        let age = { (t: SCStreamOutputType) in now - max(last[t] ?? 0, started) }
        let quiet = { (t: SCStreamOutputType) in now - max(heard[t] ?? 0, started) }
        let tapHears = probe.map { now - $0.audibleAt < 1.2 } ?? false
        if tapHears { probeUseful = true }

        // holds: the problem is visible this second (must hold `after` s in a row to act).
        // healthy: proof it's fixed, which resets the backoff. (Not just "!holds": the tap goes
        // quiet in every pause, which says nothing about whether the capture works.)
        let micOK = quiet(.microphone) < 1.5, sysOK = quiet(.audio) < 1.2
        var conditions: [(key: String, holds: Bool, healthy: Bool, after: Int, why: String)] = [
            ("mic-stalled", age(.microphone) > 1.5, age(.microphone) < 1.5, 3, "Mic audio stopped arriving"),
            ("mic-zeros", !muted && age(.microphone) < 1.5 && !micOK, micOK, 5, "Mic is delivering pure silence"),
        ]
        if !micOnly {
            conditions += [
                ("sys-stalled", age(.audio) > 1.5, age(.audio) < 1.5, 3, "System audio stopped arriving"),
                ("sys-silent", tapHears && !sysOK, sysOK, 3, "Meeting audio is playing but not being captured"),
                ("sys-zeros", !probeUseful && !sysOK && micOK, sysOK, 45, "No system audio at all for 45 s"),
            ]
        }
        var fire: (String, String)?
        for c in conditions {
            if c.healthy { attempts[c.key] = nil }
            guard c.holds else { streaks[c.key] = nil; continue }
            let n = streaks[c.key, default: 0] + 1
            streaks[c.key] = n
            // Each try needs the problem visible for `after` s in a row; after a try that didn't
            // fix it, wait 30 s, 60 s, then 2 min between tries. Guesses
            // (pure zeros without the tap to confirm, which a silent call or a hardware mute can
            // also produce) get two tries, since each restart costs a second or two of audio.
            let tries = attempts[c.key, default: 0]
            let guess = c.key == "sys-zeros" || c.key == "mic-zeros"
            if guess && tries >= 2 { continue }
            let backoff = tries == 0 ? 0.0 : [30.0, 60, 120][min(tries - 1, 2)]
            if n >= c.after, now - (lastTry[c.key] ?? 0) >= backoff, fire == nil, now - lastAutoRestart > 2 {
                fire = (c.key, c.why)
            }
        }
        let status = probe == nil ? (micOnly ? "" : "watchdog (no tap)") : probeUseful ? "watchdog ✓" : "watchdog"
        DispatchQueue.main.async { self.watchStatus = status }
        guard let (key, why) = fire else { return }
        attempts[key, default: 0] += 1
        lastTry[key] = now
        streaks[key] = 0
        lastAutoRestart = now
        DispatchQueue.main.async { self.restart(why) }
    }

    /// Switch the captured microphone mid-recording (nil = system default).
    func switchMic(to uid: String?) async throws {
        cfg.microphoneCaptureDeviceID = uid
        try await stream?.updateConfiguration(cfg)
        micUID = uid
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type != .screen, sb.isValid, !finished else { return }
        lastBuffer[type] = Self.hostNow()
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
        let pts = CMTimeGetSeconds(sb.presentationTimeStamp)

        do {
            if files[type] == nil {
                let name = type == .audio ? "system.caf" : "mic.caf"
                var settings = format.settings
                settings[AVLinearPCMIsNonInterleaved] = false  // CAF files must be interleaved
                files[type] = try AVAudioFile(
                    forWriting: outDir.appendingPathComponent(name),
                    settings: settings,
                    commonFormat: format.commonFormat,
                    interleaved: format.isInterleaved)
                firstPTS[type] = pts
                written[type] = 0
                writeOffsets()  // early, so a crashed session can still be aligned
            }
            guard let file = files[type], let start = firstPTS[type] else { return }
            let target = file.processingFormat
            // Device switches can change the format (e.g. Bluetooth mic at 16 kHz mono).
            // Muted: keep writing (silence) so the mic track stays on the timeline.
            let muted = type == .microphone && _micMuted
            let rawPeak = Self.peak(of: buf)
            if rawPeak > 0.00003 { audibleAt[type] = Self.hostNow() }   // above -90 dB: real signal
            if muted {
                mutedPeak = max(mutedPeak ?? 0, rawPeak)
                for b in UnsafeMutableAudioBufferListPointer(buf.mutableAudioBufferList) {
                    if let p = b.mData { memset(p, 0, Int(b.mDataByteSize)) }
                }
            }
            if lastFormat[type] != buf.format {
                if lastFormat[type] != nil {
                    note("\(type == .audio ? "system" : "mic") format changed: \(lastFormat[type]!) → \(buf.format)")
                }
                lastFormat[type] = buf.format
            }
            guard let out = buf.format == target ? buf : convert(buf, to: target, for: type) else {
                // Dropped: the silence padding fills the hole once conversion works again.
                let fails = failedConversions[type, default: 0] + 1
                failedConversions[type] = fails
                if fails == 1 || fails % 500 == 0 {
                    let which = type == .audio ? "system" : "mic"
                    note("\(which) audio conversion failed (\(fails)x): \(buf.format) → \(target)")
                    ui.flash("⚠ Couldn't convert \(which) audio (\(fails)x) — press r to restart capture", warn: true)
                }
                converters[type] = nil   // rebuild the converter next time
                return
            }
            failedConversions[type] = 0

            // Keep the file on the real timeline: pad with silence when buffers were missing
            // (device switches, dropouts, apps that stop sending audio while silent).
            let expected = Int64((pts - start) * target.sampleRate)
            let gap = expected - (written[type] ?? 0)
            if gap > Int64(target.sampleRate * 0.1) {
                try writeSilence(frames: min(gap, Int64(target.sampleRate) * 3600), to: file)
                written[type, default: 0] += min(gap, Int64(target.sampleRate) * 3600)
            }
            try file.write(from: out)
            written[type, default: 0] += Int64(out.frameLength)
            peaks[type] = max(peaks[type] ?? 0, muted ? 0 : rawPeak)
            if !muted { live?.feed(buf, from: type) }
        } catch {
            ui.flash("write error (\(type == .audio ? "system" : "mic")): \(error.localizedDescription)")
        }
    }

    private func convert(_ buf: AVAudioPCMBuffer, to target: AVAudioFormat, for type: SCStreamOutputType) -> AVAudioPCMBuffer? {
        if converters[type]?.inputFormat != buf.format {
            converters[type] = AVAudioConverter(from: buf.format, to: target)
        }
        guard let conv = converters[type] else { return nil }
        let cap = AVAudioFrameCount(Double(buf.frameLength) * target.sampleRate / buf.format.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap) else { return nil }
        var fed = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buf
        }
        return err == nil && out.frameLength > 0 ? out : nil
    }

    private func writeSilence(frames: Int64, to file: AVAudioFile) throws {
        let chunk: AVAudioFrameCount = 48_000
        guard let z = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk) else { return }
        z.frameLength = chunk
        for b in UnsafeMutableAudioBufferListPointer(z.mutableAudioBufferList) {
            if let p = b.mData { memset(p, 0, Int(b.mDataByteSize)) }
        }
        var left = frames
        while left > 0 {
            z.frameLength = AVAudioFrameCount(min(Int64(chunk), left))
            try file.write(from: z)
            left -= Int64(z.frameLength)
        }
    }

    /// Peak amplitude 0...1 for float or integer PCM, interleaved or not.
    private static func peak(of buf: AVAudioPCMBuffer) -> Float {
        let frames = Int(buf.frameLength)
        let stride = buf.stride
        let chans = buf.format.isInterleaved ? 1 : Int(buf.format.channelCount)
        let n = buf.format.isInterleaved ? frames * stride : frames
        var p: Float = 0
        if let ch = buf.floatChannelData {
            for c in 0..<chans { for i in 0..<n { p = max(p, abs(ch[c][i])) } }
        } else if let ch = buf.int16ChannelData {
            for c in 0..<chans { for i in 0..<n { p = max(p, abs(Float(ch[c][i])) / 32768) } }
        } else if let ch = buf.int32ChannelData {
            for c in 0..<chans { for i in 0..<n { p = max(p, abs(Float(ch[c][i])) / 2_147_483_648) } }
        }
        return p
    }

    /// Peak levels since the previous call; nil means no audio buffers arrived.
    private var mutedPeak: Float?   // raw mic level while muted (for "you're talking while muted")

    func takeLevels() -> (sys: Float?, mic: Float?, mutedMic: Float?) {
        queue.sync {
            defer { peaks.removeAll(); mutedPeak = nil }
            return (peaks[.audio], peaks[.microphone], mutedPeak)
        }
    }

    private var restarts = 0

    /// The stream died (e.g. the mic device vanished). Restart it; files stay open and
    /// the gap is padded with silence, so the recording stays continuous.
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async {
            guard !stopping, stream === self.stream else { return }   // ignore streams we replaced
            self.restarts += 1
            self.note("stream stopped with error: \(error.localizedDescription)")
            guard self.restarts <= 10 else {
                ui.stop()
                fputs("capture stopped: \(error.localizedDescription)\n", stderr)
                self.finish()
                exit(1)
            }
            self.restart("Capture interrupted (\(error.localizedDescription))", streamDied: true)
        }
    }

    func stop() async {
        await MainActor.run { watchdog?.cancel(); watchdog = nil }
        watchQueue.async { self.probe?.stop(); self.probe = nil }
        try? await stream?.stopCapture()
        finish()
        note("capture stopped")
    }

    /// Seconds since the start of the recording timeline (earliest track start).
    func elapsed() -> Double? {
        let now = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
        return queue.sync { firstPTS.values.min().map { now - $0 } }
    }

    /// Must be called on `queue`.
    private func writeOffsets() {
        let base = firstPTS.values.min() ?? 0
        let ms = { (t: SCStreamOutputType) in Int(((self.firstPTS[t] ?? base) - base) * 1000) }
        let text = "sys_ms=\(ms(.audio))\nmic_ms=\(ms(.microphone))\n"
        try? text.write(to: outDir.appendingPathComponent("offsets"), atomically: true, encoding: .utf8)
    }

    private func finish() {
        queue.sync {
            finished = true    // a stream started by a racing restart must not reopen (overwrite) the files
            writeOffsets()
            files.removeAll()  // closes/flushes files
        }
    }
}

// MARK: - System audio check (Core Audio process tap)

/// Listens to the system output through a Core Audio tap, a separate path from ScreenCaptureKit,
/// only to measure whether sound is playing. If the tap hears sound while the ScreenCaptureKit
/// system track is silent, the capture is broken and gets restarted. Our own process is excluded.
final class SystemAudioProbe {
    private(set) var error: String?
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let lock = NSLock()
    private var _audibleAt = 0.0
    private var _callbacks = 0, _peak: Float = 0
    var audibleAt: Double { lock.lock(); defer { lock.unlock() }; return _audibleAt }
    var stats: (callbacks: Int, peak: Float) { lock.lock(); defer { lock.unlock() }; return (_callbacks, _peak) }

    init(output: AudioDeviceID) {
        guard #available(macOS 14.2, *) else { error = "needs macOS 14.2"; return }
        guard let outUID = deviceString(output, kAudioDevicePropertyDeviceUID) else { error = "no output device"; return }
        var me = AudioObjectID(kAudioObjectUnknown)
        var pid = getpid()
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &me)
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: me == kAudioObjectUnknown ? [] : [me])
        desc.isPrivate = true
        desc.muteBehavior = .unmuted
        var st = AudioHardwareCreateProcessTap(desc, &tapID)
        guard st == noErr else { error = "couldn't create tap (\(st))"; return }
        let agg: [String: Any] = [
            kAudioAggregateDeviceNameKey: "meeting-recorder check",
            kAudioAggregateDeviceUIDKey: "meeting-recorder-check-\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceMainSubDeviceKey: outUID,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID]],
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]],
        ]
        st = AudioHardwareCreateAggregateDevice(agg as CFDictionary, &aggID)
        guard st == noErr else { error = "couldn't create aggregate device (\(st))"; stop(); return }
        st = AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, nil) { [weak self] _, input, _, _, _ in
            guard let self else { return }
            var peak: Float = 0
            for b in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)) {
                guard let p = b.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let n = Int(b.mDataByteSize) / MemoryLayout<Float>.size
                for i in 0..<n { peak = max(peak, abs(p[i])) }
            }
            let t = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
            self.lock.lock()
            self._callbacks += 1
            self._peak = max(self._peak, peak)
            if peak > 0.003 { self._audibleAt = t }   // about -50 dB: actual sound, not dither
            self.lock.unlock()
        }
        guard st == noErr else { error = "couldn't read the tap (\(st))"; stop(); return }
        st = AudioDeviceStart(aggID, procID)
        guard st == noErr else { error = "couldn't start the tap (\(st))"; stop(); return }
    }

    func stop() {
        if aggID != kAudioObjectUnknown {
            if let procID { AudioDeviceStop(aggID, procID); AudioDeviceDestroyIOProcID(aggID, procID) }
            AudioHardwareDestroyAggregateDevice(aggID)
            aggID = AudioObjectID(kAudioObjectUnknown)
        }
        procID = nil
        if tapID != kAudioObjectUnknown {
            if #available(macOS 14.2, *) { AudioHardwareDestroyProcessTap(tapID) }
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    deinit { stop() }
}

// MARK: - Live subtitles (via a running whisper-server)

/// Cuts one source into speech chunks (16 kHz mono) at pauses and posts them to whisper-server.
final class Chunker {
    let speaker: String
    let source: SCStreamOutputType
    private let owner: LiveTranscriber
    private let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?
    private var samples: [Float] = []
    private var voiced = 0.0, silentRun = 0.0
    private var chunkStart = Date()

    init(speaker: String, source: SCStreamOutputType, owner: LiveTranscriber) {
        self.speaker = speaker; self.source = source; self.owner = owner
    }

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
            if voiced >= 0.3 { owner.submit(samples, speaker: speaker, source: source, at: chunkStart) }
            reset()
        }
    }

    private func reset() { samples.removeAll(keepingCapacity: true); voiced = 0; silentRun = 0 }
}

/// live_speakers.py in the diarization venv: one speaker number per speech chunk.
/// Used only on LiveTranscriber's serial `http` queue.
final class SpeakerWorker {
    private let exe: String, args: [String]
    private var proc: Process?
    private var toWorker: FileHandle?
    private var fromWorker: FileHandle?
    private var readBuf = Data()

    init(python: String, script: String, model: String, count: Int) {
        exe = python
        args = [script, model] + (count > 0 ? [String(count)] : [])
    }

    /// Start the worker; returns an error description on failure.
    func start() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return error.localizedDescription }
        proc = p
        toWorker = inPipe.fileHandleForWriting
        fromWorker = outPipe.fileHandleForReading
        guard readLine() == "ready" else { proc = nil; return "speaker model failed to load" }
        return nil
    }

    /// Speaker number (1, 2, …), 0 if the chunk was too short, nil if the worker isn't running.
    func identify(_ samples: [Float]) -> Int? {
        guard proc?.isRunning == true, let h = toWorker else { return nil }
        var n = UInt32(samples.count).littleEndian
        var data = Data(bytes: &n, count: 4)
        samples.withUnsafeBufferPointer { data.append(UnsafeBufferPointer(start: $0.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: UInt8.self) }, count: $0.count * 4)) }
        do { try h.write(contentsOf: data) } catch { proc = nil; return nil }
        guard let line = readLine() else { proc = nil; return nil }
        return Int(line.trimmingCharacters(in: .whitespaces))
    }

    private func readLine() -> String? {
        guard let h = fromWorker else { return nil }
        while true {
            if let nl = readBuf.firstIndex(of: 10) {
                let line = String(decoding: readBuf[readBuf.startIndex..<nl], as: UTF8.self)
                readBuf.removeSubrange(readBuf.startIndex...nl)
                return line
            }
            let chunk = h.availableData
            if chunk.isEmpty { return nil }
            readBuf.append(chunk)
        }
    }
}

final class LiveTranscriber {
    enum Backend {
        case http(URL)                                   // whisper-server /inference
        case worker(executable: String, model: String)   // parakeet-worker serve (stdin/stdout)
    }
    let backend: Backend
    let logURL: URL
    private var proc: Process?
    private var toWorker: FileHandle?
    private var fromWorker: FileHandle?
    private var readBuf = Data()
    let start = Date()
    private let http = DispatchQueue(label: "live.http")
    private var pending = 0                     // touched on main only
    private var chunkers: [SCStreamOutputType: Chunker] = [:]
    // Read by the meter on main:
    private(set) var lines: [(speaker: String, text: String)] = []
    private(set) var status = "subtitles: waiting for speech…"

    /// Live speaker labels for one source (Them 1, Them 2 … or Speaker 1, Speaker 2 … in person).
    private let speakers: SpeakerWorker?
    private let speakerSource: SCStreamOutputType
    private var lastSpeaker: String?            // touched on `http` only

    init(backend: Backend, logURL: URL, speakers: SpeakerWorker? = nil) {
        self.backend = backend
        self.logURL = logURL
        self.speakers = speakers
        speakerSource = inPerson ? .microphone : .audio
        chunkers[.audio] = Chunker(speaker: "Them", source: .audio, owner: self)
        chunkers[.microphone] = Chunker(speaker: inPerson ? "Room" : "You", source: .microphone, owner: self)
        if case .worker(let exe, let model) = backend {
            status = "subtitles: loading Parakeet…"
            http.async { self.startWorker(exe, model) }
        }
        if let speakers { http.async { if let e = speakers.start() { self.setStatus("speaker labels off: \(e)") } } }
    }

    /// Called on the capture queue.
    func feed(_ buf: AVAudioPCMBuffer, from type: SCStreamOutputType) { chunkers[type]?.feed(buf) }

    func submit(_ samples: [Float], speaker: String, source: SCStreamOutputType, at time: Date) {
        DispatchQueue.main.async {
            if self.pending >= 4 { self.status = "subtitles: lagging, skipped a chunk"; return }
            self.pending += 1
            self.http.async {
                let (text, failure): (String?, String?)
                switch self.backend {
                case .http(let url): (text, failure) = self.postHTTP(Self.wav(samples), to: url)
                case .worker: (text, failure) = self.askWorker(samples)
                }
                var who = speaker
                if source == self.speakerSource, let sp = self.speakers, let text, Self.isSpeech(text) {
                    // Voice match per chunk; 0 = too short to tell, keep the previous label.
                    let label: String? = switch sp.identify(samples) {
                    case .some(0): self.lastSpeaker
                    case .some(let n): "\(inPerson ? "Speaker" : "Them") \(n)"
                    case .none: nil
                    }
                    if let label { who = label; self.lastSpeaker = label }
                }
                self.deliver(text, failure, speaker: who, at: time)
            }
        }
    }

    // MARK: parakeet-worker (runs on `http` queue)

    private func startWorker(_ exe: String, _ model: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = ["serve", model]
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch {
            setStatus("subtitles: couldn't start Parakeet (\(error.localizedDescription))"); return
        }
        proc = p
        toWorker = inPipe.fileHandleForWriting
        fromWorker = outPipe.fileHandleForReading
        if readLine() == "ready" { setStatus("subtitles: waiting for speech…") }
        else { setStatus("subtitles: Parakeet failed to load"); proc = nil }
    }

    private func readLine() -> String? {
        guard let h = fromWorker else { return nil }
        while true {
            if let nl = readBuf.firstIndex(of: 10) {
                let line = String(decoding: readBuf[readBuf.startIndex..<nl], as: UTF8.self)
                readBuf.removeSubrange(readBuf.startIndex...nl)
                return line
            }
            let chunk = h.availableData
            if chunk.isEmpty { return nil }   // EOF: worker died
            readBuf.append(chunk)
        }
    }

    private func askWorker(_ samples: [Float]) -> (String?, String?) {
        guard proc?.isRunning == true, let h = toWorker else { return (nil, "Parakeet isn't running") }
        var n = UInt32(samples.count).littleEndian
        var data = Data(bytes: &n, count: 4)
        samples.withUnsafeBufferPointer { data.append(UnsafeBufferPointer(start: $0.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: UInt8.self) }, count: $0.count * 4)) }
        do { try h.write(contentsOf: data) } catch { return (nil, "Parakeet stopped") }
        guard let line = readLine() else { return (nil, "Parakeet stopped") }
        return (line.trimmingCharacters(in: .whitespacesAndNewlines), nil)
    }

    private func setStatus(_ s: String) { DispatchQueue.main.async { self.status = s } }

    // MARK: whisper-server

    private func postHTTP(_ wav: Data, to url: URL) -> (String?, String?) {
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
        return (text, failure)
    }

    private func deliver(_ text: String?, _ failure: String?, speaker: String, at time: Date) {
        DispatchQueue.main.async {
            self.pending -= 1
            if let failure { self.status = "subtitles: \(failure)"; return }
            self.status = ""
            guard let text, Self.isSpeech(text) else { return }
            let clean = text
                .replacingOccurrences(of: ">>", with: " ")
                .replacingOccurrences(of: #"(?i)(?<![\w'])(?:u+m+|u+h+m*|e+r+m+|h+m+|e+h+)(?![\w']),?"#, with: "",
                                      options: .regularExpression)
                .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
                .joined(separator: " ")
            guard Self.isSpeech(clean) else { return }
            self.lines.append((speaker, clean))   // kept whole so the TUI can scroll back and search
            let el = Int(time.timeIntervalSince(self.start))
            let stamp = String(format: "[%02d:%02d:%02d]", el / 3600, el / 60 % 60, el % 60)
            if let h = try? FileHandle(forWritingTo: self.logURL) {
                h.seekToEndOfFile()
                h.write("\(stamp) \(speaker): \(clean)\n".data(using: .utf8)!)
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

// MARK: - Live topics (written by topics.py)

/// Reads the "current topic + key themes" summary that topics.py keeps in topics.json.
final class TopicsFeed {
    let url: URL
    private var mtime: Date?
    private(set) var topic = ""
    private(set) var themes: [String] = []
    private(set) var decisions: [String] = []
    private(set) var status = "topics: starting…"
    private(set) var updated: Date?

    init(url: URL) { self.url = url }

    /// Cheap enough to call every frame: only re-reads the file when it changes.
    func refresh() {
        guard let m = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
              m != mtime else { return }
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        mtime = m
        topic = obj["current_topic"] as? String ?? ""
        themes = obj["themes"] as? [String] ?? []
        decisions = obj["decisions"] as? [String] ?? []
        status = obj["status"] as? String ?? ""
        if let t = obj["updated"] as? Double, t > 0 { updated = Date(timeIntervalSince1970: t) }
    }
}

// MARK: - Ask Claude (answered by ask.py)

/// Questions go to <outdir>/ask-q.jsonl; ask.py streams the answer into <outdir>/ask.json.
final class AskFeed {
    let questionsURL: URL
    let answerURL: URL
    private var mtime: Date?
    private var nextID = 1
    private(set) var asked = 0            // id of the last question sent
    private(set) var id = 0               // id of the question the answer belongs to
    private(set) var question = ""
    private(set) var answer = ""
    private(set) var status = ""
    private(set) var done = true
    private(set) var model = "Claude"

    init(dir: URL) {
        questionsURL = dir.appendingPathComponent("ask-q.jsonl")
        answerURL = dir.appendingPathComponent("ask.json")
        FileManager.default.createFile(atPath: questionsURL.path, contents: nil)
    }

    func send(_ q: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: ["id": nextID, "q": q]),
              let h = try? FileHandle(forWritingTo: questionsURL) else { return }
        h.seekToEndOfFile(); h.write(data + Data("\n".utf8)); try? h.close()
        asked = nextID; nextID += 1
        question = q; answer = ""; status = ""; done = false
    }

    func refresh() {
        guard let m = (try? FileManager.default.attributesOfItem(atPath: answerURL.path))?[.modificationDate] as? Date,
              m != mtime,
              let data = try? Data(contentsOf: answerURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        mtime = m
        if let s = obj["model"] as? String, !s.isEmpty { model = s }
        let qid = obj["id"] as? Int ?? 0
        if qid == 0 { status = obj["status"] as? String ?? ""; return }   // startup errors
        guard qid == asked else { return }                                   // an older question
        id = qid
        question = obj["question"] as? String ?? question
        answer = obj["answer"] as? String ?? ""
        status = obj["status"] as? String ?? ""
        done = obj["done"] as? Bool ?? true
    }
}

// MARK: - Meeting app mute state (Accessibility)

/// Reads whether you're muted in Zoom, Teams or Google Meet (in a browser) by looking for
/// their mute/unmute buttons and menu items in the accessibility tree.
final class MeetingMuteWatcher {
    struct State: Equatable { let app: String; let muted: Bool }
    enum Status: Equatable { case noPermission, noMeeting, found(State) }

    private let queue = DispatchQueue(label: "mute.watcher", qos: .utility)
    private var timer: DispatchSourceTimer?
    var onChange: ((Status) -> Void)?
    private var last: Status?

    private static let browsers: Set<String> = [
        "com.google.Chrome", "org.mozilla.firefox", "com.apple.Safari", "com.microsoft.edgemac",
        "com.brave.Browser", "company.thebrowser.Browser", "com.vivaldi.Vivaldi", "com.operasoftware.Opera",
    ]

    func start() {
        // Shows the system prompt once if the terminal doesn't have Accessibility access yet.
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(1500))
        t.setEventHandler { [weak self] in self?.poll() }
        t.resume()
        timer = t
    }

    private func poll() {
        let status = Self.detect()
        guard status != last else { return }
        last = status
        DispatchQueue.main.async { self.onChange?(status) }
    }

    static func detect() -> Status {
        guard AXIsProcessTrusted() else { return .noPermission }
        for app in NSWorkspace.shared.runningApplications {
            guard let id = app.bundleIdentifier else { continue }
            let el = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(el, 0.5)
            if id == "us.zoom.xos" {
                if let m = search(attr(el, kAXMenuBarAttribute).map { $0 as! AXUIElement }, max: 1500, zoomMenu: true)
                    ?? searchWindows(el, titleContains: nil) {
                    return .found(State(app: "Zoom", muted: m))
                }
            } else if id.hasPrefix("com.microsoft.teams") {
                if let m = searchWindows(el, titleContains: nil) { return .found(State(app: "Teams", muted: m)) }
            } else if browsers.contains(id) {
                if let m = searchWindows(el, titleContains: "meet") { return .found(State(app: "Meet", muted: m)) }
            }
        }
        return .noMeeting
    }

    // MARK: AX helpers

    private static func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }

    private static func searchWindows(_ app: AXUIElement, titleContains: String?) -> Bool? {
        let windows = (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        for w in windows {
            if let needle = titleContains {
                guard let title = attr(w, kAXTitleAttribute) as? String, title.lowercased().contains(needle) else { continue }
            }
            if let m = search(w, max: 6000, zoomMenu: false) { return m }
        }
        return nil
    }

    /// Breadth-first search for a mute control; returns true = muted, false = unmuted.
    private static func search(_ root: AXUIElement?, max: Int, zoomMenu: Bool) -> Bool? {
        guard let root else { return nil }
        var queue = [root], i = 0
        let roles: Set<String> = [kAXButtonRole, kAXCheckBoxRole, kAXMenuItemRole, "AXToggle", kAXRadioButtonRole]
        while i < queue.count && i < max {
            let e = queue[i]; i += 1
            if let role = attr(e, kAXRoleAttribute) as? String, roles.contains(role) {
                for a in [kAXTitleAttribute, kAXDescriptionAttribute] {
                    if let text = attr(e, a) as? String, let m = classify(text, zoomMenu: zoomMenu) { return m }
                }
            }
            if let kids = attr(e, kAXChildrenAttribute) as? [AXUIElement] { queue += kids }
        }
        return nil
    }

    /// The control's label says what it would do: "Unmute" means you're muted now.
    static func classify(_ raw: String, zoomMenu: Bool) -> Bool? {
        let t = raw.lowercased()
        if ["all", "todos", "everyone", "notif", "chat", "video", "vídeo", "camera", "cámara", "speaker", "altavoz"]
            .contains(where: t.contains) { return nil }
        if zoomMenu && !t.contains("audio") { return nil }
        // Spanish: "desactivar micrófono" contains "activar micrófono", so check it first.
        if t.contains("turn off microphone") || t.contains("desactivar micrófono") || t.contains("desactivar el micrófono")
            || t.hasPrefix("silenciar") { return false }
        if t.hasPrefix("unmute") || t.contains("turn on microphone") || t.contains("activar micrófono")
            || t.contains("activar el micrófono") || t.hasPrefix("reactivar") || t.hasPrefix("activar audio")
            || t.hasPrefix("activar el audio") || t.hasPrefix("activar sonido") { return true }
        if t.hasPrefix("mute") { return false }
        return nil
    }
}

// MARK: - Device selection (CoreAudio)

struct AudioDev { let id: AudioDeviceID; let uid: String; let name: String; let builtIn: Bool }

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
        var a = addr(kAudioDevicePropertyTransportType)
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(id, &a, 0, nil, &size, &transport)
        return AudioDev(id: id, uid: uid, name: name, builtIn: transport == kAudioDeviceTransportTypeBuiltIn)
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

// MARK: - Saved mic preference

let micPrefURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".config/meeting-recorder/mic")

func loadSavedMic() -> String? {
    (try? String(contentsOf: micPrefURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
}

func saveMic(_ uid: String) {
    try? FileManager.default.createDirectory(at: micPrefURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? uid.write(to: micPrefURL, atomically: true, encoding: .utf8)
}

// MARK: - Terminal UI

enum PickKind { case mic, out }
struct Picker { let kind: PickKind; let devices: [AudioDev]; var index: Int }
enum Key { case up, down, pageUp, pageDown, home, end, esc, enter, char(Character) }

/// Live level waveforms, active devices, device pickers and subtitles, drawn on stderr.
final class UI {
    let tty = !control && isatty(STDERR_FILENO) != 0 && isatty(STDIN_FILENO) != 0
    private let blocks = Array("▁▂▃▄▅▆▇█")
    private var sys: [Float?] = []
    private var mic: [Float?] = []
    private var timer: DispatchSourceTimer?
    private var keys: DispatchSourceRead?
    private var start = Date()
    private var savedTermios = termios()
    private var running = false
    private var picker: Picker?
    private var message = ""
    private var messageUntil = Date.distantPast
    private var inputs: [AudioDev] = []
    private var outputs: [AudioDev] = []
    private var outID: AudioDeviceID = 0
    private var defaultInID: AudioDeviceID = 0
    private var lastRefresh = Date.distantPast
    private var messageWarn = false
    // Mic fallback: the mic the user wants, and whether we fell back because it vanished.
    var preferredMic: String?
    private var preferredMicName = ""
    private var fellBack = false
    private var switching = false
    // Silence watchdog.
    private var lastMicSound = Date()
    private var lastOutSound = Date()
    // Bookmark note being typed: (ms into recording, text so far).
    private var note: (ms: Int, text: String)?
    private var bookmarkCount = 0
    // Meeting-app mute sync.
    private let watcher = MeetingMuteWatcher()
    private var syncEnabled = true
    private var syncStarted = false   // the call watcher is running (it isn't with --no-mute-sync)
    private var meeting: MeetingMuteWatcher.Status = .noMeeting
    // "You're talking while muted" detector.
    private var talkScore = 0
    private var talkWarnUntil = Date.distantPast
    // Live topics panel (t to show / hide).
    private var showTopics = true
    // Subtitle scrollback (less-style). subTop = first visible wrapped row; nil = follow live.
    private var subTop: Int?
    private var subRoom = 10
    private var wrapped: [(entry: Int, text: String)] = []
    private var wrapWidth = 0
    private var search: String?           // search prompt being typed
    private var query = ""                // last search, highlighted
    private var matchEntry: Int?          // subtitle entry of the current match
    private var searchInfo = ""
    private var asking: String?           // question being typed (a)
    private var showAnswer = false

    func run() {
        start = Date()
        lastMicSound = start; lastOutSound = start
        if control { runControl(); return }
        guard tty else {
            fputs(micOnly ? "Recording mic. Ctrl-C to stop.\n" : "Recording system audio + mic. Ctrl-C to stop.\n", stderr)
            return
        }
        running = true
        // Raw-ish keyboard: no line buffering, no echo; keep ISIG so Ctrl-C still works.
        tcgetattr(STDIN_FILENO, &savedTermios)
        var raw = savedTermios
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO)
        tcsetattr(STDIN_FILENO, TCSANOW, &raw)
        fputs("\u{1B}[?1049h\u{1B}[?25l\u{1B}[?7l", stderr)  // alternate screen, hide cursor, no autowrap

        let k = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: .main)
        k.setEventHandler { [weak self] in
            var b = [UInt8](repeating: 0, count: 64)
            let n = read(STDIN_FILENO, &b, b.count)
            if n > 0 { self?.handle(Array(b[0..<n])) }
        }
        k.resume()
        keys = k

        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: .milliseconds(100))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    func stop() {
        guard running else { return }
        running = false
        timer?.cancel(); timer = nil
        keys?.cancel(); keys = nil
        picker = nil
        if tty {
            tcsetattr(STDIN_FILENO, TCSANOW, &savedTermios)
            fputs("\u{1B}[?7h\u{1B}[?25h\u{1B}[?1049l", stderr)  // autowrap, show cursor, leave alternate screen
        }
        fputs("Recorded \(clock()) · mic: \(micName)\(micOnly ? "" : " · output: \(outName)")\n", stderr)
    }

    private func clock() -> String { Self.hms(Int(Date().timeIntervalSince(start))) }

    /// Show a transient status message (safe from any thread).
    func flash(_ s: String, warn: Bool = false) {
        DispatchQueue.main.async {
            if !self.running { fputs(s + "\n", stderr); return }
            self.message = s
            self.messageWarn = warn
            self.messageUntil = Date().addingTimeInterval(warn ? 12 : 5)
        }
    }

    // MARK: devices

    private func refreshDevices(force: Bool = false) {
        guard force || Date().timeIntervalSince(lastRefresh) > 1 else { return }
        lastRefresh = Date()
        inputs = audioDevices(kAudioObjectPropertyScopeInput)
        outputs = audioDevices(kAudioObjectPropertyScopeOutput)
        outID = defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
        defaultInID = defaultDevice(kAudioHardwarePropertyDefaultInputDevice)
        checkMicPresence()
    }

    /// If the chosen mic disappears (Bluetooth dropout), record from the built-in mic
    /// instead, and switch back when it returns.
    private func checkMicPresence() {
        guard !switching, let want = preferredMic else { return }
        if let d = inputs.first(where: { $0.uid == want }) { preferredMicName = d.name }
        let present = inputs.contains { $0.uid == want }
        if !present && !fellBack {
            fellBack = true
            let fb = inputs.first { $0.builtIn }
            let lost = preferredMicName.isEmpty ? "Mic" : preferredMicName
            flash("⚠ \(lost) disconnected — recording from \(fb?.name ?? "system default mic") instead", warn: true)
            if recorder.micUID == want { switchMic(to: fb?.uid, remember: false) }
        } else if present && fellBack {
            fellBack = false
            flash("\(preferredMicName) is back — switched to it again")
            if recorder.micUID != want { switchMic(to: want, remember: false) }
        }
    }

    private func switchMic(to uid: String?, remember: Bool, name: String? = nil) {
        switching = true
        Task {
            do {
                try await recorder.switchMic(to: uid)
                if remember, let uid { saveMic(uid) }
                if let name { self.flash("Mic → \(name)") }
            } catch {
                self.flash("Couldn't switch mic: \(error.localizedDescription)", warn: true)
            }
            await MainActor.run { self.switching = false }
        }
    }
    private func isActiveMic(_ d: AudioDev) -> Bool {
        if let uid = recorder.micUID { return d.uid == uid }
        return d.id == defaultInID
    }

    private var micName: String {
        if let d = inputs.first(where: isActiveMic) {
            return recorder.micUID == nil ? "\(d.name) (system default)" : d.name
        }
        return recorder.micUID == nil ? "system default" : "selected mic (disconnected?)"
    }

    private var outName: String { outputs.first { $0.id == outID }?.name ?? "unknown" }

    private func openPicker(_ kind: PickKind) {
        refreshDevices(force: true)
        let devs = kind == .mic ? inputs : outputs
        guard !devs.isEmpty else { flash("No devices found"); return }
        let cur = devs.firstIndex { kind == .mic ? isActiveMic($0) : $0.id == outID } ?? 0
        picker = Picker(kind: kind, devices: devs, index: cur)
    }

    private func apply(_ d: AudioDev, _ kind: PickKind) {
        switch kind {
        case .mic:
            preferredMic = d.uid
            preferredMicName = d.name
            fellBack = false
            switchMic(to: d.uid, remember: true, name: d.name)
        case .out:
            if setDefaultOutput(d.id) {
                flash("Output → \(d.name)  (apps set to a fixed speaker won't follow)")
            } else {
                flash("Couldn't switch output to \(d.name)")
            }
            refreshDevices(force: true)
        }
    }

    // MARK: keys

    private func handle(_ bytes: [UInt8]) {
        if note != nil { handleNote(bytes); render(); return }
        if search != nil { handleSearch(bytes); render(); return }
        if asking != nil { handleAsk(bytes); render(); return }
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b == 27 {
                if i + 2 < bytes.count, bytes[i + 1] == 91 || bytes[i + 1] == 79 {  // ESC [ … / ESC O …
                    var j = i + 2
                    while j < bytes.count, (48...57).contains(bytes[j]) || bytes[j] == 59 { j += 1 }
                    guard j < bytes.count else { break }
                    let params = String(decoding: bytes[(i + 2)..<j], as: UTF8.self)
                    switch (bytes[j], params) {
                    case (65, _): key(.up)
                    case (66, _): key(.down)
                    case (72, _), (126, "1"), (126, "7"): key(.home)
                    case (70, _), (126, "4"), (126, "8"): key(.end)
                    case (126, "5"): key(.pageUp)
                    case (126, "6"): key(.pageDown)
                    default: break
                    }
                    i = j + 1
                } else {
                    key(.esc); i += 1
                }
                continue
            }
            key(b == 10 || b == 13 ? .enter : .char(Character(UnicodeScalar(b))))
            i += 1
        }
        render()
    }

    private func handleNote(_ bytes: [UInt8]) {
        guard var n = note else { return }
        for b in bytes {
            switch b {
            case 10, 13, 27: saveBookmark(n); note = nil; return   // Enter / Esc: save (Esc = no more text)
            case 127, 8: if !n.text.isEmpty { n.text.removeLast() }
            default: break
            }
        }
        // Append printable text (decoded as UTF-8 so accents work).
        let printable = bytes.filter { $0 >= 32 && $0 != 127 }
        if let str = String(bytes: printable, encoding: .utf8) { n.text += str }
        note = n
    }

    private enum LineEdit { case editing(String), submit(String), cancel }

    /// One-line text input: Enter submits, Esc cancels, Backspace deletes; text decoded as UTF-8.
    private func editLine(_ text: String, _ bytes: [UInt8]) -> LineEdit {
        var t = text
        for b in bytes {
            switch b {
            case 10, 13: return .submit(t)
            case 27: return .cancel
            case 127, 8: if !t.isEmpty { t.removeLast() }
            default: break
            }
        }
        let printable = bytes.filter { $0 >= 32 && $0 != 127 }
        if let str = String(bytes: printable, encoding: .utf8) { t += str }
        return .editing(t)
    }

    private func handleSearch(_ bytes: [UInt8]) {
        switch editLine(search ?? "", bytes) {
        case .editing(let t): search = t
        case .cancel: search = nil
        case .submit(let q):
            search = nil
            if !q.isEmpty { query = q; matchEntry = nil }
            findMatch(older: true)
        }
    }

    private func handleAsk(_ bytes: [UInt8]) {
        switch editLine(asking ?? "", bytes) {
        case .editing(let t): asking = t
        case .cancel: asking = nil
        case .submit(let q):
            asking = nil
            let q = q.trimmingCharacters(in: .whitespaces)
            if !q.isEmpty, let ask { ask.send(q); showAnswer = true }
        }
    }

    /// Jump to the next older (n) or newer (N) subtitle containing `query`, like less's ?pattern.
    private func findMatch(older: Bool) {
        guard let live, !query.isEmpty else { return }
        let hits = live.lines.indices.filter { live.lines[$0].text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        guard !hits.isEmpty else { searchInfo = "“\(query)” not found"; return }
        let from = matchEntry ?? (older ? live.lines.count : -1)
        guard let hit = older ? hits.last(where: { $0 < from }) : hits.first(where: { $0 > from }) else {
            searchInfo = "“\(query)”: no \(older ? "older" : "newer") match"; return
        }
        matchEntry = hit
        searchInfo = "“\(query)” \(hits.firstIndex(of: hit)! + 1)/\(hits.count)"
        if let row = wrapped.firstIndex(where: { $0.entry == hit }) {
            // Show the match with a couple of lines of context above it.
            scrollTo(row - min(2, subRoom / 4))
        }
    }

    private var subMaxTop: Int { max(0, wrapped.count - subRoom) }

    /// Scroll the subtitles so `row` is at the top; reaching the bottom resumes following live.
    private func scrollTo(_ row: Int) {
        let top = min(max(0, row), subMaxTop)
        subTop = top >= subMaxTop ? nil : top
    }

    private func scroll(_ by: Int) { scrollTo((subTop ?? subMaxTop) + by) }

    private func backToLive() {
        subTop = nil; query = ""; matchEntry = nil; searchInfo = ""
    }

    /// Subtitles word-wrapped to `width`, extended incrementally as new lines arrive.
    private func wrapSubtitles(_ lines: [(speaker: String, text: String)], _ width: Int) {
        if width != wrapWidth {
            let topEntry = subTop.flatMap { $0 < wrapped.count ? wrapped[$0].entry : nil }
            wrapped = []; wrapWidth = width
            wrapSubtitles(lines, width)
            if let topEntry { subTop = wrapped.firstIndex(where: { $0.entry == topEntry }) }
            return
        }
        var e = (wrapped.last?.entry ?? -1) + 1
        while e < lines.count {
            let l = lines[e]
            wrapped += wrap("\(l.speaker): \(l.text)", width).map { (e, $0) }
            e += 1
        }
    }

    private func highlight(_ s: String, _ q: String) -> String {
        guard !q.isEmpty else { return s }
        var out = "", rest = s[...]
        while let r = rest.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]), !r.isEmpty {
            out += rest[..<r.lowerBound] + "\u{1B}[7m" + rest[r] + "\u{1B}[27m"
            rest = rest[r.upperBound...]
        }
        return out + rest
    }

    func toggleMute() {
        setMuted(!recorder.micMuted, reason: nil)
    }

    private func setMuted(_ muted: Bool, reason: String?) {
        guard muted != recorder.micMuted else { return }
        recorder.micMuted = muted
        talkScore = 0
        let why = reason.map { " (\($0))" } ?? ""
        if muted { flash("🔇 Mic muted\(why) — recording silence on your track", warn: true) }
        else { lastMicSound = Date(); flash("🎙  Mic unmuted\(why)") }
    }

    func startMuteSync() {
        syncStarted = true
        watcher.onChange = { [weak self] status in
            guard let self else { return }
            self.meeting = status
            if self.syncEnabled, case .found(let st) = status {
                self.setMuted(st.muted, reason: "\(st.app) \(st.muted ? "muted" : "unmuted")")
            }
        }
        watcher.start()
    }

    private func toggleSync() {
        syncEnabled.toggle()
        if syncEnabled, case .found(let st) = meeting { setMuted(st.muted, reason: "synced with \(st.app)") }
        flash(syncEnabled ? "Mute sync on" : "Mute sync off — x controls the recorder mute only")
    }

    private var syncLabel: String {
        guard syncEnabled else { return "mute sync off (s)" }
        switch meeting {
        case .noPermission: return "mute sync: allow Accessibility for \(control ? "Meeting Recorder" : "this terminal")"
        case .noMeeting: return "mute sync: no Zoom/Teams/Meet call found"
        case .found(let st): return "⇄ synced with \(st.app)"
        }
    }

    private func startBookmark() {
        let secs = recorder.elapsed() ?? Date().timeIntervalSince(start)
        note = (Int(max(0, secs) * 1000), "")
    }

    private func saveBookmark(_ n: (ms: Int, text: String)) {
        bookmarkCount += 1
        let text = n.text.trimmingCharacters(in: .whitespaces)
        let line = "\(n.ms)\t\(text.replacingOccurrences(of: "\t", with: " "))\n"
        let url = recorder.outDir.appendingPathComponent("bookmarks.tsv")
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
        }
        flash("★ Bookmark \(bookmarkCount) at \(Self.hms(n.ms / 1000))\(text.isEmpty ? "" : ": \(text)")")
    }

    static func hms(_ el: Int) -> String {
        String(format: "%02d:%02d:%02d", el / 3600, el / 60 % 60, el % 60)
    }

    private func key(_ k: Key) {
        if var p = picker {
            let n = p.devices.count
            switch k {
            case .up: p.index = (p.index - 1 + n) % n; picker = p
            case .down: p.index = (p.index + 1) % n; picker = p
            case .enter: apply(p.devices[p.index], p.kind); picker = nil
            case .esc, .char("q"): picker = nil
            case .char("k"): p.index = (p.index - 1 + n) % n; picker = p
            case .char("j"): p.index = (p.index + 1) % n; picker = p
            case .char("m"): openPicker(.mic)
            case .char("o") where !micOnly: openPicker(.out)
            case .char(let c):
                if let d = c.wholeNumberValue, d >= 1, d <= n { apply(p.devices[d - 1], p.kind); picker = nil }
            default: break
            }
            return
        }
        if live != nil {   // subtitle scrollback, keys as in less
            let page = max(1, subRoom - 1)
            switch k {
            case .up, .char("k"), .char("y"): scroll(-1); return
            case .down, .char("j"), .char("e"): scroll(1); return
            case .pageUp, .char("\u{02}"): scroll(-page); return                 // Ctrl-B
            case .pageDown, .char(" "), .char("f"), .char("\u{06}"): scroll(page); return   // Ctrl-F
            case .char("\u{15}"): scroll(-page / 2); return                      // Ctrl-U
            case .char("\u{04}"): scroll(page / 2); return                       // Ctrl-D
            case .home, .char("g"), .char("<"): scrollTo(0); return
            case .end, .char("G"), .char(">"): subTop = nil; return
            case .char("/"), .char("?"): search = ""; return
            case .char("n"): findMatch(older: true); return
            case .char("N"): findMatch(older: false); return
            case .char("a") where ask != nil: asking = ""; return
            case .esc: showAnswer = false; backToLive(); return
            default: break
            }
        }
        switch k {
        case .char("m"): openPicker(.mic)
        case .char("o") where !micOnly: openPicker(.out)
        case .char("q"): shutdown()
        case .char("b"): startBookmark()
        case .char("x"): toggleMute()
        case .char("r"): recorder.restart("Restart requested")
        case .char("s") where !micOnly: toggleSync()
        case .char("t") where topics != nil: showTopics.toggle()
        default: break
        }
    }

    // MARK: drawing

    private func termSize() -> (cols: Int, rows: Int) {
        var w = winsize()
        guard ioctl(STDERR_FILENO, TIOCGWINSZ, &w) == 0, w.ws_col > 0 else { return (80, 24) }
        return (Int(w.ws_col), Int(max(w.ws_row, 8)))
    }
    private func columns() -> Int { termSize().cols }

    /// Word-wrap plain text to `width` columns.
    private func wrap(_ s: String, _ width: Int) -> [String] {
        var out: [String] = [], cur = ""
        for word in s.split(separator: " ") {
            var w = String(word)
            while w.count > width { out.append(cur.isEmpty ? "" : cur); cur = ""; out.append(String(w.prefix(width))); w = String(w.dropFirst(width)) }
            if cur.isEmpty { cur = w } else if cur.count + 1 + w.count <= width { cur += " " + w } else { out.append(cur); cur = w }
        }
        if !cur.isEmpty { out.append(cur) }
        return out.filter { !$0.isEmpty }
    }

    /// Columns a character takes in the terminal: 2 for emoji and East Asian wide characters.
    private static func cellWidth(_ c: Character) -> Int {
        guard let u = c.unicodeScalars.first else { return 0 }
        if c.unicodeScalars.contains(where: { $0.value == 0xFE0F }) || u.properties.isEmojiPresentation { return 2 }
        switch u.value {
        case 0x1100...0x115F, 0x2E80...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F,
             0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x1F300...0x1FAFF, 0x20000...0x3FFFD: return 2
        default: return u.properties.generalCategory == .nonspacingMark ? 0 : 1
        }
    }

    /// Cut a row with ANSI colour codes to `width` visible columns.
    private func clip(_ s: String, _ width: Int) -> String {
        var out = "", used = 0, inEsc = false
        for c in s {
            if inEsc { out.append(c); if c.isLetter { inEsc = false }; continue }
            if c == "\u{1B}" { inEsc = true; out.append(c); continue }
            let w = Self.cellWidth(c)
            if used + w > width { return out + "\u{1B}[0m" }
            used += w; out.append(c)
        }
        return out
    }

    private func fit(_ s: String, _ n: Int) -> String {
        s.count <= n ? s : String(s.prefix(max(0, n - 1))) + "…"
    }

    private func tick() {
        refreshDevices()
        let (s, m, raw) = recorder.takeLevels()
        sys.append(s); mic.append(m)
        // Talking while muted: sustained voice-level input on the (muted) mic.
        if recorder.micMuted, let raw, db(raw) > -35 { talkScore += 1 } else { talkScore = max(0, talkScore - 1) }
        if talkScore >= 8 {   // ~1 s of speech
            if Date() > talkWarnUntil { NSSound(named: "Funk")?.play() }   // own sounds aren't recorded
            talkWarnUntil = Date().addingTimeInterval(4)
            talkScore = 0
        }
        if let m, db(m) > -70 { lastMicSound = Date() }   // real mics never sit below ~-70 dB
        if let s, db(s) > -60 { lastOutSound = Date() }
        let keep = control ? 240 : max(10, columns() - 16)
        if sys.count > keep { sys.removeFirst(sys.count - keep) }
        if mic.count > keep { mic.removeFirst(mic.count - keep) }
        render()
        if control { writeStatus() }
    }

    // MARK: control mode (the Meeting Recorder app)

    private var controlBuf = Data()

    private func runControl() {
        running = true
        let k = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: .main)
        k.setEventHandler { [weak self] in
            guard let self else { return }
            var b = [UInt8](repeating: 0, count: 4096)
            let n = read(STDIN_FILENO, &b, b.count)
            if n < 0 && (errno == EINTR || errno == EAGAIN) { return }
            guard n > 0 else {   // the app went away: stop and save, as with q
                self.keys?.cancel(); self.keys = nil
                recorder.note("control input closed, stopping")
                shutdown()
                return
            }
            self.controlBuf.append(contentsOf: b[0..<n])
            while let nl = self.controlBuf.firstIndex(of: 10) {
                let line = String(decoding: self.controlBuf[self.controlBuf.startIndex..<nl], as: UTF8.self)
                self.controlBuf.removeSubrange(self.controlBuf.startIndex...nl)
                self.command(line.trimmingCharacters(in: .whitespaces))
            }
        }
        k.resume()
        keys = k
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: .milliseconds(100))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    /// One command from the app: mute on|off|toggle · sync on|off · mic <uid> · output <uid> ·
    /// bookmark [<ms>] [note] · restart · stop
    private func command(_ line: String) {
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        guard let cmd = parts.first else { return }
        let arg = parts.count > 1 ? parts[1] : ""
        switch cmd {
        case "mute": setMuted(arg == "toggle" ? !recorder.micMuted : arg != "off", reason: nil)
        case "sync" where !micOnly:
            // Started with mute sync off: the watcher isn't running yet, so start it, then switch on.
            if arg != "off", !syncStarted { syncEnabled = false; startMuteSync() }
            if (arg != "off") != syncEnabled { toggleSync() }
        case "mic":
            refreshDevices(force: true)
            if let d = inputs.first(where: { $0.uid == arg }) { apply(d, .mic) } else { flash("That mic isn't connected", warn: true) }
        case "output" where !micOnly:
            refreshDevices(force: true)
            if let d = outputs.first(where: { $0.uid == arg }) { apply(d, .out) }
        case "bookmark":
            let p = arg.split(separator: " ", maxSplits: 1).map(String.init)
            let now = Int(max(0, recorder.elapsed() ?? Date().timeIntervalSince(start)) * 1000)
            if let ms = p.first.flatMap({ Int($0) }) { saveBookmark((ms, p.count > 1 ? p[1] : "")) }
            else { saveBookmark((now, arg)) }
        case "restart": recorder.restart("Restart requested")
        case "stop": shutdown()
        default: recorder.note("unknown control command: \(line)")
        }
    }

    private func writeStatus() {
        let levels = { (h: [Float?]) -> [Any] in
            h.map { v -> Any in v.map { Double(max(self.db($0), -99)) } ?? NSNull() }
        }
        let now = Date()
        var app = "", appMuted = false
        if case .found(let st) = meeting { app = st.app; appMuted = st.muted }
        let status: [String: Any] = [
            "elapsed": recorder.elapsed() ?? now.timeIntervalSince(start),
            "muted": recorder.micMuted,
            "sync": syncEnabled && syncStarted,
            "sync_label": syncStarted ? syncLabel : "",
            "meeting_app": app,
            "meeting_muted": appMuted,
            "mic": micName,
            "output": micOnly ? "" : outName,
            "inputs": inputs.map { ["uid": $0.uid, "name": $0.name, "active": isActiveMic($0)] },
            "outputs": micOnly ? [] : outputs.map { ["uid": $0.uid, "name": $0.name, "active": $0.id == outID] },
            "watch": recorder.watchStatus,
            "restarting": recorder.restarting,
            "message": now < messageUntil ? message : "",
            "message_warn": messageWarn,
            "talking_muted": now < talkWarnUntil,
            "mic_quiet": recorder.micMuted ? 0 : Int(now.timeIntervalSince(lastMicSound)),
            "out_quiet": micOnly ? 0 : Int(now.timeIntervalSince(lastOutSound)),
            "live_status": live?.status ?? "",
            "bookmarks": bookmarkCount,
            "mic_only": micOnly,
            "in_person": inPerson,
            "sys_levels": levels(sys),
            "mic_levels": levels(mic),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: status) else { return }
        try? data.write(to: recorder.outDir.appendingPathComponent("status.json"), options: .atomic)
    }

    private func render() {
        guard tty, running else { return }
        let (cols, height) = termSize()
        let width = max(10, cols - 16)
        let dim = { (s: String) in "\u{1B}[90m\(s)\u{1B}[0m" }

        let micInfo = inPerson ? "\(micName) · in person (room mic)"
                    : micOnly ? "\(micName) · notes (mic only)" : "\(micName) · \(syncLabel)"
        var keysHelp = micOnly ? "m mic · x mute · b bookmark · r restart capture · q stop"
                               : "m mic · x mute · s sync · o output · b bookmark · r restart capture · q stop"
        if topics != nil { keysHelp = keysHelp.replacingOccurrences(of: "b bookmark", with: "b bookmark · t topics") }
        if ask != nil { keysHelp = keysHelp.replacingOccurrences(of: "b bookmark", with: "b bookmark · a ask Claude") }
        var rows: [String] = micOnly ? [] : [
            line("OUT", sys, width),
            dim("     ↳ " + fit("\(outName) · all system audio is recorded\(recorder.watchStatus.isEmpty ? "" : " · " + recorder.watchStatus)", cols - 8)),
        ]
        rows += [
            line("MIC", mic, width),
            recorder.micMuted
                ? "     \u{1B}[41;97m MUTED \u{1B}[0m " + dim(fit("\(micInfo) · x to unmute", cols - 14))
                : dim("     ↳ " + fit(micInfo, cols - 8)),
        ]
        // Key help wraps at "·" onto indented lines instead of running off the edge.
        let recLead = " \u{1B}[31m●\u{1B}[0m REC \(clock())   ", leadWidth = 18
        var keyLines: [String] = []
        for k in keysHelp.components(separatedBy: " · ") {
            if let last = keyLines.last, leadWidth + last.count + 3 + k.count <= cols { keyLines[keyLines.count - 1] += " · " + k }
            else { keyLines.append(k) }
        }
        for (i, l) in keyLines.enumerated() {
            rows.append((i == 0 ? recLead : String(repeating: " ", count: leadWidth)) + dim(l))
        }
        if Date() < talkWarnUntil {
            var where_ = "press x to unmute the recording"
            if syncEnabled, case .found(let st) = meeting, st.muted { where_ = "unmute in \(st.app) (the recorder follows)" }
            rows.append(" \u{1B}[41;97m 🔇 You're talking but you're muted — \(where_) \u{1B}[0m")
        }
        let yellow = { (s: String) in " \u{1B}[33m\(self.fit(s, cols - 2))\u{1B}[0m" }
        let micQuiet = Int(Date().timeIntervalSince(lastMicSound))
        let outQuiet = Int(Date().timeIntervalSince(lastOutSound))
        if micQuiet >= 60 && !recorder.micMuted { rows.append(yellow("⚠ MIC silent for \(micQuiet)s — wrong mic, hardware mute or disconnected? (m to change)")) }
        if outQuiet >= 60 && !micOnly { rows.append(yellow("⚠ No meeting audio for \(outQuiet)s — is the call playing on this Mac? (r restarts capture)")) }
        if Date() < messageUntil {
            rows.append(messageWarn ? yellow(message) : " \u{1B}[32m\(fit(message, cols - 2))\u{1B}[0m")
        }
        if let n = note {
            rows.append(" \u{1B}[1m★ Bookmark at \(Self.hms(n.ms / 1000))\u{1B}[0m — note: \(n.text)\u{1B}[7m \u{1B}[0m  "
                        + dim("Enter save · Esc save without more text"))
        }

        if let p = picker {
            rows.append("")
            let title = p.kind == .mic ? "Select microphone" : "Select output (sets the system default)"
            rows.append(" \u{1B}[1m\(title)\u{1B}[0m " + dim(fit("↑/↓ Enter · 1-9 · Esc cancel", max(0, cols - title.count - 3))))
            for (i, d) in p.devices.enumerated() {
                let active = p.kind == .mic ? isActiveMic(d) : d.id == outID
                let num = i < 9 ? "\(i + 1))" : "  "
                let text = fit("\(num) \(d.name)", cols - 8)
                let mark = active ? " \u{1B}[32m● active\u{1B}[0m" : ""
                rows.append(i == p.index ? "  \u{1B}[7m \(text) \u{1B}[0m\(mark)" : "   \(text) \(mark)")
            }
        } else if let live {
            if let topics, showTopics {
                topics.refresh()
                rows.append("")
                if topics.topic.isEmpty && topics.themes.isEmpty {
                    rows.append(" " + dim(fit(topics.status.isEmpty ? "topics: listening…" : topics.status, cols - 2)))
                } else {
                    let age = topics.updated.map { " · \(Int(Date().timeIntervalSince($0)))s ago" } ?? ""
                    let label = " \u{1B}[1;33mNow\u{1B}[0m    "
                    rows.append(label + "\u{1B}[1m\(fit(topics.topic.isEmpty ? "—" : topics.topic, max(10, cols - 9 - age.count)))\u{1B}[0m" + dim(age))
                    // Decisions so far, newest last; the latest three, one per line.
                    let shown = topics.decisions.suffix(3)
                    for (i, d) in shown.enumerated() {
                        let more = i == 0 && topics.decisions.count > shown.count ? dim(" (+\(topics.decisions.count - shown.count) earlier)") : ""
                        rows.append((i == 0 ? " \u{1B}[1;32mDecided\u{1B}[0m " : "         ")
                                    + "\u{1B}[32m✓ \(fit(d, max(10, cols - 13 - (more.isEmpty ? 0 : 14))))\u{1B}[0m" + more)
                    }
                    // Themes as "·"-separated chips, wrapped onto at most two lines.
                    let room = max(10, cols - 9)
                    var themeLines: [String] = []
                    for t in topics.themes {
                        let t = fit(t, room)
                        if let last = themeLines.last, last.count + 5 + t.count <= room { themeLines[themeLines.count - 1] += "  ·  " + t }
                        else { themeLines.append(t) }
                    }
                    for (i, l) in themeLines.prefix(2).enumerated() {
                        rows.append((i == 0 ? " \u{1B}[1;33mThemes\u{1B}[0m " : "        ") + "\u{1B}[33m\(l)\u{1B}[0m")
                    }
                    // Errors after a successful update (e.g. SSO expired) stay visible but quiet.
                    if !topics.status.isEmpty { rows.append(" " + dim(fit(topics.status, cols - 2))) }
                }
            }
            if let ask {
                ask.refresh()
                let tag = " \u{1B}[1;36mAsk\u{1B}[0m "
                if let q = asking {
                    rows.append("")
                    rows.append(tag + "\(q)\u{1B}[7m \u{1B}[0m  " + dim("Enter ask \(ask.model) · Esc cancel"))
                } else if showAnswer && ask.asked > 0 {
                    rows.append("")
                    rows.append(tag + "\u{1B}[36m\(fit(ask.question, cols - 7))\u{1B}[0m")
                    let lines = ask.answer.split(separator: "\n", omittingEmptySubsequences: false)
                        .flatMap { $0.isEmpty ? [""] : wrap(String($0), max(10, cols - 4)) }
                    let room = max(3, height / 2 - rows.count)
                    for l in lines.prefix(room) { rows.append("   " + l) }
                    var info: [String] = []
                    if !ask.status.isEmpty { info.append(ask.status) }
                    else if !ask.done { info.append(ask.answer.isEmpty ? "\(ask.model) is thinking…" : "…") }
                    if lines.count > room { info.append("\(lines.count - room) more lines in ask.txt") }
                    info.append("a ask again · Esc close")
                    rows.append("   " + dim(fit(info.joined(separator: " · "), cols - 4)))
                } else if !ask.status.isEmpty {
                    rows.append(" " + dim(fit(ask.status, cols - 2)))
                }
            }
            // Header: prompt while typing a search, else position / search state and scroll keys.
            wrapSubtitles(live.lines, max(10, cols - 2))
            subRoom = max(1, height - rows.count - 1)
            if let s = subTop, s >= subMaxTop { subTop = nil }   // e.g. after a resize
            var parts: [String] = []
            if !live.status.isEmpty { parts.append(live.status) }
            else if subTop == nil { parts.append("Live subtitles") }
            if let s = subTop { parts.append("paused · \(subMaxTop - s) newer lines below") }
            if !searchInfo.isEmpty { parts.append(searchInfo + " · n older · N newer") }
            if !wrapped.isEmpty {
                parts.append(subTop == nil ? "↑/PgUp scroll · / search" : "↑↓ PgUp/PgDn g/G · / search · Esc live")
            }
            if let q = search {
                rows.append(" \u{1B}[1m/\u{1B}[0m\(q)\u{1B}[7m \u{1B}[0m  " + dim("Enter search older subtitles · Esc cancel"))
            } else {
                rows.append(" " + dim(fit(parts.joined(separator: " · "), cols - 2)))
            }
            // The rest of the screen: the newest subtitles, or the scrolled-to part.
            let top = subTop ?? subMaxTop
            for r in wrapped[top..<min(wrapped.count, top + subRoom)] {
                let color = Self.speakerColor(live.lines[r.entry].speaker)
                let mark = r.entry == matchEntry ? "\u{1B}[33m▌\u{1B}[\(color)m" : " "
                rows.append("\u{1B}[\(color)m\(mark)\(highlight(r.text, query))\u{1B}[0m")
            }
        }

        // Redraw from the top-left every frame; never print more rows than fit.
        // Every row is clipped to the terminal width, so none can wrap onto a second line and push
        // the meters off the top (autowrap is off too, as a backstop).
        let frame = rows.prefix(height).map { clip($0, cols) + "\u{1B}[K" }.joined(separator: "\r\n")
        fputs("\u{1B}[H" + frame + "\u{1B}[J", stderr)
    }

    /// You = cyan; Them / Room = magenta; numbered speakers cycle through distinct colours.
    private static func speakerColor(_ who: String) -> String {
        if who == "You" { return "36" }
        guard let n = Int(who.split(separator: " ").last ?? "") else { return "35" }
        return ["35", "33", "32", "34", "91", "96", "95", "93"][(max(n, 1) - 1) % 8]
    }

    private func db(_ p: Float) -> Float { p > 0 ? 20 * log10(p) : -120 }

    private func line(_ label: String, _ hist: [Float?], _ width: Int) -> String {
        let hist = hist.suffix(width)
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

// MARK: - Main

var args = Array(CommandLine.arguments.dropFirst())
if args.first == "--probe-mute" {   // debugging aid: print what the mute watcher sees
    print(MeetingMuteWatcher.detect())
    exit(0)
}
if args.first == "--probe-tap" {   // debugging aid: does the Core Audio tap hear system audio?
    let p = SystemAudioProbe(output: defaultDevice(kAudioHardwarePropertyDefaultOutputDevice))
    if let e = p.error { print("tap unavailable: \(e)"); exit(1) }
    print("listening 5 s — play something…")
    Thread.sleep(forTimeInterval: 5)
    let (n, peak) = p.stats
    print("callbacks: \(n), peak: \(peak > 0 ? String(format: "%.1f dB", 20 * log10(peak)) : "silence")")
    p.stop()
    exit(0)
}
var liveURL: URL? = nil
let startMuted = args.contains("--muted")
let control = args.contains("--control")      // driven by the Meeting Recorder app (see UI.runControl)
let inPerson = args.contains("--in-person")   // one room mic, several people: no You / Them
let micOnly = inPerson || args.contains("--mic-only")
let noMuteSync = micOnly || args.contains("--no-mute-sync")
args.removeAll { $0 == "--no-mute-sync" || $0 == "--mic-only" || $0 == "--in-person" || $0 == "--control" }
var speakerWorker: SpeakerWorker? = nil
if let i = args.firstIndex(of: "--live-speakers"), i + 4 < args.count {
    speakerWorker = SpeakerWorker(python: args[i + 1], script: args[i + 2], model: args[i + 3], count: Int(args[i + 4]) ?? 0)
    args.removeSubrange(i...(i + 4))
}
args.removeAll { $0 == "--muted" }
var liveWorker: (String, String)? = nil
if let i = args.firstIndex(of: "--live"), i + 1 < args.count {
    liveURL = URL(string: args[i + 1])
    args.removeSubrange(i...(i + 1))
}
var askEnabled = false
if let i = args.firstIndex(of: "--ask") { askEnabled = true; args.remove(at: i) }
var topicsPath: String? = nil
if let i = args.firstIndex(of: "--topics"), i + 1 < args.count {
    topicsPath = args[i + 1]
    args.removeSubrange(i...(i + 1))
}
if let i = args.firstIndex(of: "--live-worker"), i + 2 < args.count {
    liveWorker = (args[i + 1], args[i + 2])
    args.removeSubrange(i...(i + 2))
}
guard let outPath = args.first(where: { !$0.hasPrefix("--") }) else {
    fputs("usage: meeting-capture [--mic-only] [--muted] [--no-mute-sync] [--live <whisper-server url> | --live-worker <parakeet-worker> <model>] [--topics <topics.json>] [--ask] [--in-person] [--control] [--live-speakers <python> <live_speakers.py> <embedding.onnx> <n|0>] <output-dir>\n", stderr)
    exit(2)
}

// Reuse the last mic picked with [m] if it's connected; otherwise the system default.
var initialMic: String? = nil
if let saved = loadSavedMic(), audioDevices(kAudioObjectPropertyScopeInput).contains(where: { $0.uid == saved }) {
    initialMic = saved
}

let recorder = Recorder(outDir: URL(fileURLWithPath: outPath), micUID: initialMic)
var live: LiveTranscriber? = nil
let liveBackend: LiveTranscriber.Backend? =
    liveWorker.map { .worker(executable: $0.0, model: $0.1) } ?? liveURL.map { .http($0) }
if let liveBackend {
    let log = URL(fileURLWithPath: outPath).appendingPathComponent("live.txt")
    FileManager.default.createFile(atPath: log.path, contents: nil)
    live = LiveTranscriber(backend: liveBackend, logURL: log, speakers: speakerWorker)
}
let topics: TopicsFeed? = (live != nil ? topicsPath : nil).map { TopicsFeed(url: URL(fileURLWithPath: $0)) }
let ask: AskFeed? = live != nil && askEnabled ? AskFeed(dir: URL(fileURLWithPath: outPath)) : nil
let ui = UI()
ui.preferredMic = initialMic
recorder.micMuted = startMuted

var stopping = false
func shutdown() {
    guard !stopping else { return }
    stopping = true
    ui.stop()
    Task {
        await recorder.stop()
        exit(0)
    }
}

var signalSources: [DispatchSourceSignal] = []
for sig in [SIGINT, SIGTERM] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler { shutdown() }
    src.resume()
    signalSources.append(src)
}

Task {
    do {
        try await recorder.start()
        await MainActor.run {
            ui.run()
            if !noMuteSync { ui.startMuteSync() }
        }
    } catch {
        fputs("Failed to start capture: \(error.localizedDescription)\n", stderr)
        fputs("Grant Screen & System Audio Recording + Microphone access to \(control ? "Meeting Recorder" : "your terminal") in System Settings > Privacy & Security.\n", stderr)
        exit(1)
    }
}
dispatchMain()
