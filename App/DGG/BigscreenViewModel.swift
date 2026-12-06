import Foundation
import Observation
import AVKit
import MediaPlayer
import Network
import OSLog
import UIKit
import Security
import DGGKit

/// A chat line plus its resolved badges/colour, computed once on arrival
/// rather than on every redraw — chat runs ~400 messages a minute.
struct DisplayLine: Identifiable, Hashable {
    let line: ChatLine
    let style: FlairStyle
    /// Who sent the message above: some emotes change based on it.
    var previousNick: String?
    /// Set on a whisper. For one we sent, `line.nick` is who it went to.
    var whisper: Whisper?
    /// The emoji Glorp shows before this person's name, if any.
    var icon: String?
    /// An announcement from chat itself, such as a mod removing the hosted
    /// stream. It has no sender, and shows in its own highlighted box.
    var broadcast = false
    var id: UUID { line.id }

    enum Whisper: Hashable { case received, sent }
}

/// One row in the chat rail: either a message, or a cross-message emote combo.
/// What up and down are pointing at in chat, top to bottom.
enum RailFocus: Equatable {
    case pin
    case option(Int)
}

enum ChatItem: Identifiable {
    case message(DisplayLine)
    /// `embeds` is what its posters are watching, for darkening.
    case combo(id: UUID, emote: String, count: Int, embeds: Set<EmbedRef>)

    var id: UUID {
        switch self {
        case .message(let d): return d.id
        case .combo(let id, _, _, _): return id
        }
    }
}

/// Settings live in `UserDefaults`, read once at launch and written on change.
/// Anything missing or unreadable falls back to its default.
/// The Login Key signs in as the user, so it lives in the Keychain and is only
/// ever sent to chat. It's never logged or kept in UserDefaults.
private enum LoginKey {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.murdrd.dgg.loginkey",
    ]

    static func load() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        var found: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &found) == errSecSuccess,
              let data = found as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ key: String?) {
        SecItemDelete(query as CFDictionary)
        guard let key, let data = key.data(using: .utf8) else { return }
        var q = query
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(q as CFDictionary, nil)
    }
}

private enum Saved {
    static func value<T>(_ key: String, _ fallback: T) -> T {
        UserDefaults.standard.object(forKey: key) as? T ?? fallback
    }
    static func choice<T: RawRepresentable>(_ key: String, _ fallback: T) -> T {
        (UserDefaults.standard.object(forKey: key) as? T.RawValue).flatMap(T.init) ?? fallback
    }
    static func store(_ value: Any, _ key: String) {
        UserDefaults.standard.set(value, forKey: key)
    }
}

/// Holds a stream close to the newest video AVPlayer has, and works out how
/// close each stream can stand.
///
/// AVPlayer starts well back and has no setting that moves it:
/// `configuredTimeOffsetFromLive` made no difference to these streams. Once it
/// has buffered up to the edge, everything in front of it past what's needed is
/// delay and nothing else, so this skips it in one go. Asking for 1.5x did
/// nothing on these streams: the rate stayed at 1.
///
/// What it learns is kept in memory only, per stream, so hopping away and back
/// picks up where it was, and it's gone when the stream ends or the app closes.
@MainActor
final class LiveEdge {
    private static let log = Logger(subsystem: "DGGTV", category: "latency")

    /// Seconds of buffer to keep. A stream starts where most run smoothly, and
    /// goes lower for as long as it keeps playing without a stall.
    private static let startingCushion = 3.0
    private static let lowestCushion = 1.0
    private static let highestCushion = 8.0
    private static let longestFreeze: TimeInterval = 6
    /// A little over one segment, so the buffer's low point has been seen.
    private static let samples = 5

    private struct Learned: Codable {
        var cushion = 3.0
        /// How long to go without a stall before trying less buffer. Doubles at
        /// each stall, so a stream settles rather than stalling on a schedule.
        var patience: TimeInterval = 120
        var savedAt = Date()
    }
    /// Kept for a day, so reopening the app later that night starts where the
    /// stream had settled rather than stalling its way back up. After that a
    /// streamer's connection may well be different, so it starts afresh.
    private static let memory: TimeInterval = 24 * 3600
    private static let memoryKey = "liveEdgeLearned"
    private var learned: [String: Learned] = LiveEdge.loadLearned()
    private var token = ""
    private var state = Learned() {
        didSet {
            state.savedAt = Date()
            learned[token] = state
            saveLearned()
        }
    }

    private static func loadLearned() -> [String: Learned] {
        guard let data = UserDefaults.standard.data(forKey: memoryKey),
              let all = try? JSONDecoder().decode([String: Learned].self, from: data) else { return [:] }
        return all.filter { Date().timeIntervalSince($0.value.savedAt) < memory }
    }

    private func saveLearned() {
        let fresh = learned.filter { Date().timeIntervalSince($0.value.savedAt) < Self.memory }
        if let data = try? JSONEncoder().encode(fresh) {
            UserDefaults.standard.set(data, forKey: Self.memoryKey)
        }
    }
    private var steadySince = Date()
    private var lastStall = Date.distantPast
    private var lastSkip = Date.distantPast
    /// AVPlayer reports stalls the picture never shows, which aren't worth
    /// giving up delay for, so this waits to see if the playhead really stopped.
    private var stallReported = false

    private var task: Task<Void, Never>?
    private var stalls: NSObjectProtocol?
    private weak var followed: AVPlayer?
    /// The buffer saws up and down as segments land, so its lowest point over a
    /// segment or so is what's truly spare.
    private var recent: [Double] = []

    private func ahead(_ item: AVPlayerItem) -> Double? {
        guard let range = item.loadedTimeRanges.last?.timeRangeValue else { return nil }
        return CMTimeGetSeconds(CMTimeRangeGetEnd(range)) - CMTimeGetSeconds(item.currentTime())
    }

    private func skip(_ item: AVPlayerItem, by gap: Double, on player: AVPlayer) async {
        Self.log.notice("skip \(gap, format: .fixed(precision: 1))s, keeping \(self.state.cushion, format: .fixed(precision: 1))s")
        let target = CMTimeAdd(item.currentTime(), CMTime(seconds: gap, preferredTimescale: 1000))
        await item.seek(to: target, toleranceBefore: .zero, toleranceAfter: CMTime(seconds: 1, preferredTimescale: 1000))
        // Left alone it sits on what it has until the next segment lands, which
        // loses most of what the skip gained.
        if player.currentItem === item { player.playImmediately(atRate: 1) }
    }

    private func describe(_ item: AVPlayerItem, _ player: AVPlayer) -> String {
        let left = ahead(item).map { String(format: "%.1f", $0) } ?? "?"
        return "status \(player.timeControlStatus.rawValue), "
            + "waiting \(player.reasonForWaitingToPlay?.rawValue ?? "-"), "
            + "rate \(player.rate), buffer \(left)s, keepUp \(item.isPlaybackLikelyToKeepUp)"
    }

    /// A stall means this was too little buffer for this stream.
    private func stalled() {
        guard Date().timeIntervalSince(lastStall) > 5 else { return }
        lastStall = Date()
        steadySince = Date()
        state.cushion = min(state.cushion + 1, Self.highestCushion)
        state.patience = min(state.patience * 2, 1800)
        Self.log.notice("stall, now keeping \(self.state.cushion, format: .fixed(precision: 1))s")
    }

    private func tryLessBuffer() {
        guard state.cushion > Self.lowestCushion,
              Date().timeIntervalSince(steadySince) > state.patience else { return }
        steadySince = Date()
        state.cushion = max(state.cushion - 0.5, Self.lowestCushion)
        Self.log.notice("steady, trying \(self.state.cushion, format: .fixed(precision: 1))s")
    }

    /// `onStuck` runs if the picture stops for good. AVPlayer doesn't always
    /// recover from a freeze by itself, and opening the stream again does.
    func follow(_ item: AVPlayerItem, token: String, on player: AVPlayer,
                onStuck: @escaping () -> Void) {
        stop()
        let known = learned[token]
        self.token = token
        state = known ?? Learned()
        followed = player
        steadySince = Date()
        lastStall = .distantPast
        lastSkip = .distantPast
        recent = []
        stalls = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.playbackStalledNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stallReported = true }
        }
        task = Task { [weak self, weak player, weak item] in
            var position = item?.currentTime().seconds ?? 0
            var movedAt = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let player, let item, player.currentItem === item else { return }

                let now = item.currentTime().seconds
                if self.stallReported {
                    self.stallReported = false
                    if now < position + 0.5 { self.stalled() } else { Self.log.notice("stall that never showed") }
                }
                // Pausing is the user's, so only waiting counts as stuck.
                if now > position + 0.1 || player.timeControlStatus != .waitingToPlayAtSpecifiedRate {
                    position = now
                    movedAt = Date()
                } else if Date().timeIntervalSince(movedAt) > Self.longestFreeze {
                    Self.log.error("stuck, reopening: \(self.describe(item, player))")
                    self.stalled()
                    onStuck()
                    return
                }

                guard player.timeControlStatus == .playing, let ahead = self.ahead(item) else { continue }
                self.tryLessBuffer()

                self.recent = (self.recent + [ahead]).suffix(Self.samples)
                let gap = (self.recent.min() ?? 0) - self.state.cushion
                guard self.recent.count == Self.samples, gap > 0.75,
                      Date().timeIntervalSince(self.lastSkip) > 15 else { continue }
                await self.skip(item, by: gap, on: player)
                self.lastSkip = Date()
                self.recent = []
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        if let stalls { NotificationCenter.default.removeObserver(stalls) }
        stalls = nil
        followed = nil
    }

    /// Streams that have ended start from scratch if they come back.
    /// Drops what's over a day old. A stream that ends keeps its entry until
    /// then, in case it's back later the same night.
    func forget(allBut live: Set<String>) {
        // Called every time the list is ranked, so it only writes when
        // something has actually aged out.
        let fresh = learned.filter { Date().timeIntervalSince($0.value.savedAt) < Self.memory }
        guard fresh.count != learned.count else { return }
        learned = fresh
        saveLearned()
    }
}

@MainActor
@Observable
final class BigscreenViewModel {

    enum Link: Equatable {
        case connecting
        case live
        case retrying(inSeconds: Int)

        var label: String {
            switch self {
            case .connecting: return "Connecting…"
            case .live: return "Live"
            case .retrying(let s): return "Reconnecting in \(s)s…"
            }
        }
    }

    var lines: [DisplayLine] = []
    /// What the rail actually draws, with combos folded in.
    var items: [ChatItem] = []
    /// Emote names, so a single-emote message can be recognised as a combo.
    var emotePrefixes: Set<String> = []
    var link: Link = .connecting
    var connected: Bool { link == .live }
    var viewerCount = 0

    // MARK: - Settings
    /// destiny.gg can split chat by what each person is watching. Every line
    /// carries `watching`, so this is just a filter.
    /// Plays Kick close to live. Off plays the ordinary stream.
    /// On mobile data, plays well behind live so there's a reserve to ride out
    /// a dead spot. Takes effect when a stream next opens.
    var cushionOnData: Bool = Saved.value("cushionOnData", true) {
        didSet { Saved.store(cushionOnData, "cushionOnData") }
    }
    private var onCellular = false
    private var wantsCushion: Bool { cushionOnData && onCellular }

