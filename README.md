# BlenderCam

Use an iPhone or iPad as a tracked virtual camera in Blender. Walk 1 ft and the camera moves 1 ft.

**Status:** early. Tracking, live view, recording with sound, position lock and focal length work.
Movement scale, smoothing, tap to focus, framing guides, countdown and the take browser are planned.

## Install

**Blender add-on (4.2 or newer)**

    blender --command extension build --source-dir addon/blendercam --output-dir dist

Create `dist` first if it doesn't exist. In Blender, open Preferences > Get Extensions, choose
Install from Disk in the top-right menu, and pick the zip.

**App (iOS or iPadOS 18 or newer)**, with Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen):

    cd ios && xcodegen && open BlenderCam.xcodeproj

Choose your device and run.

## Use

1. In a 3D viewport press N, open the BlenderCam tab and press Start.
2. Scan the code with the app. Both devices must be on the same network.
3. Move. The round arrow returns the camera to where it started.

**Controls**

- **Shutter:** records a take. The timeline runs from the scene start, or from the current frame if you
  choose that in the app's settings.
- **Lens:** tap a focal length, or drag across them to zoom smoothly. Zooms are part of the take.
- **Lock:** keeps the camera in place while it still pans, tilts and rolls. Unlocking carries on from
  there.
- **Microphone:** records sound with the take.

**Takes**

Each take becomes its own camera action with a matching sound strip in the Video Sequencer. Pick one in
the BlenderCam tab to use it. Playing a take stops the device from moving the camera, and turning off
Follow Device lets you scrub or edit it.

The device keeps every take until Blender confirms it. If the connection drops, keep filming: the take
is sent when Blender is back. Sound is saved in a `blendercam_audio` folder next to your .blend file, or
packed into the file if you haven't saved it yet. Takes longer than the scene's frame range don't change
the range.

The live view uses the viewport's shading. Cycles can't be streamed, so use Solid or Material
Preview, or Rendered with EEVEE.

The pairing code gives control of the scene camera, so don't share it. Unpair All Devices replaces it.
Motion and video travel unencrypted over your local network.

## Tests

    tests/run.sh [path/to/blender ...]

App unit tests run from Xcode. In the simulator the app fakes a moving device, because ARKit tracking
needs real hardware. The connection format is described in [docs/protocol.md](docs/protocol.md).

## Licenses

The add-on is GPL-3.0-or-later. It includes Project Nayuki's QR Code generator (MIT).
