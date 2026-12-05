import UIKit
import DGGKit

/// Turns a chat row into the text that gets drawn. Runs once per line: the result
/// is cached by `LineCache`, and the row's height with it.
@MainActor
enum ChatFormat {

    static func attributed(_ item: ChatItem, emotes: EmoteImageStore) -> NSAttributedString {
        let out = NSMutableAttributedString()

        switch item {
        case .combo(_, let emote, let count, _):
            out.append(ChatText.plain("\(emote) x\(count)", ChatText.ink, bold: true))
            return out

        case .message(let dl):
            // As on the site: `/me` is italic with no colon, and someone
            // following themselves gets a `>` in place of their name.
            let action = dl.line.text.lowercased().hasPrefix("/me ")
            let text = action ? String(dl.line.text.dropFirst(4)) : dl.line.text
            let continued = dl.whisper == nil
                && dl.previousNick?.lowercased() == dl.line.nick.lowercased()

            if dl.broadcast {
                // No sender: the box says who it's from.
            } else if continued {
                out.append(ChatText.plain("> ", .tertiaryLabel))
            } else {
                if dl.whisper == .sent { out.append(ChatText.plain("to ", ChatText.inkDim)) }
                for url in dl.style.badges {
                    if let img = emotes.badge(url) {
                        out.append(ChatText.attachment(img, height: ChatText.size * 1.15))
                        out.append(ChatText.plain(" ", .clear))
                    }
                }
                if let icon = dl.icon { out.append(ChatText.plain(icon + " ", ChatText.ink)) }
                out.append(dl.style.rainbow
                           ? ChatText.rainbowNick(dl.line.nick)
                           : ChatText.plain(dl.line.nick,
                                            ChatText.uiColor(hex: dl.style.colorHex),
                                            bold: true))
                out.append(ChatText.plain(dl.whisper == .received ? " whispered: " : action ? " " : ": ",
                                          ChatText.inkDim))
            }
            // Everything up to the message opens the user card when tapped.
            out.addAttribute(.chatUser, value: dl.line.nick,
                             range: NSRange(location: 0, length: out.length))

            let words = text.split(separator: " ", omittingEmptySubsequences: true)
                .map(String.init)
            // Greentext is a perk: subscribers and staff only, as on the site.
            let green = text.hasPrefix(">")
                && !Set(dl.line.features).isDisjoint(with: ["subscriber", "moderator", "protected", "admin"])
            let textColor = green ? ChatText.greentext : ChatText.ink
            // Every emote in the message at once: how each is drawn can depend
            // on the others beside it.
            var looks = emotes.looks(EmoteContext(
                username: dl.line.nick, flairs: dl.line.features,
                previousUsername: dl.previousNick,
                emotes: words.filter(emotes.isEmote)))[...]

            for (i, word) in words.enumerated() {
                if i > 0 { out.append(ChatText.plain(" ", textColor, italic: action)) }
                if emotes.isEmote(word), let look = looks.popFirst() {
                    out.append(ChatText.emote(look, store: emotes))
                } else if ChatText.isLink(word) {
                    out.append(ChatText.link(word))
                } else {
                    out.append(ChatText.plain(word, textColor, italic: action))
                }
            }
            return out
        }
    }

    /// A whisper's text alone, for a conversation bubble: emotes and links as
    /// in chat. Yours sit on blue, so their words and links are white.
    static func whisper(_ text: String, from nick: String, mine: Bool,
                        emotes: EmoteImageStore) -> NSAttributedString {
        let out = NSMutableAttributedString()
        // Greentext, as in chat; a paler green on your blue. On a theme's
        // bubble, its page colour, which always stands out from its accent.
        let onMine = Look.theme?.bg ?? .white
        let color: UIColor = text.hasPrefix(">")
            ? (mine ? (Look.theme == nil ? UIColor(red: 0.75, green: 1, blue: 0.6, alpha: 1) : onMine) : ChatText.greentext)
            : (mine ? onMine : ChatText.ink)
        let words = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        var looks = emotes.looks(EmoteContext(username: nick, flairs: [], previousUsername: nil,
                                              emotes: words.filter(emotes.isEmote)))[...]
        for (i, word) in words.enumerated() {
            if i > 0 { out.append(ChatText.plain(" ", color)) }
            if emotes.isEmote(word), let look = looks.popFirst() {
                // A little lower than in chat, to sit level with the words
                // inside a bubble.
                let e = NSMutableAttributedString(attributedString: ChatText.emote(look, store: emotes))
                if let a = e.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment {
                    a.bounds.origin.y -= ChatText.emoteHeight * 0.08
                }
                out.append(e)
            } else if ChatText.isLink(word) {
                let link = NSMutableAttributedString(attributedString: ChatText.link(word))
                if mine {
                    let all = NSRange(location: 0, length: link.length)
                    link.addAttributes([.foregroundColor: onMine, .underlineColor: onMine], range: all)
                }
                out.append(link)
            } else {
                out.append(ChatText.plain(word, color))
            }
        }
        return out
    }
}
