# SPDX-License-Identifier: GPL-3.0-or-later
"""Turns recordings sent by the app into camera actions and synced audio."""
import os
import re
import tempfile
import wave
from dataclasses import dataclass, field

import bpy
import numpy as np
from mathutils import Matrix

from . import motion, person, protocol as P

KEY = "blendercam_take"  # Custom property marking the actions and strips that belong to a take.
SAMPLE = np.dtype([("time", "<f8"), ("pos", "<f4", 3), ("rot", "<f4", 4), ("lens", "<f4"),
                   ("focus", "<f4"), ("fstop", "<f4"), ("flags", "u1")])
# What app 0.2 recorded, in case a take was still waiting to be sent when the app was updated.
SAMPLE_V2 = np.dtype([("time", "<f8"), ("pos", "<f4", 3), ("rot", "<f4", 4), ("lens", "<f4"), ("flags", "u1")])
OPTICS = ("lens", "focus", "fstop")


@dataclass
class Upload:
    """A finished transfer. The files are temporary and belong to whoever holds this."""
    take: str
    header: dict
    motion_path: str
    audio_path: str
    audio_start: float
    audio_rate: int
    stride: int = 0
    stamps_path: str = ""  # When each frame of the footage was taken
    footage_path: str = ""
    footage: dict = field(default_factory=dict)

    def discard(self):
        for path in filter(None, (self.motion_path, self.audio_path, self.stamps_path, self.footage_path)):
            try:
                os.remove(path)
            except OSError:
                pass


# Existing takes

def all_takes():
    """Camera actions made from takes, newest first."""
    found = [a for a in bpy.data.actions if KEY in a and a.get("blendercam_kind") == "camera"]
    return sorted(found, key=lambda a: a.name, reverse=True)


def find(take):
    return next((a for a in all_takes() if a[KEY] == take), None)


def next_name():
    used = [a.get("blendercam_number", 0) for a in bpy.data.actions]  # Survives renaming.
    used += [int(m[1]) for a in bpy.data.actions if (m := re.match(r"Take (\d+)", a.name))]
    return f"Take {max(used, default=0) + 1:03d}"


def assign(owner, action):
    data = owner.animation_data or owner.animation_data_create()
    data.action = action
    if hasattr(action, "slots") and action.slots:
        data.action_slot = action.slots[0]


def activate(scene, action):
    """Put a take on its camera, and let only its audio be heard."""
    camera = scene.objects.get(action.get("blendercam_camera", "")) or scene.camera
    if camera is None or camera.type != "CAMERA":
        raise ValueError("The scene has no active camera")
    camera.rotation_mode = action["blendercam_rotation_mode"]
    assign(camera, action)
    lens = lens_action(action)
    if lens:
        assign(camera.data, lens)
    if "blendercam_dof" in action:
        camera.data.dof.use_dof = bool(action["blendercam_dof"])
        if action["blendercam_dof"]:
            camera.data.dof.focus_object = None
    for strip in strips(scene):
        if KEY in strip:
            strip.mute = strip[KEY] != action[KEY]
    person.show(scene, action[KEY])


def lens_action(action):
    return next((a for a in bpy.data.actions
                 if a.get(KEY) == action[KEY] and a.get("blendercam_kind") == "lens"), None)


def rename(scene, action, name):
    name = " ".join(str(name).split())[:50]
    if not name:
        return
    lens = lens_action(action)
    action.name = name
    if lens:
        lens.name = action.name + " Lens"
    for strip in strips(scene):
        if strip.get(KEY) == action[KEY]:
            strip.name = action.name
    for card in person.cards(scene):
        if card.get(KEY) == action[KEY]:
            card.name = action.name + " Person"


def delete(scene, action):
    """Removes a take from the .blend. Its sound and footage stay on disk, so undo can bring it back."""
    for strip in [s for s in strips(scene) if s.get(KEY) == action[KEY]]:
        strips(scene).remove(strip)
    person.delete(scene, action[KEY])
    lens = lens_action(action)
    if lens:
        bpy.data.actions.remove(lens)
    bpy.data.actions.remove(action)


