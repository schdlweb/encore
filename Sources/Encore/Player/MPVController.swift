import AppKit
import CMpv
import Observation
import OpenGL.GL3

struct MediaTrack: Identifiable, Hashable {
    var id: Int
    var type: String
    var title: String?
    var lang: String?
    var codec: String?
    var profile: String?
    var channels: Int?
    var isExternal: Bool
    var isDefault: Bool
    var isForced: Bool

    /// Named as a dub or voice-over ("DubLikTV", Russian "Дубляж", "MVO", …).
    var isDub: Bool {
        guard let t = title?.lowercased() else { return false }
        return ["dub", "дубл", "mvo", "dvo", "многоголос", "двухголос", "одноголос", "закадров"].contains { t.contains($0) }
    }

    var languageName: String? {
        guard let lang, lang != "und" else { return nil }
        return Locale.current.localizedString(forLanguageCode: lang) ?? lang.uppercased()
    }

    var codecName: String? {
        guard let codec else { return nil }
        switch codec {
        case "truehd": return "Dolby TrueHD"
        case "eac3": return "Dolby Digital Plus"
        case "ac3": return "Dolby Digital"
        case "dts":
            if let p = profile, p.contains("MA") { return "DTS-HD MA" }
            if let p = profile, p.contains("HRA") || p.contains("HR") { return "DTS-HD HRA" }
            if let p = profile, p.contains("X") { return "DTS:X" }
            return "DTS"
        case "aac": return "AAC"
        case "flac": return "FLAC"
        case "opus": return "Opus"
        case "mp3": return "MP3"
        case "subrip": return "SRT"
        case "ass", "ssa": return "ASS"
        case "hdmv_pgs_subtitle": return "PGS"
        case "webvtt": return "WebVTT"
        case "dvd_subtitle": return "VobSub"
        default: return codec.uppercased()
        }
    }

    var channelLayout: String? {
        switch channels {
        case nil: nil
        case 1: "Mono"
        case 2: "Stereo"
        case 6: "5.1"
        case 8: "7.1"
        case let n?: "\(n) ch"
        }
    }

    var label: String {
        var head = languageName ?? title ?? "Track \(id)"
        if let t = title, languageName != nil, t.lowercased() != languageName?.lowercased() { head += " – \(t)" }
        return head
    }

    var detail: String {
        var parts = [codecName, channelLayout].compactMap { $0 }
        if isForced { parts.append("Forced") }
        if isExternal { parts.append("Addon") }
        return parts.joined(separator: " · ")
    }
}

/// Owns one libmpv instance: options, the event loop, and the OpenGL render context.
/// Observable state is only touched on the main thread; libmpv calls come from its
/// own event queue and from Core Animation's render callback.
@Observable
@MainActor
final class MPVController {
    var position: Double = 0
    var duration: Double = 0
    var paused = false { didSet { updateDisplayAwake() } }
    var buffering = true
    var seeking = false
    var cacheSeconds: Double = 0
    var volume: Double = 100
    var muted = false
    /// Tags the latest ao-volume request, so only its refusal triggers the fallback.
    @ObservationIgnored private var levelRequest: UInt64 = 0
    var speed: Double = 1
    var audioTracks: [MediaTrack] = []
    var subtitleTracks: [MediaTrack] = []
    var selectedAudio: Int?
    var selectedSubtitle: Int?
    var fileLoaded = false { didSet { updateDisplayAwake() } }
    var endedNaturally = false { didSet { updateDisplayAwake() } }
    /// Where the data ran out, when it ran out well before the end of the video (the
    /// connection dropped, or a debrid link expired). mpv reports that exactly as it
    /// reports a real ending. The player takes this and reconnects.
    @ObservationIgnored var cutOffAt: Double?
    /// At the end of the data, already dealt with. mpv also pauses itself there
    /// (keep-open), which the next load undoes.
    @ObservationIgnored private var atEndOfData = false
    var problem: PlaybackProblem?

    @ObservationIgnored nonisolated(unsafe) private var mpv: OpaquePointer?
    @ObservationIgnored nonisolated(unsafe) private var renderContext: OpaquePointer?
    @ObservationIgnored nonisolated private let renderLock = NSLock()
    @ObservationIgnored nonisolated private let eventQueue = DispatchQueue(label: "encore.mpv.events")
    /// Changes waiting for the main thread. mpv reports the position every frame; queueing
    /// each one separately let the main queue fall seconds behind (pause took ~10 s to
    /// show), so changes collect here and the main thread takes them all in one go.
    @ObservationIgnored nonisolated(unsafe) private var pending: [Change] = []
    @ObservationIgnored nonisolated(unsafe) private var flushScheduled = false
    @ObservationIgnored nonisolated private let pendingLock = NSLock()
    @ObservationIgnored nonisolated(unsafe) weak var layer: MPVGLLayer?
    @ObservationIgnored nonisolated(unsafe) private var lastError: String?
    /// vo=libmpv drops the video track if a file starts before the render context
    /// exists, so loads wait for the layer to create it.
    @ObservationIgnored private var renderReady = false
    @ObservationIgnored private var pendingLoad: (() -> Void)?
    /// What's known about the open file. Read on the event queue: while mpv is busy opening
    /// a file or starting the picture, each question waits for it, which froze the whole app
    /// as playback started.
    @ObservationIgnored private var facts = FileFacts()
    /// Counts loads, so an answer about the last file isn't taken for this one.
    @ObservationIgnored private var loadCount = 0
    @ObservationIgnored private var checkingEnd = false

    /// The live player, for the test hooks.
    @ObservationIgnored static weak var current: MPVController?

    /// The caption style this player was made with (its options are set once, at creation).
    @ObservationIgnored private var subtitleStyle: SubtitleStyle = .standard

