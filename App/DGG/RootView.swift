import SwiftUI
import DGGKit

@main
struct DGGApp: App {
    init() {
        // Emotes rarely change, and the default cache is too small to hold them,
        // so every launch would fetch them all again.
        URLCache.shared = URLCache(memoryCapacity: 32 << 20, diskCapacity: 256 << 20)
        WhisperAlerts.shared.setUp()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}

extension Color {
    /// The page behind chat: the theme's, or near-black in dark mode.
    static var page: Color {
        Color(uiColor: Look.theme?.bg ?? UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(white: 0.06, alpha: 1) : .systemBackground })
    }
    /// Pills, cards and fields, a step off the page in either mode.
    static var raised: Color { Look.theme.map { Color(uiColor: $0.raised) } ?? Color.primary.opacity(0.08) }
}

/// Who the user card is open for.
struct ChatUserRef: Identifiable {
    let nick: String
    var id: String { nick }
}

struct RootView: View {
    @State private var vm = BigscreenViewModel()
    @State private var emotes = EmoteImageStore()
    @State private var showSettings = false
    @State private var chatShown = true
    @State private var card: ChatUserRef?
    @State private var webPage: WebPage?
    @Environment(\.scenePhase) private var scenePhase

    private let rank = Timer.publish(every: 3, on: .main, in: .common).autoconnect()
    private let liveness = Timer.publish(every: 25, on: .main, in: .common).autoconnect()
    /// New emotes and flairs go live on the site whenever, and the app can sit
    /// open for days.
    private let catalogs = Timer.publish(every: 600, on: .main, in: .common).autoconnect()

    var body: some View {
        GeometryReader { box in
            let landscape = box.size.width > box.size.height
            // Audio only has no picture to sit beside, so chat keeps the full width.
            let sideBySide = landscape && !vm.audioMode
            if sideBySide {
                sideBySideLayout(box)
            } else {
                VStack(spacing: 0) {
                    // `streamURL` alone means the test stream hook, with nothing selected.
                    if vm.audioMode, vm.selected != nil {
                        AudioBar(vm: vm, onClose: close)
                    } else if vm.selected != nil || vm.streamURL != nil {
                        PlayerArea(vm: vm, landscape: false, chatShown: $chatShown, onClose: close)
                            .aspectRatio(16 / 9, contentMode: .fit)
                            .frame(maxWidth: .infinity)
                    }
                    chatColumn
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            // Turning end over end leaves the size as it was, so nothing else says.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(50))
                cameraOnLeft = Self.cameraIsOnLeft
            }
        }
        .onAppear { cameraOnLeft = Self.cameraIsOnLeft }
        .background(Color.page.ignoresSafeArea())
        .task {
            ChatText.size = vm.chatFontSize
            vm.start()
            #if DEBUG
            runTestHooks()
            #endif
            await emotes.load()
            vm.emotePrefixes = emotes.allPrefixes
            #if DEBUG
            vm.stageChat()
            #endif
        }
        .onReceive(rank) { _ in vm.tick() }
        .onReceive(NotificationCenter.default.publisher(for: WhisperAlerts.opened)) { n in
            vm.openWhispers(with: n.object as? String)
        }
        .onChange(of: vm.whispers.unread, initial: true) { _, n in WhisperAlerts.setBadge(n) }
        .onReceive(liveness) { _ in vm.refreshLiveness() }
        // YouTube plays in a web view, which the player state knows nothing about.
        // Audio only leaves the phone free to lock, which saves the battery.
        .onChange(of: (vm.isPlaying && !vm.audioMode) || vm.selected?.platform == .youtube,
                  initial: true) { _, on in
            UIApplication.shared.isIdleTimerDisabled = on
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background: vm.enteredBackground()
            case .active:
                vm.enteredForeground()
                refreshCatalogs()
            default: break
            }
        }
        .onReceive(catalogs) { _ in refreshCatalogs() }
        .sheet(isPresented: $showSettings) {
            // Each sheet takes the theme itself: one already open doesn't
            // follow a change of light or dark from the screen behind it.
            SettingsView(vm: vm)
                .presentationDetents([.large])
                .glorpLook(vm.glorp.theme)
        }
        .onChange(of: vm.glorp.theme?.id, initial: true) { Look.paintWindows() }
        .webSheet($webPage)
        .sheet(isPresented: Bindable(vm).whispersShown) {
            WhispersView(vm: vm, emotes: emotes, onLink: { word in
                // The sheet goes first, so a stream or page can open behind it.
                vm.whispersShown = false
                Task {
                    try? await Task.sleep(for: .milliseconds(450))
                    follow(word)
                }
            }, startWith: vm.whispersStart)
            .glorpLook(vm.glorp.theme)
        }
        .sheet(item: $card) { user in
            UserCard(nick: user.nick, vm: vm, emotes: emotes)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .glorpLook(vm.glorp.theme)
        }
        .glorpLook(vm.glorp.theme)
    }

