# Allspeak

Single-user iOS app for cinema-goers who watch films in languages they
don't fully understand. Prepare a "session" by attaching a pre-extracted
original-language audio file (`.m4a`) and a subtitle file (`.srt`). In the
cinema, listen to the original audio through one AirPod while the on-screen
scrolling subtitle window acts as a visual sync anchor. Tapping any subtitle
line seeks the audio to that line's timestamp.

The in-cinema experience is fully offline; sessions come only from the Catalog,
which the phone and the watch download from before the screening (see below).
No manual offset entry, no calibration, no accounts, no onboarding, no settings.

<p align="center">
  <img src="docs/screenshots/phones.png" width="100%" alt="Catalog, player, and session detail" />
</p>
<p align="center">
  <em>Browse the catalog&nbsp;&nbsp;·&nbsp;&nbsp;Watch with the subtitle river&nbsp;&nbsp;·&nbsp;&nbsp;See what's inside</em>
</p>

## Try it

Allspeak is in private TestFlight beta. Want a build? Reach out and I'll add you
as a tester - direct invite, no App Store review.

- **Ping me:** [Telegram @pkarpovich](https://t.me/pkarpovich) or [pavel.karpovich@outlook.com](mailto:pavel.karpovich@outlook.com)
- I'll need the **Apple ID email** for your TestFlight invite - send it privately,
  not in a public issue.

Requires an iPhone on iOS 26+ (Apple Watch on watchOS 26+ optional, for the
remote). Everything below is for building from source.

## Requirements

- macOS with Xcode 26+
- iOS 26+ target (device or simulator)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) — `brew install xcodegen`

## Build

```fish
xcodegen generate
open Allspeak.xcodeproj
```

Then in Xcode: pick the `Allspeak` scheme, choose a destination, and build /
run. There are no third-party Swift packages; all dependencies are system
frameworks (SwiftUI, AVFoundation, CoreData, WatchConnectivity, ShazamKit).

## Preparing files

Sessions are prepared on the Mac (audio extraction, subtitles, fingerprint) and
published to the catalog backend; the app has no way to create or edit a
session by hand. Each imported session lives in
`Documents/sessions/<uuid>/` with its tracks
(`track-<trackID>-<filename>`), one subtitles file, an optional opening clip and
fingerprint, and the `server.json` sidecar that ties it to its catalog entry. On
launch the app deletes any session without that sidecar (sessions created by
hand before the catalog existed, or an import that never finished).

### Audio prep pipeline

The voice track, subtitles, opening clip and fingerprint are produced by the `cinema-prep` skill in `plugins/cinema-prep` (see "Claude plugins" below): DINOv3 + DTW alignment against an English reference for ad detection and drift, Bandit v2 separation with a shout patch, MossFormer2 restoration, static-gain normalization, GigaAM subtitles and a two-layer ShazamKit catalog. `scripts/bifrost.fish` is the legacy demucs + Sidon chain, kept for comparisons only.

### Switching tracks at runtime

In `PlayerView`, a toolbar `Menu` appears when a session has more than one
track. Tapping it lists every track with a checkmark on the active one;
selecting another switches the playing audio while preserving the current
position (~100-300ms gap during reload, no crossfade). The same list lives
on the Apple Watch as its own TabView page - see below.

### Resyncing in the cinema

When the dub drifts from the screen, tap the subtitle line currently showing -
on the phone's scrolling subtitle window or in the watch's cue list - and the
audio seeks to that line's timestamp. The skip controls cover the fine
adjustment from there - ±0.5s on the phone's player, ±3s / ±1s on the watch
transport. Sessions that carry a fingerprint can also resync from the hall's
sound, see below.

### Cinema listen

A catalog session can carry an optional ShazamKit fingerprint (a
`.shazamcatalog` built on the Mac from the music and effects of the same RU
track, in 600 s chunks with 30 s overlap; each chunk's media item has
`subtitle = "abs_start=<seconds>"`). When it does, the watch shows an `Auto-sync`
page right after the transport page (see "Auto-sync" below). There is no listening UI on the phone.

The one-tap listen described in this list has had no entry point on the watch since auto-sync: the page and the Action button start auto-sync. Its code is still in place.

- The Listen page shows the film position and the time left, like the
  transport page.
