# BlenderCam protocol, version 4

One TCP connection from the app to the add-on, default port 47800.

Every message is `u32 length (big endian)`, `u8 type`, payload. The length counts the type byte.
Payload numbers are little endian.

| Type | Direction | Payload |
|---|---|---|
| 1 JSON | both | UTF-8 object with a `t` key |
| 2 pose | app → Blender | `f64 time, f32 x y z, f32 qw qx qy qz, f32 lens, f32 focus, f32 f-stop, u8 flags` |
| 3 video | Blender → app | `u32 frame id, f64 time of the pose shown`, then a JPEG |
| 4 ack | app → Blender | empty; sent once a video frame has been decoded |
| 5 chunk | app → Blender | part of a take, up to 60,000 bytes |
| 5 chunk | Blender → app | empty; one chunk was received |
| 6 view | Blender → app | `u32 frame id, f32 spread, u16 width, u16 height`, then a mask as raw deflate |

Poses are in metres in ARKit's gravity-aligned, Y-up world, already rotated for the interface
orientation, and with the movement scale, smoothing and position lock applied. `lens` (mm), `focus`
(metres) and `f-stop` are 0 unless they change with this pose. Pose flags: `1` tracking restarted, continue from the camera's current place;
`2` return to the starting position. `time` is the app's own clock and is only echoed back, which
gives the app its motion-to-picture delay. At most two video frames are unacknowledged at once.

## Pairing

The QR code holds `blendercam://pair?h=<hosts, comma separated>&p=<port>&t=<token>&n=<name>`.

1. Add-on: `{"t":"hello","v":4,"nonce":N1}`
2. App: `{"t":"auth","v":4,"nonce":N2,"mac":M,"device":name}`,
   M = hex HMAC-SHA256(token, `client|N1|N2`)
3. Add-on: `{"t":"welcome","name":name,"mac":M}`, M = HMAC(token, `server|N2|N1`),
   or `{"t":"denied","reason":"token"|"version"}`

Both ends prove they know the token without sending it. The whole handshake has to finish within 5 seconds.

From then on every message ends with a 16-byte signature, counted in its length: the start of
HMAC-SHA256(key, `u64 counter (big endian)`, `u8 type`, payload). Each direction has its own counter from 0
and its own key, HMAC-SHA256(token, `app-messages|N1|N2`) or `blender-messages|N1|N2`. A wrong signature
ends the connection. Traffic is signed but **not encrypted**.

## Green screen

While `person` is on, a view message comes before each video frame with the same frame id. `spread` is the
width of the view per metre of distance. The mask has one byte per pixel from the top left, where 255 means
the scene is nearer than the person. Its size is 0×0 when the person goes in front of everything. The app
removes the green itself, and shows the camera frame taken closest to the video frame's pose time.

## JSON messages after pairing

- App: `{"t":"quality","value":"low"|"medium"|"high"}`, `{"t":"ping"}` (every second),
  `person` (`on`, `distance` in metres or 0 for in front of everything)
- App, ignored during a take except `focus`: `focus` (`x`, `y` from 0 to 1, from the top left), `depth` (`x`, `y`), `dof` (`on`),
  `camera` (`name`), `shading` (`value`), `spot-save`, `spot-go` and `spot-delete` (`id`), `take-play`,
  `take-stop`, `take-use` and `take-delete` (`take`), `take-star` (`take`, `on`), `take-rename` (`take`, `name`)
- Add-on: `state` (problem, camera, lens, dof, fstop, focus in metres, shading), `library` (cameras, spots,
  takes, playing), `focus` (`from` and `to` in metres; the app makes the move so that it gets recorded),
  `depth` (`distance` in metres to what's at that point, `spread`: width of the view per metre of distance, `turn`: how far
  the device's room is turned around Z to fit the scene, in radians),
  `notice` (`text` to show), `{"t":"pong"}`

## Recording

1. App: `{"t":"record","take":id,"from":"start"|"current","time":t}`
2. Add-on, at the first pose no older than `time`: `{"t":"recording","take":id,"header":{...}}`, or
   `{"t":"record-failed","take":id,"reason":text}`. The header says how the app's clock and room map to
   the scene: `time` and `frame` (the same moment), `fps`, `units` per metre, `offset` (4×4, row by row),
   `camera`, `dof`, `lens`, `focus` and `fstop`.
3. App: `{"t":"stop","take":id}`

The app stores the header, every pose message it produced and the sound, then sends them, now or after
reconnecting: `{"t":"take","take":id,"header":{...},"motion":bytes,"audio":bytes,"audioStart":t,"rate":hz,"stride":49}`
followed by the motion and then the audio as chunks, with at most two unconfirmed. Motion is pose payloads
back to back. Audio is mono 16-bit PCM whose first sample was heard at `audioStart`.

With a green screen, `stamps` and `footage` give the sizes of two more parts that follow the audio: when
each movie frame was taken (`f64` each), and the movie. `footageInfo` has `spread`, `turn` (degrees
anticlockwise to make it upright), `strength` of the key and `distance` as in `person`. `color` is the
screen's red, green and blue from 0 to 1, as the camera saw it. It's left out for a green screen.

The add-on answers `{"t":"take-saved","take":id,"name":text}` or `{"t":"take-failed","take":id,"reason":text}`.
Sending a take again is safe: it is recognised by its id.