    /// Which side the camera is on in landscape, where the safe area is the
    /// same on both sides and so can't tell.
    @State private var cameraOnLeft = true

    private static var cameraIsOnLeft: Bool {
        let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene
        return scene?.effectiveGeometry.interfaceOrientation != .landscapeLeft
    }

    /// Landscape: the picture as tall as the screen lets it be, and chat in
    /// whatever width that leaves, down to a minimum. The safe area is only
    /// kept on the camera's side; the other side has nothing in the way but
    /// the rounded corner.
    @ViewBuilder
    private func sideBySideLayout(_ box: GeometryProxy) -> some View {
        let inset = box.safeAreaInsets
        let fullWidth = box.size.width + inset.leading + inset.trailing
        let fullHeight = box.size.height + inset.top + inset.bottom
        // A phone's landscape safe area is the camera's width on both sides.
        let camera = max(inset.leading, inset.trailing)
        let corner: CGFloat = camera > 0 ? 16 : 0
        let hasPicture = vm.selected != nil || vm.streamURL != nil
        let showsChat = chatShown || !hasPicture
        // The picture is on the left, chat on the right.
        let left: CGFloat = cameraOnLeft ? (vm.pastCamera ? 0 : camera) : 0
        let right: CGFloat = showsChat ? (cameraOnLeft ? corner : camera)
                                       : (cameraOnLeft || vm.pastCamera ? 0 : camera)
        let room = fullWidth - left - right
        let regular = box.size.width >= 1000
        let minChat: CGFloat = regular ? 360 : 300
        let picture = !hasPicture ? 0 : showsChat ? min(fullHeight * 16 / 9, room - minChat) : room
        HStack(spacing: 0) {
            if hasPicture {
                PlayerArea(vm: vm, landscape: true, chatShown: $chatShown, onClose: close)
                    .frame(width: picture)
                    .clipped()
                    .ignoresSafeArea(.container, edges: .vertical)
            }
            if showsChat {
                chatColumn.frame(width: room - picture)
            }
        }
        .padding(.leading, left)
        .padding(.trailing, right)
        .ignoresSafeArea(.container, edges: .horizontal)
        // On an iPad the clock would sit on the picture's buttons.
        .statusBarHidden(hasPicture)
        .animation(.snappy(duration: 0.25), value: showsChat)
    }

    private var chatColumn: some View {
        VStack(spacing: 0) {
            EmbedStrip(vm: vm, onPick: watch, onSettings: { showSettings = true })
            if let post = vm.shownXPost {
                XPostCard(post: post, size: vm.chatFontSize) {
                    if let url = post.url { openLink(url) }
                }
            }
            if let pin = vm.shownPin { PinCard(pin: pin, vm: vm, emotes: emotes) }
            PollCard(vm: vm)
            ChatList(vm: vm, emotes: emotes, onLink: follow,
                     onUser: { card = ChatUserRef(nick: $0) })
            Composer(vm: vm, emotes: emotes, onSignIn: { showSettings = true })
        }
    }

    private func refreshCatalogs() {
        Task {
            if await emotes.refresh() { vm.emotePrefixes = emotes.allPrefixes }
            await vm.refreshFlairs()
        }
    }

    #if DEBUG
    private func runTestHooks() {
        let env = ProcessInfo.processInfo.environment
        if let nick = env["DGG_TEST_SIGNED_IN"] { vm.pretendToSignIn(as: nick) }
        if env["DGG_TEST_POLL"] != nil { vm.runFakePoll() }
        if let theme = env["DGG_TEST_THEME"] { vm.glorp.pretendTheme(theme) }
        // "Glorp>AerithLight": Settings open in one, then the other a moment later.
        if let pair = env["DGG_TEST_THEME_SWITCH"]?.split(separator: ">").map(String.init), pair.count == 2 {
            vm.glorp.pretendTheme(pair[0])
            showSettings = env["DGG_TEST_BEHIND"] == nil
            Task {
                try? await Task.sleep(for: .seconds(3))
                vm.glorp.pretendTheme(pair[1])
            }
        }
        if let id = env["DGG_TEST_YOUTUBE"] { watch(EmbedRef(platform: .youtube, path: id)) }
        if let host = env["DGG_TEST_PRIMETIME"].flatMap({ EmbedRef.scan($0).first }) { vm.runFakePrimetime(host) }
        if let ref = env["DGG_TEST_WATCH"].flatMap({ EmbedRef.scan($0).first }) { watch(ref) }
        if let page = env["DGG_TEST_WEB"].flatMap(URL.init(string:)) { webPage = WebPage(url: page) }
        // A made-up conversation, opened. Kept out of the saved inbox's way
        // only by never being run outside a simulator.
        if let nick = env["DGG_TEST_WHISPERS"] {
            vm.whispers.add("hey, are you watching?", with: nick, mine: false, at: Date().addingTimeInterval(-90))
            vm.whispers.add("yeah >this stream is great", with: nick, mine: true, at: Date().addingTimeInterval(-60))
            vm.whispers.add("https://destiny.gg nice", with: nick, mine: false)
            vm.openWhispers(with: env["DGG_TEST_WHISPERS_LIST"] == nil ? nick : nil)
        }
    }
    #endif

