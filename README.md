# UVC_Viewer

English · [繁體中文](README.zh-Hant.md)

UVC_Viewer displays live USB video from a Caddx Ascent VRX Pro on macOS. It opens in 720p at 60 fps, can switch to 1080p at 30 fps, and saves the last live image when the receiver returns to its static no-signal screen.

## Build and run

Use a Mac running macOS 14 or later, connect the receiver with a USB data cable, and close any other app using the camera. Download and unpack the source, or clone the repository. From the project directory, run the following command.

```sh
./build.sh --run
```

If the compiler is missing, install Apple's Command Line Tools with `xcode-select --install` first. The script builds for your Mac's architecture and signs the app locally. On later launches, open `UVC_Viewer.app` in Finder.

Allow camera access when prompted. To change the permission later, open **System Settings → Privacy & Security → Camera**, then relaunch the viewer. The receiver normally needs about 20 seconds after USB connection before it can stream.

## Controls

| Action | Shortcut |
| --- | --- |
| Select 720p / 60 or 1080p / 30 | ⌘1 or ⌘2 |
| Reconnect | ⌘R |
| Toggle full screen | F or ⌃⌘F |
| Toggle controls | H or ⇧⌘H |
| Open or close the last saved frame | L or ⌘L |
| Browse newer or older saved frames | ← or → |
| Return to live video from a saved frame | Esc |
| Reveal saved frames in Finder | ⇧⌘S |
| Show or hide fpvOS's HUD (fpvOS source) | O |
| Switch between the USB camera and fpvOS | M or ⌘T |
| Send keys to the fpvOS receiver, on or off | K or ⌘K |
| With that on: the receiver's up / left / down / right, OK, back, record | W A S D, E, Q, R |

## fpvOS: the camera's own stream, with the receiver's HUD (experimental)

On a VRX Pro running [fpvOS](https://github.com/gehee/fpvOS) there is no USB camera. fpvOS's `scripts/vrx-hevc.py` sends the camera's own H.265 over the USB network instead, and the fpvOS source shows that in place of the UVC capture. `--rtp` starts the viewer on it; **M**, ⌘T or the Camera / fpvOS control switches while it runs:

```sh
open "$PWD/UVC_Viewer.app" --args --rtp
python3 scripts/vrx-hevc.py --recommended --osd    # in the fpvOS checkout
```

- `--rtp [PORT]` listens for RTP/H.265 on UDP (5600 by default, where QGroundControl would listen: quit it first). Any sender of H.265 by RFC 7798 with a dynamic payload type (96–127) will do: fpvOS sends 96, and an OpenIPC camera's stream received over wfb-ng, which is 97, shows the same way, without a HUD. Each whole picture goes to the system's hardware decoder and is shown at once. A picture with a lost packet is skipped, with everything up to the next keyframe.
- The same port also takes an analog camera's picture from a [QuadRF](https://github.com/ScaleRF/QuadRF) receiver, sent a line at a time and not compressed (`quadrf-ntsc-demod --line_udp HOST[:PORT]`, or `ntsc_lines.sh`, in QuadRF's `sources/demos`): one UDP datagram is one picture line, told from RTP by its first byte. The lines are put on the screen as they come, every few milliseconds, so the rows above the newest line are this field's and those below still the last one's; a seam shows where they meet when the camera moves. `--line-fields` shows whole fields only: no seam, and the top line a field (16.7 ms) older. When the sender marks which field a line is of, each field goes on its own rows, and the row between two of its lines is their average where the picture moves, or the other field's own line where it is still and has detail there; the on-screen text of a camera then stays where it is. `--line-double` puts every line on two rows instead. `--line-dump PATH` writes the picture as it stands at the end of every field, to check it against `quadrf-ntsc-demod`'s own pictures (they are the same bytes). About 150 Mbit/s, so for a wired or otherwise roomy link. No HUD comes with it.
- With `--osd` on the fpvOS side, the receiver also sends what it draws on its HUD plane. The viewer takes it on TCP 5602 (`--osd-port N`, 0 for none) and lays it over the video, so the HUD is the one the receiver's own screen shows while the video stays the low-latency original. **O** turns it on and off. It hides by itself three seconds after it stops coming.
- The receiver's menu is drawn on that HUD, and the keyboard can work it in place of the receiver's buttons. **K** turns this on (it is off at first, so that a key touched in flight opens no menu); the status line then says RECEIVER KEYS ON. **W A S D** move and repeat while held, **E** is OK (on the live picture it opens the menu), **Q** is back, **R** starts or stops a recording. The keys go back along the HUD's connection, so they need `--osd`. BIND is left to the real button. Keys are read by their place on the keyboard, so an input method in use does not matter.
- The mode buttons, Reconnect and the saved last frame belong to the UVC camera and are not used here.
- One source runs at a time. Switching to the camera closes both ports, so QGroundControl can have UDP 5600 meanwhile; switching back opens them again and video returns with the next keyframe. `--rtp PORT` and `--osd-port N` set the ports for a later switch too.
- `--rtp-dump PATH` writes every picture that was shown as an Annex B stream, to check the receiver against another decoder (`ffmpeg -f hevc -i PATH`).

