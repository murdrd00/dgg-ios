import SwiftUI
import DGGKit

/// The site's user menu: who someone is, what they've just said, and the things
/// you can do about them.
struct UserCard: View {
    let nick: String
    var vm: BigscreenViewModel
    var emotes: EmoteImageStore

    @Environment(\.dismiss) private var dismiss
    /// Nil until Stalk is pressed.
    @State private var stalked: [StalkedLine]?
    @State private var stalking = false
    @State private var stalkFailed = false
    @State private var webPage: WebPage?

    private var said: [DisplayLine] {
        vm.lines.filter { $0.line.nick.lowercased() == nick.lowercased() && $0.whisper == nil }
            .suffix(10).reversed()
    }

    /// The site's word on them: what they're watching, when they joined.
    @State private var lookup: UserInfo.Lookup?

    private var info: UserInfo? {
        if case .found(let i) = lookup { return i }
        return nil
    }

    /// From what they've said here, or the site's lookup for someone who hasn't.
    private var style: FlairStyle {
        if let s = said.first?.style { return s }
        return info.map { vm.style(features: $0.features) } ?? .plain
    }
    private var flairs: [String] { style.labels }
    private var nameColor: Color {
        Color(uiColor: ChatText.uiColor(hex: style.colorHex))
    }

    /// Their Membership Card, from their public profile page. Nil until it
    /// loads, and for someone without one.
    @State private var card: ProfileCard?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        ForEach(style.badges, id: \.self) { url in
                            if let img = emotes.badge(url) {
                                Image(uiImage: img).resizable().scaledToFit().frame(height: 18)
                            }
                        }
                        Text(info?.nick ?? nick).font(.title3.weight(.bold)).foregroundStyle(nameColor)
                            .textSelection(.enabled)
                    }
                    if !flairs.isEmpty {
                        Text(flairs.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    details
                }
                watchingRow
                actions
                if let card {
                    IDCard(card: card)
                        // Room for the near edge as it swings round mid-flip.
                        .padding(.vertical, 10)
                        .transition(.opacity)
                }
                Divider()
                history
            }
            .padding(.horizontal, 18).padding(.top, 22).padding(.bottom, 18)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .scrollIndicators(.hidden)
        .task(id: nick) {
            async let site = UserInfo.look(up: nick)
            async let page = ProfileCard.load(name: nick)
            let found = await site
            withAnimation(.easeOut(duration: 0.2)) { lookup = found }
            let loaded = await page
            withAnimation(.easeOut(duration: 0.2)) { card = loaded }
        }
        .webSheet($webPage)
    }

    /// Joined, age, gender and bio, as the site's menu lists them. The ID card
    /// below has its own bio, so it isn't said twice.
    @ViewBuilder
    private var details: some View {
        switch lookup {
        case .notFound:
            Text("No such user on the site.").font(.caption).foregroundStyle(.secondary)
        case .found(let i):
            let facts = [i.joined.map { "Joined \($0.formatted(.dateTime.day().month(.wide).year()))" },
                         i.age.map { "Age \($0)" }, i.gender].compactMap { $0 }
            if !facts.isEmpty {
                Text(facts.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
            }
            if let bio = i.bio, card?.bio == nil {
                Text(bio).font(.callout).padding(.top, 4).textSelection(.enabled)
            }
        default:
            EmptyView()
        }
    }

    /// What they have open on the Big Screen. A tap goes there too.
    @ViewBuilder
    private var watchingRow: some View {
        if let ref = info?.watching ?? vm.watching(nick) {
            let here = ref == vm.selected
            Button {
                vm.isWatching = true
                vm.select(ref)
                // Opened from Mentions, over the whispers: those go too.
                vm.whispersShown = false
                dismiss()
            } label: {
                HStack(spacing: 8) {
                    Text("Watching").foregroundStyle(.secondary)
                    PlatformIcon(platform: ref.platform).frame(width: 14, height: 14)
                    Text(vm.name(for: ref)).fontWeight(.semibold).lineLimit(1)
                    Spacer(minLength: 0)
                    if here {
                        Text("Same as you").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.subheadline)
                .padding(.horizontal, 12).frame(height: 40)
                .background(Color.raised, in: .rect(cornerRadius: 12))
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(here)
        }
    }

    private var actions: some View {
        HStack(spacing: 6) {
            action("Stalk", "eye", on: stalked != nil) { Task { await stalk() } }
            action("Highlight", vm.isHighlighted(nick) ? "star.fill" : "star",
                   on: vm.isHighlighted(nick)) { vm.toggleHighlight(nick) }
            if !vm.isMe(nick) {
                action("Mention", "at", on: false) {
                    vm.composerPrefill = "\(info?.nick ?? nick) "
                    vm.whispersShown = false
                    dismiss()
                }
                .disabled(vm.accountName == nil)
                action("Whisper", "envelope", on: false) {
                    dismiss()
                    // After this card is gone: one sheet at a time.
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(450))
                        vm.openWhispers(with: nick)
                    }
                }
                .disabled(vm.accountName == nil)
                let ignored = vm.isIgnored(nick)
                action(ignored ? "Unignore" : "Ignore", "eye.slash", on: ignored) {
                    vm.setIgnored(nick, !ignored)
                    if !ignored { dismiss() }
                }
            }
            action("Logs", "doc.text", on: false) {
                var parts = URLComponents(string: "https://rustlesearch.dev/")!
                parts.queryItems = [URLQueryItem(name: "username", value: nick)]
                if let url = parts.url { WebPage.open(url) { webPage = $0 } }
            }
        }
    }

    private func action(_ title: String, _ symbol: String, on: Bool,
                        run: @escaping () -> Void) -> some View {
        Button(action: run) {
            VStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 17)).frame(height: 21)
                Text(title).font(.caption2)
            }
            .frame(maxWidth: .infinity).frame(height: 56)
            .foregroundStyle(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
            .background(Color.raised, in: .rect(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 10) {
            if stalking {
                ProgressView().frame(maxWidth: .infinity)
            } else if stalkFailed {
                note(vm.signedIn ? "The site didn't answer. Try again later."
                                    : "Sign in to stalk someone.")
            }
            if let stalked {
                if stalked.isEmpty { note("No messages from \(nick).") }
                ForEach(stalked.reversed()) { line(text: $0.text, at: $0.at) }
            } else {
                if said.isEmpty, !stalking, !stalkFailed { note("Nothing from \(nick) in this session.") }
                ForEach(said) { line(text: $0.line.text, at: $0.line.at) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary)
    }

    private func line(text: String, at: Date) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(at, format: .dateTime.month(.abbreviated).day().hour().minute())
                .font(.caption2).foregroundStyle(.secondary)
            Text(text).font(.subheadline)
        }
    }

    private func stalk() async {
        guard !stalking else { return }
        stalking = true
        stalkFailed = false
        let found = await vm.stalk(nick)
        stalking = false
        stalked = found
        stalkFailed = found == nil
    }
}
