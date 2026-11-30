# AGENTS.md

Notes for coding agents (and humans) working on LyricsBar.

## Layout

- `Sources/main.swift`: the app entry point.
  - **Touch Bar layer:** private DFR calls, `App` (the app delegate) and `BarView` (the whole Touch Bar UI).
  - **`StreamPlayer`:** the built-in Subsonic player, with two AVPlayers for crossfade, a uid-based queue and `queue.json` persistence.
  - **Helpers:** transport routing (`transport()` / `ownPlayerInCharge()`), `LikedCache`, `ScrubBar` and the picker (`TBPicker`).
- `Sources/TouchQueue.swift`: the layer-based Up Next strip (fling, hold-drag reorder, trash), plus `LyricTouchArea` and `SlideOverlay`.
  - Long queues: every song has a layer, but only those near the visible part have a picture (`QueueStrip.draw()`, called on every offset change). Drawing all of them at once froze the bar with ~900 songs.
- `Sources/Library.swift`: the main window, with SwiftUI `NavigationSplitView`.
  - The sidebar mixes library sections and Settings sections (`SidebarItem`).
  - `LibraryWindow.toggle(settings:)` backs the 📚 button and the hold on the album art.
  - List covers go through `CoverThumbs` (`TrackCover`): keyed by cover id, so one download per album; 96 px from the server; three at a time, after a 120 ms wait that drops rows scrolled past. One full-size request per row starved the music stream on a long queue. Queue rows are `QueueRow` (equatable, so a player change doesn't redraw every row).
- `Sources/Settings.swift`: the Settings panes (General, Appearance, Providers, Discord), plus `PlaylistEditor` (a sheet opened from Library → Playlists). `SettingsWindow` is now just a shim onto `LibraryWindow`.
- `Sources/Config.swift`: `Config` (Codable) is stored in `~/.touchbar-lyrics/config.json`. `lyricsd.py` reads it too.
  - New fields need a default value; `Config.load()` merges the file over the defaults.
- `Sources/Subsonic.swift`: the Subsonic API client.
  - Use `txt()` for every user-visible string; it decodes HTML entities that some servers leave in.
- `Sources/Keychain.swift`: `Creds`, one login-Keychain item (service `com.crispy.lyricsbar`, account `credentials`) holding JSON with the `subsonic`, `spotify`, `lastfm` and `listenbrainz` entries.
- `Sources/Scrobble.swift`: Last.fm and ListenBrainz clients, plus the `ScrobbleQueue` actor (persisted retry queue).
- `Sources/DiscordIPC.swift`: a standalone Discord RPC client. It speaks the Unix-socket protocol: handshake, `SET_ACTIVITY`, ping/pong. It works with Discord and with Vesktop's arRPC.
- `Sources/Discord.swift`: `DiscordPresence`.
  - It builds the activity from the same sources the bar uses (`state.json`, or `StreamPlayer` when that's in charge).
  - It's driven from `App.tick()`, evaluates once per second and sends at most once every 4 s (Discord's rate limit).
  - Never put Subsonic cover URLs in presence: they carry the token.
- `Sources/SpotifyQueue.swift`: Spotify's Up Next, editable in both UIs. The Web API can't remove or reorder, so after the first edit LyricsBar keeps the list itself (`managed`) and edits are purely local.
  - IDs stay stable across refreshes, keyed by uri plus occurrence. While managed, `refresh()` doesn't overwrite `items`; it only records Spotify's own next song (`realNext`).
  - A 0.25 s timer (`tick`) follows the song. With ≤ 10 s left it calls `library.py spotify-feed <uri>`: if Spotify's own next is already that song nothing is added, otherwise it's added to Spotify's queue; the helper returns what Spotify then lists first. If that's our song, `fed` is set and Spotify plays it by itself (gapless).
  - If it isn't (songs queued in the Spotify app are ahead), or the first song changes after it was added (`fedAdded`), `boundary` is set: nothing more is added (`spotify-feed --peek` only checks), and `switchAtEnd` starts the song itself with AppleScript `play track` about 0.35 s before the end. An added song can't be removed from Spotify's queue again.
  - `songChanged` (confirmed with the Spotify app via `appState`, since Now Playing has fired false alarms): the fed song or the list's first → pop it; a recently played song → keep the list; Spotify's own next (`realNext`) or a song that just ended → switch to the list's first (`play`, which retries via `confirmStarted`); anything else is other music → `release()`.
  - `handleNext()` (from `transport(.next)`) plays the list's first song directly unless Spotify already has it as its next. `clear` empties the list and pauses at the end of the song (`stopAfter`).
  - `release()` gives Up Next back to Spotify: list ran out, other music, another player for 5 s, a playlist picked or queued from the bar, Reset in the Library. The list is saved to `spotify-pending.json` and restored at launch if the same song is still playing (with `boundary` set). Decisions go to `~/.touchbar-lyrics/spotify-queue.log` (song names only, last 200 lines).
  - Before any edit, "Play Now" still uses `library.py spotify-jump` (skips inside Spotify's own queue, muted).
  - `library.py` uses AppleScript (volume, `next track`) only when the active device is this Mac's Spotify app (`_spotify_local`), never launching it; otherwise the Web API.
  - While the bar's Up Next shows Spotify, `followSpotifyQueue()` reloads it on song change and every 6 s.
  - `QueueStrip.onClear`: swiping right at the start of the list reveals a red Clear pill.
- `Sources/Offline.swift`: everything kept on disk, all under `~/.touchbar-lyrics`. Files are named by an MD5 of the item's id; URLs (which carry the login) are never stored.
  - `CoverDisk` (`covers/`): `data(url)` is the one way to load a Subsonic cover (the Library's `CoverCache` and `CoverThumbs`, `StreamPlayer.trackChanged`, `NowPlayingModel`). Pruned at launch above 400 MB.
  - `LibraryDisk` (`library/`): `Subsonic.call` writes the raw answer of the list endpoints (`LibraryDisk.endpoints`) and returns the kept one when the request fails with a `URLError`. After a failure the next such calls wait 4 s instead of 20.
  - `Offline` (`songs/`, `index.json`): song files. Songs of a downloaded group (playlist, album, `liked`) are pinned; any other file was fetched ahead of playback and is pruned least-recently-played first above `songCacheMB`. Two downloads at a time; none is started while a playing stream isn't keeping up. Groups are re-read from the server 60 s after launch and every 6 h (`sync`), and whenever the Library shows one (`DownloadButton`).
  - `StreamPlayer.source(_:)` picks the file over the stream. `ensurePreload()` asks for the next song's file (`want`) and, while more than 30 s plus the crossfade remain, waits for it instead of opening a stream; once the next song is on disk it asks for the one after. A file that fails to play is discarded.
  - **Never ask a player for something on the main thread that it answers on its own queue** (`currentTime()`, `loadedTimeRanges`, the private `outputContext`): that queue is busy for as long as the player waits for data from the server, and the whole bar freezes. `shareRoute` reads them on `routeQueue`. For the same reason only files get precise timing (`asset(_:)`): with it a FLAC stream is read to its end before the player answers. A streamed song is fetched as a file as well, and `seek` moves over to the file.
  - `Watchdog` (Offline.swift) notes every main-thread hang over 1.5 s in `playback.log` and samples the app into `~/.touchbar-lyrics/hang.txt`. Read that file first when the bar freezes.
  - Downloads give way to the player: `StreamPlayer.networkUse` (0 free, 1 only songs the player asked for, 2 nothing) goes to `Offline.yield`, which stops downloads with resume data and carries them on later.
  - `PlayLog` writes stalls, recoveries and failed items to `playback.log` (song names only).
- `Sources/SeekTest.swift`: the `seektest` debug hook (see below).
- `Sources/Visualizer.swift`: `AudioTap` (FFT into band levels) and `VisualizerView`. The audio source is:
  - LyricsBar's own player: the song's file on this Mac, read a second time at the player's position (`analyzeFile`, clock from `StreamPlayer.noteTime`). A song that is only a stream gets an `MTAudioProcessingTap`, but never on Bluetooth
  - **Don't put a tap on an item that plays to Bluetooth.** Measured on A2DP earbuds: with a tap, about one in six 2 s blocks came out mistimed and the sound stuttered, worse under load; a tap that did almost nothing was no better; without one, none. The measure is the `enqueueing #N ... actual host:` lines of the unified log (`/usr/bin/log`, since zsh has its own `log`): the host-time step between blocks should equal the media-time step
  - other apps: a Core Audio process tap on that app's processes
  - fallback: a whole-system tap
- `scripts/lyricsd.py`: the lyrics daemon.
  - It runs `media-control stream`, then writes `state.json`, `artwork.jpg` and `current.txt` (the current lyric line).
  - It runs `media-control stream --micros` for exact timestamps (the plain ones are whole seconds, so events had to be anchored at arrival, which runs late). It falls back to plain timestamps if that media-control produces nothing with `--micros`.
  - Captions: when LRCLIB has nothing for a browser item and `videoCaptions` is on, `captions_for` searches YouTube with yt-dlp (`ytsearch5:` title + channel, flat), takes the result with the same title (ignoring punctuation) and length (±2 s), reads that video's caption list (`-J`) and fetches one json3 track itself. Video results are cached under a separate key (`video2|…`). No length yet means "ask again later" (None), not "none".
  - Caption lines are `[seconds, text, words]`, `words = [[seconds, word], …]` when the captions time each word. For the line on screen lyricsd writes `words.json` (`{text, words}`); `BarView.lightWords()` dims the words not yet said (own 0.05 s timer while a timed line is up, `captionWords`).
  - Firefox-based browsers send updates with no position or length (pause, resume, metadata). `_keep_times` fills those in from the last known position of the same item; read as they stand they'd mean 0:00 and length 0.
  - Music before browsers (`musicOverBrowsers`). macOS gives Now Playing to whatever started last, so a browser video or silent preview would take the bar. For the own player the app does it: `NowPlayingFilter.overBrowser` ignores browser items while `StreamPlayer` plays (the bar runs in own-player fallback mode, nothing pauses), and `now_playing()` takes `clock.json` over a browser state so the lyrics stay with the music. For Spotify and Music lyricsd does it: `_stream`'s `hold()` keeps browser events back while the app shown is still playing (asked through AppleScript, `player()`), and `watch` re-asks every 4 s, follows song changes and seeks the feed no longer reports, and lets the last browser event through when the music stops. Artwork for a Spotify song that starts during a hold is missing (it only comes through the feed). During a hold `state.json` carries `"held": true`, and `transport()` then tells Spotify/Music directly through AppleScript: `media-control` would reach the browser. The hold ends after two failed `player()` answers in a row.
  - The Now Playing feed often doesn't announce seeks, so the app writes `seek.json` (`noteSeek`) on every seek and lyricsd resets its clock from it. For 1.5 s lyricsd ignores Now Playing updates that disagree with the hint by more than 2 s (they were sent before the seek).
  - While LyricsBar (this bundle id) is the Now Playing app, lyricsd takes the song and timing from `clock.json` (title, artist, album, duration, position, time, rate), which `StreamPlayer.updateInfo()` writes on every change, instead of the feed, which arrives late. A playing clock older than 20 s is ignored (the app quit or hung).
  - It caches LRC in `cache/<md5(artist|title)>.json` (written atomically; a damaged file is refetched; "no lyrics" expires after a week; a match made without knowing the song's length isn't cached).
  - Lookups run in a thread (`_lookup`) so a slow network doesn't freeze the line; a failed lookup is retried after 5 s, 30 s, then every 2 min.
  - The AppleScript fallback (`player()`) only runs while the `media-control` stream is down, every 5 s. Problems go to `error.log` once each (`note`).
- `Resources/`: `Info.plist` (bump `CFBundleShortVersionString` for releases; `install.sh` prints old → new) and `AppIcon.icns`.
  - The icon is drawn in code by `Resources/icon/make_icon.swift`. Regenerate the `.icns` with `Resources/icon/make_icns.sh`.
- `build.sh` builds into `<name>.building.app` and swaps it in only on success. `install.sh` is also the updater: it never touches `~/.touchbar-lyrics` data or the Keychain, and it remembers the signing identity in `~/.touchbar-lyrics/sign-id`.
- `scripts/library.py`: the Spotify and Apple Music helper the app calls (Subsonic is done in Swift, `Subsonic.swift`). It only gets the Spotify login.
  - It gets credentials as JSON on **stdin** and returns refreshed tokens as `{"__result": …, "__creds": …}`.
  - It must never write credentials to disk.

## Build and run

```sh
./build.sh "$HOME/Applications/LyricsBar Beta.app"   # build into the Beta slot
~/.touchbar-lyrics/switch.sh beta                     # run it (the LaunchAgent runs ~/.touchbar-lyrics/active.app, a link)
launchctl kickstart -k gui/$(id -u)/com.crispy.lyricsbar   # restart
```

- When calling `swiftc` by hand, list the files explicitly or use a glob. zsh does not word-split `$VARS`.
- Pass `LYRICSBAR_SIGN_ID` to sign with a stable identity. Every new build changes the code hash, so the Keychain asks once per build. **The app blocks at launch until that dialog is answered.** Check with `pgrep -l SecurityAgent`.
- Batch changes before rebuilding; every build means another Keychain prompt for the user.

## Testing without a finger

The app has debug hooks: write a command to `~/.touchbar-lyrics/debug.cmd`, then send `pkill -HUP -x LyricsBar`. Most commands write their output to `~/.touchbar-lyrics/debug.out`.

| Command | Effect |
| --- | --- |
| `menu`, `pick N` | Open the picker, choose item N |
| `media` | Show the media controls |
| `apps` | Press the 📚 button |
| `arthold` | Hold the album art |
| `library <Section>` | Open a Library section (`Up Next`, `Lyrics`, `Search`, `Liked Songs`, `Albums`, `Artists`, `Playlists`, `Spotify`) |
| `settings <Section>` | Open a Settings section (`General`, `Appearance`, `Providers`, `Discord`). Playlists, including pins and editing, live in `library Playlists` |
| `qstate` | Write the queue state |
| `offline`, `offline test` / `offline untest` | Write what's on disk and being fetched (files, downloads, whether the current and next song are local). `test` downloads two songs further down the queue as a group named Test; `untest` removes it |
| `offline stream` | Play everything from the server until the app restarts, as if no song were on disk (to test streaming) |
| `offline hold` / `offline go` | Stop all downloads, and let them run again |
| `viztap off` / `viztap on` | Songs loaded from now on get no visualizer tap, or get it again |
| `qedit N` | N edits of Up Next, 0.5 s apart (remove the next song, move the fourth up), with how long each took. **Changes the queue**: use the test playlist |
| `skiptime`, `skiptime cold` | Skip to the next song and write how long its audio took to start; `cold` drops the preloaded song first, for comparison. **Changes playback**, so mute first |
| `seektest` | Seek accuracy self-test for the current song (about a minute, muted, on a separate player): compares the audio after each seek with a straight decode of the same file and writes how far it is from the time the player reports. Runs once as LyricsBar plays it (`StreamPlayer.asset`) and once with a plain `AVURLAsset` |
| `ppos` | Write the built-in player's real position, wall time and `timeControlStatus` (to check lyric timing against `clock.json`) |
| `viz` | Write the visualizer frames and levels |
| `toast <text>`, `text <s>`, `qpreview` | UI checks |
| `discordtest <socket>` / `discordtest off` | Turn presence on against a fake Discord socket (test app ID), then back off. This changes the config, so always run `off` afterwards |
| `discordpreview` | Write the activity that would be sent, plus the status |
| `spq`, `spq state`, `spq next`, `spq skip N`, `spq remove N`, `spq move A B`, `spq clear` | Read or edit Spotify's Up Next through `SpotifyQueue` (`next` = Next as pressed in LyricsBar), then write its state and the queue to `debug.out`. **Edits change real playback.** Spotify must be playing, because its API returns an empty queue for an idle device |
| `cast`, `cast self`, `cast ax`, `cast cc` | `cast` presses the Cast button: with Spotify playing it opens the Cast list (Spotify Connect devices, `library.py spotify-devices`) and writes what it shows; with anything else it opens Control Center's sound list. `cast self` sends `spotify-transfer` for the device that's already active (a harmless check of the call). `cast ax` writes whether the Accessibility permission is there. `cast cc` presses Control Center's sound list open whatever is playing (a second time closes it). Tapping another device in either list moves real playback to a real speaker: don't test that unasked |
| `spqpl`, `spqpl N` | List Spotify playlists, or queue playlist N (the picker's hold action). **This changes the real queue**, so use a small playlist |
| `regular on` / `regular off` | Hand the Touch Bar to macOS (as the strip's "regular Touch Bar" button does) / take it back |
| `playingshows lyrics\|controls\|title`, `buttons on\|off`, `kbd`, `more` (toggle the ‹ extras), `outro` (show Up Next now with a sample next song), `swipe DX [back]` (simulated drag on the lyric; `back` returns to the middle), `lyricstate` (lyric label state to debug.out) | Set what the bar shows while playing; show/hide all optional strip buttons (keyboard light, Siri, Screenshot, regular bar); read the keyboard backlight. These change the config |
| `which`, `which seed`, `which press` | What ▶ would ask about (`Sources/Chooser.swift`); `seed` counts the Now Playing app as recently heard; `press` presses ▶ |
| `esc`, `esc on` / `esc off` | Press the Esc button (sends the Esc key to the frontmost app) / show or hide it (changes the config) |
| `mutedtest` | Muted playback self-test (play, next, seek, crossfade, previous, pause, restore). No sound, no scrobbles; the log goes to `debug.out` |

Other signals: `SIGUSR1` toggles the media controls and `SIGUSR2` opens the volume slider.

Screenshots:
- Touch Bar: `screencapture -b out.png`
- Windows: `screencapture -o -l <windowID>`

**Gotchas:**

- **Never loop `pkill -HUP`** while the app may be (re)starting. A SIGHUP that arrives before the handler is installed kills it (exit 129), and launchd crash-loops.
- **Don't drive playback through `transport()` in tests.** It controls whichever app is Now Playing, which could be the user's Spotify or Music. Call `StreamPlayer` directly with `testMuted = true` (as `mutedtest` does).
- **Don't start audible playback** or send real scrobbles without asking the user.
- **Don't test Spotify queue edits (`spotify-jump`, `spotify-feed`, the `spq` hooks) on the user's account.** They change real playback.
- **Apps can't keep the Touch Bar awake.** TouchBarServer (root) turns it off ~75 s after the last *hardware* input. Tried and failed: `IOPMAssertionDeclareUserActivity` (keeps the screen on only), `DFRSetStatus(1)` (ignored), synthetic `CGEvent`s (reset `HIDIdleTime` but not the bar's timer), and CoreBrightness `suspendIdleDimming` (keyboard backlight only). The old "Touch Bar sleep" setting was removed for this reason.
- **No top-level `let`/`var` after the run loop starts in `main.swift`.** Code below `app.run()` never runs, so such a global stays uninitialised and crashes when read. Put constants in a type's `static let`.

## Touch Bar quirks

- **The next song is preloaded.** `StreamPlayer.ensurePreload()` (from the 0.25 s monitor) keeps the idle `AVPlayer` holding the song after the current one, paused, with a 20 s buffer. `playCurrent()` and `startCrossfade()` switch to it via `adoptPreload(for:)` when its `uid` matches; otherwise they load a fresh item. During a crossfade the idle player is the outgoing song, so nothing is preloaded then.
- **Player items need precise timing.** `StreamPlayer.asset()` sets `AVURLAssetPreferPreciseDurationAndTimingKey`. Without it, AVPlayer seeks by estimate: on FLAC streams the audio landed up to 11 s away from the time the player reported, so lyrics and the scrubber were off after every seek. `seektest` measures it.

- `NSButton.contentTintColor` is ignored on the Touch Bar. Use `coloredSymbol(name, size, color)`, which bakes the colour in with `isTemplate = false`.
- Touches only carry horizontal movement. There's no vertical swipe information.
- The system-modal window is 1004pt wide but `BarView` is 1000pt. `BarView.layout()` compensates so centred lyrics stay centred.
- macOS only lists an app as Now Playing after it has produced sound. Until then, `App.useOwnPlayerFallback()` drives the bar from `StreamPlayer` directly. The Library footer does the same thing.
- `NowPlayingFilter`: a *paused* Now Playing item from another app that hasn't played since LyricsBar started (e.g. Music's leftover item after a restart) is ignored, unless that app is the default player (`defaultApp`). The bar and transport then behave as if nothing were loaded. `defaultApp` starts empty; the first service connected claims it (`ConfigStore.claimDefault`).
- An accessory app needs an Edit menu in `NSApp.mainMenu` for ⌘V to work in text fields (`installMainMenu()`).

## Security rules

- Credentials go **only** through `Creds` (Keychain). Never write them to files, logs, `NSLog`, process arguments or environment variables.
- Subsonic URLs contain the auth token (`t`/`s` query parameters).
  - Keep `URLCache` memory-only.
  - Don't log those URLs.
  - Don't persist them; `queue.json` stores cover IDs, not URLs.
- Files in `~/.touchbar-lyrics` must not contain secrets. The directory is mode 700.
- Build AppleScript and Spotify URIs only from sanitised IDs (`spotifySafe()`), never from raw names.
- Never commit anything from `~/.touchbar-lyrics`: config, queue, state, cache, logs, or signing keys.

## Playback speed (`Sources/Speed.swift`)

- The `speed` strip slot is hidden unless `BarView.speedButtonWanted` (something is playing, and it is a podcast or `speedPodcastsOnly` is off). `refreshSpeed()` runs on every tick; a change of visibility calls `applyConfig()`.
- Own player: `StreamPlayer.speed` sets `defaultRate` on both players, so every `play()` uses it, and `rate` on the ones already running. `clock.json` and Now Playing carry the real rate. `trackChanged()` applies `podcastSpeed` to podcasts (`StreamTrack.podcast`, from the Subsonic song's `type`/`genre`).
- Other apps: `media-control speed X`; the label shows the rate the app reports (`state.json` `rate`), so an app that ignores the command stays at 1× and gets a toast. Podcast detection: `PlaybackSpeed.detect` (Spotify item link `spotify:episode:`, Music genre/media kind, a list of podcast-only apps).
- Spotify ignores the rate command (and reports rate 1 at any speed), so `SpotifySpeed` presses the "Speed 1×" button in Spotify's window through Accessibility and then the menu item with the wanted number (matched by the number before `×`, so any language). `BarView.position` multiplies by the speed for Spotify.
- Debug hook: `speed` writes the state; `speed step` presses the button.

## Cast and audio output (`Sources/AirPlay.swift`)

- **Spotify**: `BarView.openCast` lists Spotify Connect devices in the picker (`spotify-devices`) and moves playback with `spotify-transfer`. Spotify's API only lists devices the account has used; speakers the Spotify app finds on the network don't appear.
- **Anything else**: `ControlCenterSound.open` presses Control Center's sound list open through Accessibility: `com.apple.menuextra.sound` if it's in the menu bar, otherwise `com.apple.menuextra.controlcenter` (owned by `com.apple.MenuBarAgent` on macOS 26+) and then `controlcenter-airplay`. From the sound list a second press closes it (the menu bar item steps back one page per press).
- **Without the Accessibility permission**, the own player falls back to `AirPlayMenu`: an invisible `AVRoutePickerView` that gets clicked, which routes only that player. `StreamPlayer.shareRoute` copies the private `outputContext` to the second (crossfade) player every 0.25 s.
- **A permission given through the system dialog was pinned to one build** (TCC stored a cdhash); removing the entry and adding the app with + stored the signing requirement instead and survives rebuilds.
- **`AudioOutput`** polls every 2 s whether the sound goes to an AirPlay device (the system output's transport type, or the own player's `isExternalPlaybackActive`) and writes `output.json`. lyricsd and the Library's lyrics view then subtract `airplayLyricDelay`: AirPlay devices report no latency to CoreAudio.