    private func watch(_ ref: EmbedRef) {
        vm.isWatching = true
        vm.select(ref)
    }

    private func close() {
        vm.isWatching = false
        vm.stopPlayback()
    }

    /// An embed link plays here. Anything else opens in its own app if that's
    /// installed, and otherwise in the in-app browser.
    private func follow(_ word: String) {
        if let ref = EmbedRef.scan(word).first, ref.playsInApp || ref.platform == .youtube {
            watch(ref)
            return
        }
        let text = word.contains("://") ? word : "https://\(word)"
        guard let url = URL(string: text) else { return }
        openLink(url)
    }

    private func openLink(_ url: URL) {
        WebPage.open(url) { webPage = $0 }
    }
}

/// What's on, as a row of pills, with the connection state and Settings at the end.
struct EmbedStrip: View {
    var vm: BigscreenViewModel
    var onPick: (EmbedRef) -> Void
    var onSettings: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 6) {
                        ForEach(vm.switchableEmbeds) { entry in
                            pill(entry).id(entry.ref)
                        }
                    }
                    .padding(.leading, 10)
                }
                .scrollIndicators(.hidden)
                // Pills fade out at the end instead of being cut off.
                .mask {
                    HStack(spacing: 0) {
                        Color.black
                        LinearGradient(colors: [.black, .clear], startPoint: .leading,
                                       endPoint: .trailing).frame(width: 18)
                    }
                }
                .onChange(of: vm.selected) { _, ref in
                    guard let ref else { return }
                    withAnimation(.snappy(duration: 0.28)) {
                        proxy.scrollTo(ref, anchor: .center)
                    }
                }
            }
            if vm.pinIsHidden {
                Button { vm.togglePin() } label: {
                    Image(systemName: "pin").foregroundStyle(Color.primary.opacity(0.65))
                }
            }
            ConnectionBadge(vm: vm)
            Button { vm.openWhispers() } label: {
                Image(systemName: "envelope.fill")
                    .foregroundStyle(Color.primary.opacity(0.65))
                    .frame(width: 30, height: 34)
                    .overlay(alignment: .topTrailing) {
                        if vm.whispers.unread > 0 {
                            Text("\(min(vm.whispers.unread, 99))")
                                .font(.system(size: 10, weight: .bold)).monospacedDigit()
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4)
                                .frame(minWidth: 16, minHeight: 16)
                                .background(.red, in: .capsule)
                                .offset(x: 4, y: 2)
                        }
                    }
            }
            .accessibilityLabel(vm.whispers.unread > 0 ? "Whispers, \(vm.whispers.unread) unread" : "Whispers")
            Button(action: onSettings) {
                Image(systemName: "gearshape.fill")
                    .foregroundStyle(Color.primary.opacity(0.65))
                    .frame(width: 34, height: 34)
            }
            .padding(.trailing, 4)
        }
        .frame(height: 44)
    }

    private func pill(_ entry: EmbedTracker.Entry) -> some View {
        let on = entry.ref == vm.selected
        return Button { onPick(entry.ref) } label: {
            HStack(spacing: 5) {
                PlatformIcon(platform: entry.ref.platform).frame(width: 13, height: 13)
                Text(vm.name(for: entry.ref))
                    .font(.footnote.weight(on ? .semibold : .regular))
                    .lineLimit(1)
                Text("\(entry.viewers)")
                    .font(.caption2).monospacedDigit()
                    .foregroundStyle(on ? AnyShapeStyle(Color.page.opacity(0.65)) : AnyShapeStyle(.secondary))
            }
            .foregroundStyle(on ? Color.page : Color.primary)
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(on ? Color.primary : Color.raised, in: .capsule)
        }
        .buttonStyle(.plain)
    }
}

