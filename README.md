# LevelCast

An iPhone podcast player (Swift 5.9, SwiftUI, AVFoundation, iOS 17+) styled after Apple Podcasts, with one
addition: **Level Ads** — ad breaks are measured with ITU-R BS.1770 / EBU R128 loudness and smoothly turned
down to the loudness of the show around them, so you never ride the volume.

> **Verification status — please read.** This project was written on a Windows machine with no Swift
> toolchain, Xcode, or simulator. **Nothing here has been compiled or run, and none of the tests have been
> executed.** I traced the logic and test expectations by hand, but expect to fix a handful of compiler
> errors/warnings on first build (most likely Swift concurrency diagnostics). Start with
> `swift test` in `Packages/LoudnessKit` (pure Foundation, fastest feedback), then build the app.
> No Mac? See [Building without a Mac](#building-without-a-mac-ios-builder) — the first remote run is the
> first real compile, and it's the thing that turns this status into a verified one.

## Setup

Requirements: macOS with Xcode 15.3+ (Swift 5.9), [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```bash
brew install xcodegen
cd LevelCast
xcodegen generate            # creates LevelCast.xcodeproj from project.yml
open LevelCast.xcodeproj     # set your Team under Signing & Capabilities, run on a device
```

Tests:

```bash
# Loudness DSP / planning / ad-marking — no simulator needed
cd Packages/LoudnessKit && swift test

# App tests (engine, feeds, loudness controller, persistence, errors)
xcodebuild test -scheme LevelCast -destination 'platform=iOS Simulator,name=iPhone 15'
```

Lock-screen / Control Center / background behaviour must be verified on a real device
(`UIBackgroundModes: audio` is set in `project.yml`).

### Building without a Mac (ios-builder)

[MobAI-App/ios-builder](https://github.com/MobAI-App/ios-builder) compiles the app on a GitHub Actions macOS
runner and downloads the IPA. Nothing needs to change in the app: the runner sees there is no `.xcodeproj`,
runs `xcodegen generate --spec project.yml`, and builds the scheme named after the project (`LevelCast`).
The `.xcodeproj` stays git-ignored on purpose.

```powershell
# one-time (builder.exe v0.11.0 is already at C:\Users\T\tools\builder\builder.exe)
builder auth github
git init -b main; git add .; git commit -m "LevelCast"
git remote add origin https://github.com/<you>/LevelCast.git   # create the empty repo on GitHub first
builder init --project LevelCast --scheme LevelCast            # at "Path to iOS folder" just press Enter (= repo root)
# answer y to "Commit and push workflow", n to "Run build now" (or y to build immediately)

# every build: snapshots the working tree (honours .gitignore), builds remotely, IPA lands in ./dist
builder ios build --unsigned
```

- The IPA is **unsigned**. Installing on a device needs a paid Apple Developer account and `builder signing setup`;
  until then the build is a compile check. For a no-device look, `builder ios share` runs it in a simulator
  (needs a `MOBAI_API_KEY` secret).
- `builder init` only auto-detects native projects that already contain an `.xcodeproj`, which is why it asks
  for the iOS path here. `bundleId` is also left blank for the same reason; `project.yml` uses
  `com.example.LevelCast` — change it (and set `ios.bundleId` in `builder.json`) before signing.
- ios-builder builds only. `.github/workflows/tests.yml` is the one extra workflow: it runs `swift test` for
  `LoudnessKit` and `xcodebuild test` for the app on a simulator. Run it from the Actions tab or on push.

## Architecture

```
Packages/LoudnessKit        Pure Swift (Foundation only). Fully unit-tested in isolation.
  KWeightingFilter            BS.1770 two-stage K-weighting, coefficients derived for any sample rate
  LoudnessMeter               streaming meter → LoudnessProfile (K-weighted energy per 100 ms hop)
  LoudnessProfile             serialisable; answers "LUFS of any time range" with BS.1770 gating
  AdMarking                   AdSegment, chapter→ad classifier, ManualAdMarks (two-tap model)
  GainPlanner                 (profile + ads + settings) → GainPlan → GainEnvelope (volume ramps)

App/
  Playback/
    PlaybackEngine            queue, state machine, resume positions, retries, interruptions, sleep timer
    PlayerBackend (protocol)  the slice of AVPlayer the engine needs  ← faked in tests
    AVPlayerBackend           AVPlayer + AVAudioMix volume ramps (fallback: AVPlayer.volume)
    MediaSessionController    AVAudioSession, interruptions/route changes, Now Playing, remote commands
  Loudness/
    EpisodeAnalyzer           AVAssetReader → 48 kHz stereo Float32 → LoudnessMeter
    LoudnessController        finds ads, gets a profile (cache or analyse), plans, pushes envelope to engine
  Feed/                       RSS parser (XMLParser), FeedService, iTunes catalog search/charts, chapters
  Persistence/                LibraryStore (JSON, atomic, corruption-safe), DownloadManager
  Views/                      SwiftUI: Listen Now / Browse / Library / Search, mini player, Now Playing
Tests/LevelCastTests          engine, controller, feed, catalog, store, error mapping
```

Key seams: the **engine never imports AVFoundation** (it talks to `PlayerBackend` and
`SystemPlaybackIntegration`), and **`LoudnessKit` never imports AVFoundation** (it sees only Float samples
and numbers). `LoudnessController` is the only place the two meet, and it talks to the engine through the
one-method `GainEnvelopeSink` protocol.

### How leveling works

1. **Find ads** (`ChapterAdClassifier`, `ManualAdMarks`):
   - ID3/QuickTime chapters in the audio file, and Podcasting 2.0 `<podcast:chapters>` JSON — a chapter
     is an ad if it carries an explicit `ad`/`isAd` flag, otherwise if its title matches
     (`Ad`, `Sponsor`, `Ad break`, `Brought to you by`, …). An explicit `false` overrides the title.
   - Listener marks: long-press the waveform button in Now Playing → *Ad starts now* / *started 15 s / 30 s
     ago* → *Ad ends now*. While a mark is open it is provisionally 60 s long so leveling starts at once.
2. **Measure** (`EpisodeAnalyzer` → `LoudnessMeter`): the whole episode is decoded once to 48 kHz stereo,
   K-weighted, and stored as per-100 ms energies (~300 KB/hour, cached on disk). BS.1770 gating (−70 LUFS
   absolute, −10 LU relative) is applied when a range is queried, so any set of ad ranges can be measured
   without re-decoding.
3. **Plan** (`GainPlanner`): show loudness = gated loudness of everything outside the ads. Each ad gets
   `gain = show − ad` (dB), clamped, scaled by *Strength*, and skipped if within 1 LU.
4. **Render** (`AVPlayerBackend`): a piecewise-linear envelope with 0.5 s ramps centred on each boundary is
   applied as `AVAudioMix` volume ramps, evaluated inside the media pipeline (works with the screen locked).

## Design decisions and tradeoffs

| Decision | Choice | Why |
|---|---|---|
| How hard to normalize | Default **full match** of ads to the show, **max 15 dB cut**, 1 LU dead-band, 0.5 s ramps. *Strength* slider (25–100 %) lets people soften it. | The stated goal is "never touch the volume". Capping the cut keeps a mis-marked range from silencing real content; the dead-band avoids pointless gain changes; ramps avoid clicks. |
| What the show is matched to | Default **the show itself** (show audio is never modified). Optional **fixed level** (−24…−14 LUFS) steers both show and ads. | Matching the show is least invasive. Fixed level also evens out loud/quiet *shows*, but is clamped to what the renderer can do (see below). |
| Podcasts with no ad markers | **Do nothing.** Status says "No ads marked"; the manual control stays one long-press away. | Audio-only ad detection is unreliable; a false positive ducks real content, which is worse than leaving an ad loud. Leveling is never applied by guesswork. |
| Measuring | Whole episode, measured once, cached; always started when the feature is on (even before any ad is known). | Manual marks need a profile immediately. Cost: one extra download + decode per episode (streamed episodes are fetched to a temp file, analysed, deleted). Turn the feature off to avoid it. |
| Gain per ad | One gain per ad (integrated loudness of that ad), not a live compressor. | Predictable, testable, no pumping inside speech. Loudness *within* an ad isn't flattened. |
| Ads in the middle of a loud passage | Relative gate (−10 LU) inside the ad range ignores quiet bits (e.g. an unmarked pause) when measuring. | Prevents under-measuring an ad whose manual range is a little wide. |

## What iOS can't do (and what I did instead)

- **No gain above 0 dB on the AVPlayer path.** `AVPlayer.volume` and `AVAudioMix` ramps are limited to unity.
  So Level Ads can only *lower* loud ads; an ad that is *quieter* than the show is left alone
  (`GainPlanner(maxBoostDB: 0)`; the planner and tests support boosting if a future renderer can). Closest
  workable alternative if boosting is needed: render through `AVAudioEngine` + `AVAudioUnitEQ` (global gain
  up to +24 dB) and a peak limiter, which requires a local file rather than a stream — the
  `PlayerBackend` seam is where that would go.
- **No real-time loudness analysis of a stream.** An `AVPlayer` item can't be tapped for PCM in a supported way
  (`MTAudioProcessingTap` doesn't work for all stream types), so the episode is analysed offline.
  **Until analysis finishes (typically seconds to ~1 min for a long episode, faster on A-series chips), ads are
  not leveled**; the UI shows progress and says so. Downloaded episodes are measured from the local copy.
- **No standard ad marker exists in RSS.** There is nothing to "read" in most feeds. Chapters (ID3 or
  Podcasting 2.0 JSON) and an optional `ad`/`isAd` flag in that JSON are what is supported; the flag is a
  non-standard extension some hosts could adopt.
- **Dynamically inserted ads** (the ad changes per download) make published chapter times and cached
  profiles potentially stale for another listener's copy. Manual marks are per device for the copy you hear.
- **HLS** (`.m3u8`) enclosures can't carry an `AVAudioMix`; the volume fallback is used there.
- **Matching Apple Podcasts "exactly"** is limited to what's public: system fonts, SF Symbols, standard
  navigation/tab/sheet patterns, the purple accent, ±15/30 s skip, Listen Now/Browse/Library/Search. I did not
  copy Apple assets, and iOS 26's `tabViewBottomAccessory` mini player isn't used (a bottom `safeAreaInset`
  gives the same behaviour on iOS 17+).

## Error handling

- **Network (feeds/catalog):** every failure maps to `FeedError` with user-facing text and an `isRetryable`
  flag; cancellation is propagated, never shown as an error. Followed shows keep working offline from the saved library.
- **Feed parsing:** non-feeds (HTML/JSON), empty feeds, and broken XML are distinct errors; a *truncated* feed
  that already yielded episodes is accepted rather than discarded. External XML entities are disabled.
- **Playback:** `PlaybackError` classifies AVFoundation/URLSession failures. Connectivity errors retry
  automatically (2 s, 4 s, 8 s) from the last position, then show a Retry banner; unsupported/missing media
  fails immediately. Audio-session activation failures surface instead of silently doing nothing.
  Interruptions (calls, Siri), route loss (headphones unplugged → pause), and system pauses are handled.
- **Loudness:** analysis failure never blocks playback; it clears any volume automation (fail-safe = original
  audio), reports the reason, and offers *Try Again*.
- **Persistence:** library file is written atomically; if it can't be decoded it is moved aside
  (`library.corrupt-<time>.json`) and the user is told, rather than overwritten.

## Not built / known gaps

CarPlay, iCloud sync, push-style new-episode notifications, background URLSession downloads (downloads
are foreground and not resumable), per-show settings, restoring the last-played episode at launch, Atom feeds,
accessibility audit beyond labels on the main controls, and localisation.
