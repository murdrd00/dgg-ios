import SwiftUI
import WebKit
import AVKit
import DGGKit

/// YouTube can't be resolved to a stream on the device, but iOS has a web engine,
/// so its own player does the job. Loaded under the site's address because
/// YouTube refuses to play for a page with no origin.
///
/// It's made to behave like the other player: YouTube's own controls are off and
/// touches pass through, so a tap brings up this app's controls and a swipe
/// changes embed, the same as on Kick or Twitch. Pause and play are sent to it.
struct YouTubePlayer: UIViewRepresentable {
    let videoID: String
    var paused = false
    /// Next (+1) or previous (-1), from the lock screen or headphones.
    var onStep: (Int) -> Void = { _ in }

    final class Coordinator: NSObject, WKScriptMessageHandler {
        var loaded: String?
        var paused = false
        var pausedAt: Date?
        var onStep: (Int) -> Void = { _ in }
        weak var web: WKWebView?
        var unlock: Task<Void, Never>?

        func userContentController(_ controller: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any],
                  let kind = body["kind"] as? String else { return }
            switch kind {
            case "next": onStep(1)
            case "previous": onStep(-1)
            case "state":
                // 1 is playing. Once it is, touches go to this app's controls.
                if body["value"] as? Int == 1 {
                    unlock?.cancel()
                    web?.isUserInteractionEnabled = false
                }
            case "error":
                web?.isUserInteractionEnabled = true
            default: break
            }
        }

        /// If it never starts by itself, YouTube is showing something that needs
        /// a tap (its play button, or a message), so let touches through to it.
        func watchForStart() {
            unlock?.cancel()
            unlock = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled, let self, !self.paused else { return }
                self.web?.isUserInteractionEnabled = true
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// The lock screen and Control Center show whatever the page's media session
    /// asks for, and YouTube asks for 15 second skips. This runs in its frame
    /// before it does: skips are refused, and next and previous come here.
    private static let mediaKeys = """
    (function () {
      var ms = navigator.mediaSession;
      if (!ms || ms.dggDone) { return; }
      ms.dggDone = true;
      var post = function (kind) {
        try { window.webkit.messageHandlers.dgg.postMessage({ kind: kind }); } catch (e) {}
      };
      var set = ms.setActionHandler.bind(ms);
      var ours = {
        nexttrack: function () { post('next'); },
        previoustrack: function () { post('previous'); },
        seekbackward: null, seekforward: null, seekto: null
      };
      var apply = function () {
        for (var k in ours) { try { set(k, ours[k]); } catch (e) {} }
      };
      ms.setActionHandler = function (action, handler) {
        if (action in ours) { apply(); return; }
        try { set(action, handler); } catch (e) {}
      };
      apply();
    })();
    """

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.add(context.coordinator, name: "dgg")
        config.userContentController.addUserScript(WKUserScript(
            source: Self.mediaKeys, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false
        web.backgroundColor = .black
        web.scrollView.isScrollEnabled = false
        web.isUserInteractionEnabled = false
        context.coordinator.web = web
        return web
    }

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.unlock?.cancel()
        web.configuration.userContentController.removeScriptMessageHandler(forName: "dgg")
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        let c = context.coordinator
        c.onStep = onStep
        if c.paused != paused {
            c.paused = paused
            if paused {
                c.pausedAt = Date()
                web.evaluateJavaScript("player && player.pauseVideo && player.pauseVideo()")
            } else if let at = c.pausedAt, Date().timeIntervalSince(at) > 5 {
                // Paused for long, a live stream has moved on: start again at live.
                c.loaded = nil
            } else {
                web.evaluateJavaScript("player && player.playVideo && player.playVideo()")
            }
        }
        guard c.loaded != videoID else { return }
        c.loaded = videoID
        // Ids arrive from chat and the site's list, and this one goes into a page.
        let id = videoID.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        let html = """
        <!doctype html><html><head>
        <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
        <style>html,body{margin:0;height:100%;background:#000;overflow:hidden}
        #p,iframe{border:0;width:100%;height:100%;display:block}</style>
        </head><body><div id="p"></div><script>
        var player;
        var post = function (m) { try { window.webkit.messageHandlers.dgg.postMessage(m); } catch (e) {} };
        function onYouTubeIframeAPIReady() {
          player = new YT.Player('p', {
            width: '100%', height: '100%', videoId: '\(id)',
            playerVars: { autoplay: 1, playsinline: 1, controls: 0, rel: 0, fs: 0, disablekb: 1,
                          iv_load_policy: 3, origin: 'https://www.destiny.gg' },
            events: {
              onReady: function (e) { e.target.playVideo(); },
              onStateChange: function (e) { post({ kind: 'state', value: e.data }); },
              onError: function (e) { post({ kind: 'error', value: e.data }); }
            }
          });
        }
        </script><script src="https://www.youtube.com/iframe_api"></script></body></html>
        """
        web.isUserInteractionEnabled = false
        web.loadHTMLString(html, baseURL: URL(string: "https://www.destiny.gg"))
        c.watchForStart()
    }
}

/// The picture, and everything done to it by touch. A sideways drag follows the
/// finger and shows what's next; only going far enough changes stream.
struct PlayerArea: View {
    var vm: BigscreenViewModel
    var landscape: Bool
    @Binding var chatShown: Bool
    var onClose: () -> Void

