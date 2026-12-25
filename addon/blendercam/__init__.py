# SPDX-License-Identifier: GPL-3.0-or-later
import tomllib
from pathlib import Path

import bpy
import bpy.utils.previews
import numpy as np

from . import session, takes
from .qrcodegen import QrCode

previews = None

# Read once, so after an update this stays the version that's running until Blender restarts.
VERSION = tomllib.loads(Path(__file__).with_name("blender_manifest.toml").read_text(encoding="utf-8"))["version"]


def make_qr(text):
    qr = QrCode.encode_text(text, QrCode.Ecc.LOW)
    border, scale = 3, 8
    count = qr.get_size() + border * 2
    modules = np.array([[not qr.get_module(x - border, y - border) for x in range(count)]
                        for y in reversed(range(count))], dtype=np.float32)
    grid = modules.repeat(scale, 0).repeat(scale, 1)
    rgba = np.ones((*grid.shape, 4), dtype=np.float32)
    rgba[..., :3] = grid[..., None]
    previews.clear()
    image = previews.new("qr")
    image.image_size = grid.shape[::-1]
    image.image_pixels_float.foreach_set(rgba.ravel())


class BLENDERCAM_OT_start(bpy.types.Operator):
    bl_idname = "blendercam.start"
    bl_label = "Start"
    bl_description = "Let a paired iPhone or iPad on this network control the scene camera"

    def execute(self, context):
        try:
            make_qr(session.start().pair_url)
        except OSError as error:
            self.report({"ERROR"}, f"Could not open port {session.PORT}: {error}. "
                                   "Is BlenderCam running in another Blender window?")
            return {"CANCELLED"}
        return {"FINISHED"}


class BLENDERCAM_OT_stop(bpy.types.Operator):
    bl_idname = "blendercam.stop"
    bl_label = "Stop"
    bl_description = "Disconnect and stop listening"

    def execute(self, context):
        session.stop()
        return {"FINISHED"}


class BLENDERCAM_OT_forget(bpy.types.Operator):
    bl_idname = "blendercam.forget"
    bl_label = "Unpair All Devices"
    bl_description = "Create a new pairing code. Every device has to scan it again"

    def invoke(self, context, event):
        return context.window_manager.invoke_confirm(self, event)

    def execute(self, context):
        was_running = session.current is not None
        session.stop()
        session.load_token(renew=True)
        if was_running:
            return bpy.ops.blendercam.start()
        return {"FINISHED"}


class BLENDERCAM_OT_follow(bpy.types.Operator):
    bl_idname = "blendercam.follow"
    bl_label = "Follow Device"
    bl_description = "Turn off to scrub or edit a take without the device moving the camera"

    def execute(self, context):
        if session.current:
            session.current.follow = not session.current.follow
        return {"FINISHED"}


class BLENDERCAM_OT_use_take(bpy.types.Operator):
    bl_idname = "blendercam.use_take"
    bl_label = "Use Take"
    bl_description = "Put this take on its camera and unmute its audio"
    bl_options = {"REGISTER", "UNDO"}

    take: bpy.props.StringProperty(options={"SKIP_SAVE"})

    def execute(self, context):
        action = takes.find(self.take)
        if action is None:
            return {"CANCELLED"}
        try:
            takes.activate(context.scene, action)
        except ValueError as error:
            self.report({"ERROR"}, str(error))
            return {"CANCELLED"}
        context.scene.frame_set(action["blendercam_start"])
        return {"FINISHED"}


class BLENDERCAM_PT_panel(bpy.types.Panel):
    bl_label = "BlenderCam"
    bl_idname = "BLENDERCAM_PT_panel"
    bl_space_type = "VIEW_3D"
    bl_region_type = "UI"
    bl_category = "BlenderCam"

    def draw_header_preset(self, context):
        self.layout.label(text=f"v{VERSION}")

    def draw(self, context):
        layout = self.layout
        active = session.current
        if active is None:
            layout.operator("blendercam.start", icon="PLAY")
            self.draw_takes(context)
            return
        layout.operator("blendercam.stop", icon="PAUSE")
        if active.device:
            layout.label(text=active.device, icon="CHECKMARK")
            if active.recording:
                layout.label(text="Recording", icon="REC")
            else:
                layout.operator("blendercam.follow", depress=active.follow, icon="CON_CAMERASOLVER")
            if active.problem:
                layout.label(text=active.problem, icon="ERROR")
        else:
            layout.label(text="Scan with the iPhone or iPad app")
            if previews and "qr" in previews:
                layout.template_icon(previews["qr"].icon_id, scale=11)
        self.draw_takes(context)
        layout.operator("blendercam.forget", icon="FILE_REFRESH")

    def draw_takes(self, context):
        found = takes.all_takes()
        if not found:
            return
        camera = context.scene.camera
        used = camera and camera.animation_data and camera.animation_data.action
        column = self.layout.column(align=True)
        column.label(text="Takes")
        for action in found[:20]:
            seconds = action.get("blendercam_seconds", 0)
            row = column.operator("blendercam.use_take", text=f"{action.name}   {seconds:.1f} s",
                                  depress=action == used, icon="CAMERA_DATA")
            row.take = action[takes.KEY]


classes = (BLENDERCAM_OT_start, BLENDERCAM_OT_stop, BLENDERCAM_OT_forget,
           BLENDERCAM_OT_follow, BLENDERCAM_OT_use_take, BLENDERCAM_PT_panel)


def register():
    global previews
    previews = bpy.utils.previews.new()
    for cls in classes:
        bpy.utils.register_class(cls)


def unregister():
    global previews
    session.stop()
    for cls in reversed(classes):
        bpy.utils.unregister_class(cls)
    bpy.utils.previews.remove(previews)
    previews = None
