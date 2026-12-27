# Music Visualizer

A macOS music visualizer that draws whatever your computer is playing — Apple Music,
Spotify, YouTube, a game, anything that reaches the speakers.

No virtual audio driver (BlackHole, Loopback, Soundflower) and no screen-recording
permission. It uses a **Core Audio process tap**, the API macOS added in 14.2 for
exactly this, so the only thing it asks for is *System Audio Recording*.

## Build and run

```bash
./build.sh && open MusicVisualizer.app
```

Needs only the Xcode Command Line Tools — the Metal shaders are compiled at runtime
by the Metal framework, so a full Xcode install isn't required.

The first launch asks for permission to record system audio. Grant it, and play
something.

## Visualizations

Press `1`–`8` or click the buttons along the bottom. Switching dissolves between modes
rather than cutting.

| | Mode | What it does |
|---|---|---|
| 1 | **Aurora** | Northern lights over dark hills, mirrored in a still lake. Each curtain has its own slice of the spectrum spread along it, so a note lights its own part of the sky. |
| 2 | **Spectrum** | Frequency bars, low notes to high — left channel above the line, right below. |
| 3 | **Waveform** | The sound itself, as one glowing string per channel with a veil of finer strands behind. Mono fuses them; stereo pulls them apart. |
| 4 | **Horizon** | Driving into a sunset. Sound leaves the horizon as light and rushes under you; the mountains swell with the music. |
| 5 | **Waterfall** | Scrolling history of every frequency, lit like a relief map, with the live spectrum at its edge. |
| 6 | **Vectorscope** | Left plotted against right, inside a ring showing the spectrum. Mono is a vertical line; a wide mix opens out. |
| 7 | **Flow** | 120,000 sparks simulated on the GPU, streaming through a fluid-like current. Each is driven by its own frequency band. |
| 8 | **Ridges** | The last few seconds as a mountain range: every ridge is one instant's spectrum, carried back into the distance. |

Six color palettes, plus one taken from the current **album cover** (Music or Spotify).

## Settings

| | |
|---|---|
| **Motion** | Calm to Punchy: how far the picture jumps with the music, and how fast it settles. |
| **Look** | Crisp to Dreamy: how much glow and how long light trails. Each mode scales this to suit itself. |
| **Shift colors** | Lets the colors slide slowly within the chosen palette. |
| **Show song titles** | Title and artist when a song starts. |
| **More** | Picture quality, HDR highlights, whether to keep moving in silence, and reset. |

Each has a small `?` to hover for an explanation.

## Keyboard

| Key | Action |
|---|---|
| `1`–`8` | Pick a visualization |
| `←` `→` / `Space` | Previous / next visualization |
| `C` | Next color palette |
| `R` | Shuffle mode + palette |
| `A` | Toggle auto-switch |
| `S` or `⌘,` | Show or hide settings |
| `F`, `⌃⌘F` or double-click | Full screen (`Esc` leaves it) |
| Drag the picture | Move the window |
| `⌘Q` | Quit |

Controls fade out after a few seconds of no mouse movement, and the cursor hides
with them. Keys still work then, and a short label says what each one did.

## Other things it does

- **Auto-switch.** Pick an interval, or "each new song", and it drifts to a different
  visualization on its own. Switches wait for a beat, and the palette changes every third.
  Picking a visualization yourself restarts the interval, so it gets a full turn.
- **Song titles.** Title and artist appear briefly when a song starts in Music or Spotify.
  Both apps broadcast this, so it needs no permission.
- **Album colors.** Artwork isn't broadcast, so choosing the music-note swatch makes macOS
  ask once whether the visualizer may control your player. Spotify covers are downloaded
  from Spotify's image servers; that is the only network request the app makes.
- **Tempo tracking.** Autocorrelates the last ten seconds of onsets, so syncopated drums
  work as well as four-on-the-floor. The reading appears once it is confident.
- **Stereo throughout.** Both channels are analysed separately. The top bar shows
  stereo width, the bars split by channel, and the vectorscope plots the field directly.
- **Per-app capture.** The menu in the top right switches between the full system mix
  and a single app, so you can visualize Music while a video call runs on the same Mac.
  Browser helper processes are grouped under the browser they belong to.
- **Stays awake.** In full screen with music playing, the display won't dim or sleep.
- **Never frozen.** With nothing playing the scene keeps breathing gently instead of
  freezing, which otherwise looks like a crash.
- **Picture quality.** `Auto` measures GPU time and lowers the resolution only when a mode
  can't keep up with the display; `Full`/`Balanced`/`Performance` fix it.

## How it works

