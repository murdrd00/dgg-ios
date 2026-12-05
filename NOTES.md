# DGG for iPhone

Native iOS client for destiny.gg. `DGGKit` and the emote, chat text and player code
were copied from [dgg-tv](https://github.com/murdrd00/dgg-tv), whose NOTES.md explains
how the protocol, emote engine and Kick latency work. This file covers what's
different on a phone.

## Status

Runs on an iPhone 14 Pro as well as the simulator. Posting, audio in the background and
the lock screen controls have all been used on the phone. Still unconfirmed: whispers,
Stalk with a real Login Key, and how scrolling and battery hold up over time.

CarPlay isn't built, though the showcase image includes it. See below.

## Video in the simulator

Kick and Twitch look broken in the iOS Simulator and this is not the app. The picture
shows a soft or frozen frame, or goes black, with thousands of `err=-8969` (bad data)
from `VTDecompression` in the log. The simulator decodes in software and it chokes on
these streams:

| Test | Result |
|---|---|
| Twitch through AVPlayer on a Mac | 1080p, 54 fps, no errors |
| Kick, plain, on a Mac | 1080p, 57 fps, no errors |
| Kick through `LiveLoader`, on a Mac | 1080p, 58 fps, no errors |
| Apple's bipbop stream in the iPhone simulator | 960x720, moving, no bad data errors |

So don't chase this in the simulator. Judge video on a phone. If a stream gives no frame
within 15 seconds, the player says so rather than sitting there black.

`AVPlayerLayer` needs its scale set by hand. AVPlayer picks quality to suit the layer
and it was reporting 402x226, which is points, on a 1206x678 picture. That's what
`Surface.didMoveToWindow` is for. `primaryVideoOutputSize` in the log shows the value.

## Performance

Chat is the hot path at about 400 messages a minute, so it's a `UITableView` rather
than a SwiftUI list.

- SwiftUI doesn't observe the chat lines at all. `ChatListController` pulls them on
  its own timer, so a new message never re-evaluates a SwiftUI body.
- Each line's text and height are worked out once and cached.
- Each batch is one diffable update of only the rows that changed.
- Emotes stay Core Animation layers, so they play with no timer and no redraws.
- The chat socket opens while flairs load, rather than after.
- `URLCache` is raised to 256 MB, or emotes would download again on every launch.
- Nothing plays until a stream is picked, which also saves mobile data.

With chat running and no video, the simulator measured 0.3-3.6% CPU in a Debug build.
That's a sanity check rather than a phone figure.

Chat stops taking new lines the moment a finger lands on it, not when a drag starts.
Otherwise a link in fast chat moves out from under the tap.

Still worth measuring on a phone: rows use a `UITextView`, which is heavy. If scrolling
drops frames, drawing text into a plain layer is the next step.

## Coming back from the background

iOS freezes the app, so the socket can return dead with nothing to say so. The
watchdog would take 45 seconds to notice. `reconnectIfStale` reconnects at once if
nothing has arrived for 8 seconds, and takes about 0.1s against live chat. It skips the
backoff on purpose. Going through `noteDisconnect` took 4.4s, because the dead socket's
last callback started a second backoff.

The server replays its last 150 lines on every connect, so `.history` drops lines it
already has, on screen or waiting, matched on nick, time and text. Replayed lines get new
ids, so ids can't be used for this. Anything new queues like a normal line, so a
reconnect can't move what's being read. The simulator doesn't freeze sockets, so this
path has been tested against live chat from the command line but not seen in the app.

## People and mentions

Taken from the site's own client, `destinygg/chat-gui`, rather than guessed:

- A highlighted line uses `$color-chat-highlight`, `#06263e`, which is dark blue. Your
  name as a whole word counts, links don't, and neither do your own lines.
- Stalk is `/api/chat/stalk`, which answers 403 to a guest. It's sent the Login Key as
  the `authtoken` cookie. Chat accepts that, but whether this API does hasn't been tested.
- Open Logs goes to rustlesearch.dev.
- Whispers are `PRIVMSG {nick, data}`. Anything else starting with `/` is stopped in
  `command`, because sent as a message it would be posted publicly.
- Highlighted and ignored names are kept on this phone, not synced with the site.

The connected count starts from `NAMES` and follows `JOIN` and `QUIT`.

## Light and dark

The site's flair colours are chosen for a dark page. `ChatText.readable` darkens pale ones
in light mode. Colours in attributed strings have to be dynamic `UIColor`s, because
cached lines don't get rebuilt when the mode changes.

## Listening

Audio only drops the stream to its smallest rendition and removes the player views, so
AVPlayer stops decoding video. Twitch has a true audio rendition. Kick's lowest is 160p
video, which still downloads but is never decoded. The setting is remembered. In portrait
and landscape it swaps the picture for `AudioBar`, which gives chat the room.

Leaving the app keeps the sound going through `audiovisualBackgroundPlaybackPolicy`
and drops to the same low quality, unless Picture in Picture is showing the picture. With
the Settings toggle on, leaving floats the video instead. YouTube can't do any of this,
since it's a web player, and leaving pauses it.

A floating picture belongs to one player layer, so while it's up a change of stream
reloads that player rather than swapping to the other one.

`NowPlaying` drives the lock screen, Control Center and headphones. Next and previous
step through the embeds, and grey out at the ends of the list. Pause and every seek
command are off, because it's all live, so headphones can't pause it either. Play stays:
iOS stops the player for a call or lost headphones, and after 5 seconds it reloads to
get back to live. The simulator's lock button doesn't lock it, so check this on a phone.

## CarPlay

A real CarPlay app needs an audio entitlement Apple grants on request, which needs a paid
developer account. It would list the embeds and hand off to the audio code above.

Until then, CarPlay's own Now Playing screen should work for any app playing audio, with
`NowPlaying` supplying the title and next and previous. Not tested in a car.

## Posting

Sending is a one second hold on the button by default, with a ring that closes as it
counts, because the keyboard's own send key got pressed by accident. Return does nothing
now. iOS always keeps a key in that corner, so it's a plain grey one. Hold to send can be
turned off in Settings.

`ChatClient.send(message:)` sends `MSG {"data": ...}`, and is only called from the
send button. Chat refuses a message with `ERR`, which shows above the message box.
The reason strings in `showNotice` are from memory of the site's client and have not
been checked, so an unknown one shows as "Message not sent (reason)".

## YouTube

iOS has a web engine, so YouTube plays in a `WKWebView`, which tvOS can't do. The page
is loaded under destiny.gg's address because YouTube refuses to play with no origin.
Taps go to YouTube's player, so its close button stays up rather than auto-hiding, and
swiping the video doesn't switch embeds there. Use the pills instead.

## Testing without a device

The simulator needs the iOS runtime: `xcodebuild -downloadPlatform iOS`. These launch
environment values only exist in Debug builds, except the first two:

| Value | Does |
|---|---|
| `DGGTV_TEST_STREAM=<url>` | Plays a known-good stream |
| `DGGTV_SILENT` | No sound |
| `DGG_TEST_SIGNED_IN` | Shows the message box. What's sent only appears locally |
| `DGG_TEST_POLL` | Plays a made-up poll, and its votes go nowhere |
| `DGG_TEST_YOUTUBE=<id>` | Opens that video |
| `DGG_STAGE=<image>` | README screenshots: that picture and sample chat, with no connection to chat |
| `DGG_STAGE_AUDIO`, `DGG_STAGE_POLL` | Add audio only and a sample poll to the above |

Pass them to `simctl launch` with a `SIMCTL_CHILD_` prefix. A real poll that starts during
a test replaces the made-up one.

## Delay on Kick

`LiveEdge` matches dgg-tv: one Minimize latency switch, and a single skip after a stream
opens rather than speeding up. dgg-tv's NOTES.md has the measurements. The one difference
is that pausing is allowed here, so only a player stuck waiting counts as frozen. Checked
in the simulator as far as the skip firing, since Kick has no picture there. Judge it on
a phone.

## AngelThump

Embeds like `#angelthump/ozma` play. Its web player asks `vigor.angelthump.com/<channel>/token`
for an anonymous token, sending a fixed `Identifier` header, and then plays
`vigor.angelthump.com/hls/<channel>.m3u8?token=...`, an ordinary HLS stream. The app does
the same, once per open. Live status and titles come from `api.angelthump.com/v3/streams`.
Before this, an unknown platform in the site's feed was dropped, so an AngelThump-only
Big Screen showed nothing at all. Minimize latency is Kick only, so these run about 25s
behind.

It stalled every so often with a 4s forward buffer: one quality at about 4.5 Mbps, and
segments that take 0.4s to start arriving, so a single slow one ran it dry. It now buffers
up to 30s ahead like rewritten Kick, which doesn't change the delay.

## Pause and losing signal

Pause is back, in the middle of the picture, the audio bar, the lock screen and headphones. Playing
again within 5s carries on; after that it reloads at live.

AVPlayer rides out a short loss by itself. After a long one, like a drive through a dead
zone, the stream failed or sat waiting and needed a tap on play. Now, unless paused, a
stream that's failed or quiet for 15s is reopened, backing off from 3s to 30s between
tries, and at once when `NWPathMonitor` says the connection is back. With no connection
at all it restarts the player on the last address that worked instead of asking for a
new one, so the player is left trying rather than failing at once. A failure without
signal no longer counts against Kick's rewritten playlists.

Untested on the road. iOS may suspend an app whose audio has stopped, and nothing here
runs while it's suspended. If that's what happens, it will still pick up when the app
is opened or play is pressed, but not by itself.

## Extra buffer on mobile data

On by default. On mobile data, a stream opens as the plain playlist (no Minimize latency),
buffers up to 60s ahead, and seeks to 5s after the oldest part the site still lists.
Everything from there to live is reserve for dead spots. Kick listed 24 to 29s, so it sits
about 20 to 25s behind; faked mobile data in the simulator went from 7.6s to 28.7s behind.
Twitch's window wasn't measured. It applies when a stream opens or reconnects, not when the
connection changes mid-stream, so walking out of Wi-Fi doesn't replay what was just heard.

## Sound in audio only

Kick has no audio-only rendition, and its small renditions carry weaker sound. Measured on
one stream: 720p and 480p at 196 kbps AAC, 360p at 67, 160p at 51. Audio only used to cap
at 200 kbps, which landed Kick on 160p. Kick now caps at 1.5 Mbps, which allows 480p, and
AVPlayer still steps down on a weak signal. Twitch keeps the 200 kbps cap, which lands on
its audio-only rendition.

## Auto volume

Compresstiny's Auto volume (a Web Audio compressor: -34 dB threshold, 12 dB knee, 6:1, 4 ms
attack, 250 ms release, then 2.2x) can't be done on AVPlayer's sound for live HLS. An
`MTAudioProcessingTap` attaches to the playing audio track and is never called; the asset
lists no tracks at all before playback. So with Auto volume on, audio only on Kick and
Twitch plays through `AutoVolumePlayer` instead: it fetches the playlists and MPEG-TS
segments itself, pulls out the AAC, decodes it with `AVAudioConverter`, compresses it and
plays it through `AVAudioEngine`.

