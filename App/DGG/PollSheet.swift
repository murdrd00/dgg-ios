import SwiftUI
import SafariServices

/// A DinkDonk movie poll (dinkdonk.mov), opened from chat.
///
/// DinkDonk is its own site with its own login, through destiny.gg, so it's
/// shown in Safari's in-app browser: that shares Safari's sign-ins, so once
/// you've logged in there it's one tap. Half height by default, with chat
/// above still scrollable and tappable, so a new poll link from the caster
/// can be seen and opened.
struct PollPage: Identifiable, Equatable {
    let url: URL
    var id: URL { url }

    static func from(_ url: URL) -> PollPage? {
        guard let host = url.host?.lowercased(),
              host == "dinkdonk.mov" || host.hasSuffix(".dinkdonk.mov") else { return nil }
        return PollPage(url: url)
    }
}

struct SafariSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let config = SFSafariViewController.Configuration()
        config.barCollapsingEnabled = false
        let vc = SFSafariViewController(url: url, configuration: config)
        vc.dismissButtonStyle = .close
        vc.preferredControlTintColor = .label
        return vc
    }

    func updateUIViewController(_ vc: SFSafariViewController, context: Context) {}
}