- One tap on `Listen` starts two independent listeners at once: the phone's
  built-in mic and the watch mic. The page shows a status line per source
  (`Phone: listening 0:23`, `Watch: no match`, `interrupted`, `error: ...`)
  and a `Stop` button.
- The watch keeps listening after the screen drops to Always On or the wrist
  goes down: the watch app declares the `audio` background mode
  (`UIBackgroundModes`), and a recording started by the tap in the foreground
  may continue in the background. Only the 120 s timeout, a match, `Stop` or a
  ShazamKit error end it.
- The first match from either source shows a card with the offset
  (`+2.4 s`), the source, and `Apply` / `Cancel`, with the success haptic on
  any watch page. When every source ends without a match (and none was stopped
  by the user) the watch plays the failure haptic. watchOS ties a sound to every
  haptic and only the watch's silent mode mutes it (a Shortcuts automation on
  the cinema Focus can turn it on); no haptic plays while the app is in the
  background. The
  watch computes the offset as `(trackTime + (now - matchDate)) - position`,
  where `trackTime = abs_start + predictedCurrentMatchOffset`.
- `Apply` stops both listeners and sends
  `applySync(sessionID:trackTime:matchDate:source:sha256:)`. The phone seeks to
  `trackTime + (now - matchDate) + outputLatency` with the `sync` source only
  while `sessionID` is still the active session and `sha256` its fingerprint,
  starting a paused player since the film kept running; otherwise it replies
  with an empty snapshot. The watch shows `Done` only
  when the reply snapshot belongs to the same session.
- Each listener stops on its first match, after 120 s, or on `Stop`. A
  ShazamKit `matchAttemptFailed` (code 202) is treated as "no match yet" and
  listening goes on. Both listeners record with their own `AVAudioEngine` input
  tap and hand the buffers to `ShazamWindowMatcher`: every 3 s of audio it
  builds a signature of the newest 12 s (less at the start, so the first
  attempt comes after 3 s) and matches it with `SHSession.match`, one attempt
  at a time, so a slow attempt makes the next ones skip instead of queue.
  `SHSession.matchStreamingBuffer` is not used: with a custom catalog it dies
  with SIGBUS on the 16th consecutive window without a match (192 s) when the
  buffers are 8192 frames at 48 kHz, which is what the watch tap delivers
  (three watch crashes at Godzilla, 2026-11-10), whatever the stack size.
  The watch's audio session is `.record`. A recording on watchOS
  can only start while the app is active, so a watch listen started right
  after the first microphone prompt waits for the app to become active, and any
  other start in Always On ends as `interrupted`. Both listeners stop as
  `interrupted` when an audio interruption (a call, Siri) begins.
- A phone result that arrives while the watch is unreachable (wrist down) is
  held on the phone and re-sent when the watch becomes reachable again. If the
  phone never answers, the watch marks it `no match` 15 s after the
  phone's own timeout. If `Apply` cannot reach the phone, the card returns
  so it can be retried.
- Both apps ask for microphone access the first time `Listen` is tapped. The
  phone is usually locked in a pocket at that point, so do the first tap at
  home with Allspeak open on the phone and grant both prompts. A refused
  permission shows as `error: mic permission` for that source.
- iOS does not let an app start recording in the background, so while the
  phone app is in the background (locked phone in a pocket) the phone source
  fails at once with `in background` and never touches the audio session;
  switching the category made the dub drop out for a moment.
- The phone listener uses `SHSession` with its own `AVAudioEngine` input tap.
  While listening the audio session is `.playAndRecord` / `.default` with
  options exactly `[.allowBluetoothA2DP]` and the built-in mic as preferred
  input, so AirPods keep playing over A2DP instead of switching to the HFP mic.
  The player keeps playing, and `.playback` / `.spokenAudio` is restored
  afterwards.
- The watch gets the fingerprint together with the subtitle (see "Watch files").
- Both sources write `listen` events to the phone's diagnostics log (the watch
  reports its phases to the phone), so the logs show which mic matches better.
  The watch queues its reports with `transferUserInfo`, so they survive a
  stretch where the phone is unreachable (Always On, phone in pocket) and
  arrive later in order.

#### Listen all film