- The compressor matches those settings, stereo-linked. Web Audio adds its own makeup
  (about +17 dB here) on top of the 2.2x, so the total is +24 dB, with a soft limit above
  0.8 for peaks the attack lets through. On a Kick stream, input between -25 and -21 dB RMS
  came out between -15 and -13.
- It picks Twitch's audio-only rendition, or the most the audio cap allows on Kick (480p),
  steps down a rendition after two segments that arrive slower than 0.8x their length, and
  back up after ten fast ones. Media sequence numbers line up across renditions.
- It starts about 6s back, or at the second-oldest segment with the mobile data buffer.
  Through lost signal it keeps retrying, and starts over from the playlist if it fell out
  of the window.
- A rebuilt audio route (CarPlay or Bluetooth connecting) drops what's queued, so it
  restarts the stream. The old route going away pauses, as AVPlayer does.
- Three segments in a row with no AAC sends that stream back to AVPlayer.
- Video and the TV still use AVPlayer, so they get no compression. Doing it there means
  replacing AVPlayer's video playback too.

Checked in the simulator on Kick only: audio played with 4 to 8s queued and no gaps, and
pause then play after 5s restarted at live. No Twitch stream was live to try.

## New emotes and flairs

Emotes are added on the site without an app update. The lists used to be fetched once at
launch, through the shared URL cache, so an app left open for days never saw new ones
(mrmaga and TDS, 2026-11-15). Now the emote list, its stylesheet and the flair list are
fetched past the cache, again every 10 minutes and whenever the app comes back to the
front. When the emote list changed, chat lines are rebuilt so new ones show.