    @State private var drag: CGFloat = 0
    /// Hidden until the picture is tapped, so a stream opens clean.
    @State private var controls = false
    @State private var hideControls: Task<Void, Never>?
    @State private var pipRequest = 0
    @Environment(\.openURL) private var openURL
    /// The zoom and pan as each gesture began, which it builds on.
    @State private var zoomBase: CGFloat = 1
    @State private var panBase: CGSize = .zero
    @State private var pinching = false
    @State private var size: CGSize = .zero
    /// The picture inside black bars burned into the stream, and the frame's size.
    @State private var bars: (crop: CGRect, frame: CGSize)?
    private static let maxZoom: CGFloat = 5

    private static let toSwitch: CGFloat = 110

    private var isYouTube: Bool { vm.selected?.platform == .youtube }

    private var neighbour: EmbedTracker.Entry? {
        guard drag != 0 else { return nil }
        let list = vm.switchableEmbeds
        guard let at = list.firstIndex(where: { $0.ref == vm.selected }) else { return nil }
        let next = at + (drag < 0 ? 1 : -1)
        return list.indices.contains(next) ? list[next] : nil
    }

    /// Eases off past the switch point, and sooner if there's nothing that way.
    private var stretch: CGFloat {
        let limit: CGFloat = neighbour == nil ? 40 : 150
        let d = abs(drag)
        return (drag < 0 ? -1 : 1) * limit * (1 - exp(-d / limit))
    }

    var body: some View {
        ZStack {
            Color.black
            picture
                .offset(x: stretch)
            if let next = neighbour {
                nextLabel(next)
            }
            if let ref = vm.selected, vm.blockedByPrimetime(ref) {
                primetimeCard
            } else if let error = vm.playerError {
                errorCard(error)
            } else if vm.noPicture, !isYouTube, !vm.userPaused {
                errorCard("No picture from this stream yet.")
            }
            if controls { controlsLayer.transition(.opacity) }
        }
        .clipped()
        .contentShape(.rect)
        .onGeometryChange(for: CGSize.self, of: \.size) { size = $0 }
        // A new stream is looked at afresh.
        .onChange(of: vm.selected) { _, _ in bars = nil }
        .onChange(of: vm.cropsBars) { _, on in if !on { withAnimation(.easeInOut(duration: 0.4)) { bars = nil } } }
        .onTapGesture { toggleControls() }
        .simultaneousGesture(swipe)
        .simultaneousGesture(pinch)
    }

    // MARK: - Zoom

    /// YouTube's player is a web page with its own pinching.
    private var zoomable: Bool { !isYouTube }

