# SPDX-License-Identifier: GPL-3.0-or-later
"""Main-thread side: applies poses to the scene camera and captures the live view."""
import json
import os
import secrets
import socket
import time
import traceback
from contextlib import contextmanager
from urllib.parse import urlencode

import bpy
import gpu
import numpy as np
from mathutils import Matrix, Vector

from . import motion, person, protocol as P, takes
from .server import Server, lan_addresses

PORT = 47800
TICK = 1 / 120
LIVE_SAMPLES = 4  # EEVEE viewport samples per live frame.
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
    return space.shading.type != "RENDERED" or streams_rendered(scene)


def streams_rendered(scene):
    return scene.render.engine.startswith(("BLENDER_EEVEE", "BLENDER_WORKBENCH"))


@contextmanager
def fast_preview(scene):
    """Cheap settings for one live frame. The scene keeps its own, so saving and rendering aren't affected.

    EEVEE spends all its viewport samples on every new camera position, and motion blur smears a
    handheld view."""
    render, eevee = scene.render, scene.eevee
    samples, blur = eevee.taa_samples, render.use_motion_blur
    cheap = min(samples or LIVE_SAMPLES, LIVE_SAMPLES)  # 0 means no limit.
    try:
        if samples != cheap:
            eevee.taa_samples = cheap
        if blur:
            render.use_motion_blur = False
        yield
    finally:
        if samples != cheap:
            eevee.taa_samples = samples
        if blur:
            render.use_motion_blur = True


class Silhouette:
    """Draws objects black on white, for telling what's nearer than the person.

    Changing a viewport's shading makes Blender redraw all of its window, so this borrows a viewport from a
    workspace that isn't on screen and leaves it set up while someone is being filmed. Without one, it
    has to switch the visible viewport back and forth for every frame."""

    LOOK = {"light": "FLAT", "color_type": "SINGLE", "single_color": (0, 0, 0), "background_type": "VIEWPORT",
            "background_color": (1, 1, 1), "show_xray": False, "show_cavity": False, "show_shadows": False,
            "show_object_outline": False}

    def __init__(self):
        self.screen = None  # By name, because pointers to screens don't survive opening a file.
        self.kept = None

    @staticmethod
    def _viewport(screen):
        return next((a.spaces.active for a in screen.areas if a.type == "VIEW_3D"), None) if screen else None

    def _borrow(self):
        visible = {w.screen.name for w in bpy.context.window_manager.windows}
        if self.screen and self.screen not in visible:
            space = self._viewport(bpy.data.screens.get(self.screen))
            if space:
                return space
        self.give_back()
        for screen in bpy.data.screens:
            space = self._viewport(screen)
            if space and screen.name not in visible and not space.local_view:
                self.screen = screen.name
                self.kept = self._apply(space), space.overlay.show_overlays
                space.overlay.show_overlays = False
                return space
        return None

    def _apply(self, space):
        shading = space.shading
        kind = shading.type
        shading.type = "SOLID"  # Some of the others can only be set in Solid.
        kept = {}
        for key, value in self.LOOK.items():
            old = getattr(shading, key)
            kept[key] = tuple(old) if isinstance(value, tuple) else old
            setattr(shading, key, value)
        return kind, kept

    @staticmethod
    def _restore(space, kept):
        kind, values = kept
        for key, value in values.items():
            setattr(space.shading, key, value)
        space.shading.type = kind

    def give_back(self):
        """Also called before saving, so the file never contains the borrowed look."""
        space = self._viewport(bpy.data.screens.get(self.screen)) if self.screen else None
        if space and self.kept:
            self._restore(space, self.kept[0])
            space.overlay.show_overlays = self.kept[1]
        self.screen = self.kept = None

    def draw(self, offscreen, scene, view_layer, space, region, view, projection):
        borrowed = self._borrow()
        kept = None if borrowed else self._apply(space)
        try:
            offscreen.draw_view3d(scene, view_layer, borrowed or space, region, view, projection)
        finally:
            if kept:
                self._restore(space, kept)


def cut_off(projection, near, far):
    """The same view, without anything further than `far`."""
    result = projection.copy()
    result[2][2] = -(far + near) / (far - near)
    result[2][3] = -2 * far * near / (far - near)
    return result


def is_playing():
    return any(w.screen.is_animation_playing for w in bpy.context.window_manager.windows)