    init(settings: Settings) {
        defer { Self.current = self }
        subtitleStyle = settings.subtitleStyle
        guard let handle = mpv_create() else {
            problem = .engineFailed
            return
        }
        mpv = handle

        func opt(_ name: String, _ value: String) { mpv_set_option_string(handle, name, value) }
        opt("vo", "libmpv")
        opt("hwdec", settings.hardwareDecoding ? "auto-safe" : "no")
        opt("keep-open", "yes")
        opt("idle", "yes")
        opt("terminal", "no")
        opt("input-default-bindings", "no")
        opt("input-vo-keyboard", "no")
        opt("ytdl", "no")
        opt("user-agent", "Encore/1.0")
        opt("network-timeout", "30")
        opt("cache", "yes")
        if settings.streamBuffer == .memory {
            opt("demuxer-max-bytes", "256MiB")
            opt("demuxer-max-back-bytes", "64MiB")
        } else {
            // Downloads ahead as fast as the connection allows, into a temporary file that
            // mpv deletes when playback stops; a quarter is kept behind for instant rewinds.
            let gb = settings.streamBuffer.rawValue
            opt("cache-on-disk", "yes")
            opt("demuxer-cache-dir", Self.diskCacheDir.path)
            opt("demuxer-max-bytes", "\(gb * 1024 * 3 / 4)MiB")
            opt("demuxer-max-back-bytes", "\(gb * 1024 / 4)MiB")
            opt("cache-secs", "86400")
            opt("demuxer-readahead-secs", "86400")
        }
        // mpv's built-in Lua scripts (on-screen controller, stats, console…) aren't used here;
        // each one is a thread doing work for nothing.
        opt("load-scripts", "no")
        opt("osc", "no")
        for script in ["load-stats-overlay", "load-console", "load-select", "load-positioning",
                       "load-commands", "load-context-menu", "load-auto-profiles", "load-osd-console"] {
            opt(script, "no")
        }
        opt("cache-pause-wait", "2")
        // Audio goes through AVFoundation, which takes the surround mix as it is (7.1 stays
        // 7.1 even on AirPods) and lets macOS apply Spatial Audio to it. Sending it to
        // CoreAudio directly mixed it down to stereo first, and macOS offered no Spatial
        // Audio at all. Passthrough and exclusive mode only exist in CoreAudio.
        opt("ao", settings.passthrough || settings.exclusiveAudio ? "coreaudio" : "avfoundation,coreaudio")
        // Audio: the device decides the channel layout unless the user forces one.
        opt("audio-channels", settings.audioChannels.rawValue)
        opt("audio-spdif", settings.passthrough ? "ac3,eac3,dts,dts-hd,truehd" : "")
        opt("audio-exclusive", settings.exclusiveAudio ? "yes" : "no")
        opt("audio-normalize-downmix", settings.normalizeDownmix ? "yes" : "no")
        // Video
        opt("deband", settings.deband ? "yes" : "no")
        opt("interpolation", "no")
        // Tracks and subtitles
        if !settings.preferredAudioLanguages.isEmpty { opt("alang", settings.preferredAudioLanguages) }
        opt("slang", settings.preferredSubtitleLanguages)
        if !settings.subtitlesOnByDefault { opt("sid", "no") }
        // English subtitles even when the audio is English too.
        opt("subs-with-matching-audio", "yes")
        opt("subs-fallback", "default")
        opt("sub-scale", String(settings.subtitleSize.rawValue))
        switch settings.subtitleStyle {
        case .standard:
            opt("sub-font", "SF Pro Display")
            opt("sub-border-size", "2.5")
            opt("sub-shadow-offset", "1")
        case .clean:
            // White, not bold, no outline to speak of: a barely-there edge and a light,
            // slightly soft drop shadow, just enough to keep it readable on bright scenes.
            let font = Self.cleanFont
            if let dir = Self.bundledFontsDir { opt("sub-fonts-dir", dir.path) }
            opt("sub-font", font)
            opt("sub-bold", "no")
            opt("sub-color", "#FFFFFFFF")
            opt("sub-border-color", "#26000000")
            opt("sub-border-size", "0.8")
            opt("sub-shadow-color", "#4D000000")
            opt("sub-shadow-offset", "0.8")
            opt("sub-blur", "0.8")
            opt("sub-margin-y", String(Int(Self.restingSubtitleMargin)))
            // Styled subtitles (most anime) keep the release's own fonts, dialogue included;
            // where they name a font that isn't there, see noteMissingFont.
        }
        opt("sub-ass-override", "scale")

        // "info" for the subtitle renderer's word that a font is missing; errors as before.
        mpv_request_log_messages(handle, "info")
        guard mpv_initialize(handle) >= 0 else {
            problem = .engineFailed
            return
        }

        let observed: [(String, mpv_format)] = [
            ("time-pos", MPV_FORMAT_DOUBLE), ("duration", MPV_FORMAT_DOUBLE),
            ("pause", MPV_FORMAT_FLAG), ("paused-for-cache", MPV_FORMAT_FLAG),
            ("seeking", MPV_FORMAT_FLAG), ("demuxer-cache-duration", MPV_FORMAT_DOUBLE),
            ("speed", MPV_FORMAT_DOUBLE),
            ("track-list", MPV_FORMAT_NONE), ("video-params", MPV_FORMAT_NONE),
            ("aid", MPV_FORMAT_NONE), ("sid", MPV_FORMAT_NONE),
        ]
        for (name, format) in observed { mpv_observe_property(handle, 0, name, format) }

        let me = Unmanaged.passUnretained(self).toOpaque()
        mpv_set_wakeup_callback(handle, { ctx in
            let c = Unmanaged<MPVController>.fromOpaque(ctx!).takeUnretainedValue()
            c.eventQueue.async { c.drainEvents() }
        }, me)
    }

    /// The app's own subtitle fonts (Encore Sans), if this copy has them.
    static var bundledFontsDir: URL? {
        guard let dir = Bundle.main.resourceURL?.appendingPathComponent("Fonts"),
              FileManager.default.fileExists(atPath: dir.appendingPathComponent("EncoreSans-Regular.ttf").path) else { return nil }
        return dir
    }
    /// The "Encore Sans" subtitle style's font: Encore Sans (scripts/encore-sans), bundled with the
    /// app; Helvetica Neue for a bare build without it.
    static var cleanFont: String { bundledFontsDir == nil ? "Helvetica Neue" : "Encore Sans" }

