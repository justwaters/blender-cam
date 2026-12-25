"""Green screen test. Run like test_addon.py, inside Blender with a window."""
import importlib, os, struct, sys, threading, time, traceback, zlib
from pathlib import Path
import bpy
import numpy as np
from mathutils import Matrix, Vector

sys.path.insert(0, str(Path(__file__).parent))
from client import Device

CLIP = Path(__file__).parent / "data/footage.mp4"  # 160x120, frame n shows a square of grey 8n on green
BLUE_CLIP = CLIP.with_name("footage_blue.mp4")  # The same on rgb(30, 60, 160)
BLUE = [30 / 255, 60 / 255, 160 / 255]
SPREAD, DISTANCE, T0 = 0.6, 4.0, 500.0
out = {"views": {}}


def main():
    bpy.ops.extensions.package_install_files(filepath=os.environ["BCAM_ZIP"], repo="user_default", enable_on_install=True)
    pkg = importlib.import_module("bl_ext.user_default.blendercam")
    P, takes, person = pkg.protocol, pkg.takes, pkg.person
    P.MAX_INBOUND = 4 << 20
    session = pkg.session.start(0)
    scene, cam = bpy.context.scene, bpy.context.scene.camera
    cam.matrix_world = Matrix.Translation((0, -10, 0)) @ Matrix.Rotation(np.pi / 2, 4, "X")
    scene.render.resolution_x, scene.render.resolution_y = 320, 240
    offset = cam.matrix_world @ pkg.motion.pose_matrix(0, 0, 0, 1, 0, 0, 0).inverted()  # So the take stays put.
    def looks():
        return {screen.name: [(tuple(getattr(a.spaces.active.shading, k)) if "_color" in k else getattr(a.spaces.active.shading, k))
                              for a in screen.areas if a.type == "VIEW_3D" for k in
                              ("type", "light", "color_type", "background_type", "background_color", "show_xray")]
                             + [a.spaces.active.overlay.show_overlays for a in screen.areas if a.type == "VIEW_3D"]
                for screen in bpy.data.screens}
    before = looks()
    # The cube's front is 9 m away, so it covers someone at 12 m but not at 4 m.
    device = out["device"] = Device(P, session)  # Kept, because closing it ends the filming.

    def work():
        try:
            pose = P.POSE_FMT.pack(T0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0)
            for name, event in (("off", {"on": False}), ("front", {"on": True, "distance": 0}),
                                ("near", {"on": True, "distance": 4}), ("far", {"on": True, "distance": 12})):
                device.json({"t": "person", **event}); device.send(P.POSE, pose)
                view, videos = None, 0
                while videos < 6:
                    kind, data = device.recv()
                    if kind == P.VIEW: view = data
                    elif kind == P.VIDEO:
                        videos += 1; device.send(P.ACK)
                        if videos == 5: view = None  # Only what belongs to a settled frame counts.
                out["views"][name] = view
            stamps = T0 + 1 + np.arange(30) / 30
            stamps[20:] += 0.5  # The device missed half a second.
            motion = b"".join(P.POSE_FMT.pack(T0 + 1 + i / 60, 0, 0, 0, 1, 0, 0, 0, 50, 0, 0, 0) for i in range(100))
            for take, distance, turn, color in (("aaaaaaaa-1", DISTANCE, 0, None), ("cccccccc-3", 2, -90, None),
                                                ("dddddddd-4", DISTANCE, 0, BLUE), ("eeeeeeee-5", DISTANCE, 0, [0.5, 0.5, 0.5]),
                                                ("bbbbbbbb-2", 0, 0, None)):
                clip = (CLIP if color is None else BLUE_CLIP).read_bytes()
                device.json({"t": "take", "take": take, "motion": len(motion), "stride": 49, "audio": 0,
                    "stamps": stamps.nbytes, "footage": len(clip),
                    "footageInfo": {"spread": SPREAD, "turn": turn, "distance": distance, "strength": 0.5,
                                    **({"color": color} if color else {})},
                    "header": {"time": T0 + 1, "frame": 1, "fps": 30, "units": 1, "camera": "Camera", "lens": 50,
                               "offset": [v for row in offset for v in row]}})
                blob = motion + stamps.tobytes() + clip
                for i in range(0, len(blob), 60000): device.send(P.CHUNK, blob[i:i + 60000])
                while True:
                    kind, data = device.recv()
                    if kind == P.VIDEO: device.send(P.ACK)
                    elif kind == P.JSON and b'"take-' in data: out[take] = data.decode(); break
        except Exception: out["error"] = traceback.format_exc()
        out["done"] = True
    threading.Thread(target=work, daemon=True).start()

    def picture(frame):
        scene.frame_set(frame)
        scene.render.filepath = os.path.join(bpy.app.tempdir, "shot.png")
        bpy.ops.render.render(write_still=True)
        image = bpy.data.images.load(scene.render.filepath, check_existing=False)
        width, height = image.size
        pixels = np.array(image.pixels[:]).reshape(height, width, 4) * 255
        bpy.data.images.remove(image)
        return pixels

    def check():
        if "done" not in out: return 0.1
        try:
            assert "error" not in out, out["error"]
            views = out["views"]
            assert views["off"] is None
            covered = {}
            for name in ("front", "near", "far"):
                _, spread, w, h = P.VIEW_HEADER.unpack(views[name][:P.VIEW_HEADER.size])
                assert abs(spread - 0.72) < 1e-3, spread
                if w:
                    mask = np.frombuffer(zlib.decompress(views[name][P.VIEW_HEADER.size:], -15), np.uint8).reshape(h, w)
                    covered[name] = (mask > 128).mean(), mask[h // 2, w // 2], mask[2, 2]
            assert set(covered) == {"near", "far"}, covered
            assert covered["near"][0] == 0 and covered["far"][0] > 0.05 and covered["far"][1] > 250 and covered["far"][2] < 5, covered
            # The silhouette borrows a viewport that isn't on screen, and saving must not catch it changed.
            visible = bpy.context.window_manager.windows[0].screen
            borrowed = session.silhouette.screen
            assert borrowed and borrowed != visible.name and looks() != before
            assert looks()[visible.name] == before[visible.name]
            bpy.ops.wm.save_as_mainfile(filepath=os.path.join(bpy.app.tempdir, "copy.blend"), copy=True)
            assert looks() == before, [(k, a, b) for k in before for a, b in zip(before[k], looks()[k]) if a != b]
            # With no other viewport to borrow it uses the visible one, and puts that back too.
            area = next(a for a in visible.areas if a.type == "VIEW_3D")
            alone = type(session.silhouette)(); alone._borrow = lambda: None
            target = pkg.session.gpu.types.GPUOffScreen(64, 48)
            alone.draw(target, scene, bpy.context.view_layer, area.spaces.active, next(r for r in area.regions if r.type == "WINDOW"),
                       cam.matrix_world.inverted(), cam.calc_matrix_camera(bpy.context.evaluated_depsgraph_get(), x=64, y=48))
            assert looks() == before, [(k, a, b) for k in before for a, b in zip(before[k], looks()[k]) if a != b]

            assert "take-saved" in out["aaaaaaaa-1"] and "take-saved" in out["bbbbbbbb-2"], out
            session.follow = False
            first, second = takes.find("aaaaaaaa-1"), takes.find("bbbbbbbb-2")
            card = next(c for c in person.cards(scene) if c[takes.KEY] == "aaaaaaaa-1")
            assert card.hide_render and card.hide_viewport  # The later take is in use.
            takes.activate(scene, first); bpy.context.view_layer.update()
            assert not card.hide_render
            corners = [cam.matrix_world.inverted() @ card.matrix_world @ v.co for v in card.data.vertices]
            assert all(abs(c.z + DISTANCE) < 1e-4 for c in corners), corners
            assert abs((corners[1] - corners[0]).length - SPREAD * DISTANCE) < 1e-4

            # Filmed with the device upright, the left of the sensor's picture belongs at the top.
            sideways = next(c for c in person.cards(scene) if c[takes.KEY] == "cccccccc-3")
            corners = [cam.matrix_world.inverted() @ sideways.matrix_world @ v.co for v in sideways.data.vertices]
            assert (corners[0] - Vector((-0.45, 0.6, -2))).length < 1e-4, corners
            assert (corners[1] - Vector((-0.45, -0.6, -2))).length < 1e-4, corners

            scene.view_settings.view_transform = "Standard"
            scene.render.engine = next(e for e in ("BLENDER_EEVEE_NEXT", "BLENDER_EEVEE") if e in
                scene.render.bl_rna.properties["engine"].enum_items.keys() or bpy.app.version >= (5, 0) and e == "BLENDER_EEVEE")
            scene.eevee.taa_render_samples = 4
            card.hide_render = True; empty = picture(1)
            card.hide_render = False
            shown = {}
            # The square's middle is at the middle of the clip. After frame 20 there's a gap in the footage.
            for frame, expected in ((6, 5), (16, 15), (25, 19), (41, 25)):
                shot = picture(frame); shown[frame] = shot[120, 160, :3].round()
                assert abs(shot[120, 160, :3] - expected * 8).max() < 9, (frame, expected * 8, shot[120, 160])
                # Green became the scene behind it: compare inside the card but outside the square.
                assert abs(shot[120, 60] - empty[120, 60])[:3].max() < 4, (shot[120, 60], empty[120, 60])
            # A custom color goes the same way, and a gray one removes nothing.
            takes.activate(scene, takes.find("dddddddd-4")); blue = picture(16)
            assert abs(blue[120, 160, :3] - 120).max() < 9, blue[120, 160]
            assert abs(blue[120, 60] - empty[120, 60])[:3].max() < 4, (blue[120, 60], empty[120, 60])
            takes.activate(scene, takes.find("eeeeeeee-5")); gray = picture(16)
            assert abs(gray[120, 160, :3] - 120).max() < 9 and abs(gray[120, 60, :3] - (30, 60, 160)).max() < 20, gray[120, 60]
            takes.activate(scene, first)
            # In front of the cube at 4 m, but someone 12 m away is behind it.
            card.location.z, card.scale = -12, (12, 12, 12)
            behind = picture(16)[120, 160]
            assert abs(behind - empty[120, 160])[:3].max() < 4, (behind, empty[120, 160])
            takes.activate(scene, second)
            assert abs(picture(16)[120, 160, :3] - 120).max() < 9
            for action in takes.all_takes(): takes.delete(scene, action)
            assert not person.cards(scene)
            print("RESULT", bpy.app.version_string, {k: v[0] for k, v in covered.items()}, shown)
            print("PASS", flush=True); os._exit(0)
        except BaseException: traceback.print_exc(); sys.stdout.flush(); os._exit(1)
    bpy.app.timers.register(check)


def guarded():
    try: main()
    except BaseException: traceback.print_exc(); sys.stdout.flush(); os._exit(1)


bpy.context.preferences.view.show_splash = False
bpy.app.timers.register(guarded, first_interval=1.5)