    private var pinch: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                guard zoomable else { return }
                if !pinching {
                    pinching = true
                    zoomBase = vm.videoZoom
                    drag = 0
                }
                vm.videoZoom = min(max(zoomBase * value.magnification, 0.85), Self.maxZoom)
                vm.videoPan = clamped(vm.videoPan)
            }
            .onEnded { _ in
                pinching = false
                withAnimation(.snappy(duration: 0.25)) {
                    if vm.videoZoom < 1.04 { resetZoom() } else { vm.videoPan = clamped(vm.videoPan) }
                }
                panBase = vm.videoPan
            }
    }

    /// Never so far that the picture's edge comes away from the player's.
    private func clamped(_ p: CGSize) -> CGSize {
        let x = max(0, (vm.videoZoom - 1) * size.width / 2)
        let y = max(0, (vm.videoZoom - 1) * size.height / 2)
        return CGSize(width: min(max(p.width, -x), x), height: min(max(p.height, -y), y))
    }

    /// How much bigger the picture inside the bars fits than the whole frame.
    private var barFit: (scale: CGFloat, fit: CGFloat)? {
        guard let bars, bars.frame.width > 0, bars.frame.height > 0, size.width > 0, size.height > 0,
              bars.crop.width > 0, bars.crop.height > 0 else { return nil }
        let s = bars.frame
        let whole = min(size.width / s.width, size.height / s.height)
        let inner = min(size.width / (s.width * bars.crop.width), size.height / (s.height * bars.crop.height))
        return (inner / whole, inner)
    }

    private var barScale: CGFloat { barFit?.scale ?? 1 }

    /// Moves the picture inside the bars to the middle, for bars that aren't even.
    private var barShift: CGSize {
        guard let bars, let fit = barFit?.fit else { return .zero }
        return CGSize(width: -(bars.crop.midX - 0.5) * bars.frame.width * fit,
                      height: -(bars.crop.midY - 0.5) * bars.frame.height * fit)
    }

    private func noteBars(_ crop: CGRect?, _ frame: CGSize, player i: Int) {
        guard i == vm.active else { return }
        let next = crop.map { (crop: $0, frame: frame) }
        guard next?.crop != bars?.crop || next?.frame != bars?.frame else { return }
        withAnimation(.easeInOut(duration: 0.6)) { bars = next }
    }

    private func resetZoom() {
        vm.videoZoom = 1
        vm.videoPan = .zero
        panBase = .zero
    }

    @ViewBuilder
    private var picture: some View {
        ZStack {
            // Only the video zooms: the spinner and buttons over it stay put.
            ZStack {
                ForEach(0..<2, id: \.self) { i in
                    LivePlayerView(player: vm.players[i], isCurrent: i == vm.active,
                                   pipOnLeave: vm.pipOnLeave, pipRequest: pipRequest,
                                   onPipChange: { vm.pipActive = $0 },
                                   cropsBars: vm.cropsBars && i == vm.active,
                                   onCrop: { noteBars($0, $1, player: i) }) { vm.setDisplayReady($0, player: i) }
                        .opacity(vm.fadingOut == i ? 0 : 1)
                        .zIndex(i == vm.top ? 1 : 0)
                }
            }
            // Past any black bars first, then the pinch on top of that.
            .scaleEffect(barScale)
            .offset(barShift)
            .scaleEffect(vm.videoZoom)
            .offset(vm.videoPan)
            #if DEBUG
            if let poster = vm.stagePoster {
                Image(uiImage: poster).resizable().scaledToFit().zIndex(3)
            }
            #endif
            if vm.pipActive {
                Label("Playing in Picture in Picture", systemImage: "pip")
                    .font(.footnote).foregroundStyle(.white.opacity(0.7)).zIndex(2)
            } else if let ref = vm.selected, vm.blockedByPrimetime(ref) {
                EmptyView()
            } else if let ref = vm.selected, ref.platform == .youtube {
                YouTubePlayer(videoID: ref.path, paused: vm.userPaused,
                              onStep: { vm.step($0) }).zIndex(2)
                if vm.userPaused { centerButton("play.fill").zIndex(3) }
            } else if vm.userPaused {
                centerButton("play.fill").zIndex(2)
            } else if vm.selected != nil, !vm.isPlaying, vm.playerError == nil {
                ProgressView().tint(.white).zIndex(2)
            }
        }
        .animation(.easeInOut(duration: 0.4), value: vm.fadingOut)
    }

    private func nextLabel(_ entry: EmbedTracker.Entry) -> some View {
        let ready = abs(drag) >= Self.toSwitch
        return HStack(spacing: 6) {
            PlatformIcon(platform: entry.ref.platform).frame(width: 14, height: 14)
            Text(vm.name(for: entry.ref)).font(.subheadline.weight(.semibold)).lineLimit(1)
        }
        .foregroundStyle(ready ? .black : .white)
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(ready ? AnyShapeStyle(.white) : AnyShapeStyle(.black.opacity(0.6)), in: .capsule)
        .scaleEffect(ready ? 1.06 : 1)
        .animation(.snappy(duration: 0.16), value: ready)
        .allowsHitTesting(false)
    }

    /// As the site shows it, with a way to the one stream that's allowed.
    private var primetimeCard: some View {
        VStack(spacing: 8) {
            Image(systemName: "nosign")
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(Color(red: 0.86, green: 0.25, blue: 0.47))
            Text("Primetime mode is on").font(.headline).foregroundStyle(.white)
            Text(vm.hostedRef.map { "Everything but the hosted stream, \(vm.name(for: $0)), is blocked." }
                 ?? "Everything but the hosted stream is blocked.")
                .font(.subheadline).foregroundStyle(.white.opacity(0.7))
                .multilineTextAlignment(.center)
            if let host = vm.hostedRef, host.playsInApp || host.platform == .youtube {
                Button("Watch \(vm.name(for: host))") {
                    vm.isWatching = true
                    vm.select(host)
                }
                .buttonStyle(.bordered).tint(.white)
                .padding(.top, 4)
            }
        }
        .padding()
    }

    private func errorCard(_ message: String) -> some View {
        VStack(spacing: 10) {
            Text(message).font(.subheadline).foregroundStyle(.white).multilineTextAlignment(.center)
            Button("Try again") { vm.retryStream() }
                .buttonStyle(.bordered).tint(.white)
        }
        .padding()
    }

    private var controlsLayer: some View {
        VStack {
            HStack {
                roundButton("xmark", action: onClose)
                Spacer()
                if vm.latencyShown, vm.selected?.platform != .youtube {
                    LatencyBadge(player: vm.player)
                }
                if let ref = vm.selected, isYouTube,
                   let page = URL(string: "https://www.youtube.com/watch?v=\(ref.path)") {
                    // Its own app, for anything this player won't do.
                    roundButton("arrow.up.forward.app") { openURL(page) }
                }
                if vm.videoZoom > 1 {
                    roundButton("arrow.down.right.and.arrow.up.left") {
                        withAnimation(.snappy(duration: 0.25)) { resetZoom() }
                    }
                }
                if !isYouTube {
                    roundButton("headphones") {
                        withAnimation(.snappy(duration: 0.25)) { vm.audioOnly = true }
                    }
                    if AVPictureInPictureController.isPictureInPictureSupported() {
                        roundButton(vm.pipActive ? "pip.exit" : "pip.enter") { pipRequest += 1 }
                    }
                }
                if landscape {
                    roundButton(chatShown ? "bubble.left.fill" : "bubble.left") {
                        withAnimation(.snappy(duration: 0.25)) { chatShown.toggle() }
                    }
                }
            }
            Spacer()
        }
        .padding(10)
        .overlay {
            // Paused, the play button stays up by itself in the picture.
            if vm.isPlaying || isYouTube, !vm.userPaused, !vm.pipActive { centerButton("pause.fill") }
        }
    }

    /// Play and pause, in the middle of the picture.
    private func centerButton(_ symbol: String) -> some View {
        Button {
            vm.togglePause()
            pokeControls()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 64, height: 64)
                .background(.black.opacity(0.5), in: .circle)
        }
    }

    private func roundButton(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(.black.opacity(0.5), in: .circle)
        }
    }

    private var swipe: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                guard !pinching else { return }
                // Zoomed in, a finger moves the picture rather than switching stream.
                if vm.videoZoom > 1 {
                    vm.videoPan = clamped(CGSize(width: panBase.width + value.translation.width,
                                                 height: panBase.height + value.translation.height))
                    return
                }
                // Mostly-vertical drags aren't for this.
                guard drag != 0 || abs(value.translation.width) > abs(value.translation.height) else { return }
                drag = value.translation.width
            }
            .onEnded { value in
                if vm.videoZoom > 1 {
                    panBase = vm.videoPan
                    return
                }
                let flicked = abs(value.predictedEndTranslation.width) > Self.toSwitch * 2
                if drag != 0, abs(drag) >= Self.toSwitch || flicked {
                    vm.step(drag < 0 ? 1 : -1)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                withAnimation(.snappy(duration: 0.24)) { drag = 0 }
            }
    }

    private func toggleControls() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                        to: nil, from: nil, for: nil)
        withAnimation(.easeOut(duration: 0.18)) { controls.toggle() }
        if controls { pokeControls() }
    }

    private func pokeControls() {
        hideControls?.cancel()
        hideControls = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) { controls = false }
        }
    }
}

