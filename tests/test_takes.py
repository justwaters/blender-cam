"""Recording test. Run like test_addon.py, inside Blender with a window."""
import importlib, json, math, os, socket, struct, sys, threading, time, traceback
import bpy
import numpy as np
from mathutils import Quaternion, Vector

FOOT, RATE, T0 = 0.3048, 48000, 1000.0
TILT = Quaternion((1, 0, 0), math.radians(-26.5))
out = {}


def main():
    bpy.ops.extensions.package_install_files(filepath=os.environ["BCAM_ZIP"], repo="user_default", enable_on_install=True)
    pkg = importlib.import_module("bl_ext.user_default.blendercam")
    P, takes = pkg.protocol, pkg.takes
    P.MAX_INBOUND = 4 << 20
    session = pkg.session.start(0)
    scene, cam = bpy.context.scene, bpy.context.scene.camera
    scene.frame_start = 5
    start = cam.matrix_world.copy()
    forward = start.to_3x3() @ Vector((0, 0, -1)); forward.z = 0; forward.normalize()

    s = socket.create_connection(("127.0.0.1", session.server.port), 5)
    hello = json.loads(P.recv_message(s)[1])
    s.sendall(P.pack_json({"t": "auth", "v": P.VERSION, "nonce": "n", "device": "Test",
                           "mac": P.mac(session.server.token, "client", hello["nonce"], "n")}))
    assert json.loads(P.recv_message(s)[1])["t"] == "welcome"
    inbox, chunks = [], threading.Semaphore(2)

    def reader():
        try:
            while True:
                kind, data = P.recv_message(s)
                if kind == P.VIDEO: s.sendall(P.pack(P.ACK))
                elif kind == P.CHUNK: chunks.release()
                elif kind == P.JSON: inbox.append(json.loads(data))
        except (OSError, ConnectionError): pass

    def wait(kind, count=1):
        end = time.time() + 6
        while time.time() < end:
            found = [m for m in inbox if m["t"] == kind]
            if len(found) >= count: return found[-1]
            time.sleep(0.01)
        raise AssertionError(f"no {kind}: {inbox}")

    def record(take, seconds, audio):
        """Hold 0.2 s, then walk 1 ft per second while zooming from 50 to 80 mm."""
        base = time.time(); motion = bytearray(); now = lambda: T0 + time.time() - base
        header = None
        while now() - T0 < seconds + 0.2:
            t = now(); walked = max(0, t - T0 - 0.2) * FOOT
            pose = P.POSE_FMT.pack(t, 0, 0, -walked, *TILT, 50 + 30 * max(0, t - T0 - 0.2), 0)
            motion += pose; s.sendall(P.pack(P.POSE, pose))
            if len(motion) == 41 * 5: s.sendall(P.pack_json({"t": "record", "take": take, "from": "start", "time": t}))
            time.sleep(1 / 60)
        header = wait("recording", len([m for m in inbox if m["t"] == "take-saved"]) + 1)["header"]
        live = scene.frame_current, 5 + int((t - header["time"]) * 24), round(header["time"] - T0, 3)
        out.setdefault("live", live)
        s.sendall(P.pack_json({"t": "stop", "take": take}))
        # The audio is a click 0.5 s after the take's first frame.
        begin = T0 - 0.3
        pcm = np.zeros(int((seconds + 0.6) * RATE) if audio else 0, "<i2")
        if audio: pcm[round((header["time"] + 0.5 - begin) * RATE)] = 30000
        for _ in range(1 if audio else 2):  # Sending twice must not make two takes.
            s.sendall(P.pack_json({"t": "take", "take": take, "header": header, "motion": len(motion),
                                   "audio": pcm.nbytes, "audioStart": begin, "rate": RATE}))
            blob = bytes(motion) + pcm.tobytes()
            for i in range(0, len(blob), 60000):
                assert chunks.acquire(timeout=5); s.sendall(P.pack(P.CHUNK, blob[i:i + 60000]))
        return header

    def work():
        try:
            threading.Thread(target=reader, daemon=True).start()
            out["h1"] = record("take-one", 1.5, True); out["r1"] = wait("take-saved")
            out["h2"] = record("take-two", 0.7, False); out["r2"] = wait("take-saved", 3)
            s.sendall(P.pack_json({"t": "take", "take": "junk", "header": {"x": 1}, "motion": 0, "audio": 0}))
            out["bad"] = wait("take-failed")
        except Exception: out["error"] = traceback.format_exc()
        out["done"] = True
    threading.Thread(target=work, daemon=True).start()

    def check():
        if "done" not in out: return 0.1
        try:
            assert "error" not in out, out["error"]
            found = takes.all_takes()
            assert [a.name for a in found] == ["Take 002", "Take 001"], found
            assert abs(out["live"][0] - out["live"][1]) <= 6, out["live"]
            h = out["h1"]; assert h["frame"] == 5 and h["fps"] == 24
            session.follow = False
            bpy.ops.blendercam.use_take(take="take-one")
            strips = [x for x in takes.strips(scene)]
            assert len(strips) == 1 and not strips[0].mute and strips[0].frame_final_start == 5, strips
            for seconds in (0.25, 1.0):  # The curves must match where the device was at that moment.
                frame = 5 + round(seconds * 24); scene.frame_set(frame)
                since = max(0, h["time"] + (frame - 5) / 24 - T0 - 0.2)
                moved = cam.matrix_world.translation - start.translation
                assert (moved - forward * FOOT * since).length < 2e-3, (seconds, moved.length, FOOT * since)
                assert abs(cam.data.lens - (50 + 30 * since)) < 0.2, (cam.data.lens, since)
            sound = strips[0].sound; path = bpy.path.abspath(sound.filepath)
            import wave
            with wave.open(path) as w: pcm = np.frombuffer(w.readframes(w.getnframes()), "<i2")
            assert abs(int(np.argmax(pcm)) - RATE // 2) <= 1, np.argmax(pcm)
            assert sound.packed_file
            bpy.ops.blendercam.use_take(take="take-two"); assert strips[0].mute
            print("RESULT", bpy.app.version_string, "live frame, expected, start:", out["live"], out["r1"], out["bad"])
            print("PASS", flush=True); os._exit(0)
        except BaseException: traceback.print_exc(); sys.stdout.flush(); os._exit(1)
    bpy.app.timers.register(check)


def guarded():
    try: main()
    except BaseException: traceback.print_exc(); sys.stdout.flush(); os._exit(1)


bpy.context.preferences.view.show_splash = False
bpy.app.timers.register(guarded, first_interval=1.5)
