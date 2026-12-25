# SPDX-License-Identifier: GPL-3.0-or-later
"""Main-thread side: applies poses to the scene camera and captures the live view."""
import os
import secrets
import socket
import time
import traceback
from urllib.parse import urlencode

import bpy
import gpu
import numpy as np
from mathutils import Matrix

from . import motion, protocol as P, takes
from .server import Server, lan_addresses

PORT = 47800
TICK = 1 / 120
QUALITY = {"low": (640, 60), "medium": (960, 70), "high": (1280, 80)}


def token_path():
    return os.path.join(bpy.utils.extension_path_user(__package__, create=True), "token")


def load_token(renew=False):
    path = token_path()
    if not renew:
        try:
            with open(path, encoding="ascii") as f:
                token = f.read().strip()
            if len(token) >= 32:
                return token
        except OSError:
            pass
    token = secrets.token_hex(16)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="ascii") as f:
        f.write(token)
    return token


def frame_size(scene, long_edge):
    render = scene.render
    width = render.resolution_x * render.pixel_aspect_x
    height = render.resolution_y * render.pixel_aspect_y
    scale = long_edge / max(width, height)
    return tuple(max(16, round(v * scale / 2) * 2) for v in (width, height))


def can_stream(space, scene):
    """Cycles draws offscreen as black, and swapping shading per frame makes it restart each time."""
    return space.shading.type != "RENDERED" or scene.render.engine.startswith(
        ("BLENDER_EEVEE", "BLENDER_WORKBENCH"))


def find_viewport():
    """A viewport whose look can be streamed, or failing that any viewport."""
    fallback = None
    for window in bpy.context.window_manager.windows:
        for area in window.screen.areas:
            if area.type == "VIEW_3D":
                region = next((r for r in area.regions if r.type == "WINDOW"), None)
                if region:
                    found = window, area.spaces.active, region
                    if can_stream(found[1], window.scene):
                        return found
                    fallback = fallback or found
    return fallback