```
Core Audio process tap ─→ private aggregate device ─→ IO proc (real-time thread)
                                                          │
                                          lock-guarded stereo ring buffer
                                                          │
   Hann window → FFTs per channel (4096-pt for bass, 1024-pt for treble)
   → pink-noise tilt → 128 log-spaced bands → auto gain → fast-attack/slow-release
   envelopes → spectral-flux onset detection → autocorrelation tempo estimate
                                                          │
              spectrum / waveform / spectrogram textures, uniforms
                                                          │
      Metal: fragment shader per mode (plus lines for the vectorscope, and a compute
      simulation for Flow) → crossfade → feedback trails → glow → hue-preserving tone
      map → extended-linear
      framebuffer (XDR headroom on capable displays)
```

Some details worth knowing:

- **Everything advances by elapsed time.** Envelopes, trails, the waterfall and the
  ridges run at the same speed on 60 Hz and 120 Hz displays. Bass-driven motion is
  integrated rather than computed as time × bass, which would lurch further with every
  kick the longer the app stayed open.
- **Two window lengths.** Bass needs a long FFT window to tell notes apart, but a long
  window smears a hi-hat. Treble is read from one a quarter as long, and the two are
  crossfaded above 900 Hz.
- **Beats come from spectral flux**, not raw energy. Flux only counts frequency bins
  that grew, so a kick still registers under a sustained bass note. On synthetic test
  patterns it finds 95–100% of kicks with a median delay of 10–23 ms.
- **Tempo has limits.** On those patterns it reads within 1 BPM at 76, 96, 120 and 128,
  shows 174 at half speed (87), and gets a 140 BPM waltz with one kick per bar wrong (93).
- **Auto gain** chases the loudest band up quickly and drifts down over ~2.5 s, so a
  quiet acoustic track fills the screen as well as a loud master does.
- **Bands are blurred across neighbours** before they reach the GPU. FFT bin jitter
  otherwise shows up as a hard zigzag anywhere frequency is mapped across space.
- **Sound is drawn as curves.** The 128 bands and the waveform are read through a cubic
  spline, so outlines have no corners however large the window is.
- **Waterfall shows what stands out, not just what's loud.** In a dense mix every pitch is
  loud, so brightness comes mostly from how far a note rises above its neighbours. Notes
  also fade in and out over about a tenth of a second instead of starting as hard blocks.
- **Flashing is limited.** Beats swell over a few frames instead of switching on, and are
  played down when they come in quick succession. A limiter then watches the finished
  picture and holds back sudden jumps in overall brightness, whatever caused them. Even at
  full Punchy with HDR, in a deliberately harsh test, less than a quarter of the picture
  flashes more than three times a second, the limit used in accessibility guidance.
- **HDR lifts only highlights.** Midtones stay where they are, so turning it on makes
  lights brighter rather than the whole screen.
- **Tone mapping preserves hue.** Per-channel ACES pulls every bright pixel toward
  white, which ruins neon; this maps the peak channel and keeps the color ratio.
- **Starting the tap happens off the main thread.** `AudioHardwareCreateProcessTap`
  blocks, sometimes for a long time if another process is holding a tap open. On the
  main thread that means a launch with no window at all.

## Diagnostics

```bash
MusicVisualizer.app/Contents/MacOS/MusicVisualizer --diagnose
```

Starts the tap headless, samples for ten seconds and reports the device route,
callback count, levels, stereo width, beat count and tempo. Useful for confirming
permissions. Output is flushed line by line, so it stays useful if something hangs.

Three more modes work without opening a window or touching your settings:

- `--render <directory>` feeds synthetic music through every visualization, writes a PNG
  of each with its GPU time at 4K, and checks settings (including upgrades from older
  versions), cover-color extraction, the auto-quality logic, single-app capture, display sleep,
  and recovery from stalled or invalid audio. It exits non-zero if a check fails.
- `--flash [1-8]` measures how much each visualization flashes, for calm and busy music.
- `--snapshot <directory>` renders the controls and every help explanation to PNGs. It
  uses an offscreen window because SwiftUI's `ImageRenderer` draws sliders, pickers and
  `.ultraThinMaterial` as placeholder artwork, which is most of this interface.

Two environment variables help when testing: `VISUALIZER_STATS=1` prints the frame rate
and resolution, and `VISUALIZER_SETTINGS=<name>` keeps settings separate from your own.

Three things that look like bugs but aren't:

- **Zero IO callbacks while nothing is playing.** The aggregate device only clocks
  while the output device is active. Play something and callbacks appear. When they stop
  mid-song, the app treats the gap as silence rather than redrawing the last notes.
- **Callbacks arriving full of bit-exact zeros.** macOS does not fail tap creation
  when the audio-recording grant is missing — it silently feeds silence. The app
  detects this (silence while another app is demonstrably playing) and says so.
- **A stalled tap after something crashed.** Seen once, and it cleared after quitting
  stray copies of the app; probably a process still holding a tap open.

Note that running the binary from a terminal attributes the permission to the
*terminal*, not to Music Visualizer. Launch the `.app` to test the real grant.

## Caveats

- Requires macOS 14.4 or later (Core Audio process taps plus their TCC service).
- The app is ad-hoc signed, and macOS ties the audio-recording grant to the
  signature — so rebuilding can make it ask for permission once more.