    var minimizesLatency: Bool = Saved.value("minimizesLatency", true) {
        didSet {
            Saved.store(minimizesLatency, "minimizesLatency")
            guard let selected, selected.platform == .kick else { return }
            load(selected, quality: wantsQuality)
        }
    }

    /// Set by the view: true while a stream is open rather than the list.
    var isWatching = false
    /// Dims lines from people watching something else, as destiny.gg can.
    /// Saved under its old key: 2 meant this, and anything else is off.
    var darkensOtherEmbeds: Bool = Saved.value("chatFilter", 0) == 2 {
        didSet { Saved.store(darkensOtherEmbeds ? 2 : 0, "chatFilter") }
    }
    var chatWidth: Double = Saved.value("chatWidth", 540) {
        didSet { Saved.store(chatWidth, "chatWidth") }
    }
    var barAutoHideSeconds: Double = Saved.value("barAutoHideSeconds", 4) {
        didSet { Saved.store(barAutoHideSeconds, "barAutoHideSeconds") }
    }
    /// The top of the slider means the bar stays up for good.
    static let barNeverHides: Double = 15
    var chatFontSize: Double = Saved.value("chatFontSize", 15) {
        didSet { Saved.store(chatFontSize, "chatFontSize") }
    }

    enum ChatSide: String, CaseIterable { case right, left
        var label: String { rawValue.capitalized }
        var next: ChatSide { self == .right ? .left : .right }
    }
    /// Overlay floats over the video; pinned shrinks the video beside an
    /// opaque chat column.
    enum ChatMode: String, CaseIterable { case overlay, pinned
        var label: String { rawValue.capitalized }
        var next: ChatMode { self == .overlay ? .pinned : .overlay }
    }
    var chatSide: ChatSide = Saved.choice("chatSide", .right) {
        didSet { Saved.store(chatSide.rawValue, "chatSide") }
    }
    var chatMode: ChatMode = Saved.choice("chatMode", .overlay) {
        didSet { Saved.store(chatMode.rawValue, "chatMode") }
    }
    /// Highlighting a row on Home plays that stream muted behind the list.
    var previewOnHome: Bool = Saved.value("previewOnHome", false) {
        didSet { Saved.store(previewOnHome, "previewOnHome") }
    }
    /// Where the latency counter sits over the video, if anywhere.
    enum LatencyCorner: Int, CaseIterable {
        case off, topLeft, topRight, bottomLeft, bottomRight
        var label: String {
            switch self {
            case .off:         return "Off"
            case .topLeft:     return "Top left"
            case .topRight:    return "Top right"
            case .bottomLeft:  return "Bottom left"
            case .bottomRight: return "Bottom right"
            }
        }
        var next: LatencyCorner {
            LatencyCorner(rawValue: (rawValue + 1) % Self.allCases.count) ?? .off
        }
    }
    var latencyCorner: LatencyCorner = Saved.choice("latencyCorner", .off) {
        didSet { Saved.store(latencyCorner.rawValue, "latencyCorner") }
    }

    /// Sending takes a one second hold, so a stray tap can't post.
    var holdToSend: Bool = Saved.value("holdToSend", true) {
        didSet { Saved.store(holdToSend, "holdToSend") }
    }
    /// In landscape, the picture runs under the camera instead of stopping short of it.
    /// Whisper notifications; see `WhisperAlerts`.
    var whisperAlerts: Bool = WhisperAlerts.on {
        didSet {
            WhisperAlerts.on = whisperAlerts
            WhisperAlerts.setBadge(whispers.unread)
            if whisperAlerts {
                Task {
                    if await WhisperAlerts.askPermission() { WhisperAlerts.scheduleCheck() }
                    else { whisperAlerts = false }
                }
            }
        }
    }

    var pastCamera: Bool = Saved.value("pastCamera", true) {
        didSet { Saved.store(pastCamera, "pastCamera") }
    }

    var latencyShown: Bool = Saved.value("latencyShown", false) {
        didSet { Saved.store(latencyShown, "latencyShown") }
    }

    // Listening

    /// Audio only: no picture, and the lowest quality the stream offers.
    var audioOnly: Bool = Saved.value("audioOnly", false) {
        didSet {
            Saved.store(audioOnly, "audioOnly")
            // Whatever was true of the picture before, it starts afresh now.
            noPicture = false
            applyQuality()
            reloadForAudioPath()
        }
    }
    /// YouTube plays in its own web player, which has no audio-only form.
    var audioMode: Bool { audioOnly && selected?.platform != .youtube }

    /// Evens out loud and quiet in audio only, like Compresstiny's Auto volume.
    /// AVPlayer won't let its sound be processed, so this plays the audio itself.
    var autoVolume: Bool = Saved.value("autoVolume", false) {
        didSet {
            Saved.store(autoVolume, "autoVolume")
            reloadForAudioPath()
        }
    }
    /// True while `autoVolumePlayer` is the one making the sound.
    private var engineActive = false
    private var enginePlaying = false
    @ObservationIgnored private lazy var autoVolumePlayer: AutoVolumePlayer = {
        let p = AutoVolumePlayer()
        p.onPlaying = { [weak self] playing in
            self?.enginePlaying = playing
            self?.updatePlaying()
        }
        p.onRestartNeeded = { [weak self] in
            guard let self, self.engineActive, let ref = self.selected else { return }
            self.load(ref, quality: self.wantsQuality)
        }
        p.onRouteLost = { [weak self] in self?.pauseListening() }
        p.onUnsupported = { [weak self] in
            guard let self, self.engineActive, let ref = self.selected else { return }
            self.noAutoVolume.insert(ref.token)
            self.load(ref, quality: self.wantsQuality)
        }
        return p
    }()
    /// Streams whose audio it couldn't read, which go back to AVPlayer.
    private var noAutoVolume: Set<String> = []

    private func usesAutoVolume(_ ref: EmbedRef) -> Bool {
        autoVolume && audioOnly && (ref.platform == .kick || ref.platform == .twitch)
            && !noAutoVolume.contains(ref.token)
    }

    /// Switching to or from Auto volume changes what plays the sound.
    private func reloadForAudioPath() {
        guard let ref = selected, ref.playsInApp, usesAutoVolume(ref) != engineActive else { return }
        load(ref, quality: wantsQuality)
    }
    var backgroundAudio: Bool = Saved.value("backgroundAudio", true) {
        didSet { Saved.store(backgroundAudio, "backgroundAudio") }
    }
    /// Next and previous from outside the app skip YouTube, which can't play
    /// with the phone locked.
    var mediaControlsSkipYouTube: Bool = Saved.value("mediaControlsSkipYouTube", true) {
        didSet {
            Saved.store(mediaControlsSkipYouTube, "mediaControlsSkipYouTube")
            updateNowPlaying()
        }
    }
    /// Zoom past black bars burned into a stream, as the TV app does. See `BarDetector`.
    var cropsBars: Bool = Saved.value("cropsBars", true) {
        didSet { Saved.store(cropsBars, "cropsBars") }
    }
    var pipOnLeave: Bool = Saved.value("pipOnLeave", true) {
        didSet { Saved.store(pipOnLeave, "pipOnLeave") }
    }
    /// Pinch zoom on the picture, and where it's been moved to. Kept here so it
    /// stays through a change of stream, until it's pinched back out.
    var videoZoom: CGFloat = 1
    var videoPan: CGSize = .zero

    var pipActive = false {
        didSet { applyQuality() }
    }
    private var inBackground = false
    private var pausedAt: Date?
    /// The cap for sound without picture. Twitch has a rendition that's audio
    /// alone at full quality, and this is low enough to land on it. Kick has
    /// none, and squeezes the sound in its small renditions too: 160p carries
    /// 51 kbps and 360p 67, against 196 in 480p and up. So Kick may go up to
    /// 480p, and still drops lower by itself when the signal is weak.
    private static func audioBitRate(for ref: EmbedRef?) -> Double {
        ref?.platform == .kick ? 1_500_000 : 200_000
    }
    @ObservationIgnored private lazy var nowPlaying = NowPlaying(
        play: { [weak self] in self?.resumeListening() },
        pause: { [weak self] in self?.pauseListening() },
        toggle: { [weak self] in self?.togglePause() },
        next: { [weak self] in self?.remoteStep(1) },
        previous: { [weak self] in self?.remoteStep(-1) })

    /// Nobody is looking at the picture, so don't download one.
    private var wantsAudioOnly: Bool { audioMode || (inBackground && !pipActive) }

    private func applyQuality() {
        guard !engineActive else { return }
        player.currentItem?.preferredPeakBitRate = peak(wantsAudioOnly ? Self.audioBitRate(for: shown ?? selected) : wantsQuality,
                                                        rewritten: liveLoaders[active] != nil)
    }

    func enteredBackground() {
        inBackground = true
        WhisperAlerts.scheduleCheck()
        let keeps = selected != nil && selected?.platform != .youtube && shown != nil
            && (backgroundAudio || pipActive)
        if keeps {
            applyQuality()
        } else {
            suspend()
        }
    }

    func enteredForeground() {
        inBackground = false
        applyQuality()
        foregrounded()
        resume()
    }

    /// Paused by the user, from the app or the lock screen. Nothing recovers a
    /// stream while this is set.
    private(set) var userPaused = false

    func togglePause() {
        if userPaused { resumeListening() } else { pauseListening() }
    }

    private func pauseListening() {
        guard let selected else { return }
        // YouTube's player is a web view, which the picture tells to pause.
        guard selected.youTubeAppURL == nil else {
            userPaused = true
            return
        }
        if engineActive { autoVolumePlayer.pause() } else { player.pause() }
        pausedAt = Date()
        userPaused = true
        updateNowPlaying()
    }

    /// Picks up live: a stream paused for long has fallen behind, so it reloads.
    private func resumeListening() {
        defer { pausedAt = nil }
        userPaused = false
        if selected?.youTubeAppURL != nil { return }
        if let pausedAt, Date().timeIntervalSince(pausedAt) > 5, let selected {
            load(selected, quality: wantsQuality)
        } else if engineActive {
            autoVolumePlayer.resume()
        } else {
            player.play()
        }
    }

    /// Names the stream just picked, not the one still on screen while it
    /// loads, so the lock screen and the car show where a skip went at once.
    private func updateNowPlaying() {
        // YouTube plays in a web page, not through the players behind this.
        guard let current = selected ?? shown, current.platform != .youtube else {
            followRadio(false)
            nowPlaying.clear()
            return
        }
        if let shown {
            followRadio(shown.platform == .kick && shown.path.lowercased() == DGGRadio.channel)
        } else {
            followRadio(false)
        }
        // The song belongs to what's playing, so not while the next one loads.
        let song = shown == current ? radioTrack : nil
        nowPlaying.show(title: song?.title ?? name(for: current),
                        subtitle: song?.artist ?? titles[current.token] ?? "destiny.gg",
                        album: song.map { s in
                            [name(for: current), s.requestedBy.map { "queued by \($0)" }]
                                .compactMap { $0 }.joined(separator: " · ")
                        },
                        artwork: song == nil ? nil : radioArt,
                        playing: engineActive ? !userPaused : player.timeControlStatus != .paused,
                        canGoNext: remoteTarget(1) != nil,
                        canGoBack: remoteTarget(-1) != nil)
    }