def set_optics(data, optics, units):
    lens, focus, fstop = optics
    if lens and abs(data.lens - lens) > 1e-4:
        data.lens = max(1, min(5000, lens))
    if focus and abs(data.dof.focus_distance - focus * units) > 1e-5:
        data.dof.focus_distance = focus * units
    if fstop and abs(data.dof.aperture_fstop - fstop) > 1e-4:
        data.dof.aperture_fstop = max(0.1, min(128, fstop))


def focus_distance(scene, camera, x, y):
    """Distance along the view to what's at a point of the picture. x and y run 0-1 from the top left."""
    top_right, _, bottom_left, top_left = camera.data.view_frame(scene=scene)
    point = top_left + (top_right - top_left) * x + (bottom_left - top_left) * y
    matrix = camera.matrix_world.normalized()
    if camera.data.type == "ORTHO":
        origin, direction = matrix @ Vector((point.x, point.y, 0)), matrix.to_3x3() @ Vector((0, 0, -1))
    else:
        origin, direction = matrix.translation, matrix.to_3x3() @ point
    direction.normalize()
    layer = bpy.context.window_manager.windows[0].view_layer
    hit, location, *_ = scene.ray_cast(layer.depsgraph, origin + direction * camera.data.clip_start, direction)
    return -(matrix.inverted() @ location).z if hit else None


def load_spots(scene):
    """Kept in the scene, so they're saved with the .blend."""
    try:
        return json.loads(scene.get("blendercam_spots", "[]"))
    except ValueError:
        return []