/// The dot and the connected count. Its own view because the count follows
/// people joining and leaving, and that shouldn't redraw every pill with it.
private struct ConnectionBadge: View {
    var vm: BigscreenViewModel

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(vm.connected ? .green : .red).frame(width: 7, height: 7)
            if vm.connected {
                Text(vm.viewerCount.formatted())
                    .font(.caption2).monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(vm.connected ? "\(vm.viewerCount) connected" : vm.link.label)
    }
}

private struct PinHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Tap to read the whole pin, and the cross hides it, as on the site.
/// A post on X at the top of chat while it's up, as the site shows when
/// Destiny posts: who, the post, and a bar running down to when it goes.
/// Tapping opens the post.
struct XPostCard: View {
    let post: XPost
    let size: CGFloat
    var onOpen: () -> Void
    @State private var shownAt = Date()

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("@\(post.handle) posted on X").font(.caption.weight(.semibold))
                    Spacer(minLength: 0)
                    if post.url != nil {
                        Image(systemName: "arrow.up.forward").font(.caption2.weight(.bold))
                    }
                }
                .foregroundStyle(.secondary)
                Text(post.text)
                    .font(.system(size: size))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                TimelineView(.periodic(from: .now, by: 0.5)) { context in
                    let total = max(1, post.expires.timeIntervalSince(shownAt))
                    let share = min(max(post.expires.timeIntervalSince(context.date) / total, 0), 1)
                    GeometryReader { box in
                        Capsule().fill(Color.primary.opacity(0.35))
                            .frame(width: box.size.width * share)
                    }
                }
                .frame(height: 3)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.raised)
        }
        .buttonStyle(.plain)
        .id(post.id)
    }
}

struct PinCard: View {
    let pin: DisplayLine
    var vm: BigscreenViewModel
    var emotes: EmoteImageStore
    /// The same text object each redraw, or its emotes would restart.
    @State private var cache = LineCache()
    @State private var open = false
    @State private var fullHeight: CGFloat = 0

    /// Two whole lines, so a long pin never stops halfway through one.
    private var collapsed: CGFloat { (vm.chatFontSize * 1.62).rounded() * 2 }

    private var text: NSAttributedString {
        cache.string(id: pin.id, generation: emotes.generation + vm.glorp.looks, size: vm.chatFontSize) {
            ChatFormat.attributed(.message(pin), emotes: emotes)
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            GeometryReader { box in
                let full = ceil(text.boundingRect(
                    with: CGSize(width: box.size.width, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin], context: nil).height)
                ChatLineLabel(attributed: text, width: box.size.width)
                    .preference(key: PinHeight.self, value: full)
            }
            .onPreferenceChange(PinHeight.self) { fullHeight = $0 }
            .frame(height: open ? max(collapsed, fullHeight) : min(collapsed, max(fullHeight, 1)))
            .clipped()
            Button { vm.togglePin() } label: {
                Image(systemName: "xmark").font(.caption2.weight(.bold))
                    .foregroundStyle(Color.primary.opacity(0.65))
                    .frame(width: 22, height: 22)
            }
        }
        // Line height puts its slack above the text, so less padding goes on top
        // for the card to look even.
        .padding(.leading, 12).padding(.trailing, 8)
        .padding(.top, 2).padding(.bottom, 10)
        .background(Color.raised)
        .contentShape(.rect)
        // A long pin was cut off with no way to read the rest.
        .onTapGesture {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                            to: nil, from: nil, for: nil)
            guard fullHeight > collapsed else { return }
            withAnimation(.snappy(duration: 0.25)) { open.toggle() }
        }
    }
}

struct PollCard: View {
    var vm: BigscreenViewModel
    private static let rowHeight: CGFloat = 40
    private static let gap: CGFloat = 6
    // The site's `$color-darkred` and `$color-blue`.
    private static let bar = Color(red: 0x85 / 255, green: 0, blue: 0)
    private static let timer = Color(red: 0, green: 0x79 / 255, blue: 0xbf / 255)

    var body: some View {
        if let poll = vm.poll, !vm.pollDismissed {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    Text(poll.question).font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button { vm.pollDismissed = true } label: {
                        Image(systemName: "xmark").font(.caption2.weight(.bold))
                            .foregroundStyle(Color.primary.opacity(0.65))
                            .frame(width: 22, height: 22)
                    }
                }
                HStack {
                    Text(summary(poll)).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(poll.votes == 1 ? "1 vote" : "\(poll.votes.formatted()) votes").monospacedDigit()
                }
                .font(.caption).foregroundStyle(.secondary)
                // A long poll scrolls, or under the video it would leave no
                // room for chat. Half a row showing says there's more.
                ScrollView {
                    VStack(spacing: Self.gap) {
                        ForEach(poll.options.indices, id: \.self) { row($0, poll) }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicators(.hidden)
                .frame(height: min(Double(poll.options.count), 2.5) * (Self.rowHeight + Self.gap) - Self.gap)
                if !poll.ended { timeLeft(poll) }
            }
            .padding(10)
            .background(Color.raised)
        }
    }

