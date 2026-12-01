import MediaPlayer
import UIKit

/// The lock screen, Control Center and headphone buttons. It's all live, so there's
/// nothing to seek: next and previous step through the embeds, the way they'd skip
/// tracks. Pause stops, and play picks up at live.
@MainActor
final class NowPlaying {
    private static let art: MPMediaItemArtwork? = UIImage(named: "NowPlayingArt").map { image in
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    init(play: @escaping () -> Void, pause: @escaping () -> Void,
         toggle: @escaping () -> Void, next: @escaping () -> Void,
         previous: @escaping () -> Void) {
        let center = MPRemoteCommandCenter.shared()
        func wire(_ command: MPRemoteCommand, _ action: @escaping () -> Void) {
            command.isEnabled = true
            command.addTarget { _ in
                MainActor.assumeIsolated { action() }
                return .success
            }
        }
        wire(center.playCommand, play)
        wire(center.pauseCommand, pause)
        wire(center.togglePlayPauseCommand, toggle)
        wire(center.nextTrackCommand, next)
        wire(center.previousTrackCommand, previous)
        for command: MPRemoteCommand in [
            center.stopCommand,
            center.skipForwardCommand, center.skipBackwardCommand,
            center.seekForwardCommand, center.seekBackwardCommand,
            center.changePlaybackPositionCommand, center.changePlaybackRateCommand,
        ] {
            command.isEnabled = false
        }
    }

    /// `canGoNext` and `canGoBack` say whether there's another embed that way.
    /// `album` is a third line, which CarPlay shows under the other two.
    /// `artwork` stands in for the app's own picture.
    func show(title: String, subtitle: String, album: String? = nil, artwork: UIImage? = nil,
              playing: Bool, canGoNext: Bool, canGoBack: Bool) {
        let center = MPRemoteCommandCenter.shared()
        center.nextTrackCommand.isEnabled = canGoNext
        center.previousTrackCommand.isEnabled = canGoBack
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: subtitle,
            MPNowPlayingInfoPropertyIsLiveStream: true,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
        ]
        if let album { info[MPMediaItemPropertyAlbumTitle] = album }
        if let artwork {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: artwork.size) { _ in artwork }
        } else if let art = Self.art {
            info[MPMediaItemPropertyArtwork] = art
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    func clear() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }
}