The waveform circle between the ±3 s buttons on the watch transport screen
(gold while on, tap again to stop) keeps the watch listener recording until
`Stop`, a ShazamKit error, an audio interruption or the session ending, without
the 120 s timeout and without the phone. While it runs the watch sends `requestSession` every 5 minutes, so a listen left on after the phone app died stops within 5 minutes: `sendMessage` starts the phone app, and it answers that it has no session. A paused session does not stop the listen. A listen that ended on its own
(interruption, error) starts again the next time the app becomes active; only
`Stop` and a session change end it for good. Every match is reported as a watch `listen` event of one
`listenID`, and every attempt without a match (one per 3 s of audio) as a `nomatch` event, so the
log shows whether the matcher kept running with the wrist down. A match whose offset is over 1 s is a shift; what happens to it is in "Auto-sync" below. After `Apply` or a correction, matches are ignored until the phone answers: until then the watch still has the old position and would ask for the same shift again.
When one match names several places of the film (overlapping chunks, or
repeated music inside a scene), the watch takes the one nearest to the playing
position and the `listen` line logs the `spread` between them.
An offset over 3 s waits for a second match within 30 s whose track time
advanced with the clock (within 2 s) before it is shown: repeated music inside
a scene matches the wrong place of the film with a track time that stays put,
and a match that disagrees drops the waiting one. Telemetry
samples go to the phone in batches of 12 (one minute) instead of once at the
end.

#### Auto-sync

Listen all film corrects the dub on its own. A shift from 1 to 10 s goes to the phone as `autoSync(sessionID:trackTime:matchDate:sha256:listenID:)`, with no prompt and no haptic. The phone does not jump: it plays the dub at 1.2x (dub behind the film) or 0.8x (dub ahead) until the shift is made up, 1 s of shift per 5 s, then goes back to 1x. So no speech is skipped or repeated. Pavel heard no difference at 0.8x-1.2x on a dialogue stretch, through `AVAudioPlayer`, which plays the dub. A new correction replaces the rest of a running one. A pause, seek, skip, apply or track switch stops it. The snapshot carries the running correction (`shift`, `rate`, `endsAt`), so the watch counts the faster or slower playback into its position, and compares a new match with the position where the running correction will end.

A shift over 10 s stays a prompt: `Apply` / `Dismiss` with the success haptic, and `Apply` and the Action button send the usual `applySync`. Such a shift is almost always repeated audio in the film (+42 s on Wild Horse Nine) or the first sync after the ads.

`Undo` sends `undoSync(sessionID:)`: the phone jumps to where the dub would be without the last correction (the part applied so far if it still runs). For 2 minutes after an undo every shift is a prompt, because false matches come in series (82 s on Wild Horse Nine).

The page shows the film position, `In sync` with the last match and the last fix, or the running correction with its rate, the seconds left and a progress bar, with `Undo` and `Stop`. In Always On, which redraws an app at most once a minute, it shows the time left in large type and the sync state below it. With auto-sync off the page has one `Start` button.

The watch records the hall itself instead of using `SHManagedSession`, which records in `shazamd`. With the daemon recording, the `audio` background mode did not keep the app running: in Always On the process froze for up to 44 s while the daemon kept recording, and the first 12 s block recorded after a freeze began was matched only at wake-up, so every match after a freeze was stale by the freeze minus 12 s (Runner, Clayface first run). With the app recording, the background mode keeps the process on its own capture, and a frozen process records nothing, so there is nothing stale to match. While the mode is on the watch also runs a `WKExtendedRuntimeSession` of the `physical-therapy` type (`WKBackgroundModes`), started on the tap and re-armed whenever the app becomes active; it lasts up to an hour and raising the wrist after it expires starts a new one.

#### Action button