    private func summary(_ poll: ChatPoll) -> String {
        let kind = poll.weighted ? "Sub-weighted poll" : poll.hidden ? "Hidden poll" : "Poll"
        guard !poll.ended else { return "\(kind) ended" }
        let seconds = Int(poll.length.rounded())
        return "\(kind) started by \(poll.startedBy) for \(seconds) second\(seconds == 1 ? "" : "s")."
    }

    /// Runs down with the clock. Its own small view, so only this redraws.
    private func timeLeft(_ poll: ChatPoll) -> some View {
        TimelineView(.animation(minimumInterval: 1 / 30)) { context in
            let left = poll.ends.timeIntervalSince(context.date)
            let share = poll.length > 0 ? min(1, max(0, left / poll.length)) : 0
            GeometryReader { box in
                Self.timer.frame(width: box.size.width * share)
            }
        }
        .frame(height: 4)
        .background(Color.primary.opacity(0.12))
        .clipShape(.capsule)
    }

    private func winner(_ poll: ChatPoll) -> Int? {
        guard poll.ended, !poll.hidden, let top = poll.totals.max(), top > 0 else { return nil }
        return poll.totals.firstIndex(of: top)
    }

    private func row(_ i: Int, _ poll: ChatPoll) -> some View {
        let share = poll.votes > 0 ? Double(poll.totals[i]) / Double(poll.votes) : 0
        let mine = poll.myVote == i + 1 || vm.sentVote == i + 1
        let votes = poll.totals[i]
        return Button { vm.vote(i) } label: {
            VStack(spacing: 4) {
                HStack(spacing: 8) {
                    Text("\(i + 1)").font(.footnote.weight(.bold)).monospacedDigit()
                    Text(poll.options[i]).font(.footnote.weight(.semibold)).lineLimit(1)
                    if mine { Image(systemName: "checkmark").font(.caption2.weight(.bold)) }
                    Spacer(minLength: 8)
                    if !poll.hidden {
                        Text("\(Int((share * 100).rounded()))% (\(votes.formatted()) vote\(votes == 1 ? "" : "s"))")
                            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                GeometryReader { box in
                    ZStack(alignment: .leading) {
                        Color.primary.opacity(0.12)
                        if !poll.hidden {
                            (winner(poll) == i ? Color.green.opacity(0.7) : Self.bar)
                                .frame(width: box.size.width * share)
                        }
                    }
                }
                .frame(height: 8)
                .clipShape(.capsule)
                .animation(.easeOut(duration: 0.2), value: share)
            }
            .frame(height: Self.rowHeight)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .disabled(!vm.pollTakesRemote)
    }
}

/// Send, held rather than tapped. A ring starts the moment the finger lands and
/// sends when it closes, and letting go before that takes it back.
struct HoldToSend: View {
    var action: () -> Void

    private static let hold: Double = 1
    /// Sliding this far away from the button counts as changing your mind.
    private static let slack: CGFloat = 44

    @State private var progress: CGFloat = 0
    @State private var holding = false
    @State private var pending: Task<Void, Never>?

    var body: some View {
        ZStack {
            Circle().stroke(Color.primary.opacity(0.14), lineWidth: 3)
                .opacity(holding ? 1 : 0)
            Circle().trim(from: 0, to: progress)
                .stroke(.tint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Image(systemName: "arrow.up.circle.fill")
                .font(.system(size: 28))
                .foregroundStyle(.tint)
                .scaleEffect(holding ? 0.84 : 1)
        }
        .frame(width: 38, height: 38)
        .contentShape(.circle)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let moved = hypot(value.translation.width, value.translation.height)
                    if moved > Self.slack {
                        cancel()
                    } else if !holding, moved < 1 {
                        begin()
                    }
                }
                .onEnded { _ in cancel() })
        .accessibilityElement()
        .accessibilityLabel("Send")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { action() }
    }

    private func begin() {
        holding = true
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        withAnimation(.linear(duration: Self.hold)) { progress = 1 }
        pending = Task {
            try? await Task.sleep(for: .seconds(Self.hold))
            guard !Task.isCancelled else { return }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            action()
            reset()
        }
    }

    private func cancel() {
        pending?.cancel()
        pending = nil
        reset()
    }

    private func reset() {
        withAnimation(.easeOut(duration: 0.18)) {
            holding = false
            progress = 0
        }
    }
}

/// The message box, with emotes offered as you type.
struct Composer: View {
    var vm: BigscreenViewModel
    var emotes: EmoteImageStore
    var onSignIn: () -> Void
    /// In a whisper conversation: everything sent goes to this person.
    var whisperTo: String? = nil

    @State private var draft = ""
    @FocusState private var typing: Bool
    @State private var trayOpen = false
    /// Held emotes, first in the tray. Kept as one comma-separated string.
    @AppStorage("pinnedEmotes") private var pinnedRaw = ""
    private static let longest = 512

    private var lastWord: Substring {
        draft.split(separator: " ", omittingEmptySubsequences: false).last ?? ""
    }

    private var suggestions: [String] {
        guard lastWord.count >= 2 else { return [] }
        let start = lastWord.lowercased()
        return emotes.allPrefixes
            .filter { $0.lowercased().hasPrefix(start) && $0 != lastWord }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            .prefix(12).map { $0 }
    }

    var body: some View {
        // Worked out once: it filters and sorts every emote name.
        let offered = typing ? suggestions : []
        VStack(spacing: 0) {
            if let notice = vm.chatNotice {
                Text(notice).font(.caption).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.top, 4)
            }
            if !offered.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(offered, id: \.self) { name in
                            Button { complete(name) } label: { suggestion(name) }
                                .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                }
                .scrollIndicators(.hidden)
                .padding(.top, 6)
            }
            if trayOpen, vm.accountName != nil {
                emoteTray.transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if vm.accountName != nil {
                field
            } else {
                Button(action: onSignIn) {
                    Text(vm.signedIn ? vm.accountLabel : "Sign in to chat")
                        .font(.footnote.weight(.medium))
                        .frame(maxWidth: .infinity).frame(height: 38)
                }
            }
        }
    }

    /// The emote itself beside its name, so you can see what you're picking.
    private func suggestion(_ name: String) -> some View {
        HStack(spacing: 5) {
            if let look = emotes.preview(name) {
                let box: CGFloat = 26
                let size = min(box / CGFloat(max(look.base.height, 1)), 64 / CGFloat(look.advance))
                EmoteView(look: look, scale: size, store: emotes)
                    .frame(width: CGFloat(look.advance) * size, height: box)
                    .clipped()
            }
            Text(name).font(.footnote).lineLimit(1)
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background(Color.raised, in: .capsule)
    }

    private var field: some View {
        HStack(spacing: 8) {
            TextField(whisperTo.map { "Whisper \($0)" } ?? "Message", text: $draft, axis: .vertical)
                .lineLimit(1...4)
                .font(.subheadline)
                .focused($typing)
                .textInputAutocapitalization(.sentences)
                // A plain grey key that does nothing. It sits right where a thumb
                // lands, so a big blue send key there posted things by accident.
                .submitLabel(.return)
                .onChange(of: draft) { _, new in
                    // Chat messages are one line, so return is simply dropped.
                    if new.contains("\n") {
                        draft = new.replacingOccurrences(of: "\n", with: "")
                    } else if new.count > Self.longest {
                        draft = String(new.prefix(Self.longest))
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Color.raised, in: .rect(cornerRadius: 18))
            Button {
                withAnimation(.snappy(duration: 0.25)) { trayOpen.toggle() }
                // The tray stands in for the keyboard, like the emoji one.
                if trayOpen { typing = false } else { typing = true }
            } label: {
                // Plain grey, like the settings gear.
                Image(systemName: trayOpen ? "keyboard.fill" : "face.smiling.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(Color.primary.opacity(0.65))
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(trayOpen ? "Keyboard" : "Emotes")
            if !draft.isEmpty {
                if vm.holdToSend {
                    HoldToSend(action: send)
                } else {
                    Button(action: send) {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 28))
                    }
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .onChange(of: vm.composerPrefill, initial: true) { _, _ in takePrefill() }
        .onChange(of: typing) { _, now in
            if now, trayOpen { withAnimation(.snappy(duration: 0.25)) { trayOpen = false } }
        }
    }

    // MARK: - Emote tray

    private var pinned: [String] {
        pinnedRaw.split(separator: ",").map(String.init)
    }

    /// Every emote on the site: held ones first, the rest A to Z.
    private var trayEmotes: [String] {
        let all = emotes.allPrefixes
        let held = pinned.filter(all.contains)
        let rest = all.subtracting(held)
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return held + rest
    }

    private var emoteTray: some View {
        let held = Set(pinned)
        return ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 54), spacing: 4)], spacing: 4) {
                ForEach(trayEmotes, id: \.self) { name in
                    trayCell(name, held: held.contains(name))
                }
            }
            .padding(10)
        }
        .frame(height: 250)
        .background(Color.raised.opacity(0.5))
    }

    private func trayCell(_ name: String, held: Bool) -> some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if let look = emotes.preview(name) {
                    let box: CGFloat = 34
                    let size = min(box / CGFloat(max(look.base.height, 1)), 50 / CGFloat(look.advance))
                    EmoteView(look: look, scale: size, store: emotes)
                        .frame(width: CGFloat(look.advance) * size, height: box)
                        .clipped()
                } else {
                    Text(name).font(.caption2).lineLimit(1).minimumScaleFactor(0.6)
                }
            }
            .frame(width: 54, height: 46)
            if held {
                Image(systemName: "pin.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.tint)
                    .padding(3)
            }
        }
        .contentShape(.rect)
        // Tap adds it, with a space after, so tapping again adds another.
        .onTapGesture { insert(name) }
        // Hold pins it to the top of the tray, or unpins it.
        .onLongPressGesture(minimumDuration: 0.35) { togglePin(name) }
        .accessibilityLabel(name)
        .accessibilityHint(held ? "Hold to unpin" : "Hold to pin")
    }

    private func insert(_ name: String) {
        var text = draft
        if !text.isEmpty, !text.hasSuffix(" ") { text += " " }
        text += name + " "
        guard text.count <= Self.longest else { return }
        draft = text
    }

    private func togglePin(_ name: String) {
        var list = pinned
        if let i = list.firstIndex(of: name) { list.remove(at: i) } else { list.insert(name, at: 0) }
        pinnedRaw = list.joined(separator: ",")
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    /// Whisper, from the user card, fills the box and hands over the keyboard.
    private func takePrefill() {
        guard whisperTo == nil, let text = vm.composerPrefill else { return }
        vm.composerPrefill = nil
        draft = text
        typing = true
    }

    private func complete(_ name: String) {
        draft = String(draft.dropLast(lastWord.count)) + name + " "
    }

    private func send() {
        let text = whisperTo.map { "/w \($0) \(draft)" } ?? draft
        if vm.send(text) { draft = "" }
    }
}

