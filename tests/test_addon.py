"""Run inside Blender with a window (live view needs the GPU):
  BLENDER_USER_RESOURCES=$(mktemp -d) blender --factory-startup --python tests/test_addon.py
"""
import importlib, json, math, os, socket, struct, sys, threading, time, traceback
from pathlib import Path

import bpy
from mathutils import Matrix, Quaternion, Vector

sys.path.insert(0, str(Path(__file__).parent))
from client import Device

OUT = Path(os.environ.get("BCAM_OUT", "/tmp"))
FOOT = 0.3048


def main():
    zip_path = os.environ["BCAM_ZIP"]
    bpy.ops.extensions.package_install_files(filepath=zip_path, repo="user_default", enable_on_install=True)
    pkg = importlib.import_module("bl_ext.user_default.blendercam")
    session_mod, P, motion = pkg.session, pkg.protocol, pkg.motion
    # The panel shows the version that was built.
    assert f"-{pkg.VERSION}.zip" in zip_path, (pkg.VERSION, zip_path)
    session_mod.PORT = 0
    P.MAX_INBOUND = 4 << 20  # This test reads video with the same helper.

    # Walking 1 ft towards wherever the camera faces moves it 1 ft that way.
    for yaw in (0, 40, 200):
        cam = Matrix.Translation((3, 4, 5)) @ Matrix.Rotation(math.radians(yaw), 4, "Z") @ Matrix.Rotation(math.radians(90), 4, "X")
        spin = Quaternion((0, 1, 0), 1.1)
        at = lambda d: motion.pose_matrix(*(Vector((1, 2, 3)) + spin @ Vector((0, 0, -d))), *spin)
        for units in (1, 100):
            a = motion.Aligner(); a.align(cam, at(0), units)
            assert (a.apply(at(0), units).translation - cam.translation).length < 1e-4
            step = a.apply(at(FOOT), units).translation - cam.translation
            want = cam.to_3x3() @ Vector((0, 0, -FOOT * units))
            assert (step - want).length < 1e-3, (step, want)

    # Live frames use cheaper settings, but the scene has to keep its own.
    scene = bpy.context.scene
    for samples in (16, 2, 0):
        scene.eevee.taa_samples, scene.render.use_motion_blur = samples, True
        try:
            with session_mod.fast_preview(scene):
                assert 1 <= scene.eevee.taa_samples <= 4 and not scene.render.use_motion_blur
                raise KeyError
        except KeyError: pass
        assert scene.eevee.taa_samples == samples and scene.render.use_motion_blur
    scene.eevee.taa_samples = 16

    session = session_mod.start(0)
    pkg.make_qr(session.pair_url)
    assert Device(P, session, "wrong").reply == {"t": "denied", "reason": "token"}
    # A paired connection has to end as soon as a message was tampered with.
    forged = Device(P, session)
    message = bytearray(forged.outgoing.pack_json({"t": "take-delete"})); message[8] ^= 1
    forged.sock.sendall(message); forged.sock.settimeout(3)
    try:
        while forged.sock.recv(65536): pass
    except ConnectionError: pass
    device = Device(P, session); s = device.sock
    assert device.reply["mac"] == P.mac(session.server.token, "server", "abc", device.nonce)

    start = bpy.context.scene.camera.matrix_world.copy()
    forward = start.to_3x3() @ Vector((0, 0, -1)); forward.z = 0; forward.normalize()
    tilt = Quaternion((1, 0, 0), math.radians(-26.5))  # Aim down at the default cube.
    results = {}

    def client():
        try:
            sizes, frames, begun = set(), 0, time.time()
            acks = []
            def poses():
                t0 = time.time()
                while time.time() - t0 < 4:
                    k = min(1, (time.time() - t0) / 2)
                    try:
                        while acks: acks.pop(); device.send(P.ACK)
                        device.send(P.POSE, P.POSE_FMT.pack(time.time(), 0, 0, -FOOT * k, *tilt, 0, 0, 0, 0))
                    except OSError: return
                    time.sleep(1 / 60)
            threading.Thread(target=poses, daemon=True).start()
            delays = []
            while time.time() - begun < 3.8:
                kind, data = device.recv()
                if kind == P.VIDEO:
                    _, stamp = P.VIDEO_HEADER.unpack_from(data)
                    if stamp: delays.append(time.time() - stamp)
                    frames += 1; last = data[P.VIDEO_HEADER.size:]
                    acks.append(1)
                elif kind == P.JSON and json.loads(data)["t"] == "state": results["state"] = json.loads(data)
            (OUT / "frame.jpg").write_bytes(last)
            results.update(fps=frames / 3.8, delay_ms=1000 * sorted(delays)[len(delays) // 2])
        except Exception: results["error"] = traceback.format_exc()
        results["done"] = True

    threading.Thread(target=client, daemon=True).start()

    def finish():
        if "done" not in results: return 0.1
        try:
            print("RESULT", bpy.app.version_string, results, flush=True) if not hasattr(finish, "shot") else None
            assert "error" not in results
            moved = bpy.context.scene.camera.matrix_world.translation - start.translation
            assert (moved - forward * FOOT).length < 1e-3, (moved, forward * FOOT)
            assert results["fps"] > 10
            assert scene.eevee.taa_samples == 16 and scene.render.use_motion_blur, "live view changed the scene"
            image = bpy.data.images.load(str(OUT / "frame.jpg"))
            assert max(image.pixels) - min(image.pixels[0:4000]) > 0.2, "live view is blank"
            space = next(a for a in bpy.context.window_manager.windows[0].screen.areas if a.type == "VIEW_3D").spaces.active
            if not hasattr(finish, "shot"):
                finish.shot = 0
                engine = bpy.context.scene.render.engine
                bpy.context.scene.render.engine = "CYCLES"; space.shading.type = "RENDERED"
                finish.undo = engine
                return 1.0
            if finish.shot == 0:
                finish.shot = 1
                assert "Cycles" in (session.problem or ""), session.problem
                space.shading.type = "SOLID"; bpy.context.scene.render.engine = finish.undo
                s.close()
                area = next(a for a in bpy.context.window_manager.windows[0].screen.areas if a.type == "VIEW_3D")
                area.spaces.active.show_region_ui = True
                return 1.0
            if finish.shot == 1:
                finish.shot = 2
                # Scripts can't reliably switch sidebar tabs, so move the panel to the open one.
                panel = pkg.BLENDERCAM_PT_panel
                bpy.utils.unregister_class(panel); panel.bl_category = "Item"; bpy.utils.register_class(panel)
                return 1.0
            bpy.ops.screen.screenshot(filepath=str(OUT / "ui.png"))
            assert session.server.client is None, "disconnect not noticed"
            session_mod.stop()
            print("PASS", flush=True); os._exit(0)
        except BaseException: traceback.print_exc(); sys.stdout.flush(); os._exit(1)
    bpy.app.timers.register(finish)


def guarded():
    try: main()
    except Exception: traceback.print_exc(); sys.stdout.flush(); os._exit(1)


bpy.context.preferences.view.show_splash = False
bpy.app.timers.register(guarded, first_interval=2)
