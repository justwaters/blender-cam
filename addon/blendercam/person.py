# SPDX-License-Identifier: GPL-3.0-or-later
"""Puts a take's green screen footage in the scene, on a card fixed to the camera.

The card is as large as what the device's camera saw at that distance, so the person lines up with the
scene at any focal length, and anything nearer than the card covers them."""
import math
import os
import shutil

import bpy
import numpy as np

KEY = "blendercam_take"
KIND = "blendercam_person"


def cards(scene):
    return [o for o in scene.objects if o.get("blendercam_kind") == KIND]


def show(scene, take, viewport=True):
    """Let only this take's person be seen."""
    for card in cards(scene):
        hide = card.get(KEY) != take
        if card.hide_render != hide:
            card.hide_render = hide
        if card.hide_viewport != (hide or not viewport):
            card.hide_viewport = hide or not viewport


def delete(scene, take):
    """The footage stays on disk, so undo can bring it back."""
    for card in [c for c in cards(scene) if c.get(KEY) == take]:
        mesh, materials = card.data, list(card.data.materials)
        bpy.data.objects.remove(card)
        bpy.data.meshes.remove(mesh)
        for material in materials:
            bpy.data.materials.remove(material)


def limits(strength, custom=False):
    """How much of the screen's color a pixel must have to start fading, and to be gone. For green, that's how
    much it exceeds red and blue. For a custom color, it's a share of that color's own strength.
    Keep in step with GreenScreen.swift."""
    strength = min(1, max(0, strength))
    gone = 0.9 - 0.7 * strength if custom else 0.38 - 0.32 * strength
    return gone * 0.3, gone


def direction(color):
    """Which way a color differs from gray, and by how much. Keep in step with KeyColor in GreenScreen.swift."""
    color = np.array(color, dtype=float)
    if color.shape != (3,) or not np.isfinite(color).all():
        raise ValueError("The screen color isn't valid")
    tint = np.clip(color, 0, 1)
    tint -= tint.mean()
    saturation = float(np.linalg.norm(tint))
    if saturation < 0.12:  # Too gray to tell from the person, so the app removes nothing either.
        return (0.0, 0.0, 0.0), 1.0
    return tuple(float(v) for v in tint / saturation), saturation


def store(source, name, take):
    if bpy.data.filepath:
        folder = bpy.path.abspath("//blendercam_footage")
    else:  # Footage is too big to go inside the .blend, so it needs a lasting place on disk.
        folder = bpy.utils.extension_path_user(__package__, path="footage", create=True)
    os.makedirs(folder, exist_ok=True)
    path = os.path.join(folder, f"{name} {take[:8]}.mov")
    shutil.move(source, path)
    return bpy.path.relpath(path) if bpy.data.filepath else path


def add(scene, camera, upload, name, frames, wanted, new_curves):
    """wanted: the device's time at each of `frames`."""
    info = upload.footage
    color = info.get("color")  # Missing for green
    key = direction(color) if color is not None else None
    stamps = np.fromfile(upload.stamps_path, dtype="<f8")
    if not stamps.size or not os.path.getsize(upload.footage_path):
        return None
    image = bpy.data.images.load(store(upload.footage_path, name, upload.take))
    image.name = name + " Footage"
    image.source = "MOVIE"
    image.colorspace_settings.name = "Non-Color"  # The key works on the values the device sees.
    width, height = image.size
    if not width or not height:
        bpy.data.images.remove(image)
        raise ValueError("Blender couldn't read the footage")

    units = 1 / scene.unit_settings.scale_length
    distance = float(info.get("distance") or 0) * units
    if distance <= camera.data.clip_start:  # In front of everything
        distance = camera.data.clip_start * 1.05
    spread = float(info["spread"])
    half = (spread / 2, spread / 2 * height / width)
    mesh = bpy.data.meshes.new(name + " Person")
    mesh.from_pydata([(-half[0], -half[1], 0), (half[0], -half[1], 0), (half[0], half[1], 0), (-half[0], half[1], 0)],
                     [], [(0, 1, 2, 3)])
    mesh.uv_layers.new().data.foreach_set("uv", (0, 0, 1, 0, 1, 1, 0, 1))
    material = make_material(name, image, limits(float(info.get("strength", 0.5)), key is not None), key)
    mesh.materials.append(material)

    # Movie frames are in order but not evenly spaced, so say which one belongs to each scene frame.
    after = np.clip(np.searchsorted(stamps, wanted), 1, max(1, len(stamps) - 1))
    after = np.minimum(after, len(stamps) - 1)
    before = np.maximum(after - 1, 0)
    nearest = np.where(wanted - stamps[before] < stamps[after] - wanted, before, after)
    action = new_curves(name + " Footage", material.node_tree, "NODETREE",
                        [('nodes["Footage"].image_user.frame_offset', 0, nearest)], frames)
    action.use_fake_user = False
    data = material.node_tree.animation_data_create()
    data.action = action
    if hasattr(action, "slots") and action.slots:
        data.action_slot = action.slots[0]

    card = bpy.data.objects.new(name + " Person", mesh)
    (camera.users_collection[0] if camera.users_collection else scene.collection).objects.link(card)
    card.parent = camera
    size = distance / (camera.matrix_world.to_scale().x or 1)
    card.location = (0, 0, -size)
    card.scale = (size, size, size)
    card.rotation_euler = (0, 0, math.radians(float(info.get("turn", 0))))
    card.hide_select = True
    for ray in ("shadow", "diffuse", "glossy", "transmission", "volume_scatter"):
        setattr(card, "visible_" + ray, False)
    card[KEY] = upload.take
    card["blendercam_kind"] = KIND
    return card