The watch app exposes a `Listen` App Intent and an App Shortcut ("Listen with
Allspeak") for the Action button on Apple Watch Ultra, usually through a
shortcut that checks the current Focus. It runs with `supportedModes =
.foreground(.immediate)` because the mic needs the app in front: a press starts
listening when idle, applies a shown match, and is ignored while listening. The
watch switches to the Listen page whenever a listen starts. App Shortcuts of the
watch app run on the watch itself. The same intent is compiled into the iPhone
app only so the iPhone Shortcuts editor offers it for an Action button shortcut
(for example, one that branches on the current Focus); on the iPhone it does
nothing, since iOS does not let an app start recording from the background.

### Session diagnostics

Playing any session writes a per-screening JSONL log to
`Documents/diagnostics/` (pulled via the Files app) for after-the-fact analysis
on the Mac. It is always on and has no setting. Every line carries `ts` and
`event`. Every event except `session` records the track position in track
seconds: `pos`, or `from` / `to` for skips and `from` for seeks. Booleans are
written as `1` / `0`. A line reported by the watch adds `rxDelay`, the seconds
between the event on the watch and its logging on the phone: the event happened
at `ts - rxDelay`, while `pos` is the position when the phone logged it.
Event types:

- `session` - first line: session, title, track (id, label, file, SHA), catalog
  id and revision, the session's saved hall (`hall`, `hallName`), app version,
  build, device and OS.
- `play` / `pause` - user transport.
- `skip` - `seconds` and `source` (phone or watch), position before and after.
- `seek` - target `time`, `source` (phone, watch, or `sync` for an applied
  cinema-listen match), position before, and the subtitle `cue` index when the
  seek came from tapping a line.
- `track` - track switch.
- `tick` - every 30 s while a session is open: position, `playing`, audio
  route and output latency.
- `route` - audio route change with its reason.
- `interruption` - audio interruption began / ended.
- `app` - app moved to background / back to foreground (only while a session
  is open).
- `watch` - watch reachability change, `reachable` (only while a session is
  open).
- `hall` - cinema hall picked in the player.
- `listen` - a cinema-listen phase: `listenID` (shared by the phone and the
  watch listen of one attempt and by its `apply`; the watch sends it with `applySync`, so an apply from listen all film carries that run's id), `source` (phone or watch),
  `phase` (`start`, `match`, `nomatch`, `timeout`, `cancel`, `interrupted`,
  `failed`, `apply`, `prompt`, `dismiss`, `correct`, `undo`), `listenSec`, and `error` on failure. In auto-sync `correct` marks a shift the watch sent to the phone as a correction, with its `trackTime`, `chunk` and `watchDelta`, and `undo` the user's Undo. A watch `match` or `nomatch` carries `compute`, the seconds that attempt took (signature and catalog search). A watch `match` also carries `watchDelta`, the shift the watch computed when the match arrived (the phone's `delta` is computed when the line is delivered, which can be minutes later), and `alts`, the other candidates of that match as `[trackTime, chunk]` pairs. In listen all film `prompt` marks the moment a sync suggestion appears on the watch and `dismiss` the user rejecting it, both with the suggestion's `trackTime`, `chunk` and `watchDelta`. A match adds
  `trackTime`, the matched `chunk` start, ShazamKit's `skew` (frequency skew of
  the hall audio against the reference), `delta` against the current position
  and the output `latency`; `apply` adds `elapsed` since the match and the seek
  `target`.
- `correction` - an auto-sync correction on the phone: `phase` (`start`, `replace` for a new one over a running one, `done`, `cancel` by a pause or a jump, `undo`), `shift` (for `undo` the part taken back, with the sign of the jump), `rate`, `pos` and the `listenID` of the run.
- `watchSample` - the watch process every 5 s during a watch listen, sent in one
  batch when the listen ends: `listenID`, `listenSec`, address space in use
  `vmMB`, `footprintMB`, `availMB` left before the memory limit, watch app state
  `app` (active / inactive / background), `thermal`, `lowPower`, `battery`, and in listen all film the live state of the extended runtime session `runtime` (`none`, `notStarted`, `scheduled`, `running`, `invalid`) with `runtimeLeft`, the seconds until it expires. `uptime` is the watch's `systemUptime`: across a gap between samples it advances less than `ts` when the whole watch slept, and as much when only the app was suspended.
- `watchState` - during listen all film, a watch app phase change (`kind` app, `state` active / inactive / background) or an extended runtime session step (`kind` runtime, `state` start, didStart, willExpire, `didInvalidate:<reason>[:<error code>]`, stop), timestamped on the watch.
- `watchAborted` - a watch listen whose process died before it finished
  (crash, jetsam, force quit), reported on the next launch with `listenSec` of
  its last sample, followed by its `watchSample` lines.
- `mark` - the user marked the dub out of sync: `source`, and on the watch also
  the watch's own `watchPos`. On the watch it is the flag circle between the
  ±1 s buttons; on the phone it is the last item of the title menu.
