# Haptic Buddy
Menu-bar app (SwiftUI, macOS 13+) that makes your controller vibrate like a console game does: on crashes,
hits, gunshots and explosions, plus any button you choose. It does not buzz to all sound.

## Install
Needs macOS 13 or later and the Xcode command line tools (`xcode-select --install`).

```bash
git clone <this repo> && cd HapticBuddy
./build.sh
cp -R HapticBuddy.app /Applications/ && open /Applications/HapticBuddy.app
```

A gamepad icon appears in the menu bar. On first run:
1. Allow **Screen & System Audio Recording** in System Settings › Privacy & Security, so the app can hear the game.
   Switch Pro / Joy-Con also need **Input Monitoring**.
2. Pick your game and a preset, then turn the switch on.

If you have an Apple Development certificate, `build.sh` signs with it, so permissions survive rebuilds.
Without one the app is ad-hoc signed, and macOS asks again after every rebuild. If permission looks stuck, run
`tccutil reset ScreenCapture local.hapticbuddy` and allow it again.

Self-test: `./test.sh`.

**Controllers**:
- DualSense: rumble, adaptive-trigger vibration and light bar.
- DualShock 4 and Xbox: rumble.
- Switch Pro and Joy-Con: HD Rumble.
- Any other controller macOS supports with haptics also works.

Games that already have native rumble keep it; this adds rumble to games that don't.

## The panel
- **Play**
  - Game, Preset.
  - Style:
    - *Hits & actions*: console-like, vibrates only on events.
    - *Constant + hits*: adds continuous rumble and an optional racing engine.
  - **Strength** and **Sensitivity** sliders. Sensitivity runs from "Big hits only" to "Small hits too".
  - Sources: Sound, Screen, Light bar. Last events. Test / Try…, Pause.
- **Buttons**: give any button an effect when pressed: Tap, Thud, Recoil (gun), Surge (nitro), Explosion,
  or Rumble while held (triggers scale with how far you pull). This works with no game sound at all.
- **Settings**:
  - front-only;
  - ignore menus and cutscenes;
  - ignore dialogue and music;
  - triggers confirm gunshots;
  - heartbeat;
  - trigger motors;
  - stereo;
  - racing engine (Constant style only);
  - auto-start, login, mod events.

Settings are saved per game. Presets: Balanced, Shooter, Racing, Action, Horror, Rhythm.

## How hits are detected
1. **Multi-band spectral flux** (SuperFlux-style):
   - Analysis: a 1024-point FFT every ~5 ms, with log magnitude so game volume matters little.
   - Steady sounds ignored: a 3-bin max filter means engines and music that slide in pitch don't count.
   - Hit test: a hit needs two of three bands (low 30–150 Hz, mid, high 2–8 kHz) rising together, so
     broadband crashes count and engines, speech and music don't.
2. **Adaptive threshold**: median + k·MAD of the last ~1.2 s.
   - k comes from the Sensitivity slider.
   - It is raised during dialogue and music and lowered in gunfights.
   - An automatic loop keeps busy scenes at about ≤2.5 hits per second.
3. **Strength** is relative to this game's own big moments (95th percentile over ~20 s). A big crash locks
   out its own debris until the sound drops away, so rapid gunfire still registers each shot.
4. **Recognition**: Apple's sound classifier gives context (gunfight, explosion, music), and trigger pulls
   confirm gunshots. Each hit plays a designed pattern: crash, impact, gunshot, explosion, glass…
5. **Screen**: the game's window is captured at 160×90 and watched for:
   - flashes, which turn a bassy hit into an explosion;
   - red damage edges (low health starts a heartbeat);
   - camera shake.
6. **Output** at 100 Hz:
   - Apple haptics (handles and trigger motors), DualSense trigger vibration and light bar;
   - raw HD Rumble for Switch Pro / Joy-Con, with frequency following sharpness.

## Mod / script events
Enable "Accept events from game mods" in Settings. Send UDP JSON to `127.0.0.1:47800`:

```
echo -n '{"event":"explosion","intensity":0.8,"pan":-0.3}' | nc -u -w0 127.0.0.1 47800
echo -n '{"left":0.6,"right":0.2,"duration":0.25,"sharpness":0.3}' | nc -u -w0 127.0.0.1 47800
```
Events: gunshot, explosion, impact, crash, glass, footstep, swing, hit.
