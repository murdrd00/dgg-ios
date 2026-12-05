import SwiftUI
import WebKit
import Security
import Observation

/// Signed in on destiny.gg itself, as in a browser: the site's own cookies,
/// from its real login page. Chat takes them like it takes a Login Key, and
/// they're what the site's inbox asks for, which a Login Key isn't.
///
/// They sign in as the user, so they live in the Keychain, are only ever sent
/// to destiny.gg, and are never logged.
@MainActor @Observable
final class SiteSession {
    private(set) var signedIn = false
    @ObservationIgnored private var cookies: [String: Saved] = [:]

    struct Saved: Codable {
        let value: String
        let expires: Date?
    }

    init() {
        cookies = Store.load()
        signedIn = !cookies.isEmpty
    }

    /// Every cookie the site gave, as one header.
    var header: String? {
        let live = cookies.filter { $0.value.expires.map { $0 > Date() } ?? true }
        guard !live.isEmpty else { return nil }
        return live.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.value)" }.joined(separator: "; ")
    }

    func keep(_ found: [HTTPCookie]) {
        for c in found where c.domain.hasSuffix("destiny.gg") {
            cookies[c.name] = Saved(value: c.value, expires: c.expiresDate)
        }
        Store.save(cookies)
        signedIn = !cookies.isEmpty
    }

    func clear() {
        cookies = [:]
        Store.save(cookies)
        signedIn = false
    }

    /// A request to destiny.gg carrying the sign-in. Cookies the site renews
    /// on the way back are kept by `absorb`.
    func request(_ url: URL) -> URLRequest {
        var r = URLRequest(url: url)
        r.httpShouldHandleCookies = false
        r.timeoutInterval = 15
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        if let header { r.setValue(header, forHTTPHeaderField: "Cookie") }
        return r
    }

    /// The site hands out a fresh session from the long-lived one now and then.
    func absorb(_ response: URLResponse) {
        guard let http = response as? HTTPURLResponse, let url = http.url,
              let fields = http.allHeaderFields as? [String: String] else { return }
        let fresh = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
        if !fresh.isEmpty { keep(fresh) }
    }

    /// The JSON from a signed-in API call, or nil. A 401 or 403 means the
    /// sign-in has run out.
    func get(_ path: String) async -> (Data?, expired: Bool) {
        guard signedIn, let url = URL(string: "https://www.destiny.gg" + path) else { return (nil, false) }
        guard let (data, response) = try? await URLSession.shared.data(for: request(url)) else { return (nil, false) }
        absorb(response)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (code == 200 ? data : nil, code == 401 || code == 403)
    }

    private enum Store {
        private static let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.murdrd.dgg.sitesession",
        ]

        static func load() -> [String: Saved] {
            var q = query
            q[kSecReturnData as String] = true
            var found: CFTypeRef?
            guard SecItemCopyMatching(q as CFDictionary, &found) == errSecSuccess,
                  let data = found as? Data,
                  let saved = try? JSONDecoder().decode([String: Saved].self, from: data) else { return [:] }
            return saved
        }

        static func save(_ cookies: [String: Saved]) {
            SecItemDelete(query as CFDictionary)
            guard !cookies.isEmpty, let data = try? JSONEncoder().encode(cookies) else { return }
            var q = query
            q[kSecValueData as String] = data
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(q as CFDictionary, nil)
        }
    }
}

/// destiny.gg's own login page, in the app. It's done once the site lets
/// these cookies into the inbox, which only a signed-in visitor gets.
struct SiteSignInView: View {
    var onDone: ([HTTPCookie]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var loading = true

    var body: some View {
        NavigationStack {
            SignInWebView(loading: $loading, onDone: onDone)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle("destiny.gg")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                    if loading {
                        ToolbarItem(placement: .primaryAction) { ProgressView() }
                    }
                }
        }
    }
}

private struct SignInWebView: UIViewRepresentable {
    @Binding var loading: Bool
    var onDone: ([HTTPCookie]) -> Void
    private static let login = URL(string: "https://www.destiny.gg/login")!

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // Starts signed out every time, and keeps nothing once it closes.
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        web.load(URLRequest(url: Self.login))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let parent: SignInWebView
        private var done = false
        init(_ parent: SignInWebView) { self.parent = parent }

        /// A sign-in that wants a new window opens in this one instead.
        func webView(_ web: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if action.targetFrame == nil { web.load(action.request) }
            return nil
        }

        func webView(_ web: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.loading = false
        }

        func webView(_ web: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.loading = true
        }

        func webView(_ web: WKWebView, didFinish navigation: WKNavigation!) {
            parent.loading = false
            guard !done, let host = web.url?.host, host.hasSuffix("destiny.gg") else { return }
            web.configuration.websiteDataStore.httpCookieStore.getAllCookies { all in
                let mine = all.filter { $0.domain.hasSuffix("destiny.gg") }
                guard !mine.isEmpty else { return }
                Task { @MainActor in
                    guard !self.done, await Self.signedIn(mine) else { return }
                    self.done = true
                    self.parent.onDone(mine)
                }
            }
        }

        /// Only someone signed in is let into the inbox.
        private static func signedIn(_ cookies: [HTTPCookie]) async -> Bool {
            var r = URLRequest(url: URL(string: "https://www.destiny.gg/api/messages/unread")!)
            r.httpShouldHandleCookies = false
            r.setValue(cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
            guard let (_, response) = try? await URLSession.shared.data(for: r) else { return false }
            return (response as? HTTPURLResponse)?.statusCode == 200
        }
    }
}
