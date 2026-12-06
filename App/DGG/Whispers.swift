import SwiftUI
import Observation
import DGGKit

/// Whispers, as conversations with each person. Signed in on the site, the
/// inbox there is the record: every conversation, read or not, as on
/// destiny.gg's Messages page. Chat brings new ones as they're sent, and a copy
/// stays on the phone so it opens straight away and works with a Login Key.
@MainActor @Observable
final class WhisperBox {
    struct Message: Codable, Identifiable, Hashable {
        var id = UUID()
        let text: String
        let at: Date
        let mine: Bool
    }

    struct Conversation: Codable, Identifiable, Hashable {
        /// The other person's nick, as they write it.
        var nick: String
        var messages: [Message] = []
        var unread = 0
        var id: String { nick.lowercased() }
        var last: Message? { messages.last }
    }

    private(set) var conversations: [String: Conversation] = [:]
    /// Which conversation is on screen, so its new messages don't count as unread.
    var open: String?

    var unread: Int { conversations.values.reduce(0) { $0 + $1.unread } }

    /// Newest first.
    var list: [Conversation] {
        conversations.values.sorted { ($0.last?.at ?? .distantPast) > ($1.last?.at ?? .distantPast) }
    }

    private static let keep = 200
    nonisolated private static var file: URL {
        URL.applicationSupportDirectory.appending(path: "whispers.json")
    }

    init() {
        if let data = try? Data(contentsOf: Self.file),
           let saved = try? JSONDecoder().decode([String: Conversation].self, from: data) {
            conversations = saved
        }
    }

    func add(_ text: String, with nick: String, mine: Bool, at: Date = Date()) {
        let key = nick.lowercased()
        var c = conversations[key] ?? Conversation(nick: nick)
        if !mine { c.nick = nick }
        c.messages.append(Message(text: text, at: at, mine: mine))
        if c.messages.count > Self.keep { c.messages.removeFirst(c.messages.count - Self.keep) }
        if !mine, open != key { c.unread += 1 }
        conversations[key] = c
        save()
    }

    func markRead(_ nick: String) {
        let key = nick.lowercased()
        guard conversations[key]?.unread ?? 0 > 0 else { return }
        conversations[key]?.unread = 0
        save()
    }

    func delete(_ nick: String) {
        conversations[nick.lowercased()] = nil
        save()
    }

    /// The site's list: who, and how many are unread. A conversation the phone
    /// hasn't loaded yet shows its last message until it's opened.
    func mergeInbox(_ rows: [SiteInbox.Row]) {
        for r in rows {
            let key = r.nick.lowercased()
            var c = conversations[key] ?? Conversation(nick: r.nick)
            c.nick = r.nick
            c.unread = open == key ? 0 : r.unread
            if c.messages.isEmpty, let text = r.last, let at = r.at {
                c.messages = [Message(text: text, at: at, mine: false)]
            } else if r.unread > 0, let text = r.last, let at = r.at,
                      at > (c.last?.at ?? .distantPast), c.last?.text != text {
                // Something new for the list, before the conversation's opened.
                c.messages.append(Message(text: text, at: at, mine: false))
            }
            guard conversations[key] != c else { continue }
            conversations[key] = c
        }
        save()
    }

    /// One conversation from the site, which is the full record. Anything the
    /// site hasn't caught up with yet stays.
    func mergeConversation(_ nick: String, _ server: [Message]) {
        guard !server.isEmpty else { return }
        let key = nick.lowercased()
        var c = conversations[key] ?? Conversation(nick: nick)
        let newest = server.map(\.at).max() ?? .distantPast
        let extra = c.messages.filter { m in
            m.at > newest && !server.contains { $0.text == m.text && $0.mine == m.mine }
        }
        // Keep the ids of messages already here, so they aren't drawn again.
        var old = c.messages
        let matched = server.map { m -> Message in
            guard let i = old.firstIndex(where: { $0.text == m.text && $0.mine == m.mine && abs($0.at.timeIntervalSince(m.at)) < 120 })
            else { return m }
            var kept = m
            kept.id = old.remove(at: i).id
            return kept
        }
        let merged = Array((matched + extra).sorted { $0.at < $1.at }.suffix(Self.keep))
        // Checked every few seconds while open: a change only when there is one,
        // or everything reading it redraws each time.
        guard merged != c.messages || c.unread != 0 else { return }
        c.messages = merged
        c.unread = 0
        conversations[key] = c
        save()
    }