struct SettingsView: View {
    @Bindable var vm: BigscreenViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var glorpPage: WebPage?
    @State private var siteSignIn = false

    private static let keyPage = URL(string: "https://www.destiny.gg/profile/developer")!

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                Section {
                    if vm.signedIn || vm.accountName != nil {
                        // One row: the card, the account and signing out are inside.
                        NavigationLink {
                            ProfileView(vm: vm)
                        } label: {
                            LabeledContent("Profile", value: vm.accountLabel)
                        }
                    } else {
                        Button("Sign in on destiny.gg") { siteSignIn = true }
                        DisclosureGroup("Use a Login Key instead") {
                            SecureField("Login Key", text: $key)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            Button("Sign in with Key") {
                                vm.setLoginKey(key)
                                key = ""
                            }
                            .disabled(key.isEmpty)
                            WebLink("Get a Login Key", destination: Self.keyPage)
                        }
                    }
                } header: {
                    Text("Account")
                } footer: {
                    if !(vm.signedIn || vm.accountName != nil) {
                        Text("Signs in on the site's own page, so whispers come from your destiny.gg inbox. Kept in the Keychain.")
                    }
                }

                Section {
                    if let nick = vm.glorp.nick {
                        LabeledContent("Syncing as", value: nick)
                        Button { Task { await vm.glorp.sync() } } label: {
                            HStack {
                                Text(vm.glorp.syncing ? "Syncing…" : "Sync Now")
                                Spacer()
                                if vm.glorp.syncing { ProgressView() }
                            }
                        }
                        .disabled(vm.glorp.syncing)
                        Button("Disconnect", role: .destructive) { Task { await vm.glorp.disconnect() } }
                    } else if vm.glorp.signInURL != nil {
                        HStack {
                            Text("Waiting for destiny.gg")
                            Spacer()
                            ProgressView()
                        }
                        Button("Cancel", role: .cancel) { vm.glorp.cancelConnect() }
                    } else {
                        Button("Connect") {
                            vm.glorp.connect()
                            glorpPage = vm.glorp.signInURL.map { WebPage(url: $0) }
                        }
                    }
                } header: {
                    Text("Glorp sync")
                } footer: {
                    Text("Name icons, hidden phrases and flairs, stream rules, your phone's theme and colours, and other embeds' chat, shared with Glorp, the app and userscript by StrawWaffle. Sync runs on his server, used with his permission."
                         + (vm.glorp.nick == nil ? "" : "\n\nEach setting goes whichever way it last changed: change it here and it goes to Glorp, change it in Glorp and it comes here. This syncs by itself every 5 minutes and after a change.")
                         + (vm.glorp.status.map { "\n\n" + $0 } ?? ""))
                }