    /// Where next or previous on the lock screen, Control Center or in the car
    /// goes. YouTube plays in a web page, which stops while the phone is locked,
    /// so those controls pass over it unless that's turned off.
    private func remoteTarget(_ delta: Int) -> EmbedRef? {
        let list = switchableEmbeds
        var i = (list.firstIndex { $0.ref == selected } ?? (delta > 0 ? -1 : list.count)) + delta
        while list.indices.contains(i) {
            let ref = list[i].ref
            if !mediaControlsSkipYouTube || ref.platform != .youtube { return ref }
            i += delta
        }
        return nil
    }

    private func remoteStep(_ delta: Int) {
        guard let ref = remoteTarget(delta) else { return }
        select(ref)
        updateNowPlaying()
    }

    // MARK: - dggJams songs

    /// The song dggJams is playing where the listener is, which runs behind
    /// the radio by however late the stream is. Nil off dggJams, or while the
    /// station is quiet.
    @ObservationIgnored private var radioTrack: DGGRadio.Track?
    @ObservationIgnored private var radioArt: UIImage?
    @ObservationIgnored private var radioArtURL: URL?
    @ObservationIgnored private var radioFollower: Task<Void, Never>?

    private func followRadio(_ on: Bool) {
        if on {
            guard radioFollower == nil else { return }
            radioFollower = Task { [weak self] in await self?.runRadio() }
        } else if radioFollower != nil {
            radioFollower?.cancel()
            radioFollower = nil
            radioTrack = nil
            radioArt = nil
            radioArtURL = nil
        }
    }

    /// How far behind real time the sound is, from the stream's program
    /// date-times. Kick runs about half a minute behind when they're missing.
    private var streamLag: TimeInterval {
        let playhead = engineActive ? autoVolumePlayer.playheadDate : player.currentItem?.currentDate()
        guard let playhead else { return 30 }
        return min(max(Date().timeIntervalSince(playhead), 0), 120)
    }

    private func runRadio() async {
        // Each change of track and when it happened at the radio; the newest
        // one old enough to have reached the stream is what's heard.
        var timeline: [(at: Date, track: DGGRadio.Track?)] = []
        var lastAsk = Date.distantPast
        while !Task.isCancelled {
            if Date().timeIntervalSince(lastAsk) >= 10 {
                lastAsk = Date()
                if let state = try? await DGGRadio.state(), !Task.isCancelled {
                    if timeline.isEmpty { timeline.append((.distantPast, state.previous)) }
                    if timeline.last?.track?.id != state.current?.id {
                        timeline.append((state.changedAt ?? Date(), state.current))
                        timeline = Array(timeline.suffix(4))
                    }
                }
            }
            let heardUntil = Date().addingTimeInterval(-streamLag)
            let heard = timeline.last { $0.at <= heardUntil }?.track
            if heard != radioTrack {
                radioTrack = heard
                if heard?.artwork != radioArtURL {
                    radioArtURL = heard?.artwork
                    radioArt = nil
                    updateNowPlaying()
                    if let url = heard?.artwork {
                        let image = await Self.radioArtwork(url)
                        guard !Task.isCancelled, radioArtURL == url else { continue }
                        radioArt = image
                    }
                }
                updateNowPlaying()
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// YouTube's large cover isn't there for every video; the medium one is.
    private static func radioArtwork(_ url: URL) async -> UIImage? {
        var urls = [url]
        if url.lastPathComponent == "maxresdefault.jpg" {
            urls.append(url.deletingLastPathComponent().appendingPathComponent("hqdefault.jpg"))
        }
        for u in urls {
            if let (data, resp) = try? await URLSession.shared.data(from: u),
               (resp as? HTTPURLResponse)?.statusCode == 200, let image = UIImage(data: data) {
                return image
            }
        }
        return nil
    }

    /// A phone call or an alarm stops the audio, and iOS says when to carry on.
    private func watchInterruptions() {
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            let info = note.userInfo
            let type = (info?[AVAudioSessionInterruptionTypeKey] as? UInt)
                .flatMap(AVAudioSession.InterruptionType.init)
            let options = AVAudioSession.InterruptionOptions(
                rawValue: info?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            MainActor.assumeIsolated {
                guard let self else { return }
                // Paused by hand before the call, it stays paused after it.
                guard !self.userPaused else { return }
                if type == .began {
                    self.pausedAt = Date()
                } else if type == .ended, options.contains(.shouldResume) {
                    self.resumeListening()
                }
            }
        }
    }

    // People

    private(set) var ignored = Set(Saved.value("ignoredNicks", [String]())) {
        didSet { Saved.store(Array(ignored), "ignoredNicks") }
    }
    private(set) var highlighted = Set(Saved.value("highlightNicks", [String]())) {
        didSet { Saved.store(Array(highlighted), "highlightNicks") }
    }
    /// Bumped when a change means rows already on screen have to be redrawn.
    private(set) var rowStyle = 0
    /// Text waiting to go in the message box. The box takes it and clears this.
    var composerPrefill: String?
    @ObservationIgnored private var mentionPattern: (nick: String, regex: NSRegularExpression?)?

    func isIgnored(_ nick: String) -> Bool { ignored.contains(nick.lowercased()) }
    func isHighlighted(_ nick: String) -> Bool { highlighted.contains(nick.lowercased()) }
    func isMe(_ nick: String) -> Bool { accountName?.lowercased() == nick.lowercased() }

    func setIgnored(_ nick: String, _ on: Bool) {
        if on {
            ignored.insert(nick.lowercased())
            purge(nick)
        } else {
            ignored.remove(nick.lowercased())
        }
    }

    func toggleHighlight(_ nick: String) {
        let key = nick.lowercased()
        if highlighted.remove(key) == nil { highlighted.insert(key) }
        rowStyle += 1
    }

    private func purge(_ nick: String) {
        let target = nick.lowercased()
        lines.removeAll { $0.line.nick.lowercased() == target }
        pending.removeAll { $0.line.nick.lowercased() == target }
        items.removeAll {
            if case .message(let d) = $0 { return d.line.nick.lowercased() == target }
            return false
        }
    }

    /// As on the site: a line that says your name, or comes from someone you've
    /// chosen to highlight, but never your own, and links don't count.
    func isHighlighted(_ item: ChatItem) -> Bool {
        guard case .message(let d) = item else { return false }
        if d.whisper == .received { return true }
        if d.whisper == .sent || isMe(d.line.nick) { return false }
        if isHighlighted(d.line.nick) { return true }
        return mentionsMe(d.line.text)
    }

    /// Says your name, as a word; links don't count.
    func mentionsMe(_ text: String) -> Bool {
        guard let me = accountName, text.localizedCaseInsensitiveContains(me) else { return false }
        if mentionPattern?.nick != me {
            let pattern = "\\b" + NSRegularExpression.escapedPattern(for: me) + "\\b"
            mentionPattern = (me, try? NSRegularExpression(pattern: pattern, options: .caseInsensitive))
        }
        let text = text.split(separator: " ").map(String.init)
            .filter { !ChatText.isLink($0) }.joined(separator: " ")
        let all = NSRange(location: 0, length: (text as NSString).length)
        return mentionPattern?.regex?.firstMatch(in: text, range: all) != nil
    }

    /// Their last few messages, from the site. Nil if it wouldn't say.
    func stalk(_ nick: String) async -> [StalkedLine]? {
        try? await ChatHistory.stalk(nick, limit: 10, loginKey: LoginKey.load(), siteCookies: site.header)
    }

    /// Why chat refused the last message, for a few seconds.
    private(set) var chatNotice: String?
    private var noticeHide: Task<Void, Never>?

    /// Chat answers a refused message with a bare reason such as `muted`.
    private func showNotice(_ raw: String) {
        let reason = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\" \n"))
        let known = ["muted": "You're muted", "banned": "You're banned",
                     "throttled": "Slow down a little", "duplicate": "You just said that",
                     "needlogin": "Sign in to chat", "submode": "Chat is in sub-only mode"]
        say(known[reason] ?? "Message not sent (\(reason))")
    }

    private func say(_ notice: String) {
        chatNotice = notice
        noticeHide?.cancel()
        noticeHide = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.chatNotice = nil
        }
    }

    /// True when a line is about something other than what you're watching.
    func isOffTopic(_ item: ChatItem) -> Bool {
        if case .message(let d) = item, d.broadcast { return false }
        guard darkensOtherEmbeds, isWatching, let sel = selected else { return false }
        // With one thing on there's nothing else to tell apart, so chat shows
        // as normal whatever the setting. Destiny's own streams (Kick, YouTube)
        // are one thing: people on any of them are watching the same stream.
        guard Set(embeds.map { topic($0.ref) }).count > 1 else { return false }
        let mine = topic(sel)
        // Someone watching nothing in chat is nearly always watching somewhere
        // else (a TV, another tab): Destiny while he's live, otherwise the
        // main embed. They're greyed only if you're watching something else.
        // A tag for something not in the list (a stream that's ended, a
        // video no one else is on, an old pick stuck on someone) counts the
        // same: there's no choosing it here, and it greyed people whatever
        // you watched.
        let destinyOn = !(destinyLiveTokens?.isEmpty ?? true)
        let nothing = destinyOn ? "destiny" : embeds.max { $0.viewers < $1.viewers }.map { topic($0.ref) }
        let listed = Set(embeds.map { topic($0.ref) })
        func on(_ ref: EmbedRef?) -> String? {
            guard let ref, listed.contains(topic(ref)) else { return nothing }
            return topic(ref)
        }
        switch item {
        case .message(let d):
            return on(d.line.watching?.embed) != mine
        case .combo(_, _, _, let refs):
            let topics = refs.isEmpty ? [nothing] : refs.map(on)
            return !topics.contains(mine)
        }
    }

    /// What an embed shows, for telling chat apart: Destiny's live streams
    /// all count as one, anything else as itself.
    private func topic(_ ref: EmbedRef) -> String {
        destinyLiveTokens?.contains(ref.token) == true ? "destiny" : ref.token
    }

    /// A message that is EXACTLY one emote can start or extend a combo.
    private func comboToken(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard !t.contains(" "), emotePrefixes.contains(t) else { return nil }
        return t
    }

    var embeds: [EmbedTracker.Entry] = [] {
        didSet {
            // An empty list only means it hasn't arrived yet.
            guard !embeds.isEmpty else { return }
            liveEdge.forget(allBut: Set(embeds.map(\.ref.token)).subtracting(offline))
        }
    }
    /// What the player can switch between. YouTube is included even though it
    /// can't play here: landing on one offers to open it instead.
    var switchableEmbeds: [EmbedTracker.Entry] {
        embeds.filter { $0.ref.playsInApp || $0.ref.youTubeAppURL != nil }
    }

    /// YouTube embeds arrive as bare video ids. Token -> channel name.
    private(set) var channelNames: [String: String] = [:]
    /// Token -> stream title, for any platform that gives one.
    private(set) var titles: [String: String] = [:]
    private var nameLookups: Set<String> = []
    /// Private or removed videos.
    private var unavailableVideos: Set<String> = []
    /// Token -> is it live, and when that was last checked.
    private var videoLive: [String: (live: Bool, checked: Date)] = [:]

    func name(for ref: EmbedRef) -> String {
        channelNames[ref.token] ?? ref.displayName
    }