    /// ~/Library/Caches/Encore/Stream: where the disk buffer lives (emptied when playback stops).
    static let diskCacheDir: URL = {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Encore/Stream", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// The first player after launch also loads the graphics driver and mpv's own libraries,
    /// on the main thread. Done here once ahead of time, so opening it doesn't stall.
    nonisolated static func warmUp() {
        Thread.detachNewThread {
            if let format = MPVGLLayer.makePixelFormat() {
                var context: CGLContextObj?
                CGLCreateContext(format, nil, &context)
                if let context { CGLDestroyContext(context) }
                CGLDestroyPixelFormat(format)
            }
            guard let handle = mpv_create() else { return }
            mpv_set_option_string(handle, "vo", "libmpv")
            mpv_set_option_string(handle, "idle", "yes")
            mpv_set_option_string(handle, "load-scripts", "no")
            mpv_set_option_string(handle, "osc", "no")
            mpv_initialize(handle)
            mpv_terminate_destroy(handle)
        }
    }

    // MARK: Commands

    func load(url: String, headers: [String: String], startAt: Double?, audioLanguages: String? = nil) {
        guard mpv != nil else { return }
        guard renderReady else {
            pendingLoad = { [weak self] in self?.load(url: url, headers: headers, startAt: startAt, audioLanguages: audioLanguages) }
            return
        }
        if let audioLanguages { set("alang", audioLanguages) }
        loadCount += 1
        fileLoaded = false
        endedNaturally = false
        cutOffAt = nil
        stalledChecks = 0
        lastError = nil
        // Out of data, mpv pauses itself (keep-open), perhaps only just now.
        let pausedItself = atEndOfData || getFlag("eof-reached")
        atEndOfData = false
        problem = nil
        buffering = true
        set("start", startAt.map { String(Int($0)) } ?? "none")
        // As a list, not one comma-joined string: a value with a comma in it (a cookie, an
        // Accept header) would otherwise be cut in two.
        setList("http-header-fields", headers.map { "\($0.key): \($0.value)" })
        command(["loadfile", url, "replace"])
        // Only now: while the old file was still open, mpv could pause itself again, and
        // wouldn't report it (paused, then paused), leaving the new one on its first frame.
        if pausedItself { setPaused(false) }
    }

    func addSubtitle(url: String, title: String, lang: String) {
        commandAsync(["sub-add", url, "auto", title, lang])
    }

    func togglePause() { setPaused(!paused) }
    /// Updates the button at once and lets mpv catch up in the background; mpv's own
    /// report follows and confirms it.
    func setPaused(_ value: Bool) {
        paused = value
        setAsync("pause", value ? "yes" : "no")
    }
    // Seeks and track/volume changes are sent without waiting for mpv: on a stream that
    // has stalled, waiting meant the whole window froze until the network answered.
    func seek(to seconds: Double) { commandAsync(["seek", String(seconds), "absolute+keyframes"]) }
    /// To this exact time (used for a scrub preview's own frame time, which is a keyframe,
    /// so it's as quick as a keyframe seek).
    func seekExact(to seconds: Double) { commandAsync(["seek", String(seconds), "absolute+exact"]) }
    func seek(by seconds: Double) { commandAsync(["seek", String(seconds), "relative"]) }
    func setVolume(_ v: Double) {
        volume = Double(Int(min(max(v, 0), 150)))
        applyLevel()
    }
    func toggleMute() {
        muted.toggle()
        applyLevel()
    }

    /// Volume and mute go to the audio output itself (`ao-volume`), which acts at once.
    /// mpv's own `volume` is applied before the output's buffer, and AVFoundation keeps a
    /// lot queued, so a change there was only heard after a noticeable delay. mpv's
    /// `volume` now only carries the boost above 100%. Where the output has no volume
    /// control (passthrough, exclusive mode, no audio yet) it all falls back to mpv's.
    /// `volume` and `muted` are ours alone; mpv's reports aren't read back, so a late
    /// report can't pull the slider back while it's being dragged.
    private func applyLevel() {
        levelRequest &+= 1
        // ao-volume is linear gain; mpv's volume is cubic. Matching it keeps the slider's feel.
        let gain = min(volume, 100) / 100
        setAsync("ao-volume", String(gain * gain * gain * 100), reply: levelRequest)
        setAsync("ao-mute", muted ? "yes" : "no")
        setAsync("volume", String(Int(max(volume, 100))))
        setAsync("mute", "no")
    }

    /// The output refused ao-volume: let mpv's own volume do all of it.
    private func levelFallback(request: UInt64) {
        guard request == levelRequest else { return }
        setAsync("volume", String(Int(volume)))
        setAsync("mute", muted ? "yes" : "no")
    }
    func setSpeed(_ s: Double) {
        speed = s
        setAsync("speed", String(s))
    }
    func selectAudio(_ id: Int) { setAsync("aid", String(id)) }
    func selectSubtitle(_ id: Int?) { setAsync("sid", id.map(String.init) ?? "no") }
    func setSubtitleDelay(_ seconds: Double) { setAsync("sub-delay", String(seconds)) }
    /// How much must be buffered before playback resumes after running out.
    func setRebufferWait(seconds: Int) { setAsync("cache-pause-wait", String(seconds)) }
    func setAudioDelay(_ seconds: Double) { setAsync("audio-delay", String(seconds)) }

    /// A readable snapshot of what is actually playing, for the info panel.
    func mediaInfo() -> [(String, String)] {
        var rows: [(String, String)] = []
        func add(_ label: String, _ value: String?) { if let v = value, !v.isEmpty { rows.append((label, v)) } }

        let w = getString("video-params/w"), h = getString("video-params/h")
        add("Resolution", w.flatMap { w in h.map { "\(w) × \($0)" } })
        add("Video", getString("video-format").map { $0.uppercased() } ?? getString("video-codec"))
        let dv = dolbyVisionProfile()
        switch getString("video-params/gamma") {
        case _ where dv != nil: add("Dynamic range", "Dolby Vision (profile \(dv!))")
        case "pq": add("Dynamic range", "HDR10 (PQ)")
        case "hlg": add("Dynamic range", "HLG")
        case .some: add("Dynamic range", "SDR")
        case nil: break
        }
        add("Frame rate", getDouble("container-fps").map { String(format: "%.3f fps", $0) })
        add("Decoder", getString("hwdec-current").map { $0 == "no" ? "Software" : "Hardware (\($0))" })
        add("Video bitrate", getDouble("video-bitrate").map { String(format: "%.1f Mbps", $0 / 1_000_000) })
        if let a = audioTracks.first(where: { $0.id == selectedAudio }) {
            let atmos = [a.profile, a.title].contains { ($0 ?? "").localizedCaseInsensitiveContains("atmos") }
            add("Audio track", [a.codecName, a.channelLayout, atmos ? "Atmos" : nil].compactMap { $0 }.joined(separator: " "))
        }
        add("Decoded audio", getString("audio-params/hr-channels").map { layout in
            let rate = getDouble("audio-params/samplerate").map { String(format: " · %.1f kHz", $0 / 1000) } ?? ""
            return layout + rate
        })
        let outFormat = getString("audio-out-params/format") ?? ""
        add("Output", outFormat.hasPrefix("spdif")
            ? "Passthrough (\(outFormat.replacingOccurrences(of: "spdif-", with: "").uppercased()))"
            : getString("audio-out-params/hr-channels").map { "PCM \($0)" })
        add("Audio device", getString("audio-device"))
        add("Container", getString("file-format"))
        add("Buffered", getDouble("demuxer-cache-duration").map { String(format: "%.0f s", $0) })
        return rows
    }

    func debugProperty(_ name: String) -> String? { getString(name) }
    func debugCommand(_ args: [String]) { command(args) }
    func debugProperty(_ name: String) -> String { getString(name) ?? "-" }

    /// Whether the video is HDR (PQ or HLG).
    var isHDRVideo: Bool { ["pq", "hlg"].contains(facts.gamma ?? "") }

    private(set) var hdrOutput = false

    /// Real HDR on an HDR screen: mpv outputs PQ (BT.2020) into the half-float buffer and
    /// the layer is marked as extended-range PQ, so highlights go brighter than SDR white.
    /// `peakNits` is the screen's peak. Off: mpv tone-maps to SDR as before.
    func setHDROutput(_ on: Bool, peakNits: Double) {
        guard on != hdrOutput else { return }
        hdrOutput = on
        guard let layer else { applyHDR(on, peakNits: peakNits); return }
        // Fade the picture out, switch mpv's output and the layer's color mode while it's
        // dark (the two never line up on the same frame, which showed as a flash), then
        // fade back in once a frame in the new mode has been drawn.
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.25)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeIn))
        layer.opacity = 0
        CATransaction.commit()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.27) { [weak self, weak layer] in
            guard let self, let layer, self.hdrOutput == on else { return }
            self.applyHDR(on, peakNits: peakNits)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak layer] in
                guard let layer else { return }
                CATransaction.begin()
                CATransaction.setAnimationDuration(0.45)
                CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
                layer.opacity = 1
                CATransaction.commit()
            }
        }
    }

    private func applyHDR(_ on: Bool, peakNits: Double) {
        if on {
            set("target-prim", "bt.2020")
            set("target-trc", "pq")
            set("target-peak", String(Int(peakNits)))
        } else {
            set("target-prim", "auto")
            set("target-trc", "auto")
            set("target-peak", "auto")
        }
        guard let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.wantsExtendedDynamicRangeContent = on
        layer.colorspace = on ? CGColorSpace(name: CGColorSpace.itur_2100_PQ) : MPVGLLayer.sdrColorSpace
        CATransaction.commit()
        layer.setNeedsDisplay()
    }

    /// Short labels for what's actually playing, e.g. ["4K", "Dolby Vision", "5.1"].
    func qualityTags() -> [String] {
        var tags: [String] = []
        if let w = facts.width, let h = facts.height, w > 0 {
            // By width too, so scope films (3840×1600) still count as 4K.
            switch (w, h) {
            case _ where w >= 3200 || h >= 1800: tags.append("4K")
            case _ where w >= 1800 || h >= 1000: tags.append("1080p")
            case _ where w >= 1200 || h >= 700: tags.append("720p")
            default: tags.append("\(h)p")
            }
        }
        if dolbyVisionProfile() != nil {
            tags.append("Dolby Vision")
        } else {
            switch facts.gamma {
            case "pq": tags.append("HDR10")
            case "hlg": tags.append("HLG")
            default: break
            }
        }
        if let a = audioTracks.first(where: { $0.id == selectedAudio }) {
            if (a.profile ?? "").localizedCaseInsensitiveContains("atmos") || (a.title ?? "").localizedCaseInsensitiveContains("atmos") {
                tags.append("Atmos")
            } else if let c = a.channels, c > 2, let layout = a.channelLayout {
                tags.append(layout)
            }
        }
        return tags
    }

    /// Display size of the video (aspect-corrected), once known.
    func videoDisplaySize() -> CGSize? {
        guard let w = facts.displayWidth, let h = facts.displayHeight, w > 0, h > 0 else { return nil }
        return CGSize(width: w, height: h)
    }

    /// The name of the file actually opened (after a season pack picked one).
    func openedFileName() -> String? {
        facts.name
    }

    /// Dolby Vision profile of the video track, if the container says.
    func dolbyVisionProfile() -> Int? {
        facts.dolbyVision ?? (facts.colorMatrix == "dolbyvision" ? 5 : nil)
    }

    func chapters() -> [(title: String, time: Double)] {
        facts.chapters
    }

    /// Asked twice a second rather than observed: mpv only reports a property when it
    /// changes, so a reload that runs out of data again right away (true, then true) goes
    /// unreported and playback would sit on the last frame for good.
    func checkEndOfData() {
        // Once the error card is up, nothing more happens until the user picks something.
        guard fileLoaded, problem == nil, !checkingEnd else { return }
        checkingEnd = true
        let load = loadCount
        eventQueue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            self.enqueue(.endCheck(load: load, ended: Self.int(mpv, "eof-reached", flag: true) == 1,
                                   at: Self.double(mpv, "time-pos"), speed: Self.int(mpv, "cache-speed") ?? 0))
        }
    }

    private func endChecked(load: Int, ended: Bool, at time: Double?, speed: Int) {
        checkingEnd = false
        guard load == loadCount, fileLoaded, problem == nil else { return }
        let stalled = updateStall(speed: speed)
        if ended {
            guard !atEndOfData else { return }
            atEndOfData = true
            // Never further than playback has actually got: a position that jumps as the
            // data runs out mustn't read as having reached the end.
            reportStop(at: min(time ?? position, position + 5))
        } else {
            atEndOfData = false
            // Resumed onto a dead link, mpv can sit there "playing" forever without ever
            // reporting the end of the data.
            if stalled, cutOffAt == nil { reportStop(at: position) }
        }
    }

    private func reportStop(at: Double) {
        if CutoffRecovery.isRealEnding(position: at, duration: duration) { endedNaturally = true } else { cutOffAt = at }
    }

    /// Counted in checks, not clock time, so a Mac that slept doesn't look like a stall.
    @ObservationIgnored private var stalledChecks = 0
    @ObservationIgnored private var lastCheckedPosition = -1.0
    /// 30 s at two checks a second, the same patience mpv's own network timeout has.
    private static let checksBeforeStalled = 60

    /// True once, when playback has gone 30 s without moving and with nothing arriving.
    /// A pause doesn't count, and neither does a slow connection: data still coming in
    /// means it's filling the buffer, however long that takes.
    private func updateStall(speed: Int) -> Bool {
        guard !paused, position == lastCheckedPosition, speed == 0 else {
            lastCheckedPosition = position
            stalledChecks = 0
            return false
        }
        stalledChecks += 1
        guard stalledChecks >= Self.checksBeforeStalled else { return false }
        stalledChecks = 0
        return true
    }

    // MARK: Display sleep

    /// Held while a video is playing, so the screen doesn't dim or sleep mid-episode. (mpv
    /// does this itself only for its own windows; here it draws into Encore's view.)
    @ObservationIgnored private var displayAwake: NSObjectProtocol?

    private func updateDisplayAwake() {
        let playing = mpv != nil && fileLoaded && !paused && !endedNaturally
        if playing, displayAwake == nil {
            displayAwake = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated],
                                                                 reason: "Playing video")
        } else if !playing, let token = displayAwake {
            ProcessInfo.processInfo.endActivity(token)
            displayAwake = nil
        }
    }

    // MARK: Teardown

    func shutdown() {
        // The GL context first, then mpv's: the drawing thread takes them in that order.
        let ctx = layer?.glContext
        if let ctx { CGLLockContext(ctx) }
        renderLock.lock()
        if let rc = renderContext {
            mpv_render_context_set_update_callback(rc, nil, nil)
            if let ctx {
                CGLSetCurrentContext(ctx)
                mpv_render_context_free(rc)
            }
        }
        renderContext = nil
        renderLock.unlock()
        if let ctx { CGLUnlockContext(ctx) }
        guard let handle = mpv else { return }
        mpv_set_wakeup_callback(handle, nil, nil)
        mpv = nil
        updateDisplayAwake()
        nonisolated(unsafe) let dying = handle
        eventQueue.async { mpv_terminate_destroy(dying) }
    }

    // MARK: Caption placement

    /// Encore Sans captions sit where streaming apps put them: up inside the picture, about
    /// 7.5% of the height from the bottom (mpv's own 3% landed on the letterbox edge).
    /// In mpv's units: a 720-high frame, scaled to the window.
    nonisolated static let restingSubtitleMargin: Double = 54

    /// mpv's sub-margin-y that keeps captions `covered` points above the bottom of a view
    /// `height` points tall, or at rest when nothing covers them.
    nonisolated static func subtitleMargin(covered: Double, height: Double) -> Double {
        guard height > 0 else { return restingSubtitleMargin }
        return max(restingSubtitleMargin, (covered / height * 720).rounded())
    }

    /// Lifts Encore Sans captions above the playback controls while they show (`covered` is
    /// how much of the bottom they take), and lets them back down after. SF Pro stays put.
    func placeSubtitles(covered: Double, height: Double) {
        guard subtitleStyle == .clean else { return }
        setAsync("sub-margin-y", String(Int(Self.subtitleMargin(covered: covered, height: height))))
    }

    /// Fonts this file's styled subtitles asked for that it doesn't have.
    @ObservationIgnored private(set) var missingFonts: Set<String> = []
    @ObservationIgnored private var fontOverrides = ""

    private func noteMissingFont(_ family: String) {
        guard subtitleStyle == .clean, missingFonts.insert(family).inserted else { return }
        styleMissingFonts()
    }

    /// Draws the current track's dialogue as plain Encore Sans captions where its own font
    /// is missing; everything else keeps the release's look.
    private func styleMissingFonts() {
        guard subtitleStyle == .clean else { return }
        let overrides = missingFonts.isEmpty ? "" : SubtitleFonts.plainOverrides(
            header: getString("sub-ass-extradata") ?? "", missing: missingFonts,
            font: Self.cleanFont, fontSize: getDouble("sub-font-size") ?? 38)
        guard overrides != fontOverrides else { return }
        fontOverrides = overrides
        set("sub-ass-style-overrides", overrides)
    }

    // MARK: libmpv plumbing

    private func set(_ name: String, _ value: String) {
        guard let mpv else { return }
        mpv_set_property_string(mpv, name, value)
    }

    /// Sets a list option (e.g. HTTP headers) item by item, so no item needs escaping.
    private func setList(_ name: String, _ values: [String]) {
        guard let mpv else { return }
        let strings = values.map { strdup($0) }
        defer { strings.forEach { free($0) } }
        var items = strings.map { s -> mpv_node in
            var n = mpv_node()
            n.format = MPV_FORMAT_STRING
            n.u.string = s
            return n
        }
        items.withUnsafeMutableBufferPointer { buffer in
            var list = mpv_node_list(num: Int32(buffer.count), values: buffer.baseAddress, keys: nil)
            withUnsafeMutablePointer(to: &list) { listPointer in
                var node = mpv_node()
                node.format = MPV_FORMAT_NODE_ARRAY
                node.u.list = listPointer
                mpv_set_property(mpv, name, MPV_FORMAT_NODE, &node)
            }
        }
    }

    private func setAsync(_ name: String, _ value: String, reply: UInt64 = 0) {
        guard let mpv else { return }
        value.withCString { v in
            var p: UnsafePointer<CChar>? = v
            _ = mpv_set_property_async(mpv, reply, name, MPV_FORMAT_STRING, &p)
        }
    }

    private func command(_ args: [String]) {
        guard let mpv else { return }
        var cargs: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) } + [nil]
        defer { for p in cargs { free(UnsafeMutablePointer(mutating: p)) } }
        mpv_command(mpv, &cargs)
    }

    private func commandAsync(_ args: [String]) {
        guard let mpv else { return }
        var cargs: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) } + [nil]
        defer { for p in cargs { free(UnsafeMutablePointer(mutating: p)) } }
        mpv_command_async(mpv, 0, &cargs)
    }

    private func getString(_ name: String) -> String? {
        guard let mpv, let c = mpv_get_property_string(mpv, name) else { return nil }
        defer { mpv_free(c) }
        return String(cString: c)
    }

    private func getDouble(_ name: String) -> Double? {
        guard let mpv else { return nil }
        var d: Double = 0
        return mpv_get_property(mpv, name, MPV_FORMAT_DOUBLE, &d) >= 0 ? d : nil
    }

    private func getInt(_ name: String) -> Int? {
        guard let mpv else { return nil }
        var i: Int64 = 0
        return mpv_get_property(mpv, name, MPV_FORMAT_INT64, &i) >= 0 ? Int(i) : nil
    }

    private func getFlag(_ name: String) -> Bool {
        guard let mpv else { return false }
        var f: Int32 = 0
        return mpv_get_property(mpv, name, MPV_FORMAT_FLAG, &f) >= 0 && f != 0
    }

    private enum Change {
        case double(String, Double)
        case flag(String, Bool)
        case facts(FileFacts)
        case endCheck(load: Int, ended: Bool, at: Double?, speed: Int)
        case fileLoaded
        case endFile(reason: mpv_end_file_reason, error: Int32)
        case audioReconfig
        case levelRefused(UInt64)
        case missingFont(String)
    }

    nonisolated private func drainEvents() {
        // Several of these change together as a file opens: read once for all of them.
        var factsChanged = false
        while let handle = mpv {
            guard let event = mpv_wait_event(handle, 0) else { return }
            let e = event.pointee
            if e.event_id == MPV_EVENT_NONE {
                if factsChanged { enqueue(.facts(FileFacts(handle))) }
                return
            }
            var change: Change?
            switch e.event_id {
            case MPV_EVENT_PROPERTY_CHANGE:
                let p = e.data.assumingMemoryBound(to: mpv_event_property.self).pointee
                let name = String(cString: p.name)
                switch p.format {
                case MPV_FORMAT_DOUBLE: change = .double(name, p.data.assumingMemoryBound(to: Double.self).pointee)
                case MPV_FORMAT_FLAG: change = .flag(name, p.data.assumingMemoryBound(to: Int32.self).pointee != 0)
                default: factsChanged = true // track-list, video-params, aid, sid
                }
            case MPV_EVENT_FILE_LOADED:
                enqueue(.facts(FileFacts(handle)))
                factsChanged = false
                change = .fileLoaded
            case MPV_EVENT_END_FILE:
                let f = e.data.assumingMemoryBound(to: mpv_event_end_file.self).pointee
                change = .endFile(reason: f.reason, error: f.error)
            case MPV_EVENT_AUDIO_RECONFIG:
                change = .audioReconfig
            case MPV_EVENT_SET_PROPERTY_REPLY where e.error < 0 && e.reply_userdata != 0:
                change = .levelRefused(e.reply_userdata)
            case MPV_EVENT_LOG_MESSAGE:
                let m = e.data.assumingMemoryBound(to: mpv_event_log_message.self).pointee
                let text = String(cString: m.text).trimmingCharacters(in: .whitespacesAndNewlines)
                if m.log_level.rawValue <= MPV_LOG_LEVEL_ERROR.rawValue {
                    lastError = text
                } else if let family = SubtitleFonts.missingFamily(inLog: text) {
                    change = .missingFont(family)
                }
            case MPV_EVENT_SHUTDOWN:
                return
            default:
                break
            }
            if let change { enqueue(change) }
        }
    }

    nonisolated private func enqueue(_ change: Change) {
        pendingLock.lock()
        // A newer value of the same number replaces the waiting one (position, cache…).
        if case .double(let name, _) = change,
           let i = pending.lastIndex(where: { if case .double(name, _) = $0 { true } else { false } }) {
            pending[i] = change
        } else {
            pending.append(change)
        }
        let schedule = !flushScheduled
        flushScheduled = true
        pendingLock.unlock()
        guard schedule else { return }
        DispatchQueue.main.async { [weak self] in self?.flush() }
    }

    private func flush() {
        pendingLock.lock()
        let changes = pending
        pending = []
        flushScheduled = false
        pendingLock.unlock()
        for change in changes { apply(change) }
    }

    private func apply(_ change: Change) {
        switch change {
        // Published at most ~4×/s: every change redraws the player, and nothing on screen
        // needs per-frame precision. Jumps (seeks) go through at once.
        case .double("time-pos", let v): if abs(v - position) >= 0.25 { position = v }
        case .double("duration", let v): duration = v
        case .double("demuxer-cache-duration", let v): if abs(v - cacheSeconds) >= 1 { cacheSeconds = v }
        case .double("speed", let v): speed = v
        case .flag("pause", let v): paused = v
        case .flag("paused-for-cache", let v): buffering = v
        case .flag("seeking", let v): seeking = v
        // A new audio output starts at full volume.
        case .audioReconfig: applyLevel()
        case .levelRefused(let request): levelFallback(request: request)
        case .facts(let f):
            facts = f
            audioTracks = f.audio
            subtitleTracks = f.subtitles
            selectedAudio = f.selectedAudio
            selectedSubtitle = f.selectedSubtitle
            styleMissingFonts()
        case .endCheck(let load, let ended, let time, let speed):
            endChecked(load: load, ended: ended, at: time, speed: speed)
        case .missingFont(let family): noteMissingFont(family)
        case .fileLoaded:
            fileLoaded = true
            buffering = false
            missingFonts = []
            styleMissingFonts()
        case .endFile(let reason, let error):
            if reason == MPV_END_FILE_REASON_ERROR {
                let detail = lastError ?? String(cString: mpv_error_string(error))
                NSLog("Encore: playback failed: %@", detail)
                problem = .couldNotPlay
            }
        default: break
        }
    }

    nonisolated static func string(_ mpv: OpaquePointer, _ name: String) -> String? {
        guard let c = mpv_get_property_string(mpv, name) else { return nil }
        defer { mpv_free(c) }
        return String(cString: c)
    }

    nonisolated static func double(_ mpv: OpaquePointer, _ name: String) -> Double? {
        var d: Double = 0
        return mpv_get_property(mpv, name, MPV_FORMAT_DOUBLE, &d) >= 0 ? d : nil
    }

    nonisolated static func int(_ mpv: OpaquePointer, _ name: String, flag: Bool = false) -> Int? {
        if flag {
            var f: Int32 = 0
            return mpv_get_property(mpv, name, MPV_FORMAT_FLAG, &f) >= 0 ? Int(f) : nil
        }
        var i: Int64 = 0
        return mpv_get_property(mpv, name, MPV_FORMAT_INT64, &i) >= 0 ? Int(i) : nil
    }

    // MARK: Rendering (called by MPVGLLayer with its GL context current)

    nonisolated func createRenderContext() {
        renderLock.lock()
        defer { renderLock.unlock() }
        guard renderContext == nil, let mpv else { return }
        let api = strdup("opengl")
        defer { free(api) }
        var initParams = mpv_opengl_init_params(
            get_proc_address: { _, name in
                guard let name else { return nil }
                let symbol = CFStringCreateWithCString(kCFAllocatorDefault, name, CFStringBuiltInEncodings.ASCII.rawValue)
                let bundle = CFBundleGetBundleWithIdentifier("com.apple.opengl" as CFString)
                return CFBundleGetFunctionPointerForName(bundle, symbol)
            },
            get_proc_address_ctx: nil
        )
        var rc: OpaquePointer?
        withUnsafeMutablePointer(to: &initParams) { ip in
            var params = [
                mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: UnsafeMutableRawPointer(api)),
                mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, data: UnsafeMutableRawPointer(ip)),
                mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
            ]
            mpv_render_context_create(&rc, mpv, &params)
        }
        guard let rc else { return }
        renderContext = rc
        // mpv says when a frame is due, and the layer draws it on its own thread. (Core
        // Animation drew it on the main thread, where opening and starting a video stalled
        // the rest of the app.) Unretained: shutdown removes this before the controller goes.
        mpv_render_context_set_update_callback(rc, { ctx in
            guard let ctx else { return }
            Unmanaged<MPVController>.fromOpaque(ctx).takeUnretainedValue().layer?.frameDue()
        }, Unmanaged.passUnretained(self).toOpaque())
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.renderReady = true
            let load = self.pendingLoad
            self.pendingLoad = nil
            load?()
        }
    }

    /// Does mpv have a frame due? (Asked before each draw.)
    nonisolated func wantsFrame() -> Bool {
        renderLock.lock()
        defer { renderLock.unlock() }
        guard let rc = renderContext else { return false }
        return mpv_render_context_update(rc) & UInt64(MPV_RENDER_UPDATE_FRAME.rawValue) != 0
    }

    nonisolated func render(fbo: GLint, width: GLint, height: GLint) {
        renderLock.lock()
        defer { renderLock.unlock() }
        guard let rc = renderContext else { return }
        // Tell mpv the target is half-float so it doesn't dither down to 8 bits.
        var fboParam = mpv_opengl_fbo(fbo: Int32(fbo), w: Int32(width), h: Int32(height), internal_format: 0x881A /* GL_RGBA16F */)
        var flip: Int32 = 1
        // By default mpv holds the call until the frame's display time. Frames are asked
        // for when they're due, so there's nothing to wait for.
        var block: Int32 = 0
        withUnsafeMutablePointer(to: &fboParam) { f in
            withUnsafeMutablePointer(to: &flip) { fl in
                withUnsafeMutablePointer(to: &block) { b in
                    var params = [
                        mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_FBO, data: UnsafeMutableRawPointer(f)),
                        mpv_render_param(type: MPV_RENDER_PARAM_FLIP_Y, data: UnsafeMutableRawPointer(fl)),
                        mpv_render_param(type: MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, data: UnsafeMutableRawPointer(b)),
                        mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
                    ]
                    mpv_render_context_render(rc, &params)
                }
            }
        }
    }

    nonisolated func reportSwap() {
        renderLock.lock()
        if let rc = renderContext { mpv_render_context_report_swap(rc) }
        renderLock.unlock()
    }
}