def strips(scene, create=False):
    editor = scene.sequence_editor
    if editor is None:
        if not create:
            return ()
        editor = scene.sequence_editor_create()
    return editor.strips if hasattr(editor, "strips") else editor.sequences  # Before 4.4


# Building

def new_curves(name, owner, id_type, channels, frames):
    """channels: [(data path, index, values)]. Hides the change to slotted actions in 4.4."""
    action = bpy.data.actions.new(name)
    action.use_fake_user = True
    if hasattr(action, "slots"):
        slot = action.slots.new(id_type=id_type, name=owner.name)
        strip = action.layers.new("Layer").strips.new(type="KEYFRAME")
        curves = strip.channelbag(slot, ensure=True).fcurves
    else:
        action.id_root = id_type
        curves = action.fcurves
    for path, index, values in channels:
        curve = curves.new(path, index=index)
        curve.keyframe_points.add(len(frames))
        curve.keyframe_points.foreach_set("co", np.column_stack((frames, values)).astype(np.float32).ravel())
        curve.keyframe_points.foreach_set("interpolation", np.ones(len(frames), dtype=np.int32))  # Linear
        curve.update()
    return action


def replay(samples, header):
    """World matrix and optics for every sample, applying restarts the way the live view did."""
    units = header["units"]
    aligner = motion.Aligner()
    aligner.offset = Matrix([header["offset"][i:i + 4] for i in range(0, 16, 4)])
    now = [float(header.get(key) or 0) for key in OPTICS]
    times, locations, rotations, optics = [], [], [], []
    result = None
    for s in samples:
        pose = motion.pose_matrix(*map(float, s["pos"]), *map(float, s["rot"]))
        # Flags up to the first recorded pose are already part of the offset.
        if s["flags"] & P.FLAG_REALIGN and result is not None and s["time"] > header["time"]:
            aligner.align(result, pose, units)
        for i, key in enumerate(OPTICS):
            if key in samples.dtype.names and s[key] > 0:
                now[i] = float(s[key])
        result = aligner.apply(pose, units)
        rotation = result.to_quaternion()
        if rotations:
            rotation.make_compatible(rotations[-1])
        times.append(float(s["time"]))
        locations.append(result.translation.copy())
        rotations.append(rotation)
        optics.append(tuple(now))
    return np.array(times), locations, rotations, np.array(optics)