- `download` - a step of getting a file on the watch: `kind` (subtitle or fingerprint), `phase` (`start`, `done`, `failed`, `cached`), `source` (`catalog` or `phone`, absent for `cached`), `sha`, `attempt`, and `bytes` / `seconds` on success or `error` on failure. For a file from the phone `seconds` counts from the moment the phone queued it. `cached` means the file was already on the watch when the session opened.
- `transfer` - a step of the phone sending a file to the watch: `kind`, `phase`, `sha`. `queued` carries `bytes`. `pending` is a repeated request for a file still in the queue and carries `progress` (0-1), so a transfer that does not move shows as the same `progress` in successive lines. `missing` means no session on the phone has that sha. `cancel` means the watch got the file another way. `sent` and `failed` carry `seconds` since `queued`, `failed` also `error`.
- `sessionRequest` - the watch asked the phone for the live session: on a watch launch and every 5 minutes of listen all film. A run of these lines with the wrist down shows that the watch still reaches the phone.

A watch report or a `transfer` step that happens with no session open is not dropped. The phone holds it and writes it into the next session's log right after the `session` line, with the time it happened and without `pos`. Such lines are older than the `session` line of that log and can belong to another film.

The player's title capsule is a menu with the Cinema City Łódź Manufaktura hall
list (IMAX, Sala 1-14). The hall is saved on the session, so it can be picked
at home before going to the cinema: every later log of that session carries it
in the `session` header, and the hall name shows under the title. Changing it
logs a `hall` event. While a session has no hall, the player opens with a "Which hall are you in?" sheet every time. Halls are stored by number, since the sponsor part of a name changes.

Logs older than 365 days are deleted when the next session starts.

### Log upload

Every log goes to the catalog backend on its own: when a session ends and whenever the app becomes active, the phone posts each log whose size differs from the copy it sent to `POST /api/v1/sessions/{catalogID}/diagnostics?name=<file>` with the read token, and remembers its size and time in `Documents/diagnostics/uploaded.json`. The server replaces its copy, so the log of a session that is still open goes up as it grows and is not tied to the session ending, which may not happen for days. A log that grew waits 10 minutes since its last upload, so a screening sends a few snapshots rather than one per wake. A log whose session header has no catalog id, or whose session the server does not know, is skipped; a network failure leaves the log for the next run. Settings shows how many logs wait and the last result. Its `Send logs now` button sends every log the server lacks at once, ignoring the 10 minutes and retrying skipped logs. The phone also keeps every MetricKit diagnostic payload (a crash on the next launch, a hang or an exception at once) as `Documents/diagnostics/reports/<kind>-<time>.json` and posts it to `POST /api/v1/diagnostics/crashes?name=<file>`. watchOS has no MetricKit, so watch crashes still only reach Xcode Organizer through TestFlight.

## Catalog (online session distribution)

Sessions prepared on the Mac no longer have to reach the phone over AirDrop.
The Mac uploads a session once to the personal catalog backend
(`https://allspeak.pkarpovich.dev`), and the phone imports it from anywhere -
LTE on the way to the cinema included.

The Sessions screen carries a `Mine` / `Catalog` segmented control below the
large title. `Mine` (the default) is the usual list of local sessions; `Catalog`
lists the sessions published to the backend, newest first, each row showing the
title, total download size, and track labels.

### Importing from the catalog

1. Switch to the `Catalog` segment. Rows fetch on appear; a fetch failure shows
   a plain inline error with a `Retry` button.
2. Tap a row for the detail screen (title, size, a `What's inside` list of every
   audio track with its size, plus the subtitle row) or tap `Import` directly on
   the row.
