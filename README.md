# Tuneglass

<img src="assets/Tuneglass.png" width="88" height="88" alt="Tuneglass icon">

A small native macOS overlay for Spotify and SoundCloud, with the same glass styling as Clipglass and Timeglass. See what is playing, skip, and switch playlists from the keyboard.

<img src="docs/tuneglass.png" width="578" alt="Tuneglass showing the current track, controls and recent playlists">

1. Press **Cmd+Shift+S** (S for Spotify; edit `Sources/App.swift` to change it, or click the Dock icon) to open the panel.
2. See what is playing, skip, pause, seek, shuffle or like the track.
3. Press **Down** to browse the full playlist library with **Up/Down**, or start typing to search. Six rows fit on screen; the list scrolls as you move. Press **Enter** to play.

Volume applies to whatever is playing: Spotify's device volume, Tuneglass's own SoundCloud player, or the volume slider of a SoundCloud tab in Chrome. The new level shows in the top right of the search row. Tuneglass's SoundCloud volume is remembered between launches. Spotify devices that cannot report or set their volume (some phones and speakers) show a short message instead.

**Esc** clears the search, then hides the panel. Clicking another app hides it too.

| Key | Action |
| --- | --- |
| Left / Right | Previous / next track |
| Space | Play / pause |
| . / , | Volume up / down by 5% (in the player; in the search box they type normally) |
| Down | Move into the playlist search (typing a letter or pasting also does) |
| Up / Down, Enter | Pick and play a playlist (returns to the player) |
| Esc | Clear search, then back to the player, then hide |

## SoundCloud

Tuneglass plays your SoundCloud playlists, albums and Likes in its own player, so no browser tab is involved. They appear in the same scrollable list as your Spotify playlists, each row marked with a small Spotify or SoundCloud logo. The list alternates services, starting with the highest-ranked playlist and keeping recent/frequent order within each service. Search covers the full library without alternating services. Picking one pauses Spotify; picking a Spotify playlist stops SoundCloud. Space, the arrow keys, seek and shuffle work the same, and the Mac's media keys control SoundCloud while it plays.

To connect, keep a signed-in soundcloud.com tab open in Chrome and open Tuneglass. macOS asks once whether Tuneglass may control Chrome. Tuneglass reads your session from that tab, keeps it in the Keychain and renews it the same way (SoundCloud sessions last 24 hours; without a fresh one, public playlists and Likes still play). Connect or disconnect from the Tuneglass menu. Chrome needs View > Developer > Allow JavaScript from Apple Events turned on.

Ordinary MP3/AAC streams use AVPlayer. Encrypted-only tracks use SoundCloud's official widget in a private in-app WebKit player, without opening Chrome or importing your browser cookies. SoundCloud and macOS handle the licenses and decryption. The wrapper is served only on a temporary loopback port and closes with the player. Blocked tracks and previews remain excluded.

Library metadata uses SoundCloud's web API, which can change without notice; encrypted playback uses its official Widget API. There is no like button for SoundCloud tracks yet.

The panel follows whatever is playing. If SoundCloud plays in a Chrome tab (not in Tuneglass), it shows that track and Space, ←/→ press the page's play, previous and next buttons, and clicking or dragging the progress bar seeks the page's timeline; shuffle is not available there.

## How it works

- Playback and playlists use the Spotify Web API. It controls whichever Spotify device is active; if none is, Tuneglass launches the Spotify app and starts there.
- Sign in once with Spotify (OAuth with PKCE, no client secret). Tokens are stored in the macOS Keychain.
- Spotify requires Premium for playback control, and for the app owner's developer account.
- "Recent" playlists are the ones you last played from Tuneglass or any other Spotify app, then your recently played history, then the rest of your library. Liked Songs is included.
- Album and playlist covers come from Spotify and are cached in `~/Library/Caches/com.moritz.tuneglass`.
- Playback state is polled every 3 seconds while the panel is open, and not at all while it is hidden.

The Spotify code sits behind the `MusicService` protocol in `Sources/Service.swift`, so a second source such as SoundCloud can be added later.

## Build

```sh
sh scripts/test.sh            # model tests
sh scripts/test-player.sh     # offline widget/native queue and source-switching tests
sh scripts/test-navigation.sh # full-library keyboard navigation tests
sh scripts/build.sh --release # build/tuneglass
sh scripts/install.sh         # package, sign and install /Applications/Tuneglass.app
```

Needs macOS 26 (Liquid Glass) and the Xcode command line tools. `TUNEGLASS_FIXTURE=1` launches with fake data and no Spotify, for layout checks.

The opt-in `scripts/test-widget-live.py --allow-host-test TRACK_ID DURATION_MS` tests an authorized library track through the real official widget. It creates a temporary test app, mutes output for the test, restores the original mute state, and never replaces installed Tuneglass. DRM playback needs physical-Mac validation: the test VM's WebKit player failed where the physical Mac succeeded.

`mockup/index.html` is the original clickable HTML design.

## Spotify app

The developer app "Tuneglass" lives in the owner's Spotify developer dashboard. Client ID `8028a16d61874a97ad198b8a9ea4bf00`, redirect URI `tuneglass://callback`, Personal tier (the owner plus up to five users added under User Management).