## Following hosts

Same as dgg-tv (its NOTES.md has the details of the site's `dggApi:hosting` and
`dggApi:streamInfo` messages): with Follow hosts on, the app switches when the mods host
something new or one of Destiny's streams newly goes live, only while a stream is open and
only on the change, skipping YouTube. `EmbedFeed.swift` is copied from dgg-tv for this.

## Remembering buffers for a day

What `LiveEdge` learns per stream (the buffer it settled on and its patience) is saved in
UserDefaults (`liveEdgeLearned`) and kept for 24 hours, including after the stream ends
or the app closes. Reopening Destiny the same night starts at the 5.5s it had worked up
to instead of 3s, rather than stalling several times to get back there. After a day an
entry is dropped, since a streamer's connection may be different by then. It still tries
less buffer after a steady stretch, so a remembered buffer comes down by itself.

## Profile

Settings shows one Profile row when signed in, opening the destiny.gg Membership Card,
the account and signing out. The card comes from the public page destiny.gg/u/<name>
(`ProfileCard`, read by its `id-card__` classes), so the Login Key isn't sent for it. It
has the photo, tier, team, name, member-since date, nationality, gender, age, standing,
bio, the hand-drawn signature (SVG path data in a 5900 x 1000 box) and member number;
the card turns over to show the back. Editing stays on the site: `/profile/update` is a
form for the website session, and posting it from the app would mean imitating the site
as the user. `dggprobe profile <name>` prints what the parser reads.