3. Import downloads all files (audio tracks + `.srt`) from Cloudflare R2 via
   short-lived presigned URLs, then creates a local session through
   `importMultiTrackSession`; it appears under `Mine` with its tracks (the
   server's default track pre-selected) and subtitles.
   When the server lists an optional `fingerprint` (the ShazamKit catalog used
   by cinema listen), it is downloaded too and stored in the session directory
   as `fingerprint-<sha>-<name>`; sessions without one import as before.
4. Downloads run inside a `BGContinuedProcessingTask`: locking the phone
   mid-download does not stop it, and the system shows a progress card. Files are
   staged and sha256-verified one at a time under `Application Support`, so a
   download interrupted by lock, expiry, or a killed app resumes by skipping the
   files already verified on the next `Import` tap.

### Staying in sync

Each imported session records the server `id`, `revision`, and per-file sha256
hashes in a sidecar `server.json` inside the session directory (invisible to the
rest of the app, deleted with the session folder - no Core Data schema change).

`Mine` rows for catalog-linked sessions show a `Catalog · v<revision>` badge.
When the last catalog fetch reports a higher revision, that row gains an `Update`
button and an `N updates available` banner appears above the list (no background
polling - the state derives from the store's last fetch). Tapping `Update` opens
a sync sheet that shows, per file, whether it `changed` or is the `same`, plus
the total download size. Applying the sync downloads **only** the changed files
and reconciles the local session with existing repository mutations (add / remove
track, replace subtitle, rename), preserving the current playback position.
The fingerprint is diffed like any other file, so a revision that only adds or
changes it downloads just the fingerprint.

### Build-time config (the iOS ".env")

The backend URL and read token are baked in at build time via an xcconfig, the
same pattern used for signing. For a fresh checkout:

```fish
cp Allspeak/CatalogConfig.xcconfig.example Allspeak/CatalogConfig.xcconfig
# then edit Allspeak/CatalogConfig.xcconfig:
#   ALLSPEAK_CATALOG_URL       = https://allspeak.pkarpovich.dev
#   ALLSPEAK_CATALOG_READ_TOKEN = <your read token>
```

`Allspeak/CatalogConfig.xcconfig` is git-ignored; `Signing.xcconfig` pulls it in
with `#include? "CatalogConfig.xcconfig"` (optional - an absent file does not
break the build, and undefined settings substitute as empty strings, so CI and
first-run builds still compile). The two values flow into `Info.plist`
(`AllspeakCatalogURL` / `AllspeakCatalogReadToken`) and are read by
`CatalogConfig`. On push to `main`,
`.github/workflows/deploy-testflight.yml` writes the real `CatalogConfig.xcconfig`
from the `ALLSPEAK_CATALOG_URL` / `ALLSPEAK_CATALOG_READ_TOKEN` GitHub secrets.
That workflow uploads a TestFlight build only when the push changes the app (`Allspeak/`, `AllspeakWatch/`, `AllspeakWatchWidget/`, `project.yml` or the workflow itself), a newer run cancels one still in progress, and it also runs monthly and by hand (`gh workflow run deploy-testflight.yml`).

## Apple Watch remote

Allspeak ships with a companion watchOS app (`AllspeakWatch`) that lets you
resync subtitles in a cinema without taking the iPhone out of your pocket.
The watch is a thin remote: it sends commands (play/pause, skip ±1s / ±3s,
seek-to-cue, set volume, start / stop cinema listen) to the iPhone, which
remains the audio host. During cinema listen the watch also runs its own mic
listener as a second source.

<p align="center">
  <img src="docs/screenshots/watch.png" width="100%" alt="Apple Watch remote and subtitle river" />
</p>
<p align="center">
  <em>Transport controls&nbsp;&nbsp;·&nbsp;&nbsp;Tap a line to seek</em>
</p>

### Pairing

1. Pair the Apple Watch with the test iPhone via the iOS `Watch` app
   (Settings → Watch).
2. Install both builds — the watch app installs automatically alongside the
   iPhone app once the bundle reaches the device (TestFlight, Xcode, or
   ad-hoc).
3. Foreground both apps at least once after install. WatchConnectivity
   requires both peers to have been launched by the user before delivery
   starts working.
4. Open a session on the iPhone. The watch receives the session metadata via
   `updateApplicationContext`, including the catalog session id and the sha256
   of the subtitle and the fingerprint, and gets both files by them (see
   "Watch files" below).

### Watch files

The watch needs the subtitle and the fingerprint of the session. Both are kept in Application Support under their sha256 (`subtitles/<sha>.srt`, `fingerprint/<sha>.shazamcatalog`), the four most recently used of each kind, so a cached file is used at once. A file reaches the cache in one of three ways, and the first copy with the right sha256 wins:

1. The phone sends both files with `WCSession.transferFile` when it imports a session from the catalog, and the changed ones when it updates a session. The system picks the delivery moment, which can be minutes or hours later, so this is done ahead of the screening and not in the hall.
2. When a session opens and a file is not cached, the watch downloads it from the catalog with `URLSession`, which watchOS routes through the paired iPhone, Wi-Fi or LTE. `WatchCatalogDownloader` calls `GET /api/v1/sessions/{catalogID}` with the read token for fresh presigned URLs and downloads the files whose sha256 match the metadata.
3. At the same moment the watch asks the phone for the file with `requestFile`, and the phone queues a `transferFile` unless that file is already in its queue. This is the path that works in a hall without internet.

Subtitles are parsed on the watch with `SRTParser`. `transferFile` does not work between simulators, so this path is only checked on devices: open a session that the watch has not cached with internet off on both devices and read the `transfer` and `download` lines of the log.

A failed catalog attempt is retried after 5, 15 and 45 s, and again whenever the watch app becomes active or the phone becomes reachable. The request to the phone is repeated at the same moments. Every step is reported to the phone as a `download` diagnostics line. The watch reads the catalog URL and read token from its own Info.plist (`AllspeakCatalogURL` / `AllspeakCatalogReadToken`), filled from `Allspeak/CatalogConfig.xcconfig` through `AllspeakWatch/Signing.xcconfig`.

### Usage

- **Page 1** (default, transport): a stacked transport layout — a centered
  pair of ±3s coarse skips on top, a full-width Play/Pause, a non-interactive
  film progress bar (gold fill with the elapsed time on the left and a remaining
  countdown on the right, self-advancing while playing - 1 Hz with the wrist
  raised, stepping once per minute in the Always-On Display so it never freezes
  mid-film with the wrist down), and a centered pair of ±1s fine skips
  beneath. Both skip rows are bare two-button pairs — no center element. The
  skip controls are circular glass buttons whose icon is a
  curved arrow with the interval inside it (`3`, `1`); every skip tap plays a
  click haptic. Play/Pause is a warm-tinted glowing pill. The Digital Crown
  drives the phone's real system output volume (re-synced from the phone's
  reported `outputVolume` while the Crown is idle) with haptic ticks at each
  detent; the native Crown indicator fills with loudness so a full bar = max
  volume. As a consequence of the system locking fill direction to rotation
  direction, turning the Crown **down** raises the volume. Rapid rotation
  coalesces into a single trailing-edge command.
- **Listen page** (swipe up, only when the session has a fingerprint):
  `Listen` resyncs from the hall's sound, see
  [Cinema listen](#cinema-listen).
- **Cue list** (swipe up): scrollable list of all cues with the current line
  highlighted; tap any line to seek the iPhone audio to that timestamp.
- **Track list** (swipe up again): list of audio tracks on the current
  session, with a checkmark on the active one. Tap any track to switch
  the iPhone-side audio. Shows a `Single track` placeholder when the
  session has only one track.
- Rapid skip taps (fine or coarse) coalesce inside a 250ms window so five
  quick ±1s taps send a single `skip(+5)` command rather than five
  round-trips; mixed fine + coarse taps sum in the same window.
- Between authoritative snapshots from the iPhone, the watch interpolates
  the displayed position locally (`currentTime + (now - serverDate)` while
  playing) so the UI never feels frozen. The progress readout re-anchors from
  whichever source has the newer `serverDate` - the live `sendMessage` snapshot
  or the latest-wins `SessionMetadata` application context (which now carries
  its own `serverDate` anchor, refreshed on every playback state change). That
  context is delivered in the background, so even after the watch has been
  unreachable for a stretch (phone in pocket, screen off), the next wrist-down
  Always-On redraw re-anchors to the freshest position rather than freezing.

The commands round-tripped over WatchConnectivity are: `play`, `pause`,
`togglePlayPause`, `skip(seconds:)`, `seek(time:)`, `switchTrack(id:)`,
`setVolume(_:)`, for cinema listen `startListening(listenID:)`,
`cancelListening(listenID:)`, `listenEvent(_:)` and
`applySync(sessionID:trackTime:matchDate:source:sha256:)`, for session files
`requestFile(kind:sha256:)`, and for diagnostics
`watchDownload(_:)`, `watchSamples(_:)`, `watchAborted(_:)` and `syncMark(_:)`.
The diagnostics commands and `listenEvent(_:)` travel over `transferUserInfo`
instead of `sendMessage`.
When its WatchConnectivity session activates, a relaunched watch (after a crash included) restores the last session context the phone sent, since `receivedApplicationContext` is valid only after activation and WC does not re-deliver a context it already delivered, then sends `requestSession`: the phone re-sends the live session's context, or the session-ended signal when it has none, and replies with the current snapshot. An older phone build answers with a decode error and the watch keeps the restored context. A reply that says the phone has no session drops the session on the watch at once, without waiting for the session-ended context.
Session metadata delivered to the watch carries a `tracks: [TrackInfo]` array,
the current `activeTrackID`, an optional `serverDate` playback anchor, and
optional `fingerprintSHA`, `catalogID` and `subtitleSHA` (all decoded with
`decodeIfPresent`, so an older phone build still decodes). The
wire contract lives in
`Allspeak/Watch/WireProtocol.swift` — see the header comment there for
the protocol summary.

## Architecture

- **UI**: SwiftUI, dark-only, single device family (iPhone, portrait).
  Liquid Glass surfaces use iOS 26's `.glassEffect()` with warm-tint overlays
  per the design's chrome / plate variants.
- **Persistence**: Core Data with `Session` and `AudioTrack` entities
  (one-to-many, cascade delete). Persistent history tracking is enabled;
  lightweight migration carries pre-multitrack sessions forward by
  back-filling a single `AudioTrack(label: "Original", isDefault: true)`
  from the legacy `Session.audioFilename` field. The current model version is
  `Allspeak v6`, which adds the optional `Session.hallKey` (the cinema hall
  saved for diagnostics). v5 dropped the two optional `Session` fields that
  carried the removed cinema-sync files (`catalogFilename`, added in v3, and
  `dtwMapFilename`, added in v4). Every migration in the chain is lightweight
  and inferred, so a store written by any earlier build opens in place with its
  sessions intact. File payloads (audio + srt) are not stored in Core Data —
  only filenames.
- **Audio**: Single `AVAudioPlayer` per player session, `.playback` category,
  `.spokenAudio` mode. Background audio is permitted via the `audio` entry in
  `UIBackgroundModes`. While cinema listen runs, the category is temporarily
  `.playAndRecord` with a separate `AVAudioEngine` input tap, and `.playback` /
  `.spokenAudio` is restored afterwards (see Cinema listen).
- **Now Playing**: Lock-screen and Control Center integration via
  `MPNowPlayingInfoCenter` (metadata + elapsed time) and
  `MPRemoteCommandCenter` (play/pause, ±15s skip, scrub). The card and
  remote-command transport (lock screen, Control Center, AirPods stem,
  external Bluetooth remotes) are driven by the same `AudioController`
  state — there is no separate playback path.
- **SRT parsing**: pure Swift, parsed on demand when entering the player.
- **Design tokens**: all colors, fonts, and glyphs live in
  `Allspeak/Design/{Tokens,Glass,Icons}.swift`. No inline hex outside
  `Tokens.swift`.

## Testing

Tests use [Swift Testing](https://developer.apple.com/documentation/testing)
(`@Test`, `#expect`, `#require`), not XCTest. Run from Xcode (`⌘U`) or:

```fish
xcodebuild test -scheme Allspeak \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro'
```

Suites are tagged (`.parser`, `.coreData`, `.storage`, `.audio`, `.catalog`)
so subsets can be run with the `--filter` flag.

## Claude plugins

The repository is a Claude Code plugin marketplace (`.claude-plugin/marketplace.json`) named `allspeak`. It carries the `cinema-prep` plugin (`plugins/cinema-prep`): the skill that prepares film sources into the dub track, subtitles and ShazamKit fingerprint the app plays. Install it anywhere with:

```
/plugin install cinema-prep --marketplace pkarpovich/allspeak
```

This checkout enables it through `.claude/settings.json`. To try an edit to the skill before it merges, start Claude Code with `claude --plugin-dir ./plugins/cinema-prep`, which shadows the installed copy for that session.

## Commit messages

[Conventional Commits](https://www.conventionalcommits.org/) — `feat:`,
`fix:`, `refactor:`, `docs:`, `test:`, `chore:`.
