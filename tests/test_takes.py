"""Recording test. Run like test_addon.py, inside Blender with a window."""
import importlib, json, math, os, socket, struct, sys, threading, time, traceback
from pathlib import Path
import bpy
import numpy as np
from mathutils import Quaternion, Vector

sys.path.insert(0, str(Path(__file__).parent))
from client import Device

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
    second = bpy.data.objects.new("Second", bpy.data.cameras.new("Second")); scene.collection.objects.link(second)
    start = cam.matrix_world.copy()
    forward = start.to_3x3() @ Vector((0, 0, -1)); forward.z = 0; forward.normalize()

    device = Device(P, session); s = device.sock
    assert device.reply["t"] == "welcome"
    sending = threading.Lock()  # Signatures are counted, so messages must leave in order.
    def send(kind, payload=b""):
        with sending: device.send(kind, payload)
    def send_json(obj):
        with sending: device.json(obj)
    inbox, chunks = [], threading.Semaphore(2)

    def reader():
        try:
            while True:
                kind, data = device.recv()
                if kind == P.VIDEO: send(P.ACK)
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
            pose = P.POSE_FMT.pack(t, 0, 0, -walked, *TILT, 50 + 30 * max(0, t - T0 - 0.2),
                                    2 + max(0, t - T0 - 0.2), 2.8, 0)
            motion += pose; send(P.POSE, pose)
            if len(motion) == P.POSE_FMT.size * 5: send_json(({"t": "record", "take": take, "from": "start", "time": t}))
            time.sleep(1 / 60)
        header = wait("recording", len([m for m in inbox if m["t"] == "take-saved"]) + 1)["header"]
        live = scene.frame_current, 5 + int((t - header["time"]) * 24), round(header["time"] - T0, 3)
        out.setdefault("live", live)
        send_json(({"t": "stop", "take": take}))
        # The audio is a click 0.5 s after the take's first frame.
        begin = T0 - 0.3
        pcm = np.zeros(int((seconds + 0.6) * RATE) if audio else 0, "<i2")
        if audio: pcm[round((header["time"] + 0.5 - begin) * RATE)] = 30000
        for _ in range(1 if audio else 2):  # Sending twice must not make two takes.
            send_json(({"t": "take", "take": take, "header": header, "motion": len(motion), "stride": P.POSE_FMT.size,
                                   "audio": pcm.nbytes, "audioStart": begin, "rate": RATE}))
            blob = bytes(motion) + pcm.tobytes()
            for i in range(0, len(blob), 60000):
                assert chunks.acquire(timeout=5); send(P.CHUNK, blob[i:i + 60000])
        return header

    def work():
        try:
            threading.Thread(target=reader, daemon=True).start()
            out["h1"] = record("aaaaaaaa-1", 1.5, True); out["r1"] = wait("take-saved")
            out["h2"] = record("bbbbbbbb-2", 0.7, False); out["r2"] = wait("take-saved", 3)
            send_json(({"t": "take", "take": "cccccccc-3", "header": {"x": 1}, "motion": 0, "audio": 0}))
            out["bad"] = wait("take-failed")
            # Commands. Point the device at the cube first, then ask for focus in the middle.
            hold = threading.Event()
            def idle():
                while not hold.is_set():
                    send(P.POSE, P.POSE_FMT.pack(T0 + 500 + time.time() % 100, 0, 0, 0, *TILT, 0, 0, 0, 0)); time.sleep(1 / 60)
            threading.Thread(target=idle, daemon=True).start()
            send_json({"t": "focus", "x": 0.5, "y": 0.5}); out["focus"] = wait("focus")
            send_json({"t": "depth", "x": 0.5, "y": 0.5}); out["depth"] = wait("depth")
            send_json({"t": "focus", "x": 0.01, "y": 0.01}); out["no_focus"] = wait("notice")["text"]
            send_json({"t": "spot-save"}); send_json({"t": "shading", "value": "MATERIAL"})
            send_json({"t": "take-star", "take": "aaaaaaaa-1", "on": True})
            send_json({"t": "take-rename", "take": "aaaaaaaa-1", "name": "Hero  shot"})
            send_json({"t": "take-delete", "take": "bbbbbbbb-2"})
            send_json({"t": "take-play", "take": "aaaaaaaa-1"})
            def until(test, what):  # First use of a shading mode can stall Blender for seconds.
                end = time.time() + 25
                while time.time() < end:
                    found = next((m for m in reversed(inbox) if test(m)), None)
                    if found: return found
                    time.sleep(0.02)
                raise AssertionError(f"never saw {what}: {inbox[-3:]}")
            library = lambda m: m["t"] == "library"
            during = until(lambda m: library(m) and m["playing"], "playing")
            out["during"] = during, scene.use_preview_range
            after = until(lambda m: library(m) and not m["playing"] and inbox.index(m) > inbox.index(during), "end of playback")
            out["after"] = after, scene.use_preview_range
            send_json({"t": "camera", "name": "Second"})
            out["second"] = until(lambda m: m["t"] == "state" and m.get("camera") == "Second", "second camera")
            send_json({"t": "camera", "name": "Camera"}); send_json({"t": "spot-go", "id": 1}); time.sleep(1)
            hold.set()
        except Exception: out["error"] = traceback.format_exc()
        out["done"] = True
    threading.Thread(target=work, daemon=True).start()

    def check():
        if "done" not in out: return 0.1
        try:
            assert "error" not in out, out["error"]
            found = takes.all_takes()
            assert [a.name for a in found] == ["Hero shot"], found
            assert takes.next_name() == "Take 002"  # Renaming must not free up the number.
            assert out["no_focus"] == "Nothing there to focus on"
            # The cube's near corner is a bit over 9 m from the default camera.
            assert 8 < out["focus"]["to"] < 11, out["focus"]
            assert abs(out["depth"]["distance"] - out["focus"]["to"]) < 0.01, out["depth"]
            # Turning the device's room by this much must give the scene's directions.
            assert abs(out["depth"]["turn"] - session.aligner.offset.to_euler().z) < 1e-4, out["depth"]
            assert abs(out["depth"]["spread"] - 0.72) < 0.001, out["depth"]  # 36 mm sensor, 50 mm lens
            during, after = out["during"], out["after"]
            assert during[0]["playing"] == "aaaaaaaa-1" and during[1], during
            assert after[0]["playing"] is None and not after[1], after
            take, = after[0]["takes"]
            assert take["name"] == "Hero shot" and take["star"] and take["used"], take
            assert after[0]["spots"] == [{"id": 1, "name": "Spot 1"}] and after[0]["cameras"] == ["Camera", "Second"]
            assert out["second"]["camera"] == "Second" and out["second"]["shading"] == "MATERIAL", out["second"]
            import bl_ext.user_default.blendercam.session as sm
            spot = sm.load_spots(scene)[0]["matrix"]
            assert (cam.matrix_world.translation - Vector((spot[3], spot[7], spot[11]))).length < 0.02
            assert abs(out["live"][0] - out["live"][1]) <= 6, out["live"]
            h = out["h1"]; assert h["frame"] == 5 and h["fps"] == 24
            session.follow = False
            bpy.ops.blendercam.use_take(take="aaaaaaaa-1")
            strips = [x for x in takes.strips(scene)]
            assert len(strips) == 1 and not strips[0].mute and strips[0].frame_final_start == 5, strips
            for seconds in (0.25, 1.0):  # The curves must match where the device was at that moment.
                frame = 5 + round(seconds * 24); scene.frame_set(frame)
                since = max(0, h["time"] + (frame - 5) / 24 - T0 - 0.2)
                moved = cam.matrix_world.translation - start.translation
                assert (moved - forward * FOOT * since).length < 2e-3, (seconds, moved.length, FOOT * since)
                assert abs(cam.data.dof.focus_distance - (2 + since)) < 0.01, cam.data.dof.focus_distance
                assert abs(cam.data.dof.aperture_fstop - 2.8) < 1e-4
                assert abs(cam.data.lens - (50 + 30 * since)) < 0.2, (cam.data.lens, since)
            sound = strips[0].sound; path = bpy.path.abspath(sound.filepath)
            import wave
            with wave.open(path) as w: pcm = np.frombuffer(w.readframes(w.getnframes()), "<i2")
            assert abs(int(np.argmax(pcm)) - RATE // 2) <= 1, np.argmax(pcm)
            assert sound.packed_file
            assert strips[0].name == "Hero shot" and cam.data.dof.use_dof
            print("RESULT", bpy.app.version_string, "live frame, expected, start:", out["live"], out["r1"], out["bad"])
            print("PASS", flush=True); os._exit(0)
        except BaseException: traceback.print_exc(); sys.stdout.flush(); os._exit(1)
    bpy.app.timers.register(check)


def guarded():
    try: main()
    except BaseException: traceback.print_exc(); sys.stdout.flush(); os._exit(1)


bpy.context.preferences.view.show_splash = False
bpy.app.timers.register(guarded, first_interval=1.5)