    private func apply(_ s: StreamStatus, to token: String) {
        if let channel = s.channel { channelNames[token] = channel }
        if let title = s.title { titles[token] = title }
        if s.unavailable { unavailableVideos.insert(token) }
        else if s.channel != nil { unavailableVideos.remove(token) }
    }

    /// New videos shouldn't wait for the 25s check to get a name.
    private func lookUpNewVideos(_ refs: [EmbedRef]) {
        for ref in refs where ref.youTubeAppURL != nil {
            guard nameLookups.insert(ref.token).inserted else { continue }
            Task { [resolver] in
                apply(await resolver.status(ref), to: ref.token)
                tick()
            }
        }
    }

    /// When a streamer restarts, the ended stream lingers with a few viewers.
    /// A channel listed twice is the signal: only then is it worth fetching
    /// the watch pages to see which one is really live. A lone finished video
    /// stays, since a mod may have put it up for everyone to watch.
    private func hiddenDuplicates(_ refs: [EmbedRef]) -> Set<String> {
        let videos = refs.filter { $0.youTubeAppURL != nil && channelNames[$0.token] != nil }
        var hidden: Set<String> = []
        for group in Dictionary(grouping: videos, by: { channelNames[$0.token] }).values
        where group.count > 1 {
            for ref in group { checkLive(ref) }
            let live = group.filter { videoLive[$0.token]?.live == true }
            guard !live.isEmpty else { continue }
            hidden.formUnion(group.filter { videoLive[$0.token]?.live == false }.map(\.token))
        }
        return hidden
    }

    private func checkLive(_ ref: EmbedRef) {
        if let known = videoLive[ref.token],
           Date().timeIntervalSince(known.checked) < 120 { return }
        // Claimed now so the 3s tick can't start a second fetch of the page.
        videoLive[ref.token] = (videoLive[ref.token]?.live ?? false, Date())
        Task {
            let state = await YouTubeInfo.pageState(videoID: ref.path)
            if state == .unknown {
                videoLive[ref.token] = nil
                return
            }
            if state == .unavailable { unavailableVideos.insert(ref.token) }
            videoLive[ref.token] = (state == .live, Date())
            tick()
        }
    }
    var selected: EmbedRef?
    /// What was playing before returning to the list, so focus lands back on
    /// that row rather than jumping to the top.
    private(set) var lastWatched: EmbedRef?
    var streamURL: URL?
    var playerError: String?
    /// A YouTube thumbnail filling in for video. Downloaded before it's shown,
    /// and kept until something replaces it, so there's never a gap.
    private(set) var backdrop: UIImage?
    private var thumbnails: [String: UIImage] = [:]

    /// TWO players for the whole app lifetime, taking turns. The next stream
    /// loads out of sight while the current one keeps playing, then they swap,
    /// so changing streams never shows a gap. Creating one inside `body` makes
    /// a new one on every redraw, and the stream never gets past buffering.
    let players: [AVPlayer] = [BigscreenViewModel.makePlayer(), BigscreenViewModel.makePlayer()]
    /// Which one is the current stream.
    private(set) var active = 0
    /// Which one is drawn on top. Both stay fully opaque, because a hidden
    /// player may not decode: the next stream comes up underneath the current
    /// one, then the current one fades out to reveal it.
    private(set) var top = 0
    private(set) var fadingOut: Int?
    /// Whether each player has a frame to show.
    @ObservationIgnored private var displayReady = [false, false]

    func setDisplayReady(_ ready: Bool, player index: Int) {
        displayReady[index] = ready
        if ready, index == active { noPicture = false }
    }

    /// Playing, but with no frame to show after a fair wait. Sound may still be
    /// coming through, so this says so rather than leaving a silent black box.
    private(set) var noPicture = false
    var player: AVPlayer { players[active] }
    private var standby: AVPlayer { players[1 - active] }

    private static func makePlayer() -> AVPlayer {
        let p = AVPlayer()
        // Leave this TRUE. Setting it false starts playback before enough is
        // buffered; on a slow decoder it stalls at once and never recovers
        // (the playhead freezes a few seconds in and AVKit just reheartbeats).
        p.automaticallyWaitsToMinimizeStalling = true
        // Keeps the sound going when the app leaves the screen, picture attached or not.
        p.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        return p
    }

    /// Lines arrive in bursts (~400/min). Buffer them and flush on a timer so
    /// SwiftUI redraws a few times a second instead of per message.
    private var pending: [DisplayLine] = []
    /// Lines waiting while chat is scrolled back.
    var pendingCount: Int { pending.count }

    private let client = ChatClient()
    /// Only used when the site's feed can't be reached.
    private let tracker = EmbedTracker()

    /// Someone's colour and flair icons from their features, as chat draws them.
    func style(features: [String]) -> FlairStyle {
        FlairStyle.resolve(features: features, catalog: flairs, hidden: glorp.hiddenFlairs)
    }

    /// What someone in chat is watching, for their user card.
    func watching(_ nick: String) -> EmbedRef? { tracker.watching(nick) }
    private let embedFeed = EmbedFeed()
    private var feedTask: Task<Void, Never>?
    /// The site's list. Nil until it arrives, and the app falls back to working
    /// one out from chat until then.
    private var feedItems: [EmbedFeed.Item]?

    // MARK: - Hosting

    /// Goes where the site sends everyone: whatever the mods host, and Destiny's
    /// stream when he goes live. Only at the moment either changes, so switching
    /// away afterwards sticks. YouTube is skipped: his Kick goes live first, and
    /// his YouTube following it seconds later shouldn't pull the app over.
    var followsHosts: Bool = Saved.value("followsHosts", true) {
        didSet { Saved.store(followsHosts, "followsHosts") }
    }
    /// What the feed said last. The first of each is only noted: opening the app
    /// shouldn't pull you off what you came back to.
    private var lastHost: String??
    private var destinyLiveTokens: Set<String>?

    /// What the mods are hosting, for primetime mode.
    private(set) var hostedRef: EmbedRef?
    /// Primetime mode, set by the mods: the site blocks every embed but the
    /// hosted one, and so does this app.
    private(set) var primetime = false

    /// Whether primetime keeps this from playing. With nothing hosted there's
    /// nothing it's protecting, so nothing is blocked.
    func blockedByPrimetime(_ ref: EmbedRef?) -> Bool {
        guard primetime, let ref, let host = hostedRef else { return false }
        return ref != host
    }

    private func setPrimetime(_ on: Bool) {
        guard on != primetime else { return }
        primetime = on
        primetimeChanged()
    }

    /// Stops what's now blocked, or starts what no longer is.
    private func primetimeChanged() {
        guard let ref = selected else { return }
        if blockedByPrimetime(ref) {
            load(ref, quality: wantsQuality)
        } else if shown == nil, streamURL == nil, ref.playsInApp || ref.youTubeAppURL != nil {
            load(ref, quality: wantsQuality)
        }
    }

    #if DEBUG
    /// Dev hook: `DGG_TEST_PRIMETIME=#linkers/pizza` turns primetime on with
    /// that hosted, a few seconds in.
    func runFakePrimetime(_ host: EmbedRef) {
        Task {
            try? await Task.sleep(for: .seconds(4))
            hostedRef = host
            setPrimetime(true)
        }
    }
    #endif

    private func hosted(_ ref: EmbedRef?, name: String? = nil) {
        let token = ref?.token
        if let token, let name, !name.isEmpty, channelNames[token] != name { channelNames[token] = name }
        if hostedRef != ref {
            hostedRef = ref
            primetimeChanged()
        }
        defer { lastHost = .some(token) }
        guard let previous = lastHost, previous != token, let ref else { return }
        follow(ref)
    }

    private func destinyLive(_ refs: [EmbedRef]) {
        let now = Set(refs.map(\.token))
        defer { destinyLiveTokens = now }
        guard let before = destinyLiveTokens else { return }
        let fresh = refs.filter { !before.contains($0.token) && $0.playsInApp }
            .sorted { ($0.platform == .kick ? 0 : 1) < ($1.platform == .kick ? 0 : 1) }
        // Already on one of his live streams: stay there.
        guard let target = fresh.first, !(selected.map { now.contains($0.token) } ?? false) else { return }
        follow(target)
    }

    private func follow(_ ref: EmbedRef) {
        guard followsHosts, isWatching, ref.playsInApp, ref != selected else { return }
        select(ref)
    }

    private func receive(_ items: [EmbedFeed.Item]) {
        feedItems = items
        // Only what's different: every write here redraws whatever reads it,
        // and the feed repeats itself every few seconds.
        for item in items {
            let token = item.ref.token
            if let name = item.name, !name.isEmpty, channelNames[token] != name { channelNames[token] = name }
            if let title = item.title, !title.isEmpty, titles[token] != title { titles[token] = title }
        }
        let down = Set(items.filter { $0.live == false }.map(\.ref.token))
        if down != offline { offline = down }
        if !checkedOnce { checkedOnce = true }
        tick()
        // The order changes with the viewers, and so what next and previous can do.
        updateNowPlaying()
    }
    private let resolver = StreamResolver()
    private var flairs: [String: Flair] = [:]

    /// Flairs get added without an app update too.
    func refreshFlairs() async {
        guard await FlairCatalog.shared.refresh() else { return }
        flairs = await FlairCatalog.shared.snapshot()
    }
    private var pump: Task<Void, Never>?
    /// True while the picture is actually moving, which is what should hold
    /// off the screensaver. A stream that ends stops counting.
    private(set) var isPlaying = false
    private var playingObservers: [NSKeyValueObservation] = []

    private func updatePlaying() {
        isPlaying = engineActive ? enginePlaying : player.timeControlStatus == .playing
        updateNowPlaying()
    }
    private let maxLines = 300

    // Signing in

    private(set) var hasLoginKey = false
    /// The name chat knows us by, once it has said.
    private(set) var accountName: String?
    private var accountChecked = false

    var accountLabel: String {
        if !signedIn { return "Not signed in" }
        if let accountName { return accountName }
        return accountChecked ? "Key not accepted" : "Checking…"
    }

    // Pinned message

    private var pinned: DisplayLine?
    private var pinID = ""
    /// Hiding is per pin, as on the site: a new one always shows.
    private var hiddenPin: String = Saved.value("hiddenPin", "") {
        didSet { Saved.store(hiddenPin, "hiddenPin") }
    }

    var shownPin: DisplayLine? { pinID == hiddenPin ? nil : pinned }

    // MARK: - Posts on X

    /// When Destiny posts on X, chat shows it at the top for a while (the
    /// site's event bar). Those still up, soonest to go first.
    private(set) var xPosts: [XPost] = []
    /// The newest one up.
    var shownXPost: XPost? { xPosts.max { $0.expires < $1.expires } }
    @ObservationIgnored private var xPostExpiry: Task<Void, Never>?