/// The open file's tracks, picture and chapters, read from mpv in one go (off the main thread).
struct FileFacts {
    var audio: [MediaTrack] = [], subtitles: [MediaTrack] = []
    var selectedAudio: Int?, selectedSubtitle: Int?
    /// The Dolby Vision profile the container gives the video track.
    var dolbyVision: Int?
    var width: Int?, height: Int?, displayWidth: Int?, displayHeight: Int?
    var gamma: String?, colorMatrix: String?
    var name: String?
    var chapters: [(title: String, time: Double)] = []

    init() {}

    init(_ mpv: OpaquePointer) {
        func string(_ n: String) -> String? { MPVController.string(mpv, n) }
        func int(_ n: String) -> Int? { MPVController.int(mpv, n) }
        func flag(_ n: String) -> Bool { MPVController.int(mpv, n, flag: true) == 1 }
        for i in 0..<(int("track-list/count") ?? 0) {
            let p = "track-list/\(i)/"
            guard let type = string(p + "type") else { continue }
            if type == "video" {
                dolbyVision = dolbyVision ?? int(p + "dolby-vision-profile")
                continue
            }
            guard let id = int(p + "id") else { continue }
            let t = MediaTrack(
                id: id, type: type, title: string(p + "title"), lang: string(p + "lang"),
                codec: string(p + "codec"), profile: string(p + "codec-profile"),
                channels: int(p + "demux-channel-count"), isExternal: flag(p + "external"),
                isDefault: flag(p + "default"), isForced: flag(p + "forced")
            )
            if type == "audio" { audio.append(t) } else if type == "sub" { subtitles.append(t) }
        }
        selectedAudio = int("aid")
        selectedSubtitle = int("sid")
        width = int("video-params/w")
        height = int("video-params/h")
        displayWidth = int("video-params/dw")
        displayHeight = int("video-params/dh")
        gamma = string("video-params/gamma")
        colorMatrix = string("video-params/colormatrix")
        name = string("filename/no-ext") ?? string("media-title")
        chapters = (0..<(int("chapter-list/count") ?? 0)).compactMap { i in
            guard let t = MPVController.double(mpv, "chapter-list/\(i)/time") else { return nil }
            return (string("chapter-list/\(i)/title") ?? "", t)
        }
    }
}

