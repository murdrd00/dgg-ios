import SwiftUI
import SafariServices

/// A web page opened from the app, shown in Safari's in-app browser (which
/// shares Safari's sign-ins).
///
/// A DinkDonk movie poll (dinkdonk.mov) starts at half height, with chat
/// above still scrollable and tappable, so a new poll link from the caster
/// can be seen and opened. Every page starts that way; drag up for full height.
struct WebPage: Identifiable, Equatable {
    let url: URL
    var id: URL { url }

    var isPoll: Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "dinkdonk.mov" || host.hasSuffix(".dinkdonk.mov")
    }

    /// Opens `url` in its own app if one that handles it is installed (X,
    /// Reddit, Instagram...), and otherwise calls `inApp` to show it here.
    /// DinkDonk always stays in the app.
    @MainActor
    static func open(_ url: URL, inApp: @escaping (WebPage) -> Void) {
        let page = WebPage(url: url)
        guard url.scheme == "http" || url.scheme == "https" else {
            UIApplication.shared.open(url); return
        }
        if page.isPoll { inApp(page); return }
        UIApplication.shared.open(url, options: [.universalLinksOnly: true]) { opened in
            if !opened { inApp(page) }
        }
    }
}

extension View {
    /// Shows `page` in the in-app browser.
    func webSheet(_ page: Binding<WebPage?>) -> some View {
        sheet(item: page) { page in
            WebSheet(page: page)
        }
    }
}

private struct WebSheet: View {
    let page: WebPage
    @State private var detent: PresentationDetent

    init(page: WebPage) {
        self.page = page
        // Always half height first. Opened full height, the app behind
        // stayed blurred even after dragging it down to half.
        _detent = State(initialValue: .medium)
    }

    var body: some View {
        SafariSheet(url: page.url)
            .ignoresSafeArea()
            .presentationDetents([.medium, .large], selection: $detent)
            .presentationDragIndicator(.visible)
            // Chat above stays live at half height.
            .presentationBackgroundInteraction(.enabled(upThrough: .medium))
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

/// A `Link` that opens in the page's own app if installed, else in the app.
struct WebLink: View {
    let title: String
    let destination: URL
    @State private var page: WebPage?

    init(_ title: String, destination: URL) {
        self.title = title
        self.destination = destination
    }

    var body: some View {
        Button(title) { WebPage.open(destination) { page = $0 } }
            .webSheet($page)
    }
}
