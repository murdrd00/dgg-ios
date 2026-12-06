import SwiftUI
import DGGKit

/// Everything that's named you in chat, newest first, from polecat.me's
/// logger (as Glorp's mentions screen): not just this session, back to
/// December 2025. A name opens their profile, the end loads more.
struct MentionsView: View {
    var vm: BigscreenViewModel
    var emotes: EmoteImageStore

    @State private var lines: [Mentions.Line] = []
    @State private var loading = false
    @State private var failed = false
    @State private var ended = false
    @State private var cache = LineCache()
    @State private var loadedFor: String?
    @State private var card: Who?

    private struct Who: Identifiable { let nick: String; var id: String { nick } }

    private var me: String? {
        #if DEBUG
        // To see the list without signing in: someone else's mentions.
        if let nick = ProcessInfo.processInfo.environment["DGG_STAGE_MENTIONS"] { return nick }
        #endif
        return vm.accountName
    }

    var body: some View {
        GeometryReader { box in
            let width = max(80, box.size.width - 32)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if me == nil {
                        note("Sign in on destiny.gg in Settings to see who's mentioned you.")
                    }
                    ForEach(lines) { line in
                        row(line, width: width)
                            .onAppear { if line.id == lines.last?.id { Task { await more() } } }
                    }
                    if loading {
                        ProgressView().frame(maxWidth: .infinity)
                    } else if failed {
                        HStack {
                            note("polecat.me didn't answer.")
                            Button("Try Again") { Task { await more() } }
                        }
                    } else if me != nil, lines.isEmpty, ended {
                        note("No mentions yet.")
                    }
                }
                .padding(16)
            }
            .refreshable { await reload() }
        }
        .background(Color.page)
        .navigationTitle("Mentions")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: me) {
            guard let me, loadedFor != me else { return }
            loadedFor = me
            await reload()
        }
        .sheet(item: $card) { who in
            UserCard(nick: who.nick, vm: vm, emotes: emotes)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .glorpLook(vm.glorp.theme)
        }
    }

    private func row(_ m: Mentions.Line, width: CGFloat) -> some View {
        let text = cache.string(id: uuid(m.id), generation: emotes.generation, size: vm.chatFontSize) {
            let line = ChatLine(nick: m.nick, features: m.flairs, text: m.text, at: m.at, watching: nil)
            return ChatFormat.attributed(.message(DisplayLine(line: line, style: vm.style(features: m.flairs))),
                                         emotes: emotes)
        }
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Button(m.nick) { card = Who(nick: m.nick) }
                    .buttonStyle(.plain)
                    .font(.caption.weight(.semibold))
                Text(m.at, format: .dateTime.month(.abbreviated).day().hour().minute())
                    .font(.caption).foregroundStyle(.secondary)
            }
            ChatLineLabel(attributed: text, width: width)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
    }

    /// The line cache is keyed by UUID; polecat's ids are numbers.
    private func uuid(_ id: Int) -> UUID {
        let hex = String(format: "%032llx", UInt64(bitPattern: Int64(id)))
        let s = "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20))"
        return UUID(uuidString: s) ?? UUID()
    }

    private func reload() async {
        lines = []
        ended = false
        await more()
    }

    private func more() async {
        guard let me, !loading, !ended else { return }
        loading = true
        failed = false
        let page = await Mentions.page(me, offset: lines.count)
        loading = false
        guard let page else { failed = true; return }
        let seen = Set(lines.map(\.id))
        lines += page.filter { !seen.contains($0.id) }
        if page.count < Mentions.pageSize { ended = true }
    }
}