## Emote tray

The smiley next to the message box opens every emote on the site in place of the
keyboard. A tap adds the emote and a space, so tapping again adds another. Holding one
pins it to the front of the tray with a small pin, or unpins it; the list is kept as one
comma-separated string (`pinnedEmotes`).

## Whispers

The site's inbox (`/api/messages/inbox`, `/api/messages/usr/{nick}/inbox`) only
accepts the website's own session cookies, not the Login Key. "Sign in on destiny.gg"
opens the real login page in a WKWebView with a throwaway data store; once the cookies
it ends with get a 200 from `/api/messages/unread`, they're kept in the Keychain
(`SiteSession`) and sent to chat too. With them, `WhisperBox` merges the site's
conversations and unread counts; chat adds new whispers live, and a copy is kept in
Application Support. With only a Login Key, it keeps what chat delivers. Google's
sign-in refuses embedded pages, so X, Kick, Twitch, Reddit or Discord.

## Glorp sync

`GlorpSync.swift` is the same as dgg-tv's, with StrawWaffle's permission. Signing in
opens his sign-in page in the in-app browser, and the app polls until it finishes.

## Landscape and iPad

The picture is as tall as the screen allows and chat takes the rest, down to 300
points (360 on an iPad). The safe area is kept only on the camera's side, which
comes from the scene's orientation since the insets are the same on both sides.
