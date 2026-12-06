import SwiftUI
import AVKit

/// A bare video surface: no scrubber, no transport controls, no Now Playing UI.
///
/// `VideoPlayer` always brings AVKit's playback controls, which are meaningless
/// for a live stream — there is nothing to seek to. This wraps an
/// `AVPlayerLayer` directly so the picture is all you get.
struct LivePlayerView: UIViewRepresentable {

    let player: AVPlayer
    /// The one on screen, and so the one Picture in Picture should take.
    var isCurrent = true
    /// Whether leaving the app should float the video by itself.
    var pipOnLeave = false
    /// Each increase toggles Picture in Picture on the current player.
    var pipRequest = 0
    var onPipChange: (Bool) -> Void = { _ in }
    /// Look for black bars burned into the stream, like 4:3 sent as 16:9.
    var cropsBars = false
    /// The picture inside any bars, as a fraction of the frame, and the frame's size.
    var onCrop: (CGRect?, CGSize) -> Void = { _, _ in }
    /// Whether a frame is actually ready to show. "Playing" can come first,
    /// and swapping to a player at that point shows nothing.
    var onDisplayReady: (Bool) -> Void = { _ in }

    final class Surface: UIView, AVPictureInPictureControllerDelegate {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        var onDisplayReady: (Bool) -> Void = { _ in }
        var onPipChange: (Bool) -> Void = { _ in }
        var pip: AVPictureInPictureController?
        var seenRequest = 0
        let bars = BarDetector()
        var onCrop: (CGRect?, CGSize) -> Void = { _, _ in }
        private var readyObserver: NSKeyValueObservation?
        /// Floated by itself as the app went away, rather than by the button.
        /// Only that kind closes again when the app comes back, so it's seamless.
        private var startedOnLeave = false
        private var returnObserver: NSObjectProtocol?

        func setUpPip() {
            guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
            let controller = AVPictureInPictureController(
                contentSource: .init(playerLayer: playerLayer))
            // Live: there's nowhere to seek to, so no skip buttons either.
            controller.requiresLinearPlayback = true
            controller.delegate = self
            pip = controller
            returnObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.startedOnLeave else { return }
                    self.startedOnLeave = false
                    self.pip?.stopPictureInPicture()
                }
            }
        }

        deinit {
            if let returnObserver { NotificationCenter.default.removeObserver(returnObserver) }
        }

        func pictureInPictureControllerWillStartPictureInPicture(_ c: AVPictureInPictureController) {
            startedOnLeave = UIApplication.shared.applicationState != .active
            onPipChange(true)
        }

        func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
            startedOnLeave = false
            onPipChange(false)
        }

        func pictureInPictureController(_ c: AVPictureInPictureController,
                                        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
                                        completion: @escaping (Bool) -> Void) {
            completion(true)
        }

        /// AVPlayer picks its quality to suit the layer, going by this scale. Left
        /// alone it counts points as pixels, so a phone got a third of the
        /// resolution its screen can show, and a soft picture.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let scale = window?.screen.scale else { return }
            contentScaleFactor = scale
            playerLayer.contentsScale = scale
        }

        func watchReadiness() {
            readyObserver = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] l, _ in
                let ready = l.isReadyForDisplay
                DispatchQueue.main.async { self?.onDisplayReady(ready) }
            }
        }
    }

    func makeUIView(context: Context) -> Surface {
        let v = Surface()
        // Clear, so the background shows until the first frame arrives.
        v.backgroundColor = .clear
        v.playerLayer.player = player
        v.playerLayer.videoGravity = .resizeAspect
        v.onDisplayReady = onDisplayReady
        v.onPipChange = onPipChange
        v.seenRequest = pipRequest
        v.watchReadiness()
        v.setUpPip()
        v.onCrop = onCrop
        v.bars.onChange = { [weak v] in
            guard let v else { return }
            v.onCrop(v.bars.crop, v.playerLayer.player?.currentItem?.presentationSize ?? .zero)
        }
        v.bars.watch(player, enabled: cropsBars)
        return v
    }

    /// Going to audio only or closing the player takes the view away with a
    /// floating picture still up. Its "stopped" message then never arrives, and
    /// the app went on believing the picture was floating: the next stream
    /// showed "Playing in Picture in Picture" over nothing.
    static func dismantleUIView(_ v: Surface, coordinator: ()) {
        v.pip?.stopPictureInPicture()
        v.bars.watch(nil, enabled: false)
        let stopped = v.onPipChange
        DispatchQueue.main.async { stopped(false) }
    }

    func updateUIView(_ v: Surface, context: Context) {
        if v.playerLayer.player !== player { v.playerLayer.player = player }
        v.onDisplayReady = onDisplayReady
        v.onPipChange = onPipChange
        v.onCrop = onCrop
        v.bars.watch(player, enabled: cropsBars)
        v.pip?.canStartPictureInPictureAutomaticallyFromInline = isCurrent && pipOnLeave
        guard v.seenRequest != pipRequest else { return }
        v.seenRequest = pipRequest
        guard isCurrent, let pip = v.pip else { return }
        if pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        } else {
            pip.startPictureInPicture()
        }
    }
}

/// How far behind live the picture is, like an FPS counter.
///
/// `currentDate()` is the wall-clock time of the frame on screen, taken from
/// the stream's `EXT-X-PROGRAM-DATE-TIME` tags, so this is real delay rather
/// than distance from the end of the playlist. Shows a dash while buffering,
/// when the playhead isn't moving and the figure means nothing, and for a
/// stream without those tags.
struct LatencyBadge: View {
    let player: AVPlayer

    // Held in state so chat redraws of the parent don't restart the timer.
    @State private var tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    /// Nothing until there's a reading: some streams never give one.
    @State private var label: String?

    var body: some View {
        ZStack {
            if let label {
                Text(label)
                    // Reads like the connected count at the top of chat.
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.5), in: .capsule)
            }
        }
            .onReceive(tick) { now in
                guard player.timeControlStatus == .playing,
                      let frame = player.currentItem?.currentDate() else {
                    label = nil
                    return
                }
                label = String(format: "%.1fs", max(0, now.timeIntervalSince(frame)))
            }
    }
}
