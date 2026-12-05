import SwiftUI
import DGGKit

/// Settings → Profile: the Membership Card from destiny.gg/u/<name>, the
/// account, and signing out, so that doesn't sit at the top of Settings.
/// Editing is on the site; see `ProfileCard` for why.
struct ProfileView: View {
    @Bindable var vm: BigscreenViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var card: ProfileCard?
    @State private var loaded = false
    @State private var siteSignIn = false

    private static let editPage = URL(string: "https://www.destiny.gg/profile")!

    var body: some View {
        Form {
            Section {
                Group {
                    if let card {
                        IDCard(card: card)
                            // Room for the near edge as it swings toward you
                            // mid-turn: the row crops anything outside it.
                            .padding(.vertical, 28)
                            .padding(.horizontal, 6)
                    } else if loaded {
                        Text("Couldn't load the Membership Card.")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 120)
                    } else {
                        ProgressView().frame(maxWidth: .infinity, minHeight: 220)
                    }
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            } footer: {
                if card != nil { Text("Tap the card to flip it.") }
            }

            Section("Account") {
                LabeledContent("Signed in as", value: vm.accountLabel)
                if let page = card?.page {
                    WebLink("View public profile", destination: page)
                }
                WebLink("Edit profile on destiny.gg", destination: Self.editPage)
            }

            Section {
                if vm.site.signedIn {
                    LabeledContent("Whispers", value: "From your inbox")
                } else {
                    Button("Sign in on destiny.gg") { siteSignIn = true }
                }
            } footer: {
                if !vm.site.signedIn {
                    Text("Your Login Key covers chat. Signing in on the site too brings your whole whisper inbox, as on destiny.gg.")
                }
            }

            Section {
                Button("Sign out", role: .destructive) {
                    vm.signOut()
                    dismiss()
                }
            }
        }
        .sheet(isPresented: $siteSignIn) {
            SiteSignInView { cookies in
                vm.signInOnSite(cookies)
                siteSignIn = false
            }
        }
        .navigationTitle("Profile")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: vm.accountName) {
            guard let name = vm.accountName else { return }
            card = await ProfileCard.load(name: name)
            loaded = true
        }
    }
}

/// The card as the site draws it: the front with photo and details, the back
/// with the signature and member number. Tap turns it over.
struct IDCard: View {
    let card: ProfileCard
    @State private var flipped = false

    private static let logo = URL(string: "https://cdn.destiny.gg/img/dgg-icon.d1d8f07375806583e6fc.png")
    private static let blue = Color(red: 0.32, green: 0.56, blue: 0.85)

    var body: some View {
        // The front sets the size and the back lies over it, so both sides
        // are the same and nothing stretches.
        front
            .fixedSize(horizontal: false, vertical: true)
            .opacity(flipped ? 0 : 1)
            .overlay {
                back.opacity(flipped ? 1 : 0)
                    .rotation3DEffect(.degrees(180), axis: (0, 1, 0))
            }
        .rotation3DEffect(.degrees(flipped ? 180 : 0), axis: (0, 1, 0), perspective: 0.25)
        .contentShape(.rect)
        .onTapGesture {
            withAnimation(.spring(duration: 0.5)) { flipped.toggle() }
        }
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Turns the card over")
    }

    private func face<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Self.blue.frame(height: 8)
            content().padding(16)
        }
        // Both faces fill the stack, so the back is as tall as the front.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(red: 0.11, green: 0.12, blue: 0.15))
        .clipShape(.rect(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(.white.opacity(0.1)))
        .environment(\.colorScheme, .dark)
    }

    private var front: some View {
        face {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    AsyncImage(url: Self.logo) { $0.resizable().scaledToFit() } placeholder: { Color.clear }
                        .frame(width: 28, height: 28)
                    VStack(alignment: .leading, spacing: 0) {
                        Text("DESTINY.GG").font(.caption.weight(.heavy))
                        Text("Membership Card").font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let tier = card.tier { badge(tier, Self.blue) }
                }
                HStack(alignment: .top, spacing: 14) {
                    VStack(spacing: 8) {
                        AsyncImage(url: card.photo) { $0.resizable().scaledToFill() } placeholder: {
                            Color.white.opacity(0.08)
                        }
                        .frame(width: 84, height: 104)
                        .clipShape(.rect(cornerRadius: 8))
                        if let team = card.team { badge(team, .green) }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        label("Name")
                        Text(card.name).font(.title3.weight(.bold))
                        if let since = card.since {
                            Text(since).font(.caption2).foregroundStyle(.secondary)
                        }
                        Divider().padding(.vertical, 4)
                        ForEach(card.fields, id: \.self) { field in
                            HStack(alignment: .firstTextBaseline) {
                                label(field.label)
                                Spacer(minLength: 6)
                                Text(field.value).font(.caption).multilineTextAlignment(.trailing)
                            }
                        }
                    }
                }
                if let bio = card.bio {
                    VStack(alignment: .leading, spacing: 3) {
                        label("Biography")
                        Text(bio).font(.footnote)
                    }
                }
            }
        }
    }

    private var back: some View {
        face {
            VStack(alignment: .leading, spacing: 10) {
                label("Signature")
                if let signature = card.signature {
                    SVGShape(d: signature, viewBox: 5900, viewBoxHeight: 1000)
                        .stroke(.white.opacity(0.9), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                        .frame(height: 70)
                } else {
                    Text("Not signed").font(.footnote).foregroundStyle(.secondary).frame(height: 70)
                }
                Divider()
                if let number = card.memberNumber {
                    label("Member No.")
                    Text(number).font(.system(.body, design: .monospaced).weight(.semibold))
                }
            }
        }
    }

    private func label(_ text: String) -> some View {
        Text(text.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
    }

    private func badge(_ text: String, _ color: Color) -> some View {
        Text(text).font(.caption2.weight(.semibold))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(color.opacity(0.25), in: .capsule)
            .foregroundStyle(color)
    }
}