The HUD's wire format is described at the top of `Sources/OSDOverlay.swift` and of fpvOS's `scripts/vrx-rtp/osd.go`; the two must be the same version. Tested with a 720p60 camera on the bench: every picture of a two-minute recording shown, and no difference in smoothness or in this app's CPU use (about 7 % of one core) between HUD on and off. Not tested in armed flight.

## Saved frames

When the receiver switches from live video to its static splash screen, the viewer saves a JPEG of the most recent usable frame. If available, it also saves a frame from about one second earlier. The viewer keeps receiving video while you browse saved images.

Look in `Last Frames/` next to the app, or in `~/Pictures/FPV Viewer/` if the app's folder is read-only. Use `--frames-dir` to choose another folder. Detection depends on this receiver's splash-screen behavior and can miss other kinds of signal loss.

## Device selection and diagnostics

The viewer looks for an external camera whose name contains Caddx or Ascent, then falls back to the exact name `UVC Camera`. If several devices match, the status message lists their IDs. Quit the running viewer before passing launch options.

```sh
open ./UVC_Viewer.app --args --device-id "YOUR_DEVICE_ID"
```

| Option | Purpose |
| --- | --- |
| `--device-name NAME` | Select an external camera by its full name. |
| `--device-id ID` | Select a specific receiver when names overlap. |
| `--frames-dir PATH` | Set the folder for saved JPEGs. |
| `--settle-seconds N` | Set the USB startup delay in seconds. The default is 20. |
| `--probe-only` | Measure frame delivery with the preview layer disconnected. |
| `--default-pixel-format` | Use the default output pixel format for troubleshooting. |

If the receiver reports a USB timeout or remains unresponsive, power-cycle it and allow the startup countdown to finish. To collect diagnostics, quit the viewer and run its executable from Terminal.

```sh
./UVC_Viewer.app/Contents/MacOS/UVC_Viewer --probe-only 2>&1 | tee probe.log
```

FPS measures samples delivered to the app over the last two seconds. The drop count comes from the capture delegate. Neither metric measures radio packet loss or end-to-end display latency.

## Source guide

Start with [CaptureController.swift](Sources/CaptureController.swift) for device selection, format negotiation, and reconnection. [FrameMeter.swift](Sources/FrameMeter.swift) receives capture samples. [RTPVideoSource.swift](Sources/RTPVideoSource.swift) takes the network stream; [LineStream.swift](Sources/LineStream.swift) is QuadRF's picture sent a line at a time, on the same port. [LinkLossRecorder.swift](Sources/LinkLossRecorder.swift) detects the splash screen and selects frames to save. [AppDelegate.swift](Sources/AppDelegate.swift) handles the window, menus, and keyboard controls.

The standard build includes prebuilt icon resources. To regenerate them after editing [make-icon.swift](make-icon.swift), use full Xcode and run `./build.sh --rebuild-icon`.

## License

Copyright © 2026 Wayne Chen. Distributed under the [MIT License](LICENSE).