/// Core Animation layer that mpv draws each frame into.
/// Drawn on its own queue (see `frameDue`); what it shares with the main thread is locked.
final class MPVGLLayer: CAOpenGLLayer, @unchecked Sendable {
    static let sdrColorSpace = CGColorSpace(name: CGColorSpace.sRGB)
    weak var controller: MPVController?
    private(set) var glContext: CGLContextObj?
    /// Set on resize so the current frame is redrawn at the new size.
    private nonisolated(unsafe) var forceDraw = true
    private let forceLock = NSLock()
    /// Where frames are drawn: off the main thread, so a busy app doesn't hold up the
    /// picture and drawing doesn't hold up the app.
    private let drawQueue = DispatchQueue(label: "encore.mpv.draw", qos: .userInteractive)

    /// A new size: the current frame is drawn again at it, on the drawing thread. (Core
    /// Animation would draw it on the main thread, every step of the window's resize.)
    override var bounds: CGRect {
        didSet {
            guard bounds.size != oldValue.size else { return }
            setForceDraw(true)
            frameDue()
        }
    }

    @discardableResult
    private func setForceDraw(_ on: Bool) -> Bool {
        forceLock.lock()
        defer { forceLock.unlock() }
        let was = forceDraw
        forceDraw = on
        return was
    }