def make_material(name, image, fade, custom=None):
    """custom: what `direction` says about the screen's color, or None for green."""
    material = bpy.data.materials.new(name + " Person")
    material.use_nodes = True
    material.surface_render_method = "BLENDED"
    nodes, links = material.node_tree.nodes, material.node_tree.links
    nodes.clear()

    def node(kind, x, y, label=None, **settings):
        n = nodes.new("ShaderNode" + kind)
        n.location = x, y
        if label:
            n.name = n.label = label
        for key, value in settings.items():
            setattr(n, key, value)
        return n

    def math_node(operation, x, y, a, b, label=None):
        n = node("Math", x, y, label, operation=operation)
        for socket, value in zip(n.inputs, (a, b)):
            if isinstance(value, (int, float)):
                socket.default_value = value
            else:
                links.new(value, socket)
        return n.outputs[0]

    def vector_node(operation, x, y, a, b=None, scale=None, label=None):
        n = node("VectorMath", x, y, label, operation=operation)
        for socket, value in zip([n.inputs[i] for i in (0, 1, 3)], (a, b, scale)):  # 3 is Scale
            if isinstance(value, tuple):
                socket.default_value = value
            elif value is not None:
                links.new(value, socket)
        return n.outputs["Value" if operation in {"DOT_PRODUCT", "LENGTH"} else "Vector"]

    footage = node("TexImage", -1100, 0, "Footage", image=image, extension="CLIP")
    user = footage.image_user
    # One cyclic frame always means the movie's first, which leaves the offset to choose the frame.
    user.frame_start, user.frame_duration, user.use_cyclic, user.use_auto_refresh = 1, 1, True, True
    if custom:
        towards, saturation = custom
        rgb = footage.outputs["Color"]
        # How far each pixel goes from gray towards the color, less how far it strays to either side.
        gray = vector_node("DOT_PRODUCT", -1000, -350, rgb, (1 / 3, 1 / 3, 1 / 3))
        tint = vector_node("SUBTRACT", -850, -350, rgb, gray)
        along = vector_node("DOT_PRODUCT", -700, -250, tint, towards, label="Screen Color")
        aside = vector_node("LENGTH", -700, -450, vector_node(
            "SUBTRACT", -850, -550, tint, vector_node("SCALE", -1000, -550, towards, scale=along)))
        extra = math_node("MAXIMUM", -400, -250, math_node("SUBTRACT", -550, -250, along, aside), 0)
        amount = math_node("DIVIDE", -400, -100, extra, saturation, "Screen Amount")
        spill = vector_node("SCALE", -550, 200, towards, scale=extra)
        cleaned = vector_node("MAXIMUM", -300, 350, vector_node("SUBTRACT", -400, 200, rgb, spill, label="Remove Tint"), (0.0, 0.0, 0.0))
    else:
        split = node("SeparateColor", -800, 0)
        links.new(footage.outputs["Color"], split.inputs[0])
        red, green, blue = split.outputs[:3]
        other = math_node("MAXIMUM", -600, -100, red, blue)
        amount = math_node("SUBTRACT", -400, -100, green, other, "Green Amount")
        clean = node("CombineColor", -400, 200)
        links.new(red, clean.inputs[0])
        links.new(math_node("MINIMUM", -600, 150, green, other, "Remove Green Tint"), clean.inputs[1])
        links.new(blue, clean.inputs[2])
        cleaned = clean.outputs[0]
    alpha = node("MapRange", -200, -100, "Green Screen Key")
    for key, value in zip(("From Min", "From Max", "To Min", "To Max"), (*fade, 1, 0)):
        alpha.inputs[key].default_value = value
    links.new(amount, alpha.inputs["Value"])
    linear = node("Gamma", -200, 200)
    linear.inputs["Gamma"].default_value = 2.2
    links.new(cleaned, linear.inputs["Color"])
    light, clear = node("Emission", 0, 200), node("BsdfTransparent", 0, 50)
    links.new(linear.outputs[0], light.inputs["Color"])
    mix = node("MixShader", 200, 100)
    links.new(alpha.outputs[0], mix.inputs[0])
    links.new(clear.outputs[0], mix.inputs[1])
    links.new(light.outputs[0], mix.inputs[2])
    links.new(mix.outputs[0], node("OutputMaterial", 400, 100).inputs["Surface"])
    return material