    private func save() {
        let all = conversations
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: URL.applicationSupportDirectory,
                                                     withIntermediateDirectories: true)
            try? JSONEncoder().encode(all).write(to: WhisperBox.file, options: .atomic)
        }
    }
}

/// The list of people you've whispered with.
struct WhispersView: View {
    var vm: BigscreenViewModel
    var emotes: EmoteImageStore
    /// A stream tapped in a whisper, which plays behind once this closes.
    var onLink: (String) -> Void
    /// Other links open over the conversation, so closing one leaves you
    /// where you were, ready to reply.
    @State private var webPage: WebPage?
    @Environment(\.dismiss) private var dismiss
    @State private var path: [String] = []
    @State private var newTo = ""
    @State private var asking = false

    /// Opens straight into a conversation, as from someone's user card.
    var startWith: String?

    var body: some View {
        NavigationStack(path: $path) {
            List {
                // Everything that's named you, beside who's written to you.
                NavigationLink {
                    MentionsView(vm: vm, emotes: emotes)
                } label: {
                    Label("Mentions", systemImage: "at")
                }
                .listRowBackground(Look.theme.map { Color(uiColor: $0.surface) })
                if vm.whispers.list.isEmpty {
                    Text(vm.site.signedIn ? "No whispers yet."
                         : "Sign in on destiny.gg in Settings to see your whole inbox. Until then, whispers that come while the app is open show here.")
                        .foregroundStyle(.secondary)
                }
                ForEach(vm.whispers.list) { c in
                    NavigationLink(value: c.nick) { row(c) }
                        .listRowBackground(Look.theme.map { Color(uiColor: $0.surface) })
                }
                .onDelete { at in
                    let list = vm.whispers.list
                    for i in at { vm.whispers.delete(list[i].nick) }
                }
            }
            .themedForm(Look.theme)
            .navigationTitle("Whispers")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: String.self) { nick in
                ConversationView(vm: vm, emotes: emotes, onLink: follow, nick: nick)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { asking = true } label: { Image(systemName: "square.and.pencil") }
                        .disabled(vm.accountName == nil)
                }
            }
            .alert("New whisper", isPresented: $asking) {
                TextField("Nick", text: $newTo)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Open") {
                    let nick = newTo.trimmingCharacters(in: .whitespaces)
                    newTo = ""
                    if !nick.isEmpty, !vm.isMe(nick) { path = [nick] }
                }
                Button("Cancel", role: .cancel) { newTo = "" }
            }
        }
        // Pulling down closes it from the list; inside a conversation it's
        // only scrolling.
        .interactiveDismissDisabled(!path.isEmpty)
        .webSheet($webPage)
        .onAppear { if let startWith, path.isEmpty { path = [startWith] } }
        // Kept current on its own while it's open, so nothing needs pulling.
        .task {
            while !Task.isCancelled {
                await vm.refreshWhispers()
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    private func follow(_ word: String) {
        if let ref = EmbedRef.scan(word).first, ref.playsInApp || ref.platform == .youtube {
            onLink(word)
            return
        }
        let text = word.contains("://") ? word : "https://\(word)"
        guard let url = URL(string: text) else { return }
        WebPage.open(url) { webPage = $0 }
    }

    private func row(_ c: WhisperBox.Conversation) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Circle().fill(c.unread > 0 ? Color.accentColor : .clear).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(c.nick).font(.body.weight(c.unread > 0 ? .semibold : .regular))
                    Spacer()
                    if let at = c.last?.at {
                        Text(at, format: .relative(presentation: .named))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let last = c.last {
                    Text((last.mine ? "You: " : "") + last.text)
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
    }
}

/// One conversation, with a reply box.
struct ConversationView: View {
    var vm: BigscreenViewModel
    var emotes: EmoteImageStore
    var onLink: (String) -> Void
    let nick: String
    /// The same text object each redraw, or emotes would restart.
    @State private var cache = LineCache()
    /// How far the bubbles are pulled aside to show their times, as in
    /// Messages. Follows the drag, and springs back on letting go.
    @State private var reveal: CGFloat = 0
    @State private var revealing = false
    private static let timeWidth: CGFloat = 64

    /// Past the times' width it gives way, rather than stopping dead.
    private func pull(_ distance: CGFloat) {
        let d = max(0, distance)
        reveal = d < Self.timeWidth ? d : Self.timeWidth + (d - Self.timeWidth) * 0.15
    }

    private func letGo() {
        revealing = false
        withAnimation(.spring(duration: 0.35, bounce: 0.15)) { reveal = 0 }
    }

    private var messages: [WhisperBox.Message] {
        vm.whispers.conversations[nick.lowercased()]?.messages ?? []
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Not lazy: a lazy stack guesses the height of rows it hasn't
                // drawn, and the guess left it scrolled into empty space.
                VStack(spacing: 2) {
                    let all = messages
                    // Each row keeps to its message. By position, a row was handed
                    // another message when the full history came in, and could
                    // keep the old one's size: text hung out below its bubble.
                    ForEach(all.indices.map { (i: $0, id: all[$0].id) }, id: \.id) { item in
                        row(all, item.i).id(item.id)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
            }
            .defaultScrollAnchor(.bottom)
            .background((Look.theme.map { Color(uiColor: $0.bg) } ?? .clear).ignoresSafeArea())
            // The full history comes in after it opens: stay on the newest.
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            .scrollDismissesKeyboard(.interactively)
            // Dragged left, the times slide in, as in Messages. Only a
            // mostly sideways drag, so scrolling up and down is left alone.
            .simultaneousGesture(DragGesture(minimumDistance: 12)
                .onChanged { v in
                    if !revealing {
                        guard v.translation.width < 0,
                              abs(v.translation.width) > abs(v.translation.height) else { return }
                        revealing = true
                    }
                    pull(-v.translation.width)
                }
                .onEnded { _ in letGo() })
            // Tapping the conversation puts the keyboard away, as in chat.
            .simultaneousGesture(TapGesture().onEnded {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                to: nil, from: nil, for: nil)
            })
            .onChange(of: messages.last?.id) { _, id in
                guard let id else { return }
                withAnimation(.snappy(duration: 0.2)) { proxy.scrollTo(id, anchor: .bottom) }
            }
        }
        .safeAreaInset(edge: .bottom) {
            // The same box as chat: autocomplete, the emote tray, hold to send.
            Composer(vm: vm, emotes: emotes, onSignIn: {}, whisperTo: nick)
                .background { if let t = Look.theme { Color(uiColor: t.surface) } else { Rectangle().fill(.bar) } }
        }
        .navigationTitle(nick)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            vm.whispers.open = nick.lowercased()
            vm.whispers.markRead(nick)
        }
        // Whispers you send from another device never come over chat, only
        // from the site, so the open conversation asks it every few seconds.
        .task {
            while !Task.isCancelled {
                await vm.loadConversation(nick)
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .onDisappear {
            if vm.whispers.open == nick.lowercased() { vm.whispers.open = nil }
            vm.whispers.markRead(nick)
        }
    }

    /// A gap this long starts a new run, with the time above it.
    private static let gap: TimeInterval = 3600

    /// As in Messages: runs from one person sit close, the last has the
    /// tail, and a long gap puts the time between.
    @ViewBuilder
    private func row(_ all: [WhisperBox.Message], _ i: Int) -> some View {
        let m = all[i]
        let prev = i > 0 ? all[i - 1] : nil
        let next = i + 1 < all.count ? all[i + 1] : nil
        let gapBefore = prev.map { m.at.timeIntervalSince($0.at) > Self.gap } ?? true
        let gapAfter = next.map { $0.at.timeIntervalSince(m.at) > Self.gap } ?? true
        let startsRun = gapBefore || prev?.mine != m.mine
        let endsRun = gapAfter || next?.mine != m.mine
        VStack(spacing: 0) {
            if gapBefore {
                Text(m.at, format: .dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.top, i == 0 ? 0 : 14).padding(.bottom, 6)
            }
            bubble(m, tail: endsRun)
                .padding(.top, startsRun && !gapBefore ? 8 : 0)
        }
    }

    private func bubble(_ m: WhisperBox.Message, tail: Bool) -> some View {
        bubbleBody(m, tail: tail)
            .offset(x: -reveal)
            .overlay(alignment: .trailing) {
                Text(m.at, format: .dateTime.hour().minute())
                    .font(.caption2).monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .offset(x: Self.timeWidth - reveal)
                    .opacity(Double(min(1, reveal / Self.timeWidth)))
            }
    }

    private func bubbleBody(_ m: WhisperBox.Message, tail: Bool) -> some View {
        HStack(spacing: 0) {
            if m.mine { Spacer(minLength: 60) }
            WhisperText(attributed: cache.string(id: m.id, generation: emotes.generation + vm.glorp.looks, size: vm.chatFontSize) {
                ChatFormat.whisper(m.text, from: m.mine ? (vm.accountName ?? "") : nick, mine: m.mine, emotes: emotes)
            }, onLink: onLink)
                // Line height leaves its slack above the words, so less on top.
                // The tail's side is wider by what the tail takes.
                .padding(.top, 6).padding(.bottom, 9)
                .padding(.leading, m.mine ? 13 : 13 + Bubble.tail)
                .padding(.trailing, m.mine ? 13 + Bubble.tail : 13)
                .background(Bubble(mine: m.mine, tail: tail).fill(m.mine ? Color.mineBubble : Color.theirBubble))
            if !m.mine { Spacer(minLength: 60) }
        }
    }
}

/// A message bubble with a tail curling out of its bottom corner on the
/// sender's side.
struct Bubble: Shape {
    var mine: Bool
    var tail: Bool
    /// Room the tail takes beside the bubble.
    static let tail: CGFloat = 6

    func path(in rect: CGRect) -> Path {
        var body = rect
        if mine { body.size.width -= Self.tail } else { body.origin.x += Self.tail; body.size.width -= Self.tail }
        let r = min(18, body.height / 2)
        guard tail else { return Path(roundedRect: body, cornerRadius: r, style: .continuous) }
        // The corner on the tail's side tucks in, and the tail grows out of it.
        let corner = min(5, r)
        let p = UnevenRoundedRectangle(
            topLeadingRadius: r,
            bottomLeadingRadius: mine ? r : corner,
            bottomTrailingRadius: mine ? corner : r,
            topTrailingRadius: r,
            style: .continuous).path(in: body)
        // Drawn for the right side, then flipped for the left. Flipped, the
        // bubble's left edge lands on the right one's, which is short of
        // the box's edge by the tail's room.
        let x = mine ? body.maxX : rect.maxX - Self.tail, y = body.maxY
        var t = Path()
        t.move(to: CGPoint(x: x, y: y - 14))
        t.addCurve(to: CGPoint(x: x + Self.tail, y: y),
                   control1: CGPoint(x: x, y: y - 5),
                   control2: CGPoint(x: x + 2, y: y - 1))
        t.addCurve(to: CGPoint(x: x - 12, y: y - 2),
                   control1: CGPoint(x: x - 2, y: y + 1),
                   control2: CGPoint(x: x - 8, y: y))
        t.addLine(to: CGPoint(x: x - 12, y: y - 14))
        t.closeSubpath()
        if !mine {
            t = t.applying(CGAffineTransform(translationX: rect.minX + rect.maxX, y: 0).scaledBy(x: -1, y: 1))
        }
        // Joined, not just added: flipped, the tail winds the other way and
        // would cut a notch where it overlaps.
        return p.union(t)
    }
}

/// A whisper's text, with emotes, as wide as it needs up to the space given,
/// and links that open when tapped.
private struct WhisperText: UIViewRepresentable {
    let attributed: NSAttributedString
    var onLink: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> ChatTextView {
        let v = ChatLineLabel.makeTextView(width: 300)
        v.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator,
                                                      action: #selector(Coordinator.tapped)))
        return v
    }

    func updateUIView(_ v: ChatTextView, context: Context) {
        context.coordinator.onLink = onLink
        v.apply(attributed)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView v: ChatTextView, context: Context) -> CGSize? {
        let most = proposal.width ?? 300
        // Short ones hug their words, as a message bubble does.
        let line = ceil(attributed.boundingRect(with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
                                                options: [.usesLineFragmentOrigin], context: nil).width) + 1
        let w = min(most, line)
        // Measure this text, not whatever the view last showed.
        v.apply(attributed)
        if v.textContainer.size.width != w {
            v.textContainer.size.width = w
            v.setNeedsLayout()
        }
        return CGSize(width: w, height: v.height(forWidth: w))
    }

    final class Coordinator: NSObject {
        var onLink: (String) -> Void = { _ in }

        @objc func tapped(_ tap: UITapGestureRecognizer) {
            guard let v = tap.view as? ChatTextView else { return }
            let p = tap.location(in: v)
            let manager = v.layoutManager
            guard manager.numberOfGlyphs > 0 else { return }
            let glyph = manager.glyphIndex(for: p, in: v.textContainer)
            let box = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: v.textContainer)
            guard box.insetBy(dx: -6, dy: -3).contains(p) else { return }
            let i = manager.characterIndexForGlyph(at: glyph)
            if i < v.textStorage.length,
               let link = v.textStorage.attribute(.chatLink, at: i, effectiveRange: nil) as? String {
                onLink(link)
            }
        }
    }
}

/// destiny.gg's inbox, as its Messages page reads it. Needs the site sign-in.
enum SiteInbox {
    struct Row {
        let nick: String
        let unread: Int
        let last: String?
        let at: Date?
    }

    static func rows(_ data: Data) -> [Row] {
        guard let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return list.compactMap { d in
            guard let nick = string(d["user"]) ?? string(d["username"]), !nick.isEmpty else { return nil }
            return Row(nick: nick, unread: int(d["unread"]) ?? 0,
                       last: string(d["message"]), at: date(d["timestamp"]))
        }
    }

    /// Oldest first. Mine is whatever the other person didn't send.
    static func messages(_ data: Data, with nick: String) -> [WhisperBox.Message] {
        guard let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return list.compactMap { d -> WhisperBox.Message? in
            guard let text = string(d["message"]), let at = date(d["timestamp"]) else { return nil }
            let from = string(d["from"]) ?? ""
            return WhisperBox.Message(text: text, at: at, mine: from.lowercased() != nick.lowercased())
        }
        .sorted { $0.at < $1.at }
    }

    private static func string(_ v: Any?) -> String? {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    private static func int(_ v: Any?) -> Int? {
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s) }
        return nil
    }

    private static func date(_ v: Any?) -> Date? {
        if let n = v as? NSNumber { return Date(timeIntervalSince1970: n.doubleValue > 1e11 ? n.doubleValue / 1000 : n.doubleValue) }
        guard let s = v as? String else { return nil }
        // The inbox and a conversation write times differently:
        // "2026-12-04T19:32:02+0000" and "2026-12-05T03:09:11.857+00:00".
        if let d = try? Date(s, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(separator: .colon)) { return d }
        if let d = try? Date(s, strategy: .iso8601) { return d }
        for f in formats { if let d = f.date(from: s) { return d } }
        return nil
    }

    nonisolated(unsafe) private static let formats: [DateFormatter] = ["yyyy-MM-dd'T'HH:mm:ssZ", "yyyy-MM-dd'T'HH:mm:ss.SSSZZZZZ", "yyyy-MM-dd HH:mm:ss"].map {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = $0
        return f
    }
}

extension Color {
    /// destiny.gg's blue, for what you sent.
    static let dggBlue = Color(red: 0.11, green: 0.42, blue: 0.75)
    /// Yours in the theme's own colour, theirs in its cards'.
    static var mineBubble: Color { Look.theme.map { Color(uiColor: $0.action) } ?? dggBlue }
    static var theirBubble: Color { Color(uiColor: Look.theme?.raised ?? .systemGray5) }
}