/// Audio only: a slim bar in place of the picture, so chat gets the room. Drags the
/// same way the picture does, following the finger before it switches.
struct AudioBar: View {
    var vm: BigscreenViewModel
    var onClose: () -> Void

    @State private var drag: CGFloat = 0
    private static let toSwitch: CGFloat = 90

    private var name: String { vm.selected.map(vm.name(for:)) ?? "" }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onClose) {
                Image(systemName: "xmark").font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                    .background(Color.raised, in: .circle)
            }
            Button { vm.togglePause() } label: {
                Image(systemName: vm.userPaused ? "play.fill" : "pause.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 32, height: 32)
                    .background(Color.raised, in: .circle)
            }
            .buttonStyle(.plain)
            Image(systemName: "waveform")
                .symbolEffect(.variableColor.iterative, isActive: vm.isPlaying)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(vm.userPaused ? "Paused" : vm.isPlaying ? "Audio only" : "Connecting…")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .offset(x: 60 * (1 - exp(-abs(drag) / 60)) * (drag < 0 ? -1 : 1))
            Spacer(minLength: 8)
            Button {
                withAnimation(.snappy(duration: 0.25)) { vm.audioOnly = false }
            } label: {
                Label("Video", systemImage: "play.rectangle.fill")
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 12).frame(height: 32)
                    .background(Color.raised, in: .capsule)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .frame(height: 54)
        .contentShape(.rect)
        .gesture(
            DragGesture(minimumDistance: 12)
                .onChanged { drag = $0.translation.width }
                .onEnded { _ in
                    if abs(drag) >= Self.toSwitch {
                        vm.step(drag < 0 ? 1 : -1)
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    }
                    withAnimation(.snappy(duration: 0.24)) { drag = 0 }
                })
    }
}