def save_spots(scene, spots):
    scene["blendercam_spots"] = json.dumps(spots)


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
        self.start_matrices = {}  # Where each camera was when the device first took it over
        self.playing = None
        self.silhouette = Silhouette()
        self._reset(None)
        bpy.app.handlers.save_pre.append(self._before_save)
        bpy.app.timers.register(self.tick, persistent=True)

    def _reset(self, client):
        if self.client:
            while self.client.uploads:  # The app sends these again when it reconnects.
                self.client.uploads.popleft().discard()
        self.client = client
        self.aligner = motion.Aligner()
        self.jump = None  # Move the camera here at the next pose
        self.library = None
        self.next_library = 0.0
        self.recording = None  # {"take", "optics", "after"}, plus the header once the first pose arrives
        self.quality = "medium"
        self.pending = None  # A frame that was drawn but not read back yet.
        self.frame_id = 0
        self.pose_time = 0.0
        self.state = None
        self.problem = None
        self.next_frame = 0.0
        self.silhouette.give_back()
        self.person = None  # While the app films someone: how far away they are, or 0 for in front
        self.cover = None  # Offscreen for what's nearer than the person
        self.offscreen = None  # Freed by Blender when the last reference goes.

    def _before_save(self, *_):
        self.silhouette.give_back()

    @property
    def device(self):
        return self.client.device if self.client else None

    def stop(self):
        self.running = False
        if self.playing:
            self._stop_playback()
        self._show_person(always=True)
        if bpy.app.timers.is_registered(self.tick):
            bpy.app.timers.unregister(self.tick)
        self.server.stop()
        if self._before_save in bpy.app.handlers.save_pre:
            bpy.app.handlers.save_pre.remove(self._before_save)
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
            self._watch_playback()
            self._show_person()
            self._apply_poses(client)
            if client.uploads and not self.recording:
                self._save_take(client, client.uploads.popleft())
            self._send_library(client)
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
            elif event.get("t") == "person":
                self.person = max(0.0, float(event.get("distance") or 0)) if event.get("on") else None
                if not self.person:
                    self.silhouette.give_back()
            elif event.get("t") == "record" and self.recording is None:
                self._begin(client, event)
            elif event.get("t") == "stop" and self.recording:
                header = self.recording.get("header")
                self.recording = None
                if header:
                    bpy.context.scene.frame_set(header["frame"])
                redraw_panels()
            elif self.recording is None or event.get("t") == "focus":
                try:
                    self._command(client, event)
                except ValueError as error:
                    self.notify(client, str(error))
                self.next_library = 0

    def notify(self, client, text):
        self.server.send_json(client, {"t": "notice", "text": text})

    def _command(self, client, event):
        """Other requests from the app. During a take only focus is allowed, since the rest would spoil it."""
        scene, kind = bpy.context.scene, event.get("t")
        camera = scene.camera
        if kind == "camera":
            chosen = scene.objects.get(str(event.get("name")))
            if chosen is None or chosen.type != "CAMERA":
                raise ValueError("That camera is gone")
            self._stop_playback()
            scene.camera = chosen
        elif kind == "shading" and event.get("value") in ("SOLID", "MATERIAL", "RENDERED"):
            viewport = find_viewport()
            if viewport is None:
                raise ValueError("Open a 3D viewport in Blender")
            if event["value"] == "RENDERED" and not streams_rendered(scene):
                raise ValueError("Cycles can't be shown live. Material Preview is the closest look")
            viewport[1].shading.type = event["value"]
        elif kind.startswith("take-"):
            action = takes.find(event.get("take"))
            if action is None:
                raise ValueError("That take is no longer in this file")
            self._take_command(kind, action, event)
        elif camera is None or camera.type != "CAMERA":
            raise ValueError("The scene has no active camera")
        elif kind == "focus":
            distance = focus_distance(scene, camera, float(event["x"]), float(event["y"]))
            if distance is None:
                raise ValueError("Nothing there to focus on")
            units = 1 / scene.unit_settings.scale_length
            dof = camera.data.dof
            reply = {"t": "focus", "to": distance / units,
                     "from": dof.focus_distance / units if dof.use_dof and not dof.focus_object else 0}
            dof.focus_object = None
            dof.use_dof = True
            self.server.send_json(client, reply)  # The app moves the focus, so a pull gets recorded.
        elif kind == "depth":  # Lets the scene follow the user's fingers while they reposition it.
            frame = camera.data.view_frame(scene=scene)
            distance = focus_distance(scene, camera, float(event["x"]), float(event["y"]))
            offset = self.aligner.offset
            self.server.send_json(client, {
                "t": "depth", "turn": offset.to_euler().z if offset else 0, "spread": (frame[0] - frame[3]).length / max(1e-6, -frame[0].z),
                "distance": (distance or camera.data.dof.focus_distance) * scene.unit_settings.scale_length})
        elif kind == "dof":
            camera.data.dof.use_dof = bool(event.get("on"))
        elif kind == "spot-save":
            spots = load_spots(scene)
            number = max((s["id"] for s in spots), default=0) + 1
            spots.append({"id": number, "name": f"Spot {number}", "lens": camera.data.lens,
                          "matrix": [v for row in camera.matrix_world.normalized() for v in row]})
            save_spots(scene, spots)
        elif kind == "spot-delete":
            save_spots(scene, [s for s in load_spots(scene) if s["id"] != event.get("id")])
        elif kind == "spot-go":
            spot = next((s for s in load_spots(scene) if s["id"] == event.get("id")), None)
            if spot is None:
                raise ValueError("That spot is no longer in this file")
            self._stop_playback()
            self.follow = True
            self.jump = Matrix([spot["matrix"][i:i + 4] for i in range(0, 16, 4)])
            camera.data.lens = spot["lens"]

    def _take_command(self, kind, action, event):
        scene = bpy.context.scene
        if kind == "take-stop":
            self._stop_playback()
        elif kind == "take-play":
            self._stop_playback()
            takes.activate(scene, action)
            self._play(scene, action)
        elif kind == "take-use":
            self._stop_playback()
            takes.activate(scene, action)
            scene.frame_set(action["blendercam_start"])
        elif kind == "take-star":
            action["blendercam_star"] = bool(event.get("on"))
        elif kind == "take-rename":
            takes.rename(scene, action, event.get("name", ""))
            self._push_undo("Rename Take")
        elif kind == "take-delete":
            self._stop_playback()
            takes.delete(scene, action)
            self._push_undo("Delete Take")
        redraw_panels()

    # Playing a take for the app. Blender plays the preview range, so the sound is in sync.

    def _play(self, scene, action):
        first, last = (int(round(v)) for v in action.frame_range)
        self.playing = {"take": action[takes.KEY], "last": last, "frame": first, "scene": scene.name,
                        "restore": (scene.use_preview_range, scene.frame_preview_start,
                                    scene.frame_preview_end, scene.sync_mode)}
        scene.use_preview_range = True
        scene.frame_preview_start, scene.frame_preview_end = first, max(first + 1, last)
        scene.sync_mode = "AUDIO_SYNC"
        scene.frame_set(first)
        with bpy.context.temp_override(window=bpy.context.window_manager.windows[0]):
            bpy.ops.screen.animation_play()

    def _watch_playback(self):
        if self.playing:
            frame = bpy.context.scene.frame_current
            if not is_playing() or frame >= self.playing["last"] or frame < self.playing["frame"]:
                self._stop_playback()
            else:
                self.playing["frame"] = frame

    def _stop_playback(self):
        for window in bpy.context.window_manager.windows:
            if window.screen.is_animation_playing:
                with bpy.context.temp_override(window=window):
                    bpy.ops.screen.animation_cancel(restore_frame=False)
        playing, self.playing = self.playing, None
        scene = playing and bpy.data.scenes.get(playing["scene"])
        if scene:
            use, first, last, sync = playing["restore"]
            scene.frame_preview_start, scene.frame_preview_end = first, last
            scene.use_preview_range = use
            scene.sync_mode = sync
        self.next_library = 0

    def _send_library(self, client):
        """Things that change rarely, checked a few times a second."""
        now = time.perf_counter()
        if now < self.next_library:
            return
        self.next_library = now + 0.3
        scene = bpy.context.scene
        used = scene.camera and scene.camera.animation_data and scene.camera.animation_data.action
        library = {
            "t": "library",
            "cameras": sorted(o.name for o in scene.objects if o.type == "CAMERA")[:50],
            "spots": [{"id": s["id"], "name": s["name"]} for s in load_spots(scene)],
            "playing": self.playing["take"] if self.playing else None,
            "takes": [{"id": a[takes.KEY], "name": a.name, "seconds": round(a["blendercam_seconds"], 1),
                       "star": bool(a.get("blendercam_star")), "used": a == used}
                      for a in takes.all_takes()[:200]]}
        if library != self.library:
            self.library = library
            self.server.send_json(client, library)

    # Recording. The app keeps the real copy of a take and sends it afterwards. While it runs,
    # this only moves the timeline along with the app's clock and notes how the two line up.

    def _begin(self, client, event):
        scene = bpy.context.scene
        if scene.camera is None or scene.camera.type != "CAMERA":
            self.server.send_json(client, {"t": "record-failed", "take": event.get("take"),
                                           "reason": "The scene has no active camera"})
            return
        self._stop_playback()
        self.follow = True
        data, units = scene.camera.data, 1 / scene.unit_settings.scale_length
        dof = data.dof.use_dof
        optics = [data.lens, data.dof.focus_distance / units if dof and not data.dof.focus_object else 0,
                  data.dof.aperture_fstop if dof else 0]
        if event.get("from") != "current":
            scene.frame_set(scene.frame_start)
        self.recording = {"take": event.get("take"), "optics": optics, "dof": dof,
                          "after": float(event.get("time", 0))}
        redraw_panels()

    def _start_clock(self, client, stamp, units):
        scene = bpy.context.scene
        header = {
            "time": stamp, "frame": scene.frame_current,
            "fps": scene.render.fps / scene.render.fps_base, "units": units,
            "offset": [v for row in self.aligner.offset for v in row],
            "camera": scene.camera.name, "dof": self.recording["dof"],
            **dict(zip(takes.OPTICS, self.recording["optics"]))}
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

    def _show_person(self, always=False):
        """A take's card would block the view of the next shot, and Solid can't show it as footage."""
        scene = bpy.context.scene
        camera = scene.camera
        if camera is None or not person.cards(scene):
            return
        action = camera.animation_data and camera.animation_data.action
        viewport = find_viewport()
        person.show(scene, action.get(takes.KEY) if action else None, always or bool(
            self.reviewing(camera) and viewport and viewport[1].shading.type != "SOLID"))

    def reviewing(self, camera):
        """Playing back a take: the device must not override it."""
        if self.recording:
            return False
        action = camera.animation_data and camera.animation_data.action
        return not self.follow or bool(action and takes.KEY in action and is_playing())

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
            self.start_matrices.setdefault(camera.name, camera.matrix_world.copy())
            self.aligner.offset = None
        if self.reviewing(camera):
            if any(values[11] & P.FLAG_REALIGN for values in poses):
                self.aligner.offset = None
            self.pose_time = poses[-1][0]
            return
        result, changed = None, [0, 0, 0]
        for values in poses:
            stamp, flags = values[0], values[11]
            pose = motion.pose_matrix(*values[1:8])
            if self.jump:
                self.aligner.align(self.jump, pose, units)
                self.jump = None
            elif flags & P.FLAG_RECENTER:
                self.aligner.align(self.start_matrices[camera.name], pose, units)
            elif flags & P.FLAG_REALIGN or self.aligner.offset is None:
                self.aligner.align(result or camera.matrix_world, pose, units)
            result = self.aligner.apply(pose, units)
            changed = [new or old for new, old in zip(values[8:11], changed)]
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
            # Changing frame replays an earlier take on this camera, so put the optics back too.
            changed = [new or old for new, old in zip(changed, self.recording["optics"])]
            self.recording["optics"] = changed
        set_optics(camera.data, changed, units)
        location, rotation, _ = result.decompose()
        camera.matrix_world = Matrix.LocRotScale(
            location, rotation, camera.matrix_world.to_scale())

    def _send_state(self, problem, scene=None):
        state = {"t": "state", "problem": problem}
        if scene and scene.camera:
            data = scene.camera.data
            state.update(camera=scene.camera.name)
            if scene.camera.type == "CAMERA":
                state.update(lens=round(data.lens, 2), dof=data.dof.use_dof,
                             fstop=round(data.dof.aperture_fstop, 2),
                             focus=round(data.dof.focus_distance * scene.unit_settings.scale_length, 2))
            viewport = find_viewport()
            if viewport:
                state.update(shading=viewport[1].shading.type)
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
        if now < self.next_frame:
            return
        if self.pending:
            self._collect(client)
        if problem or not self.server.can_send_frame():
            return

        window, space, region = viewport
        view_layer = window.view_layer
        long_edge, jpeg_quality = QUALITY[self.quality]
        width, height = frame_size(scene, long_edge)
        if self.offscreen is None or (self.offscreen.width, self.offscreen.height) != (width, height):
            self.offscreen = gpu.types.GPUOffScreen(width, height)
        overlays = space.overlay.show_overlays
        if overlays:
            space.overlay.show_overlays = False
        try:
            with fast_preview(scene):
                view_layer.update()
                view = camera.matrix_world.normalized().inverted()
                projection = camera.calc_matrix_camera(view_layer.depsgraph, x=width, y=height)
                self.offscreen.draw_view3d(scene, view_layer, space, region, view, projection,
                                           do_color_management=True)
                filmed = self._draw_cover(scene, view_layer, space, region, view, projection)
        finally:
            if overlays:
                space.overlay.show_overlays = True
        self.pending = (self.pose_time, jpeg_quality, filmed)
        # Collecting a Solid frame on a later tick lets the GPU work while Blender draws its own
        # window, for about 60% more frames. EEVEE frames would only arrive later.
        if space.shading.type != "SOLID":
            self._collect(client)
        spent = time.perf_counter() - now
        # Leave Blender time to draw its own window and react to input.
        self.next_frame = now + spent + max(0.008, spent / 4)

    def _draw_cover(self, scene, view_layer, space, region, view, projection):
        """Returns (view width per metre, whether there's a silhouette of what's nearer than the person)."""
        if self.person is None:
            return None
        spread = 2 / projection[0][0]
        data = scene.camera.data
        near = data.clip_start
        far = self.person / scene.unit_settings.scale_length
        if far <= near or data.type != "PERSP":
            return spread, False
        size = self.offscreen.width // 2, self.offscreen.height // 2
        if self.cover is None or (self.cover.width, self.cover.height) != size:
            self.cover = gpu.types.GPUOffScreen(*size)
        self.silhouette.draw(self.cover, scene, view_layer, space, region, view, cut_off(projection, near, far))
        return spread, True

    @staticmethod
    def _read(offscreen):
        width, height = offscreen.width, offscreen.height
        with offscreen.bind():
            buffer = gpu.state.active_framebuffer_get().read_color(
                0, 0, width, height, 4, 0, "UBYTE")
        buffer.dimensions = width * height * 4
        return np.array(buffer, dtype=np.uint8).reshape(height, width, 4)

    def _collect(self, client):
        (stamp, jpeg_quality, filmed), self.pending = self.pending, None
        pixels = self._read(self.offscreen)
        if filmed:
            filmed = filmed[0], 255 - self._read(self.cover)[..., 0] if filmed[1] else None
        self.frame_id = (self.frame_id + 1) & 0xFFFFFFFF
        self.server.send_frame(client, pixels, jpeg_quality, self.frame_id, stamp, filmed)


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