    private func showXPosts(_ posts: [XPost]) {
        xPosts = posts.filter { $0.expires > Date() }.sorted { $0.expires < $1.expires }
        xPostExpiry?.cancel()
        guard let next = xPosts.first else { return }
        xPostExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0.5, next.expires.timeIntervalSinceNow)))
            guard !Task.isCancelled, let self else { return }
            self.showXPosts(self.xPosts)
        }
    }
    /// Something's pinned but hidden, so the small button stands in for it.
    var pinIsHidden: Bool { pinned != nil && shownPin == nil }

    func togglePin() {
        guard pinned != nil else { return }
        hiddenPin = pinIsHidden ? "" : pinID
    }

    // What the remote points at

    /// Starts empty so that a Select pressed for something else, just as a poll
    /// appears, can't cast a vote or hide a pin.
    private(set) var railFocus: RailFocus? {
        didSet { dropPinFocusLater() }
    }
    private var railIdle: Task<Void, Never>?

    var pollFocus: Int? {
        if case .option(let i) = railFocus { return i }
        return nil
    }

    /// Set by Home while focus is over chat, where the remote works it too.
    private(set) var homeChatFocused = false
    /// True where the highlight means something.
    var railActive: Bool { isWatching || homeChatFocused }
    /// Whether there's anything in chat to go to.
    var railHasStops: Bool { !railStops.isEmpty }

    func setHomeChatFocused(_ on: Bool) {
        homeChatFocused = on
        railFocus = on ? railStops.first : nil
    }

    /// Where focus goes when what it was on has gone. Home needs a highlight
    /// for as long as focus is over chat.
    private func settleRailFocus() {
        railFocus = homeChatFocused ? railStops.first : nil
    }

    private var railStops: [RailFocus] {
        var stops: [RailFocus] = pinned == nil ? [] : [.pin]
        if pollTakesRemote, let poll {
            stops += poll.options.indices.map { .option($0) }
        }
        return stops
    }

    /// An up or down click, moving through the pin and any poll options. Up stops
    /// at the top, and down past the end lets go unless a poll or Home holds it.
    func moveRailFocus(_ by: Int) {
        if poll != nil { logPollState("move \(by)") }
        let stops = railStops
        guard !stops.isEmpty else { return }
        if let railFocus, let at = stops.firstIndex(of: railFocus) {
            let next = at + by
            if stops.indices.contains(next) {
                self.railFocus = stops[next]
            } else if by > 0, !pollTakesRemote, !homeChatFocused {
                self.railFocus = nil
            }
            return
        }
        if by < 0 || homeChatFocused {
            railFocus = stops.first
        } else if pollTakesRemote {
            railFocus = stops.first { $0 != .pin }
        }
    }

    /// Select. False means nothing was highlighted, so it does its usual job.
    func railSelect() -> Bool {
        if poll != nil { logPollState("select") }
        switch railFocus {
        case .pin:
            togglePin()
            dropPinFocusLater()
            return true
        case .option(let i):
            return vote(i)
        case nil:
            return false
        }
    }

    func clearRailFocus() { railFocus = nil }

    private func logPollState(_ what: String) {
        PollLog.add("\(what) watching=\(isWatching) homeChat=\(homeChatFocused) "
            + "focus=\(String(describing: railFocus)) takes=\(pollTakesRemote) "
            + "can=\(poll?.canVote ?? false) ended=\(poll?.ended ?? false) "
            + "myVote=\(poll?.myVote ?? 0) sent=\(String(describing: sentVote)) "
            + "left=\(Int(poll?.ends.timeIntervalSinceNow ?? 0))/\(Int(poll?.length ?? 0)) "
            + "account=\(accountName != nil)")
    }

    /// With the pin highlighted Select won't do its usual job, so don't let
    /// that linger after the remote is put down.
    private func dropPinFocusLater() {
        railIdle?.cancel()
        // On Home the highlight is where focus is, so it has to stay.
        guard railFocus == .pin, !homeChatFocused else { return }
        railIdle = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, self?.railFocus == .pin else { return }
            self?.railFocus = nil
        }
    }

    // Polls

    /// What's on screen. Votes can arrive by the hundred each second, so they
    /// collect in `livePoll` and reach the screen a few times a second.
    private(set) var poll: ChatPoll?
    private var livePoll: ChatPoll?
    private var pollRefresh: Task<Void, Never>?
    private var pollHide: Task<Void, Never>?
    private var voteTimeout: Task<Void, Never>?
    /// Sent, and waiting for chat to confirm it.
    private(set) var sentVote: Int?
    private var fakePoll = false

    /// True while up, down and Select belong to the poll.
    var pollTakesRemote: Bool {
        guard let poll else { return false }
        return poll.canVote && !poll.ended && sentVote == nil
    }

    /// A tap on a poll option.
    @discardableResult
    func vote(_ index: Int) -> Bool {
        guard pollTakesRemote, poll?.options.indices.contains(index) == true else { return false }
        let option = index + 1
        sentVote = option
        settleRailFocus()
        if fakePoll {
            Task { await handle(.voteCounted(option: option)) }
        } else {
            client.vote(option: option)
        }
        // If it's never confirmed, let them try again.
        voteTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.sentVote = nil
        }
        return true
    }

    private func showPoll() {
        guard pollRefresh == nil else { return }
        pollRefresh = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled else { return }
            self.pollRefresh = nil
            self.poll = self.livePoll
        }
    }

    /// Closed with its cross. Only hides it here, as on the site.
    var pollDismissed = false

    private func clearPoll() {
        pollDismissed = false
        pollHide?.cancel()
        pollRefresh?.cancel(); pollRefresh = nil
        voteTimeout?.cancel()
        livePoll = nil
        poll = nil
        if pollFocus != nil { settleRailFocus() }
        sentVote = nil
    }

    /// Dev hook: plays a made-up poll through the real parser. Votes in it go
    /// nowhere. `hidden` runs one whose results stay secret until the end.
    func runFakePoll(hidden: Bool = false) {
        fakePoll = true
        // The server's real format, including its date style.
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.timeZone = TimeZone(secondsFromGMT: 0)
        clock.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
        let now = clock.string(from: Date())
        let start = """
        POLLSTART {"canvote":true,"myvote":0,"nick":"TEST","weighted":false,"hidden":\(hidden),\
        "start":"\(now)","now":"\(now)","time":40000,"question":"Is this poll working?",\
        "options":["Yes","No","Only on Apple TV","Ask me again later","Wait and see","Maybe","What poll?"],\
        "totals":[12,5,3,1,0,0,0],"totalvotes":21}
        """
        Task { [weak self] in
            for frame in [start] + (1...30).map({ "VOTECAST {\"vote\":\"\($0 % 3 + 1)\",\"quantity\":\($0 % 4 + 1)}" }) {
                guard let self, let event = FrameParser.parse(frame) else { return }
                await self.handle(event)
                try? await Task.sleep(for: .seconds(1))
            }
            if let self, let end = FrameParser.parse("POLLSTOP {\"totals\":[40,18,20,1,0,0,0],\"totalvotes\":79}") {
                await self.handle(end)
            }
        }
    }

    /// Nil signs out. Chat only reads who you are on connecting, so this
    /// reconnects, and starts clean because the server replays its history.
    /// Signed in on destiny.gg itself; see `SiteSession`.
    let site = SiteSession()

    /// Signed in either way: on the site, or with a Login Key.
    var signedIn: Bool { hasLoginKey || site.signedIn }

    /// After destiny.gg's own login page.
    func signInOnSite(_ cookies: [HTTPCookie]) {
        site.keep(cookies)
        reconnectAs()
        Task { await refreshWhispers() }
    }

    /// Out of both, and back to chat as a guest.
    func signOut() {
        LoginKey.save(nil)
        hasLoginKey = false
        site.clear()
        reconnectAs()
    }

    func setLoginKey(_ key: String?) {
        let clean = key?.trimmingCharacters(in: .whitespacesAndNewlines)
        let usable = clean?.isEmpty == false ? clean : nil
        LoginKey.save(usable)
        hasLoginKey = usable != nil
        reconnectAs()
    }

    /// Chat again, as whoever is signed in now.
    private func reconnectAs() {
        accountName = nil
        accountChecked = false
        client.loginKey = LoginKey.load()
        client.siteCookies = site.header
        stop()
        clearPoll()
        pending = []
        lines = []
        items = []
        connectChat()
    }

    private func connectChat() {
        pump = Task { [weak self] in
            guard let self else { return }
            // Opens the socket now. Its events wait in the stream while flairs
            // load, so the two run side by side rather than one after the other.
            let events = self.client.connect()
            await FlairCatalog.shared.load()
            self.flairs = await FlairCatalog.shared.snapshot()
            for await event in events {
                await self.handle(event)
            }
        }
    }

    func start() {
        guard pump == nil else { return }
        let key = LoginKey.load()
        client.loginKey = key
        client.siteCookies = site.header
        hasLoginKey = key != nil
        Task { await refreshWhispers() }
        // Dev hook: no sound at all, for testing where audio isn't welcome.
        if ProcessInfo.processInfo.environment["DGGTV_SILENT"] != nil {
            players.forEach { $0.volume = 0 }
        }
        // Plays with the ringer switch on silent, as a video app should.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        watchInterruptions()
        watchConnection()
        playingObservers = players.map {
            $0.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor in self?.updatePlaying() }
            }
        }
        // Diagnostic hook: DGGTV_TEST_STREAM=<url> plays a known-good stream
        // instead of a resolved embed, to separate "our stream is broken"
        // from "this device can't render video at all".
        if let t = ProcessInfo.processInfo.environment["DGGTV_TEST_STREAM"],
           let u = URL(string: t) {
            testMode = true
            streamURL = u
            player.replaceCurrentItem(with: AVPlayerItem(url: u))
            player.play()
        }
        #if DEBUG
        if stagePoster != nil {
            setUpStage()
            return
        }
        #endif
        connectChat()
        glorp.darkens = { [weak self] in self?.darkensOtherEmbeds ?? true }
        glorp.setDarkens = { [weak self] in self?.darkensOtherEmbeds = $0 }
        glorp.start()
        feedTask = Task { [weak self, embedFeed] in
            for await update in embedFeed.updates() {
                switch update {
                case .embeds(let items): self?.receive(items)
                case .hosting(let ref, let name): self?.hosted(ref, name: name)
                case .primetime(let on): self?.setPrimetime(on)
                case .destinyLive(let refs): self?.destinyLive(refs)
                }
            }
        }
    }

    func stop() {
        pump?.cancel(); pump = nil
        client.disconnect()
    }

    /// Glorp's settings sync; see `GlorpSync`.
    let glorp = GlorpSync()

    /// Whispers by person; see `WhisperBox`.
    let whispers = WhisperBox()
    /// The Whispers sheet, and who it opens on.
    var whispersShown = false
    var whispersStart: String?

    func openWhispers(with nick: String? = nil) {
        whispersStart = nick
        whispersShown = true
    }

    /// The site's inbox list and unread counts.
    func refreshWhispers() async {
        guard site.signedIn else { return }
        let (data, expired) = await site.get("/api/messages/inbox?s=0")
        if expired { siteExpired(); return }
        if let data { whispers.mergeInbox(SiteInbox.rows(data)) }
    }

    /// One conversation in full. The site marks it read, as its page does.
    func loadConversation(_ nick: String) async {
        #if DEBUG
        // Stage: the site's full history arrives a moment after it opens.
        if ProcessInfo.processInfo.environment["DGG_STAGE_WHISPERS"] != nil, nick == "nightowl" {
            try? await Task.sleep(for: .seconds(1.5))
            var many: [WhisperBox.Message] = []
            for i in 0..<30 {
                let at = Date().addingTimeInterval(-Double(36000 - i * 600))
                many.append(WhisperBox.Message(text: "older message \(i) PepeLaugh", at: at, mine: i % 3 == 0))
            }
            whispers.mergeConversation(nick, many + (whispers.conversations["nightowl"]?.messages ?? []))
            return
        }
        #endif
        guard site.signedIn,
              let path = nick.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return }
        let (data, expired) = await site.get("/api/messages/usr/\(path)/inbox?s=0")
        if expired { siteExpired(); return }
        if let data { whispers.mergeConversation(nick, SiteInbox.messages(data, with: nick)) }
    }

    /// The site let the sign-in lapse: sign in again from Settings.
    private func siteExpired() {
        site.clear()
        reconnectAs()
        say("Signed out of destiny.gg. Sign in again in Settings.")
    }

    private func hiddenByGlorp(_ l: ChatLine) -> Bool {
        glorp.hides(l, me: accountName, mentionsMe: isHighlighted(l.nick) || mentionsMe(l.text))
    }

    /// Replayed lines get new ids, so this is what says they're the same line.
    private static func fingerprint(_ l: ChatLine) -> String {
        "\(l.nick)|\(l.at.timeIntervalSince1970)|\(l.text)"
    }

    private func display(_ l: ChatLine) -> DisplayLine {
        DisplayLine(line: l, style: FlairStyle.resolve(features: l.features,
                                                       catalog: flairs,
                                                       hidden: glorp.hiddenFlairs),
                    icon: glorp.nameIcons[l.nick.lowercased()])
    }

    private func append(_ new: [DisplayLine]) {
        for dl in new { appendOne(dl) }
        lines.append(contentsOf: new)
        // A little at a time. Dropping lines in big batches is a large sudden
        // change to the list, which slower Apple TVs may show as chat blinking out.
        // New lines only arrive while chat is following, so this can't move
        // something being read.
        if lines.count > maxLines { lines.removeFirst(lines.count - maxLines) }
        if items.count > maxLines { items.removeFirst(items.count - maxLines) }
    }

    /// destiny.gg folds consecutive single-emote messages — from ANY users —
    /// into one counter line and drops the usernames entirely.
    private func appendOne(_ dl: DisplayLine) {
        if dl.whisper == nil, !dl.broadcast, let token = comboToken(dl.line.text), let last = items.last {
            switch last {
            case .combo(let id, let emote, let n, let embeds) where emote == token:
                items[items.count - 1] = .combo(
                    id: id, emote: emote, count: n + 1,
                    embeds: embeds.union([dl.line.watching?.embed].compactMap { $0 }))
                return
            case .message(let prev) where comboToken(prev.line.text) == token:
                // Two in a row: replace the first message with a combo of 2.
                items[items.count - 1] = .combo(
                    id: UUID(), emote: token, count: 2,
                    embeds: Set([prev.line.watching?.embed, dl.line.watching?.embed].compactMap { $0 }))
                return
            default:
                break
            }
        }
        var line = dl
        if case .message(let above)? = items.last { line.previousNick = above.line.nick }
        items.append(.message(line))
    }

    private func handle(_ event: ChatEvent) async {
        switch event {
        case .connected:
            link = .live
        case .me(let nick):
            #if DEBUG
            if pretendSignedIn { break }
            #endif
            accountName = nick
            accountChecked = true

        case .pin(let id, let line):
            pinID = id
            pinned = line.map(display)
            if line == nil, railFocus == .pin { settleRailFocus() }

        case .pollStart(let new):
            clearPoll()
            livePoll = new
            poll = new

        case .voteCast(let option, let quantity):
            guard var p = livePoll else { break }
            if !p.hidden, p.totals.indices.contains(option - 1) {
                p.totals[option - 1] += quantity
            }
            p.votes += quantity
            livePoll = p
            showPoll()

        case .voteCounted(let option):
            voteTimeout?.cancel()
            sentVote = nil
            guard var p = livePoll else { break }
            p.canVote = false
            p.myVote = option
            livePoll = p
            poll = p

        case .pollStop(let totals, let votes):
            guard var p = livePoll else { break }
            p.ended = true
            if p.hidden, let totals, totals.count == p.options.count {
                p.hidden = false
                p.totals = totals
                p.votes = votes ?? p.votes
            }
            pollRefresh?.cancel(); pollRefresh = nil
            livePoll = p
            poll = p
            if pollFocus != nil { settleRailFocus() }
            // The same seven seconds the site leaves the result up.
            pollHide = Task { [weak self] in
                try? await Task.sleep(for: .seconds(7))
                guard !Task.isCancelled else { return }
                self?.clearPoll()
            }
        case .disconnected:
            link = .connecting
            // The site does this too, or it could sit there forever.
            clearPoll()
        case .reconnecting(_, let secs):
            link = .retrying(inSeconds: max(1, Int(secs.rounded())))

        case .names(let count, let users):
            // Check liveness as soon as we know what is out there, instead of
            // waiting for the periodic timer — the list showed dead channels
            // as live for the first several seconds.
            defer { refreshLiveness() }
            // Every connected user carries `watching`, so the embed list is
            // fully populated the instant we connect.
            viewerCount = count
            tracker.seed(users: users)
            // Force past the throttle. HISTORY arrives first and calls
            // refreshEmbeds() with an empty tracker, which starts the 2s
            // window; NAMES then lands inside it, gets throttled, and the
            // embed list stays empty with nothing ever selected.
            tick()

        case .history(let old):
            // Server replays recent lines, so chat opens full instead of blank.
            for l in old { tracker.observe(l) }
            // A phone reconnects every time it comes back from the background,
            // and each time the server replays lines already on screen.
            // Lines waiting while chat is scrolled back count as seen too.
            let seen = Set((lines + pending).map { Self.fingerprint($0.line) })
            let fresh = old.filter { !seen.contains(Self.fingerprint($0)) && !isIgnored($0.nick) && !hiddenByGlorp($0) }
                .map(display)
            // Anything new queues like any other line, so it can't move what's
            // being read. Only an empty chat takes it straight away.
            if lines.isEmpty { append(fresh) } else { pending.append(contentsOf: fresh) }
            refreshEmbeds()

        case .userUpdate(let u):
            tracker.update(u)

        case .message(let l):
            // Traffic means we are live, whatever the delegate reported.
            if link != .live { link = .live }
            tracker.observe(l)
            if !isIgnored(l.nick), !hiddenByGlorp(l) { pending.append(display(l)) }
            // Listening with the phone locked, nothing is taking these.
            if pending.count > 600 { pending.removeFirst(pending.count - 600) }

        case .whisper(let l):
            guard !isIgnored(l.nick) else { break }
            var line = display(l)
            line.whisper = .received
            pending.append(line)
            whispers.add(l.text, with: l.nick, mine: false, at: l.at)
            if inBackground { WhisperAlerts.post(from: l.nick, l.text, at: l.at) }
            else { WhisperAlerts.seen(l.nick, at: l.at) }

        case .whisperSent:
            say("Whisper sent")

        case .moderated(let nick, _):
            // Match the web client: a muted/banned user's messages disappear.
            purge(nick)

        case .protocolError(let reason):
            showNotice(reason)

        // NAMES only gives the count on connecting, so these keep it current.
        case .join:
            viewerCount += 1
        case .quit:
            viewerCount = max(0, viewerCount - 1)

        case .xpost(let post):
            showXPosts(xPosts.filter { $0.id != post.id } + [post])
        case .xposts(let posts):
            showXPosts(posts)
        case .broadcast(let text, let at):
            guard !text.isEmpty else { break }
            var line = display(ChatLine(nick: "", features: [], text: text, at: at, watching: nil))
            line.broadcast = true
            pending.append(line)

        case .unhandled:
            break
        }
    }

    /// Tokens known to be offline. Only ever holds embeds we positively
    /// confirmed are down — an unreachable check leaves them visible.
    private(set) var offline: Set<String> = []
    /// Tokens confirmed LIVE. With hide-offline on we show only these, so a
    /// channel can't appear and then vanish a moment later once its check
    /// comes back — which is what made PRSEK and xQc pop in and out.
    private(set) var confirmedLive: Set<String> = []
    private(set) var checkedOnce = false
    private var livenessRun: Task<Void, Never>?

    /// Re-checked periodically; one request per Kick/Twitch embed.
    func refreshLiveness() {
        // The site's list already knows, so there's nothing to check.
        guard feedItems == nil, livenessRun == nil else { return }
        let refs = tracker.ranked().map(\.ref)
        livenessRun = Task { [resolver] in
            var down: Set<String> = []
            var up: Set<String> = []
            var found: [String: StreamStatus] = [:]
            await withTaskGroup(of: (String, StreamStatus).self) { group in
                for r in refs {
                    group.addTask { (r.token, await resolver.status(r)) }
                }
                for await (token, status) in group {
                    found[token] = status
                    if status.live == false { down.insert(token) }
                    if status.live == true { up.insert(token) }
                }
            }
            // A newer check replaced this one, and its results are the ones
            // to keep. Clearing `livenessRun` here would orphan that check.
            guard !Task.isCancelled else { return }
            for (token, status) in found { self.apply(status, to: token) }
            self.offline = down
            // Anything we couldn't check stays visible rather than vanishing.
            self.confirmedLive = up.union(refs.map(\.token)
                                            .filter { !down.contains($0) && !up.contains($0) })
            self.checkedOnce = true
            self.livenessRun = nil
            self.tick()
        }
    }

    private var lastRank = Date.distantPast
    private func refreshEmbeds() {
        #if DEBUG
        if stagePoster != nil { return }
        #endif
        // Re-ranking on every message would be wasteful at 400/min.
        guard Date().timeIntervalSince(lastRank) > 2 else { return }
        lastRank = Date()
        if let feedItems {
            // A finished YouTube video stays: a mod may have put it up on purpose.
            show(feedItems
                .filter { $0.live != false || $0.ref.platform == .youtube }
                .map { EmbedTracker.Entry(ref: $0.ref, viewers: $0.watching) })
            return
        }
        let all = tracker.ranked()
        lookUpNewVideos(all.map(\.ref))
        let hidden = unavailableVideos.union(hiddenDuplicates(all.map(\.ref)))
        let ranked = all.filter { !hidden.contains($0.ref.token) }
        // Offline channels are never listed. Before the first check nothing
        // is known, so show everything rather than an empty list.
        show(checkedOnce
            ? ranked.filter { confirmedLive.contains($0.ref.token) }
            : ranked)

        // No auto-select: the app opens on the embed list and the user picks.
    }

    /// The list is ranked every few seconds and is usually the same as before.
    /// Setting it regardless redrew the row of pills each time.
    private func show(_ list: [EmbedTracker.Entry]) {
        if list != embeds { embeds = list }
    }

    func tick() { lastRank = .distantPast; refreshEmbeds() }

    /// Manual refresh from the home screen: re-rank and re-check liveness.
    func refreshNow() {
        lastRefresh = Date()
        nameLookups = Set(channelNames.keys)
        tick()
        livenessRun?.cancel()
        livenessRun = nil
        refreshLiveness()
    }

    private(set) var lastRefresh = Date.distantPast

    /// Dev hook: inject a synthetic line so animation can be tested without
    /// waiting for chat to happen to use an animated emote.
    func injectTestLine(_ text: String, nick: String = "TEST", features: [String] = []) {
        let line = ChatLine(nick: nick, features: features, text: text,
                            at: Date(), watching: nil)
        append([display(line)])
    }

    /// Posts as the signed-in user. Nothing else in the app sends a message.
    /// False means it wasn't sent and the message box should keep what was typed.
    @discardableResult
    func send(_ text: String) -> Bool {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, accountName != nil else { return false }
        #if DEBUG
        if pretendSignedIn {
            injectTestLine(clean, nick: "TEST")
            return true
        }
        #endif
        // With chat down the message went nowhere and the box was emptied anyway.
        guard connected else {
            say("Chat is reconnecting. Try again in a moment")
            return false
        }
        if clean.hasPrefix("/"), !clean.lowercased().hasPrefix("/me ") {
            command(clean)
            return true
        }
        client.send(message: clean)
        return true
    }

    /// A command must never reach chat as a message: `/w someone secret` would
    /// post the secret for everyone to read.
    private func command(_ text: String) {
        let parts = text.split(separator: " ", maxSplits: 2).map(String.init)
        let whisperVerbs = ["/w", "/whisper", "/msg", "/message", "/tell", "/t", "/notify"]
        guard whisperVerbs.contains(parts[0].lowercased()) else {
            say("That command isn't available here")
            return
        }
        guard parts.count == 3 else {
            say("Use /w nick message")
            return
        }
        guard !isMe(parts[1]) else {
            say("You can't whisper yourself")
            return
        }
        client.whisper(to: parts[1], message: parts[2])
        var echo = display(ChatLine(nick: parts[1], features: [], text: parts[2], at: Date(), watching: nil))
        echo.whisper = .sent
        pending.append(echo)
        whispers.add(parts[2], with: parts[1], mine: true)
    }

    #if DEBUG
    /// Dev hook for README screenshots: `DGG_STAGE=<image>` shows that picture and
    /// sample chat, with no connection to chat at all, so no real people appear.
    let stagePoster = ProcessInfo.processInfo.environment["DGG_STAGE"].flatMap(UIImage.init(contentsOfFile:))

    private func setUpStage() {
        if let text = ProcessInfo.processInfo.environment["DGG_STAGE_BROADCAST"] {
            Task {
                try? await Task.sleep(for: .seconds(3))
                var line = display(ChatLine(nick: "", features: [], text: text, at: Date(), watching: nil))
                line.broadcast = true
                append([line])
            }
        }
        if ProcessInfo.processInfo.environment["DGG_STAGE_WHISPERS"] != nil, whispers.list.isEmpty {
            let ago = { (m: Double) in Date().addingTimeInterval(-m * 60) }
            whispers.add(">be me watching the debate later", with: "nightowl", mine: false, at: ago(42))
            whispers.add("yeah on the TV app PepeLaugh", with: "nightowl", mine: true, at: ago(40))
            whispers.add("nice OMEGALUL link is destiny.gg/bigscreen", with: "nightowl", mine: false, at: ago(3))
            whispers.add("thanks for the link earlier", with: "sidequest", mine: true, at: ago(300))
        }
        let destiny = EmbedRef(platform: .kick, path: "destiny")
        let others = [EmbedRef(platform: .kick, path: "anythingelse"),
                      EmbedRef(platform: .kick, path: "dggjams")]
        channelNames = [destiny.token: "Destiny", others[0].token: "anythingelse", others[1].token: "dggJams"]
        embeds = [EmbedTracker.Entry(ref: destiny, viewers: 69_400),
                  EmbedTracker.Entry(ref: others[0], viewers: 636),
                  EmbedTracker.Entry(ref: others[1], viewers: 3)]
        selected = destiny
        link = .live
        viewerCount = 1_739
        pretendToSignIn(as: "nightowl")
        let env = ProcessInfo.processInfo.environment
        if env["DGG_STAGE_AUDIO"] != nil { audioOnly = true }
        Task { @MainActor [weak self] in
            await FlairCatalog.shared.load()
            guard let self else { return }
            self.flairs = await FlairCatalog.shared.snapshot()
            self.isPlaying = true
            guard env["DGG_STAGE_POLL"] != nil else { return }
            self.fakePoll = true
            let clock = DateFormatter()
            clock.locale = Locale(identifier: "en_US_POSIX")
            clock.timeZone = TimeZone(secondsFromGMT: 0)
            clock.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
            let now = clock.string(from: Date())
            let frame = """
            POLLSTART {"canvote":true,"myvote":0,"nick":"Bot","weighted":false,"hidden":false,\
            "start":"\(now)","now":"\(now)","time":60000,"question":"Where are you watching?",\
            "options":["Apple TV","iPhone","The website"],"totals":[64,27,9],"totalvotes":100}
            """
            if let event = FrameParser.parse(frame) { await self.handle(event) }
        }
    }

    func stageChat() {
        guard stagePoster != nil else { return }
        let lines: [(String, [String], String)] = [
            ("bluecheese", ["flair13"], "watching this on my phone DankWave"),
            ("lurker", ["flair127", "flair13"], "wait this is native?? OOOO"),
            ("sidequest", [], "AngelThump AngelThump"),
            ("porchlight", ["flair1"], "swiping the video feels so good"),
            ("halfdome", ["flair127", "flair3"], "way less delay than the website"),
            ("sofaking", ["flair13", "subscriber"], ">still using the website"),
            ("chatter42", [], "nightowl are you on the app yet DinkDonk"),
            ("couchpotato", ["flair8"], "just signed in DankWave"),
            ("livingroom", ["flair127"], "chat fits so well FISHIES"),
            ("remotecontrol", ["flair42"], "emotes even animate OOOO"),
        ]
        for (nick, features, text) in lines { injectTestLine(text, nick: nick, features: features) }
        for i in 0..<12 { injectTestLine("AngelThump", nick: "viewer\(i)") }
        injectTestLine("posting this from the app AngelThump", nick: "nightowl", features: ["flair13"])
        injectTestLine("best seat in the house CINEMA", nick: "sidequest")
        injectTestLine("audio only in the car DankWave", nick: "bluecheese", features: ["flair13"])
        guard ProcessInfo.processInfo.environment["DGG_STAGE_PIN"] != nil else { return }
        let body = (try? JSONSerialization.data(withJSONObject: [
            "uuid": "stage-pin", "nick": "Bot", "features": ["bot"],
            "timestamp": Int64(Date().timeIntervalSince1970 * 1000),
            "data": "Welcome in, be nice to each other DankWave"])) ?? Data()
        if let event = FrameParser.parse("PIN " + (String(data: body, encoding: .utf8) ?? "")) {
            Task { await handle(event) }
        }
    }

    /// Dev hook: shows the message box with no account. What's typed only appears
    /// locally, and never reaches chat.
    private var pretendSignedIn = false

    func pretendToSignIn(as nick: String) {
        pretendSignedIn = true
        accountName = nick
    }
    #endif

    /// Back from the background, where the socket may have died unnoticed.
    func foregrounded() {
        client.reconnectIfStale()
    }

    /// Called ~8x a second by the view.
    func flush() {
        guard !pending.isEmpty else { return }
        append(pending)
        pending.removeAll(keepingCapacity: true)
    }

    /// Surface stalls and failures instead of showing a silent black screen.
    private var stallObservers: [NSObjectProtocol] = []

    private func watchPlayback(_ item: AVPlayerItem) {
        stallObservers.forEach(NotificationCenter.default.removeObserver)
        stallObservers.removeAll()

        let nc = NotificationCenter.default
        stallObservers.append(nc.addObserver(
            forName: AVPlayerItem.playbackStalledNotification,
            object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.stalls += 1 }
            })
        stallObservers.append(nc.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.streamDropped(item) }
            })
    }

    /// A stream died while on screen, usually a network blip or the source
    /// restarting. The last frame stays up while it reloads, so one drop passes
    /// as a pause. A second soon after means it really has gone.
    private func streamDropped(_ item: AVPlayerItem) {
        guard item === player.currentItem, let ref = selected, ref == shown else { return }
        guard Date().timeIntervalSince(lastDropRetry) > 30 else {
            fail(Self.wontPlay)
            return
        }
        lastDropRetry = Date()
        load(ref, quality: wantsQuality)
    }
    private var lastDropRetry = Date.distantPast

    /// Moves to the oldest part of the stream the site still has, a few seconds
    /// in so it isn't dropped while playing. Everything from there to live is
    /// then reserve. Kick keeps 24 to 29s, so this sits about 20 to 25s behind.
    private func fallBack(_ item: AVPlayerItem) async {
        guard let range = item.seekableTimeRanges.first?.timeRangeValue else { return }
        let target = CMTimeAdd(range.start, CMTime(seconds: 5, preferredTimescale: 1000))
        guard CMTimeGetSeconds(item.currentTime()) - CMTimeGetSeconds(target) > 5 else { return }
        await item.seek(to: target, toleranceBefore: .zero, toleranceAfter: CMTime(seconds: 1, preferredTimescale: 1000))
    }

    // MARK: - Auto volume

    private func loadAutoVolume(_ ref: EmbedRef, id: Int, reuse: URL?) {
        Task { [resolver] in
            do {
                let url: URL
                if let reuse { url = reuse } else { url = try await resolver.resolve(ref) }
                guard id == loadID else { return }
                liveEdge.stop()
                players.forEach { $0.replaceCurrentItem(with: nil) }
                settleLayers()
                engineActive = true
                enginePlaying = false
                autoVolumePlayer.start(master: url, cap: Self.audioBitRate(for: ref), cushion: wantsCushion)
                streamURL = url
                shown = ref
                backdrop = nil
                noPicture = false
                lastGood = (ref.token, url, Date())
                updatePlaying()
            } catch {
                guard id == loadID else { return }
                fail(Self.explain(error))
            }
        }
    }

    private func stopAutoVolume() {
        guard engineActive else { return }
        engineActive = false
        enginePlaying = false
        autoVolumePlayer.stop()
    }

    // MARK: - Getting back after losing signal

    /// AVPlayer rides out a short loss by itself. After a long one the stream
    /// has failed or sits waiting for good, and before this it took a tap on
    /// play to bring it back. Now it keeps trying, and goes at once when the
    /// connection comes back.
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    private var networkUp = true
    private var lastLoad = Date.distantPast
    private var lastProgress = Date.distantPast
    private var recoveryAttempts = 0
    private var nextRecovery = Date.distantPast
    /// The last address that played, so a retry with no signal can still start
    /// the player waiting rather than failing straight away and going quiet.
    private var lastGood: (token: String, url: URL, at: Date)?
    private var recoveryTask: Task<Void, Never>?

    private func watchConnection() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let up = path.status == .satisfied
            let cellular = path.usesInterfaceType(.cellular) && !path.usesInterfaceType(.wifi)
            Task { @MainActor in
                guard let self else { return }
                if up { self.onCellular = cellular }
                let cameBack = up && !self.networkUp
                self.networkUp = up
                if cameBack {
                    self.nextRecovery = .distantPast
                    self.recoverIfNeeded()
                }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "com.murdrd.dgg.path"))
        recoveryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                self?.recoverIfNeeded()
            }
        }
    }

    private func recoverIfNeeded() {
        guard isWatching, let ref = selected, ref.playsInApp, !userPaused,
              playerError != Self.offlineMessage,
              // Left in the background without sound, it was stopped on purpose.
              !inBackground || backgroundAudio || pipActive else {
            recoveryAttempts = 0
            return
        }
        // It keeps trying through lost signal by itself.
        if isPlaying || engineActive {
            lastProgress = Date()
            recoveryAttempts = 0
            return
        }
        let quietFor = Date().timeIntervalSince(max(lastProgress, lastLoad))
        guard playerError != nil || quietFor > 15, Date() >= nextRecovery else { return }
        recoveryAttempts += 1
        nextRecovery = Date().addingTimeInterval(min(3 * pow(2, Double(recoveryAttempts - 1)), 30))
        if !networkUp, let lastGood, lastGood.token == ref.token,
           Date().timeIntervalSince(lastGood.at) < 15 * 60 {
            load(ref, quality: wantsQuality, reuse: lastGood.url)
        } else {
            load(ref, quality: wantsQuality)
        }
    }

    /// The picture froze and AVPlayer isn't getting it back. Reopening clears it,
    /// so that's tried a few times before calling the stream dead.
    private func reopenStuck(_ item: AVPlayerItem) {
        guard item === player.currentItem, let ref = selected, ref == shown else { return }
        stuckReopens = stuckReopens.filter { Date().timeIntervalSince($0) < 120 } + [Date()]
        guard stuckReopens.count <= 3 else {
            stuckReopens = []
            fail(Self.wontPlay)
            return
        }
        load(ref, quality: wantsQuality)
    }
    private var stuckReopens: [Date] = []

    /// Select on the error screen.
    func retryStream() {
        guard playerError != nil, let ref = selected else { return }
        load(ref, quality: wantsQuality)
    }

    private static let wontPlay = "This stream wouldn't play."

    private static let offlineMessage = "This stream is offline."
    /// AngelThump passes on AV1, which only newer iPhones (15 Pro on) decode.
    private static let av1Message = "This stream is in AV1, which this iPhone can't play. Audio only works."

    private static func explain(_ error: Error) -> String {
        if case ResolveError.offline = error { return offlineMessage }
        return wontPlay
    }

    var stalls = 0
    private var testMode = false

    // MARK: - Remote

    func step(_ delta: Int) {
        let list = switchableEmbeds
        guard !list.isEmpty else { return }
        let idx = list.firstIndex { $0.ref == selected } ?? 0
        // Stops at the ends: going past the busiest shouldn't land on the quietest.
        let next = idx + delta
        guard list.indices.contains(next) else { return }
        select(list[next].ref)
    }

    /// The stream on screen, which lags `selected` while the next one loads.
    private var shown: EmbedRef?
    private var wantsMuted = false
    private var wantsQuality = BigscreenViewModel.fullBitRate
    /// Bumped by every change of stream, so a slow load can see it was replaced.
    private var loadID = 0

    func stopPlayback() {
        defer { nowPlaying.clear() }
        selected = nil
        playerError = nil
        backdrop = nil
        clearPicture()
    }

    private func clearPicture() {
        stopAutoVolume()
        loadID += 1
        players.forEach { $0.replaceCurrentItem(with: nil) }
        streamURL = nil
        shown = nil
        settleLayers()
    }

    private func settleLayers() {
        top = active
        fadingOut = nil
    }

    /// Muted and low bitrate: it sits blurred behind the list, so full quality
    /// would be wasted decoding.
    func preview(_ ref: EmbedRef) {
        guard ref != selected else { return }
        wantsMuted = true
        load(ref, quality: Self.previewBitRate)
    }

    /// Watch it properly. If it's already previewing this just turns the sound
    /// and quality up, with no reload, which is what makes entering seamless.
    func select(_ ref: EmbedRef) {
        wantsMuted = false
        guard ref == selected else {
            load(ref, quality: Self.fullBitRate)
            return
        }
        wantsQuality = Self.fullBitRate
        // Otherwise it's still loading, and these apply when it appears.
        if shown == ref {
            player.isMuted = false
            applyQuality()
        }
    }

    /// Menu from the player.
    func leavePlayer() {
        lastWatched = selected
        guard previewOnHome else {
            stopPlayback()
            return
        }
        wantsMuted = true
        wantsQuality = Self.previewBitRate
        player.isMuted = true
        applyQuality()
    }

    /// Keeps `selected`, so `resume` can bring the same stream back at the
    /// live edge rather than picking up minutes behind.
    func suspend() {
        clearPicture()
    }

    func resume() {
        guard let ref = selected, shown == nil else { return }
        load(ref, quality: wantsQuality)
    }

    private static let previewBitRate: Double = 1_500_000
    private static var fullBitRate: Double {
        #if targetEnvironment(simulator)
        // The simulator decodes in software and cannot keep up with 1080p60,
        // so cap it here only. Real hardware stays unlimited and AVPlayer
        // picks the best rendition on its own.
        2_500_000
        #else
        0
        #endif
    }

    /// Loads into the hidden player. What's on screen stays until this is
    /// actually running, and only a failure leaves nothing to show.
    /// `reuse` plays an address it already had instead of asking for a new one,
    /// which needs no network to start, so the player keeps trying.
    private func load(_ ref: EmbedRef, quality: Double, reuse: URL? = nil) {
        #if DEBUG
        if stagePoster != nil { return }
        #endif
        selected = ref
        updateNowPlaying()
        playerError = nil
        wantsQuality = quality
        userPaused = false
        lastLoad = Date()
        loadID += 1
        let id = loadID
        settleLayers()
        if blockedByPrimetime(ref) {
            clearPicture()
            return
        }
        // A floating picture is tied to one player, so it reloads that one
        // rather than swapping, which would leave the window empty.
        let inPlace = pipActive
        let nextIndex = inPlace ? active : 1 - active
        let next = players[nextIndex]
        next.replaceCurrentItem(with: nil)
        displayReady[nextIndex] = false

        guard ref.youTubeAppURL == nil else {
            // YouTube's own player covers the picture straight away. The last
            // stream used to carry on underneath, muted, until a thumbnail
            // nothing here shows had downloaded, and for good if it never did.
            clearPicture()
            return
        }

        if usesAutoVolume(ref) {
            loadAutoVolume(ref, id: id, reuse: reuse)
            return
        }
        stopAutoVolume()

        Task { [resolver] in
            do {
                let url: URL
                if let reuse { url = reuse } else { url = try await resolver.resolve(ref) }
                guard id == loadID else { return }
                // Rewritten playlists are what get Kick's delay down. If one
                // ever fails, this stream goes back to the plain one.
                let cushioned = wantsCushion
                let lowLatency = ref.platform == .kick && minimizesLatency && !cushioned
                    && !plainStreams.contains(ref.token)
                let loader = lowLatency ? LiveLoader() : nil
                liveLoaders[nextIndex] = loader
                let item = loader.map { AVPlayerItem(asset: $0.asset(for: url)) } ?? AVPlayerItem(url: url)
                item.preferredPeakBitRate = peak(wantsAudioOnly ? Self.audioBitRate(for: ref) : quality,
                                                 rewritten: lowLatency)
                // Rewritten streams buffer all the way to the edge, so one skip
                // can see the whole distance. With 4 it took several small ones.
                // AngelThump has one quality and slow-starting segments, so 4s
                // was a single segment of reserve and it stalled. Delay is the
                // same either way: this is only how much is held in hand.
                item.preferredForwardBufferDuration = cushioned ? 60
                    : lowLatency || ref.platform == .angelthump ? 30 : 4
                next.isMuted = true
                next.replaceCurrentItem(with: item)
                next.play()
                watchPlayback(item)

                let deadline = Date().addingTimeInterval(15)
                // With no picture to wait for, sound is what counts.
                while !displayReady[nextIndex], item.status != .failed, Date() < deadline,
                      !(wantsAudioOnly && next.timeControlStatus == .playing) {
                    try await Task.sleep(for: .milliseconds(100))
                    guard id == loadID else { return }
                }
                guard id == loadID else { return }
                if cushioned, item.status == .readyToPlay { await fallBack(item) }
                guard id == loadID else { return }
                // Without signal everything fails, which says nothing about the
                // rewritten stream.
                if item.status == .failed, ref.platform == .angelthump, !StreamFormat.deviceDecodesAV1,
                   await StreamFormat.isAV1(master: url) {
                    guard id == loadID else { return }
                    fail(Self.av1Message)
                } else if item.status == .failed, lowLatency, networkUp, reuse == nil {
                    plainStreams.insert(ref.token)
                    load(ref, quality: quality)
                } else if item.status == .failed {
                    fail(Self.wontPlay)
                } else if !displayReady[nextIndex], !isWatching {
                    // No picture yet: stay on the one we have. A stream being
                    // watched still goes ahead, for its audio.
                    fail("no picture")
                } else {
                    if lowLatency {
                        liveEdge.follow(item, token: ref.token, on: next) { [weak self, weak item] in
                            if let item { self?.reopenStuck(item) }
                        }
                    } else {
                        liveEdge.stop()
                    }
                    let framed = displayReady[nextIndex] || wantsAudioOnly
                    lastGood = (ref.token, url, Date())
                    if inPlace {
                        streamURL = url
                        shown = ref
                        backdrop = nil
                        next.isMuted = wantsMuted
                        applyQuality()
                        updateNowPlaying()
                    } else {
                        reveal(ref, url: url, id: id)
                    }
                    noPicture = !framed
                }
            } catch {
                guard id == loadID else { return }
                fail(Self.explain(error))
            }
        }
    }

    /// Behind the list, what's on screen stays up, and selecting the row later
    /// tries again. While watching, the error needs showing.
    private func fail(_ message: String) {
        guard isWatching else {
            standby.replaceCurrentItem(with: nil)
            selected = shown
            return
        }
        clearPicture()
        playerError = message
    }

    private var liveLoaders: [LiveLoader?] = [nil, nil]

    /// Rewritten playlists state their bitrates scaled down, so a cap has to be too.
    private func peak(_ quality: Double, rewritten: Bool) -> Double {
        rewritten ? quality / LiveLoader.bitrateScale : quality
    }
    private var plainStreams: Set<String> = []
    @ObservationIgnored private let liveEdge = LiveEdge()

    private func thumbnail(_ ref: EmbedRef) async -> UIImage? {
        if let hit = thumbnails[ref.token] { return hit }
        for url in ref.youTubeThumbnailURLs {
            guard let (data, resp) = try? await URLSession.shared.data(from: url),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let image = UIImage(data: data) else { continue }
            thumbnails[ref.token] = image
            return image
        }
        return nil
    }

    /// Swaps the hidden player to the front.
    private func reveal(_ ref: EmbedRef, url: URL, id: Int) {
        let outgoing = player
        fadingOut = active
        active = 1 - active
        streamURL = url
        shown = ref
        backdrop = nil
        outgoing.isMuted = true
        player.isMuted = wantsMuted
        applyQuality()
        updatePlaying()
        try? AVAudioSession.sharedInstance().setActive(true)
        Task {
            try? await Task.sleep(for: .seconds(0.45))
            // A newer load already owns that player, and has cleared it.
            guard id == loadID else { return }
            outgoing.replaceCurrentItem(with: nil)
            settleLayers()
        }
    }
}
