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

Start with [CaptureController.swift](Sources/CaptureController.swift) for device selection, format negotiation, and reconnection. [FrameMeter.swift](Sources/FrameMeter.swift) receives capture samples. [LinkLossRecorder.swift](Sources/LinkLossRecorder.swift) detects the splash screen and selects frames to save. [AppDelegate.swift](Sources/AppDelegate.swift) handles the window, menus, and keyboard controls.

The standard build includes prebuilt icon resources. To regenerate them after editing [make-icon.swift](make-icon.swift), use full Xcode and run `./build.sh --rebuild-icon`.

## License

Copyright © 2026 Wayne Chen. Distributed under the [MIT License](LICENSE).
