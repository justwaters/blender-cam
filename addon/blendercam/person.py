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


def limits(strength):
    """How much greener than red and blue a pixel must be to start fading, and to be gone.
    Keep in step with GreenScreen.swift."""
    gone = 0.38 - 0.32 * min(1, max(0, strength))
    return gone * 0.3, gone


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
    material = make_material(name, image, limits(float(info.get("strength", 0.5))))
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


def make_material(name, image, fade):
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

    footage = node("TexImage", -1100, 0, "Footage", image=image, extension="CLIP")
    user = footage.image_user
    # One cyclic frame always means the movie's first, which leaves the offset to choose the frame.
    user.frame_start, user.frame_duration, user.use_cyclic, user.use_auto_refresh = 1, 1, True, True
    split = node("SeparateColor", -800, 0)
    links.new(footage.outputs["Color"], split.inputs[0])
    red, green, blue = split.outputs[:3]
    other = math_node("MAXIMUM", -600, -100, red, blue)
    amount = math_node("SUBTRACT", -400, -100, green, other, "Green Amount")
    alpha = node("MapRange", -200, -100, "Green Screen Key")
    for key, value in zip(("From Min", "From Max", "To Min", "To Max"), (*fade, 1, 0)):
        alpha.inputs[key].default_value = value
    links.new(amount, alpha.inputs["Value"])
    clean = node("CombineColor", -400, 200)
    links.new(red, clean.inputs[0])
    links.new(math_node("MINIMUM", -600, 150, green, other, "Remove Green Tint"), clean.inputs[1])
    links.new(blue, clean.inputs[2])
    linear = node("Gamma", -200, 200)
    linear.inputs["Gamma"].default_value = 2.2
    links.new(clean.outputs[0], linear.inputs["Color"])
    light, clear = node("Emission", 0, 200), node("BsdfTransparent", 0, 50)
    links.new(linear.outputs[0], light.inputs["Color"])
    mix = node("MixShader", 200, 100)
    links.new(alpha.outputs[0], mix.inputs[0])
    links.new(clear.outputs[0], mix.inputs[1])
    links.new(light.outputs[0], mix.inputs[2])
    links.new(mix.outputs[0], node("OutputMaterial", 400, 100).inputs["Surface"])
    return material
