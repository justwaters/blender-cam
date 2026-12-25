# BlenderCam

Use an iPhone or iPad as a tracked virtual camera in Blender. Walk 1 ft and the camera moves 1 ft.

**Status:** early. Recording real video alongside the camera move is planned.

## Install

**Blender add-on (4.2 or newer)**

Download `blendercam-<version>.zip` from the [latest release](https://github.com/justwaters/blender-cam/releases/latest).
In Blender, open Preferences > Get Extensions, choose Install from Disk in the top-right menu, and pick the zip.
Use the same version of the app and the add-on.

To build it yourself, create a `dist` folder and run:

    blender --command extension build --source-dir addon/blendercam --output-dir dist

**App (iOS or iPadOS 17 or newer)**, with Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen):

    cd ios && xcodegen && open BlenderCam.xcodeproj

Choose your device and run.

## Use

1. In a 3D viewport press N, open the BlenderCam tab and press Start.
2. Scan the code with the app. Both devices must be on the same network.
3. Move.

**Controls**

- **Shutter:** records a take. The timeline runs from the scene start, or from the current frame if you
  choose that in the app's settings.
- **Lens:** tap a focal length, or drag across them to zoom smoothly. Zooms are part of the take.
- **Lock:** keeps the camera in place while it still pans, tilts and rolls. Unlocking carries on from
  there.
- **Movement:** scales how far you travel, from 0.05× for miniatures to 50× for flying over a city. At
  10×, walking 1 ft moves the camera 10 ft. Turning is never scaled. Smoothing steadies the camera, and
  makes it follow a little later.
- **Focus:** tap the picture to focus there. Focus pulls and aperture changes are part of the take. The
  blur shows in Blender's camera view and in renders, but not in the app's live view.
- **Reposition** (the hand): move your place in the scene without walking. Drag to slide, pinch to go
  closer or further, and twist two fingers to turn the scene around what you're touching. Not available
  during a take.
- **Spots:** return to the starting position, or save places in the scene to jump back to. Spots are
  stored in the .blend file.
- **Camera name:** switches between the scene's cameras.
- **Settings:** sound, countdown, grid, level, safe areas, frame shapes, viewport shading and picture
  quality.
- **Settings > Focal Lengths:** choose up to 8 focal lengths for the viewfinder. The app suggests the ones
  that match your device's own cameras, and you can add any length from 12 to 200 mm.

**Takes**

Each take becomes its own camera action with a matching sound strip in the Video Sequencer. Use the
app's take browser to play, star, rename, delete or switch takes, or pick one in the BlenderCam tab. Playing a take stops the device from moving the camera, and turning off
Follow Device lets you scrub or edit it.

The device keeps every take until Blender confirms it. If the connection drops, keep filming: the take
is sent when Blender is back. Sound is saved in a `blendercam_audio` folder next to your .blend file, or
packed into the file if you haven't saved it yet. Takes longer than the scene's frame range don't change
the range.

The live view uses the viewport's shading. Cycles can't be streamed, so use Solid or Material
Preview, or Rendered with EEVEE.

To keep up in heavy scenes, live frames use at most 4 EEVEE samples and no motion blur. Your scene's own
settings, and your renders, don't change. If it's still slow, Solid is the fastest.

The pairing code gives control of the scene camera, so don't share it. Unpair All Devices replaces it.
Every message is
signed, so others on the network can't take over or alter a connection, but motion, video and sound aren't
encrypted, so they could be watched. Use a network you trust, or a VPN.

## Tests

    tests/run.sh [path/to/blender ...]

App unit tests run from Xcode. In the simulator the app fakes a moving device, because ARKit tracking
needs real hardware. The connection format is described in [docs/protocol.md](docs/protocol.md).

## Licenses

The add-on is GPL-3.0-or-later. It includes Project Nayuki's QR Code generator (MIT).
