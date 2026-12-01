import Foundation

/// dggJams on Kick plays DGG Radio, a shared queue of YouTube and SoundCloud
/// tracks whose server says what's on. The Kick stream's title never changes,
/// so the song comes from there.
public enum DGGRadio {
    /// The Kick channel that carries the station.
    public static let channel = "dggjams"

    public struct Track: Equatable, Sendable {
        public let id: String
        public let title: String
        public let artist: String
        public let artwork: URL?
        public let requestedBy: String?
    }

    /// What the station said, as two points on a timeline: the track before
    /// and when it ended, and the one on now (nil when nothing is) and when
    /// it began.
    public struct State: Sendable {
        public let previous: Track?
        public let current: Track?
        /// When `current` began, or when the station went quiet.
        public let changedAt: Date?
    }

    private static let url = URL(string: "https://radio-api.strawwaffle.dev/api/stations/main")!

    public static func state() async throws -> State {
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw ResolveError.badResponse("radio http")
        }
        let s = try JSONDecoder().decode(Station.self, from: data)
        let reveal = s.settings?.revealRequester ?? false
        let current = s.onAir == false ? nil : s.current.map { c in
            track(id: c.id, title: c.media.title, uploader: c.media.artist,
                  artwork: c.media.thumbnailUrl.flatMap(URL.init(string:)),
                  requestedBy: reveal ? c.requestedBy?.username : nil)
        }
        let previous = s.previous.map {
            track(id: $0.id, title: $0.title, uploader: $0.artist, artwork: nil, requestedBy: nil)
        }
        let changedAt = s.current.flatMap { date($0.startedAt) } ?? s.previous.flatMap { date($0.finishedAt) }
        return State(previous: previous, current: current, changedAt: changedAt)
    }

    private static func track(id: String, title: String, uploader: String?, artwork: URL?,
                              requestedBy: String?) -> Track {
        let (song, artist) = split(title: title, uploader: uploader ?? "")
        return Track(id: id, title: song, artist: artist, artwork: artwork, requestedBy: requestedBy)
    }

    /// YouTube titles mostly read "Artist - Song (Official Video)", under
    /// whoever uploaded it. Music that YouTube files itself comes from
    /// "Artist - Topic" with the song alone as the title.
    public static func split(title: String, uploader: String) -> (title: String, artist: String) {
        var uploader = uploader.trimmingCharacters(in: .whitespaces)
        if uploader.hasSuffix(" - Topic") { uploader.removeLast(8) }
        uploader = uploader.replacingOccurrences(of: "VEVO", with: "", options: [.anchored, .backwards])
        let cleaned = strippingCruft(title)
        for dash in [" - ", " – ", " — ", " -- "] {
            if let r = cleaned.range(of: dash) {
                let artist = cleaned[..<r.lowerBound].trimmingCharacters(in: .whitespaces)
                let song = cleaned[r.upperBound...].trimmingCharacters(in: .whitespaces)
                if !artist.isEmpty, !song.isEmpty { return (song, artist) }
            }
        }
        return (cleaned, uploader)
    }

    /// "(Official Music Video)", "[Lyrics]", "(HD)" and the like say nothing
    /// about the song.
    private static func strippingCruft(_ title: String) -> String {
        let words = "official|video|audio|lyrics?|visuali[sz]er|music|hd|hq|4k|mv|m/v|clip|animated"
        let pattern = "\\s*[\\(\\[](?:\\s*(?:\(words))\\b[^\\)\\]]*)[\\)\\]]"
        let out = title.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespaces)
        return out.isEmpty ? title : out
    }

    private static func date(_ text: String?) -> Date? {
        guard let text else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
            ?? (try? Date.ISO8601FormatStyle().parse(text))
    }

    private struct Station: Decodable {
        struct Settings: Decodable { let revealRequester: Bool? }
        struct Current: Decodable {
            struct Media: Decodable {
                let title: String
                let artist: String?
                let thumbnailUrl: String?
            }
            struct User: Decodable { let username: String? }
            let id: String
            let media: Media
            let requestedBy: User?
            let startedAt: String?
        }
        struct Previous: Decodable {
            let id: String
            let title: String
            let artist: String?
            let finishedAt: String?
        }
        let onAir: Bool?
        let settings: Settings?
        let current: Current?
        let previous: Previous?
    }
}