class Session:
    def __init__(self, port=PORT):
        self.server = Server(load_token(), socket.gethostname().split(".")[0], port)
        self.server.start()
        self.pair_url = "blendercam://pair?" + urlencode({
            "h": ",".join(lan_addresses()), "p": self.server.port,
            "t": self.server.token, "n": self.server.name})
        self.running = True
        self.follow = True
        self.client = None
        self.camera_name = None
        self.start_matrix = None
        self._reset(None)
        bpy.app.timers.register(self.tick, persistent=True)

    def _reset(self, client):
        if self.client:
            while self.client.uploads:  # The app sends these again when it reconnects.
                self.client.uploads.popleft().discard()
        self.client = client
        self.aligner = motion.Aligner()
        self.recording = None  # {"take", "lens", "after"}, plus the header once the first pose arrives
        self.quality = "medium"
        self.frame_id = 0
        self.pose_time = 0.0
        self.state = None
        self.problem = None
        self.next_frame = 0.0
        self.offscreen = None  # Freed by Blender when the last reference goes.

    @property
    def device(self):
        return self.client.device if self.client else None

    def stop(self):
        self.running = False
        if bpy.app.timers.is_registered(self.tick):
            bpy.app.timers.unregister(self.tick)
        self.server.stop()
        self._reset(None)

    def tick(self):
        if not self.running:
            return None
        try:
            client = self.server.client
            if client is not self.client:
                self._reset(client)
                redraw_panels()
            if client is None:
                return 0.1
            # Blender's data must not change while a render is reading it.
            if bpy.app.is_job_running("RENDER"):
                client.poses.clear()
                self._send_state("Blender is rendering")
                return 0.1
            self._handle_events(client)
            self._apply_poses(client)
            if client.uploads and not self.recording:
                self._save_take(client, client.uploads.popleft())
            self._stream(client)
        except Exception:
            traceback.print_exc()
            return 0.5  # Keep going, without flooding the console.
        return TICK

    def _handle_events(self, client):
        while client.events:
            event = client.events.popleft()
            if event.get("t") == "quality" and event.get("value") in QUALITY:
                self.quality = event["value"]
            elif event.get("t") == "record" and self.recording is None:
                self._begin(client, event)
            elif event.get("t") == "stop" and self.recording:
                header = self.recording.get("header")
                self.recording = None
                if header:
                    bpy.context.scene.frame_set(header["frame"])
                redraw_panels()

    # Recording. The app keeps the real copy of a take and sends it afterwards. While it runs,
    # this only moves the timeline along with the app's clock and notes how the two line up.

    def _begin(self, client, event):
        scene = bpy.context.scene
        if scene.camera is None or scene.camera.type != "CAMERA":
            self.server.send_json(client, {"t": "record-failed", "take": event.get("take"),
                                           "reason": "The scene has no active camera"})
            return
        for window in bpy.context.window_manager.windows:
            if window.screen.is_animation_playing:
                with bpy.context.temp_override(window=window):
                    bpy.ops.screen.animation_cancel(restore_frame=False)
        self.follow = True
        lens = scene.camera.data.lens
        if event.get("from") != "current":
            scene.frame_set(scene.frame_start)
        self.recording = {"take": event.get("take"), "lens": lens,
                          "after": float(event.get("time", 0))}
        redraw_panels()

    def _start_clock(self, client, stamp, units):
        scene = bpy.context.scene
        header = {
            "time": stamp, "frame": scene.frame_current,
            "fps": scene.render.fps / scene.render.fps_base, "units": units,
            "offset": [v for row in self.aligner.offset for v in row],
            "camera": scene.camera.name, "lens": self.recording["lens"]}
        self.recording["header"] = header
        self.server.send_json(client, {"t": "recording", "take": self.recording["take"], "header": header})

    def _save_take(self, client, upload):
        scene = bpy.context.scene
        reply = {"t": "take-saved", "take": upload.take}
        frame = scene.frame_current
        try:
            action = takes.build(scene, upload)
            reply["name"] = action.name
            frame = action["blendercam_start"]
            self._push_undo("Record " + action.name)
        except Exception as error:
            if not isinstance(error, ValueError):
                traceback.print_exc()
            reply = {"t": "take-failed", "take": upload.take,
                     "reason": str(error) or type(error).__name__}
        finally:
            upload.discard()
            scene.frame_set(frame)
        self.server.send_json(client, reply)
        redraw_panels()

    def _push_undo(self, message):
        window = bpy.context.window_manager.windows[0]
        with bpy.context.temp_override(window=window):
            if bpy.ops.ed.undo_push.poll():
                bpy.ops.ed.undo_push(message=message)

    def reviewing(self, camera):
        """Playing back a take: the device must not override it."""
        if self.recording:
            return False
        action = camera.animation_data and camera.animation_data.action
        return not self.follow or bool(action and takes.KEY in action and any(
            w.screen.is_animation_playing for w in bpy.context.window_manager.windows))

    def _apply_poses(self, client):
        poses = []
        while client.poses:
            poses.append(client.poses.popleft())
        camera = bpy.context.scene.camera
        if camera is None or not poses:
            return
        units = 1 / bpy.context.scene.unit_settings.scale_length
        if camera.name != self.camera_name:
            self.camera_name = camera.name
            self.start_matrix = camera.matrix_world.copy()
            self.aligner.offset = None
        if self.reviewing(camera):
            if any(values[9] & P.FLAG_REALIGN for values in poses):
                self.aligner.offset = None
            self.pose_time = poses[-1][0]
            return
        result, lens = None, 0
        for values in poses:
            stamp, flags = values[0], values[9]
            pose = motion.pose_matrix(*values[1:8])
            if flags & P.FLAG_RECENTER:
                self.aligner.align(self.start_matrix, pose, units)
            elif flags & P.FLAG_REALIGN or self.aligner.offset is None:
                self.aligner.align(result or camera.matrix_world, pose, units)
            result = self.aligner.apply(pose, units)
            lens = values[8] or lens
            self.pose_time = stamp
            # Poses queued from before the button was pressed aren't part of the take.
            if self.recording and "header" not in self.recording and stamp >= self.recording["after"]:
                self._start_clock(client, stamp, units)
        if self.recording and "header" in self.recording:
            header = self.recording["header"]
            scene = bpy.context.scene
            frame = header["frame"] + int((self.pose_time - header["time"]) * header["fps"])
            if frame != scene.frame_current:
                scene.frame_set(frame)
            # Changing frame replays an earlier take on this camera, so put the lens back too.
            lens = self.recording["lens"] = lens or self.recording["lens"]
        if lens and abs(camera.data.lens - lens) > 1e-4:
            camera.data.lens = max(1, min(5000, lens))
        location, rotation, _ = result.decompose()
        camera.matrix_world = Matrix.LocRotScale(
            location, rotation, camera.matrix_world.to_scale())

    def _send_state(self, problem, scene=None):
        state = {"t": "state", "problem": problem}
        if scene and scene.camera:
            state.update(camera=scene.camera.name, lens=round(scene.camera.data.lens, 2))
        if state != self.state:
            self.state = state
            self.problem = problem
            self.server.send_json(self.client, state)
            redraw_panels()

    def _stream(self, client):
        scene = bpy.context.scene
        camera = scene.camera
        viewport = find_viewport()
        problem = None
        if camera is None or camera.type != "CAMERA":
            problem = "The scene has no active camera"
        elif viewport is None:
            problem = "Open a 3D viewport in Blender"
        elif not can_stream(viewport[1], scene):
            problem = "Cycles can't be streamed. Switch the Blender viewport to Material Preview"
        self._send_state(problem, scene)
        now = time.perf_counter()
        if problem or now < self.next_frame or not self.server.can_send_frame():
            return

        window, space, region = viewport
        view_layer = window.view_layer
        long_edge, jpeg_quality = QUALITY[self.quality]
        width, height = frame_size(scene, long_edge)
        if self.offscreen is None or (self.offscreen.width, self.offscreen.height) != (width, height):
            self.offscreen = gpu.types.GPUOffScreen(width, height)
        view_layer.update()
        depsgraph = view_layer.depsgraph
        view = camera.matrix_world.normalized().inverted()
        projection = camera.calc_matrix_camera(depsgraph, x=width, y=height)
        overlays = space.overlay.show_overlays
        if overlays:
            space.overlay.show_overlays = False
        try:
            self.offscreen.draw_view3d(scene, view_layer, space, region, view, projection,
                                       do_color_management=True)
        finally:
            if overlays:
                space.overlay.show_overlays = True
        with self.offscreen.bind():
            buffer = gpu.state.active_framebuffer_get().read_color(
                0, 0, width, height, 4, 0, "UBYTE")
        buffer.dimensions = width * height * 4
        pixels = np.array(buffer, dtype=np.uint8).reshape(height, width, 4)
        self.frame_id = (self.frame_id + 1) & 0xFFFFFFFF
        self.server.send_frame(client, pixels, jpeg_quality, self.frame_id, self.pose_time)
        # Leave Blender at least as much time as the capture took, so its UI stays usable.
        spent = time.perf_counter() - now
        self.next_frame = now + max(1 / 60, spent * 2)


def redraw_panels():
    for window in bpy.context.window_manager.windows:
        for area in window.screen.areas:
            if area.type == "VIEW_3D":
                for region in area.regions:
                    if region.type == "UI":
                        region.tag_redraw()


current = None


def start(port=PORT):
    global current
    if current is None:
        current = Session(port)
    return current


def stop():
    global current
    if current:
        current.stop()
        current = None