                Section {
                    Picker("Theme", selection: Binding(
                        get: { vm.glorp.theme?.id ?? "Destiny" },
                        set: { vm.glorp.themeName = $0 })) {
                        ForEach(GlorpTheme.choices, id: \.id) { Text($0.label).tag($0.id) }
                    }
                    // The menu button keeps the tint it was made with otherwise.
                    .id(vm.glorp.theme?.id)
                } header: {
                    Text("Appearance")
                } footer: {
                    Text("Themes from Glorp, by StrawWaffle. With Glorp sync on, this is Glorp's Phone and tablet look, so it changes there too.")
                }

                Section {
                    LabeledContent("Text size") {
                        Stepper("\(Int(vm.chatFontSize))", value: $vm.chatFontSize, in: 12...22)
                    }
                    Toggle("Darken other embeds' chat", isOn: $vm.darkensOtherEmbeds)
                    Toggle("Hold to send", isOn: $vm.holdToSend)
                    NavigationLink {
                        IgnoredList(vm: vm)
                    } label: {
                        LabeledContent("Ignored", value: vm.ignored.isEmpty ? "No one" : "\(vm.ignored.count)")
                    }
                    Toggle("Whisper notifications", isOn: $vm.whisperAlerts)
                } header: {
                    Text("Chat")
                } footer: {
                    Text("Whispers alert right away while the app is open or playing in the background. Otherwise iOS lets the app check every so often, so they can come late. Needs the destiny.gg sign-in.")
                }