def build(scene, upload):
    """Create the actions and audio strip for an upload, and return the camera action."""
    existing = find(upload.take)
    if existing:  # Sent again because our reply got lost.
        return existing
    header = upload.header
    camera = scene.objects.get(header["camera"]) or scene.camera
    if camera is None or camera.type != "CAMERA":
        raise ValueError("The scene has no active camera")

    raw = np.fromfile(upload.motion_path, dtype=np.uint8)
    sample = SAMPLE if upload.stride == SAMPLE.itemsize else SAMPLE_V2
    samples = raw[:raw.size // sample.itemsize * sample.itemsize].view(sample)
    samples = samples[np.isfinite(samples["time"])]
    samples = samples[np.argsort(samples["time"], kind="stable")]
    # Keep one sample before the start so the first frame can be interpolated.
    first = max(0, int(np.searchsorted(samples["time"], header["time"], "right")) - 1)
    samples = samples[first:]
    if len(samples) < 2 or samples["time"][-1] <= header["time"]:
        raise ValueError("The take is too short")

    times, locations, rotations, optics = replay(samples, header)
    count = int((times[-1] - header["time"]) * header["fps"]) + 1
    frames = np.arange(count) + header["frame"]
    wanted = header["time"] + np.arange(count) / header["fps"]
    after = np.clip(np.searchsorted(times, wanted), 1, len(times) - 1)
    span = np.maximum(times[after] - times[after - 1], 1e-9)
    blend = np.clip((wanted - times[after - 1]) / span, 0, 1)

    if camera.rotation_mode == "AXIS_ANGLE":
        camera.rotation_mode = "QUATERNION"
    mode = camera.rotation_mode
    parented = camera.parent is not None
    location_keys, rotation_keys = [], []
    previous = None
    for frame, i, f in zip(frames, after, blend):
        location = locations[i - 1].lerp(locations[i], f)
        rotation = rotations[i - 1].slerp(rotations[i], f)
        if parented:  # Keys are relative to the parent, which may itself be moving.
            scene.frame_set(int(frame))
            camera.matrix_world = Matrix.LocRotScale(location, rotation, camera.matrix_world.to_scale())
            location, rotation, _ = camera.matrix_basis.decompose()
        if mode == "QUATERNION":
            if previous:
                rotation.make_compatible(previous)
            previous = rotation
        else:
            previous = rotation.to_euler(mode, previous) if previous else rotation.to_euler(mode)
        location_keys.append(tuple(location))
        rotation_keys.append(tuple(previous))
    location_keys, rotation_keys = np.array(location_keys), np.array(rotation_keys)

    name = next_name()
    path = "rotation_quaternion" if mode == "QUATERNION" else "rotation_euler"
    channels = [("location", i, location_keys[:, i]) for i in range(3)]
    channels += [(path, i, rotation_keys[:, i]) for i in range(rotation_keys.shape[1])]
    action = new_curves(name, camera, "OBJECT", channels, frames)
    # Optics start at 0 when unknown. Use the first real value until then, not a ramp from 0.
    for column in optics.T:
        known = np.flatnonzero(column > 0)
        if known.size:
            column[:known[0]] = column[known[0]]
    optics[:, 1] *= header["units"]
    keys = optics[after - 1] + (optics[after] - optics[after - 1]) * blend[:, None]
    uses_dof = bool(header.get("dof") or (optics[:, 1] > 0).any())
    channels = [("lens", 0, keys[:, 0])]
    if uses_dof:
        channels += [(path, 0, keys[:, i]) for i, path in
                     ((1, "dof.focus_distance"), (2, "dof.aperture_fstop")) if keys[0, i] > 0]
    optics_action = new_curves(name + " Lens", camera.data, "CAMERA", channels, frames)
    action["blendercam_dof"] = uses_dof
    action["blendercam_number"] = int(name.split()[-1])
    for item, kind in ((action, "camera"), (optics_action, "lens")):
        item[KEY] = upload.take
        item["blendercam_kind"] = kind
    action["blendercam_camera"] = camera.name
    action["blendercam_rotation_mode"] = mode
    action["blendercam_start"] = header["frame"]
    action["blendercam_seconds"] = count / header["fps"]

    add_audio(scene, upload, name, header, count)
    if upload.footage:
        person.add(scene, camera, upload, name, frames, wanted, new_curves)
    activate(scene, action)
    return action


def add_audio(scene, upload, name, header, frame_count):
    pcm = np.fromfile(upload.audio_path, dtype="<i2")
    rate = upload.audio_rate
    if not pcm.size or not 8000 <= rate <= 192000:
        return
    # Cut the sound so that its first sample belongs to the take's first frame.
    lead = round((header["time"] - upload.audio_start) * rate)
    pcm = pcm[lead:] if lead >= 0 else np.concatenate((np.zeros(min(-lead, rate * 60), "<i2"), pcm))
    pcm = pcm[:round(frame_count / header["fps"] * rate)]
    if not pcm.size:
        return
    saved = bool(bpy.data.filepath)
    folder = bpy.path.abspath("//blendercam_audio") if saved else tempfile.mkdtemp(prefix="blendercam_")
    os.makedirs(folder, exist_ok=True)
    path = os.path.join(folder, f"{name} {upload.take[:8]}.wav")
    with wave.open(path, "wb") as f:
        f.setnchannels(1)
        f.setsampwidth(2)
        f.setframerate(rate)
        f.writeframes(pcm.tobytes())

    collection = strips(scene, create=True)
    end = header["frame"] + frame_count
    busy = {s.channel for s in collection
            if s.frame_final_start < end and s.frame_final_end > header["frame"]}
    channel = next((c for c in range(1, 129) if c not in busy), 128)
    strip = collection.new_sound(name, path, channel, header["frame"])
    strip[KEY] = upload.take
    if saved:
        strip.sound.filepath = bpy.path.relpath(path)
    else:  # An unsaved file has no folder to keep audio in, so it goes inside the .blend.
        strip.sound.pack()
