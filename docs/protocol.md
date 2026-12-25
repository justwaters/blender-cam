# BlenderCam protocol, version 2

One TCP connection from the app to the add-on, default port 47800.

Every message is `u32 length (big endian)`, `u8 type`, payload. The length counts the type byte.
Payload numbers are little endian.

| Type | Direction | Payload |
|---|---|---|
| 1 JSON | both | UTF-8 object with a `t` key |
| 2 pose | app → Blender | `f64 time, f32 x y z, f32 qw qx qy qz, f32 lens, u8 flags` |
| 3 video | Blender → app | `u32 frame id, f64 time of the pose shown`, then a JPEG |
| 4 ack | app → Blender | empty; sent once a video frame has been decoded |
| 5 chunk | app → Blender | part of a take, up to 60,000 bytes |
| 5 chunk | Blender → app | empty; one chunk was received |

Poses are in metres in ARKit's gravity-aligned, Y-up world, already rotated for the interface
orientation, and with the position lock applied. `lens` is the focal length in mm when it changes with
this pose, otherwise 0. Pose flags: `1` tracking restarted, continue from the camera's current place;
`2` return to the starting position. `time` is the app's own clock and is only echoed back, which
gives the app its motion-to-picture delay. At most two video frames are unacknowledged at once.

## Pairing

The QR code holds `blendercam://pair?h=<hosts, comma separated>&p=<port>&t=<token>&n=<name>`.

1. Add-on: `{"t":"hello","v":2,"nonce":N1}`
2. App: `{"t":"auth","v":2,"nonce":N2,"mac":M,"device":name}`,
   M = hex HMAC-SHA256(token, `client|N1|N2`)
3. Add-on: `{"t":"welcome","name":name,"mac":M}`, M = HMAC(token, `server|N2|N1`),
   or `{"t":"denied","reason":"token"|"version"}`

Both ends prove they know the token without sending it. Traffic after that is **not encrypted**.

## JSON messages after pairing

- App: `{"t":"quality","value":"low"|"medium"|"high"}`, `{"t":"ping"}` (every 2 s)
- Add-on: `{"t":"state","problem":text|null,"camera":name,"lens":mm}`, `{"t":"pong"}`

## Recording

1. App: `{"t":"record","take":id,"from":"start"|"current","time":t}`
2. Add-on, at the first pose no older than `time`: `{"t":"recording","take":id,"header":{...}}`, or
   `{"t":"record-failed","take":id,"reason":text}`. The header says how the app's clock and room map to
   the scene: `time` and `frame` (the same moment), `fps`, `units` per metre, `offset` (4×4, row by row),
   `camera` and `lens`.
3. App: `{"t":"stop","take":id}`

The app stores the header, every pose message it produced and the sound, then sends them, now or after
reconnecting: `{"t":"take","take":id,"header":{...},"motion":bytes,"audio":bytes,"audioStart":t,"rate":hz}`
followed by the motion and then the audio as chunks, with at most two unconfirmed. Motion is pose payloads
back to back. Audio is mono 16-bit PCM whose first sample was heard at `audioStart`.

The add-on answers `{"t":"take-saved","take":id,"name":text}` or `{"t":"take-failed","take":id,"reason":text}`.
Sending a take again is safe: it is recognised by its id.