    /// mpv has a frame ready (called from mpv's own thread).
    nonisolated func frameDue() {
        drawQueue.async { [weak self] in
            guard let self else { return }
            CATransaction.begin()
            self.display()
            CATransaction.commit()
            // Nothing on this thread ends a run loop turn to send it.
            CATransaction.flush()
        }
    }

    override init() {
        super.init()
        // Drawn when mpv says, and on resize (`frameDue`); not polled on every refresh.
        isAsynchronous = false
        // The buffer is half-float; without a color space macOS reads float values as
        // linear light, which crushed SDR video's mid-tones (harsh contrast). mpv's normal
        // output is gamma-encoded sRGB/BT.709.
        colorspace = Self.sdrColorSpace
        backgroundColor = NSColor.black.cgColor
    }

    override init(layer: Any) {
        super.init(layer: layer)
        if let l = layer as? MPVGLLayer { controller = l.controller }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func copyCGLPixelFormat(forDisplayMask mask: UInt32) -> CGLPixelFormatObj { Self.makePixelFormat()! }

    nonisolated static func makePixelFormat() -> CGLPixelFormatObj? {
        let attrs: [CGLPixelFormatAttribute] = [
            kCGLPFAOpenGLProfile, CGLPixelFormatAttribute(UInt32(kCGLOGLPVersion_3_2_Core.rawValue)),
            kCGLPFADoubleBuffer, kCGLPFAAccelerated, kCGLPFAAllowOfflineRenderers,
            // Half-float buffer: room for HDR values above SDR white (and finer gradients in SDR).
            kCGLPFAColorFloat, kCGLPFAColorSize, CGLPixelFormatAttribute(64),
            CGLPixelFormatAttribute(0),
        ]
        var pf: CGLPixelFormatObj?
        var count: GLint = 0
        CGLChoosePixelFormat(attrs, &pf, &count)
        return pf
    }

    override func copyCGLContext(forPixelFormat pf: CGLPixelFormatObj) -> CGLContextObj {
        let ctx = super.copyCGLContext(forPixelFormat: pf)
        var swap: GLint = 1
        CGLSetParameter(ctx, kCGLCPSwapInterval, &swap)
        CGLSetCurrentContext(ctx)
        glContext = ctx
        controller?.createRenderContext()
        return ctx
    }

    override func canDraw(inCGLContext ctx: CGLContextObj, pixelFormat pf: CGLPixelFormatObj,
                          forLayerTime t: CFTimeInterval, displayTime ts: UnsafePointer<CVTimeStamp>?) -> Bool {
        let due = controller?.wantsFrame() ?? false
        return setForceDraw(false) || due
    }

    override func draw(inCGLContext ctx: CGLContextObj, pixelFormat pf: CGLPixelFormatObj,
                       forLayerTime t: CFTimeInterval, displayTime ts: UnsafePointer<CVTimeStamp>?) {
        var fbo: GLint = 0
        glGetIntegerv(GLenum(GL_DRAW_FRAMEBUFFER_BINDING), &fbo)
        var viewport: [GLint] = [0, 0, 0, 0]
        glGetIntegerv(GLenum(GL_VIEWPORT), &viewport)
        if viewport[2] > 0, viewport[3] > 0 {
            controller?.render(fbo: fbo, width: viewport[2], height: viewport[3])
        } else {
            glClearColor(0, 0, 0, 1)
            glClear(GLbitfield(GL_COLOR_BUFFER_BIT))
        }
        glFlush()
        controller?.reportSwap()
    }
}

/// NSView hosting the mpv layer, kept at the window's pixel density.
final class MPVVideoView: NSView {
    let glLayer = MPVGLLayer()

    init(controller: MPVController) {
        super.init(frame: .zero)
        glLayer.controller = controller
        controller.layer = glLayer
        // Layer-hosting: assign the layer before turning layers on, so AppKit leaves it alone.
        layer = glLayer
        wantsLayer = true
        // The layer redraws itself on resize, off the main thread.
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        glLayer.contentsScale = window?.backingScaleFactor ?? 2
        // Draw once right away: that is what makes Core Animation create the GL context.
        if window != nil { glLayer.frameDue() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        glLayer.contentsScale = window?.backingScaleFactor ?? 2
    }
}