                Section {
                    if UIDevice.current.userInterfaceIdiom == .phone {
                        Toggle("Video past the camera", isOn: $vm.pastCamera)
                    }
                    Toggle("Latency counter", isOn: $vm.latencyShown)
                    Toggle("Keep playing in the background", isOn: $vm.backgroundAudio)
                    Toggle("Media controls skip YouTube", isOn: $vm.mediaControlsSkipYouTube)
                    Toggle("Crop black bars", isOn: $vm.cropsBars)
                    Toggle("Picture in Picture on leaving", isOn: $vm.pipOnLeave)
                    Toggle("Minimize latency", isOn: $vm.minimizesLatency)
                    Toggle("Follow hosts", isOn: $vm.followsHosts)
                    Toggle("Extra buffer on mobile data", isOn: $vm.cushionOnData)
                    Toggle("Auto volume in audio only", isOn: $vm.autoVolume)
                } header: {
                    Text("Streams")
                } footer: {
Text("Video past the camera runs the picture under the Dynamic Island in landscape. Minimize latency is Kick only. Extra buffer plays about 20 seconds behind on mobile data to ride out dead spots. Auto volume is Kick and Twitch.")
                }

                Section {
                    LabeledContent("Version", value: version)
                } header: {
                    Text("About")
                } footer: {
                    Text("Unofficial fan app by murdrd. Glorp sync by StrawWaffle, github.com/StrawWaffle/glorp.")
                }
                }
                .listRowBackground(vm.glorp.theme.map { Color(uiColor: $0.surface) })
            }
            .themedForm(vm.glorp.theme)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $siteSignIn) {
                SiteSignInView { cookies in
                    vm.signInOnSite(cookies)
                    siteSignIn = false
                }
            }
            .sheet(item: $glorpPage) { page in
                SafariSheet(url: page.url).ignoresSafeArea()
            }
            // Signed in: the page has done its job.
            .onChange(of: vm.glorp.nick) { _, nick in if nick != nil { glorpPage = nil } }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        // Here as well as on the sheet, so the tint follows a theme picked
        // while the sheet is open.
        .glorpLook(vm.glorp.theme)
    }
}

/// Everyone you've ignored, to take back with a swipe.
struct IgnoredList: View {
    var vm: BigscreenViewModel

    var body: some View {
        List {
            if vm.ignored.isEmpty {
                Text("No one. Tap a name in chat, then Ignore.")
                    .foregroundStyle(.secondary)
            }
            ForEach(vm.ignored.sorted(), id: \.self) { nick in
                Text(nick)
                    .swipeActions {
                        Button("Unignore") { vm.setIgnored(nick, false) }.tint(.blue)
                    }
            }
        }
        .navigationTitle("Ignored")
        .navigationBarTitleDisplayMode(.inline)
    }
}
