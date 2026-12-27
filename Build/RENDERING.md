# Video rendering

`MPVVideoPlayer` hosts the video layer. `MPVPlayer` controls playback through the shared session and [patched native library](PATCHES.md).

## Apple output

| Output        | Rendering path                                    | Use                                                               |
| ------------- | ------------------------------------------------- | ----------------------------------------------------------------- |
| Metal         | mpv → libplacebo → MoltenVK → `CAMetalLayer`      | Scaling, tone mapping, custom shaders, and rendering presets      |
| Sample buffer | mpv → AVFoundation → `AVSampleBufferDisplayLayer` | Native presentation, supported Dolby Vision metadata, and iOS PiP |

Sample-buffer output is the default. Choose `videoOutput` when creating the player. It stays fixed for the player's lifetime. Unsupported settings have no effect. See [MPVPlayerConfiguration](../Sources/Models/MPVPlayerConfiguration.swift) for option support.

```swift
let player = MPVPlayer(configuration: .init(videoOutput: .sampleBuffer))
```

Unsupported native formats or missing required metadata report a playback error. Native sample buffers support subtitles, overlays, and geometry changes for ordinary video. Native Dolby Vision preserves frames with reference processing unit (RPU) metadata, so it can't apply these features to the frames. Metal shaders and presets apply only to Metal output.

### Dynamic range and picture in picture

`hdrPolicy` controls high dynamic range (HDR). `sdrOutput` controls Metal standard dynamic range (SDR) precision. Native HDR overrides require OS 26. Earlier systems use automatic native HDR behavior. Constrained HDR and Metal HDR on tvOS require OS 26. `player.mediaInformation.hdr` and `player.playbackDiagnostics` expose metadata and playback observations.

Metal extended dynamic range (EDR) uses linear floating-point output with an effectively zero black level. SDR uses automatic contrast.

iOS picture in picture requires sample-buffer output. macOS supports both outputs through its private `PIP.framework` presenter. Use `videoOverlay` for content that should travel with the video into PiP.

### Display matching

On tvOS, the active video surface sends frame-rate and color hints through [`AVDisplayCriteria`](https://developer.apple.com/documentation/avfoundation/avdisplaycriteria). Enable **Match Dynamic Range** and **Match Frame Rate** in **Settings > Video and Audio > Match Content**. tvOS selects an HDMI mode supported by the settings, display, and connection.

Dolby Vision hints require a validated decoder session and per-frame RPU metadata. They describe the effective output profile, including Profile 8.1 after opt-in Profile 7 conversion. Source tags or a conversion request alone are insufficient. Metal supplies HDR and SDR hints. Disabling HDR removes HDR and Dolby Vision hints.

Matching distinguishes fractional rates such as 23.976 from 24 fps. tvOS reads only the refresh rate and the dynamic range from a hint. Both are usually known when the file opens: the container or the codec's header declares the transfer function, and a header that declares none means SDR. The hint goes out at once then, so the switch doesn't wait for a decoder that may reject the first keyframe. The decoded signal corrects a wrong declaration with a second switch. Some items wait for their first decoded frame: Dolby Vision, whose native output has to be validated, a BT.2020 10 or 12-bit transfer function, which an SEI message can replace with HLG, and files whose header isn't read at opening, such as VP9 and MPEG-2 in Matroska without container color. A preparation sends them while the load still seeks to the start. Hints update when timing or validated output changes. They belong to the attached surface and remain through seeks, buffering, a stop or an item's end, and the next item's loading until its format is known, so the display doesn't return to its default mode between items. Display switches suspend the media clock on the frame on screen, and playback goes on from that frame. An item known to have no video (embedded cover art counts as none), a next item that shows a frame while its format stays unknown, a playback failure, or removing the active surface restores default criteria. Hints never change during a switch the display reports, which would leave it reported for good. A switch is reported some milliseconds after the hint that causes it, and a hint that changes in between can still do that. A surface that leaves meanwhile clears them once the switch ends, unless the next one takes them over.

Display matching is tvOS-only. When unavailable, native HDR presentation continues unchanged. Display hints don't confirm the TV's actual signal. Check the TV's status display.

### Playback starts

The display takes each frame well before it shows it, and mpv hands sample-buffer frames over a queue lead (250 ms) ahead for that. With sample-buffer video every start waits as long, and picture and sound start together: after `play()`, buffering, a load, a seek, or the next item. A pause stops sound and picture at once and keeps the frames already handed over. Until the start the state is already `playing`, and the position and the picture stand still. A start at a host time keeps that time, a frame step shows its frame at once, and Metal output starts at once. So does passthrough from a source too slow to have enough of it ready for a later start.

### Coordinated playback

Hosts that keep several players in step start them at one host clock time with `play(atHostTime:)`. Sample-buffer video, PCM audio and AC3/E-AC3 passthrough start at that time. With Metal output, or a time that has passed, playback starts at once and mpv logs why. An audio output opened before that time, after a route change for example, keeps it. `setPreparesStartWhilePaused(true)` makes a paused load or seek prepare passthrough audio before it reports ready, so a later start is on time too. `pauseReadingPosition()` pauses and returns the position the next start goes on from, for the other players. The picture can be a few frames past it, because the display has taken those already. `pauseAndWait()` also waits for a seek that is still running.

### Subtitles and fonts

Use the text-subtitle APIs for app-rendered plain text. mpv renders styled ASS and bitmap subtitles. `subtitleLuminance` controls HDR subtitle white.

MPVUI bundles no fonts. Before creating the player, set these entries in `additionalOptions`:

- `sub-fonts-dir`: a directory containing the app's `.ttf` or `.otf` files.
- `sub-font`: the font's internal family name.

Keep the directory available during playback. mpv uses this family for unstyled text and as a fallback for missing ASS fonts or glyphs. Apps rendering `makeTextSubtitleStream()` snapshots choose fonts in their own UI.

## Android output

Choose `PlayerConfiguration.videoOutput` when creating the player. Explicit choices remain selected and report unsupported requests. Only `AUTOMATIC` permits native-to-GPU fallback for the current item.

| Output           | Behavior                                                                                           |
| ---------------- | -------------------------------------------------------------------------------------------------- |
| `GPU`            | Default. Uses libplacebo and OpenGL ES for subtitle composition, filters, and tone mapping to SDR. |
| `NATIVE_SURFACE` | Uses MediaCodec's display surface for HDR on compatible codecs and displays.                       |
| `AUTOMATIC`      | Selects native output when the display and requested features allow it, with GPU fallback.         |

Native output doesn't support mpv's styled or bitmap subtitle composition, filters, or shaders. Text interception supplies snapshots for app overlays, and the Compose view provides a basic text overlay. Use GPU output when authored styling or video processing matters.

GPU output maps HDR10, HLG, and Dolby Vision to SDR. Native Dolby Vision requires device codec and display support. Opt-in Profile 7 compatibility conversion discards the enhancement layer and doesn't reconstruct its detail.

`PlaybackSnapshot.hdr` separates source metadata from output observations. Source tags and display capabilities don't confirm native HDR presentation. Check appearance and output switching on the target hardware. Android frame-rate hints also depend on device support and user settings.
