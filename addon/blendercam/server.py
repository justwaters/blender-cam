# SPDX-License-Identifier: GPL-3.0-or-later
"""Network side of the add-on. Runs on background threads and never touches bpy."""
import collections
import hmac
import json
import os
import queue
import re
import secrets
import shutil
import socket
import tempfile
import threading
import zlib

import numpy as np

from . import protocol as P
from .takes import Upload

HANDSHAKE_TIMEOUT = 5
IDLE_TIMEOUT = 25
MAX_PENDING_HANDSHAKES = 8
MAX_FRAMES_IN_FLIGHT = 2
MAX_MOTION_BYTES = 64 << 20
MAX_AUDIO_BYTES = 1 << 30
MAX_FOOTAGE_BYTES = 16 << 30


def lan_addresses():
    """Addresses a phone could use, most likely first."""
    found = []
    # Connecting a UDP socket sends nothing; it only picks the outgoing interface.
    for target in ("224.0.0.251", "192.168.0.1", "10.0.0.1", "8.8.8.8"):
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
                s.connect((target, 9))
                found.append(s.getsockname()[0])
        except OSError:
            pass
    host = socket.gethostname()
    try:
        found += [i[4][0] for i in socket.getaddrinfo(host, None, socket.AF_INET)]
    except OSError:
        pass
    result = [a for a in dict.fromkeys(found)
              if not a.startswith(("127.", "169.254.", "0."))][:4]
    # The .local name keeps working after the router hands out a new address.
    result.append(host if host.endswith(".local") else host.split(".")[0] + ".local")
    return result


class Client:
    def __init__(self, sock, device, incoming, outgoing):
        self.sock = sock
        self.incoming = incoming
        self.outgoing = outgoing
        self.device = device
        self.poses = collections.deque(maxlen=240)
        self.events = collections.deque(maxlen=64)
        self.uploads = collections.deque()
        self.receiving = None
        self.outbox = queue.Queue()
        self.in_flight = 0
        self.lock = threading.Lock()
        self.alive = True

    def close(self):
        self.alive = False
        self.outbox.put(None)
        try:
            self.sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        self.sock.close()


class Receiver:
    """Writes an incoming take to temporary files, one after the other."""

    PARTS = (("motion", MAX_MOTION_BYTES), ("audio", MAX_AUDIO_BYTES),
             ("stamps", MAX_MOTION_BYTES), ("footage", MAX_FOOTAGE_BYTES))

    def __init__(self, message):
        self.left = [int(message.get(name, 0)) for name, _ in self.PARTS]
        if any(not 0 <= size <= limit for size, (_, limit) in zip(self.left, self.PARTS)):
            raise ValueError("take too large")
        info = message.get("footageInfo") or {}
        if not isinstance(message["header"], dict) or not isinstance(info, dict):
            raise ValueError("bad take header")
        # The id ends up in file names.
        if not re.fullmatch(r"[0-9a-f-]{8,64}", str(message["take"])):
            raise ValueError("bad take id")
        values = (float(message.get("audioStart", 0)), int(message.get("rate", 0)), int(message.get("stride", 0)))
        paths = []
        self.files = []
        for name, _ in self.PARTS:
            fd, path = tempfile.mkstemp(prefix="blendercam_", suffix="." + name)
            paths.append(path)
            self.files.append(os.fdopen(fd, "wb"))
        self.upload = Upload(str(message["take"]), message["header"], paths[0], paths[1], *values,
                             paths[2], paths[3], info if self.left[3] else {})

    @property
    def done(self):
        return not any(self.left)

    def write(self, data):
        for i, file in enumerate(self.files):
            part = data[:self.left[i]]
            file.write(part)
            self.left[i] -= len(part)
            data = data[len(part):]
        if data:
            raise ValueError("take longer than announced")

    def close(self):
        for f in self.files:
            f.close()

    def abandon(self):
        self.close()
        self.upload.discard()


class Server:
    def __init__(self, token, name, port):
        self.token = token
        self.name = name
        self.port = port
        self.client = None
        self._listener = None
        self._lock = threading.Lock()
        self._handshakes = threading.Semaphore(MAX_PENDING_HANDSHAKES)

    def start(self):
        listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            if os.name != "nt":
                listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            listener.bind(("0.0.0.0", self.port))
            listener.listen(8)
        except OSError:
            listener.close()
            raise
        self.port = listener.getsockname()[1]
        self._listener = listener
        threading.Thread(target=self._accept, args=(listener,), daemon=True).start()

    def stop(self):
        listener, self._listener = self._listener, None
        if listener:
            try:
                listener.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            listener.close()
        with self._lock:
            client, self.client = self.client, None
        if client:
            client.close()

    # Main-thread API

    def can_send_frame(self):
        client = self.client
        return client is not None and client.in_flight < MAX_FRAMES_IN_FLIGHT

    def send_frame(self, client, pixels, quality, frame_id, pose_time, view=None):
        """view: (view width per metre of distance, what covers the person or None)"""
        with client.lock:
            client.in_flight += 1
        client.outbox.put(("frame", pixels, quality, frame_id, pose_time, view))

    def send_json(self, client, obj):
        client.outbox.put(("json", obj))

    # Threads

    def _accept(self, listener):
        while self._listener is listener:
            try:
                sock, _ = listener.accept()
            except OSError:
                return
            if not self._handshakes.acquire(blocking=False):
                sock.close()
                continue
            threading.Thread(target=self._serve, args=(sock,), daemon=True).start()

    def _serve(self, sock):
        client = None
        try:
            try:
                sock.settimeout(HANDSHAKE_TIMEOUT)
                sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                # A socket timeout restarts with every byte, so also limit the whole handshake.
                deadline = threading.Timer(HANDSHAKE_TIMEOUT, hang_up, (sock,))
                deadline.daemon = True
                deadline.start()
                try:
                    client = self._handshake(sock)
                finally:
                    deadline.cancel()
            finally:
                self._handshakes.release()
            if client is None:
                return
            sock.settimeout(IDLE_TIMEOUT)
            with self._lock:
                if self._listener is None:
                    return
                previous, self.client = self.client, client
            if previous:
                previous.close()
            threading.Thread(target=self._write, args=(client,), daemon=True).start()
            self._read(client)
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            pass  # A dropped or malformed connection only ends that connection.
        finally:
            with self._lock:
                if client is not None and self.client is client:
                    self.client = None
            if client is not None:
                client.close()
                if client.receiving:
                    client.receiving.abandon()
            else:
                sock.close()

    def _handshake(self, sock):
        """Both ends prove they know the QR token without sending it."""
        nonce = secrets.token_hex(16)
        sock.sendall(P.pack_json({"t": "hello", "v": P.VERSION, "nonce": nonce}))
        kind, payload = P.recv_message(sock, P.MAX_HANDSHAKE)
        if kind != P.JSON:
            return None
        auth = json.loads(payload)
        if auth.get("v") != P.VERSION:
            sock.sendall(P.pack_json({"t": "denied", "reason": "version"}))
            return None
        theirs = str(auth["nonce"])
        expected = P.mac(self.token, "client", nonce, theirs)
        if not hmac.compare_digest(expected.encode(), str(auth["mac"]).encode()):
            sock.sendall(P.pack_json({"t": "denied", "reason": "token"}))
            return None
        sock.sendall(P.pack_json({
            "t": "welcome", "name": self.name,
            "mac": P.mac(self.token, "server", theirs, nonce)}))
        return Client(sock, str(auth.get("device", "Device"))[:64],
                      P.Signer(self.token, "app-messages", nonce, theirs),
                      P.Signer(self.token, "blender-messages", nonce, theirs))

    def _read(self, client):
        while client.alive:
            kind, payload = client.incoming.recv(client.sock)
            if kind == P.POSE and len(payload) == P.POSE_FMT.size:
                values = P.POSE_FMT.unpack(payload)
                if np.isfinite(values).all():
                    client.poses.append(values)
            elif kind == P.ACK:
                with client.lock:
                    client.in_flight = max(0, client.in_flight - 1)
            elif kind == P.CHUNK and client.receiving:
                client.receiving.write(payload)
                self._finish_upload(client)
                client.outbox.put(("chunk",))
            elif kind == P.JSON:
                message = json.loads(payload)
                if message.get("t") == "ping":
                    self.send_json(client, {"t": "pong"})
                elif message.get("t") == "take":
                    if client.receiving:
                        client.receiving.abandon()
                    client.receiving = Receiver(message)
                    self._finish_upload(client)
                else:
                    client.events.append(message)

    def _finish_upload(self, client):
        receiver = client.receiving
        if receiver.done:
            receiver.close()
            client.receiving = None
            client.uploads.append(receiver.upload)

    def _write(self, client):
        folder = tempfile.mkdtemp(prefix="blendercam_")
        path = os.path.join(folder, "frame.jpg")
        try:
            while True:
                item = client.outbox.get()
                if item is None:
                    return
                if item[0] == "json":
                    client.sock.sendall(client.outgoing.pack_json(item[1]))
                    continue
                if item[0] == "chunk":
                    client.sock.sendall(client.outgoing.pack(P.CHUNK))
                    continue
                _, pixels, quality, frame_id, pose_time, view = item
                if view:
                    client.sock.sendall(client.outgoing.pack(P.VIEW, encode_view(frame_id, *view)))
                jpeg = encode_jpeg(pixels, quality, path)
                header = P.VIDEO_HEADER.pack(frame_id, pose_time)
                client.sock.sendall(client.outgoing.pack(P.VIDEO, header + jpeg))
        except OSError:
            pass
        finally:
            client.close()
            shutil.rmtree(folder, ignore_errors=True)


def hang_up(sock):
    try:
        sock.shutdown(socket.SHUT_RDWR)
    except OSError:
        pass


def encode_view(frame_id, spread, cover):
    height, width = cover.shape if cover is not None else (0, 0)
    header = P.VIEW_HEADER.pack(frame_id, spread, width, height)
    if cover is None:
        return header
    packer = zlib.compressobj(1, zlib.DEFLATED, -15)  # Raw deflate, which is what Apple calls zlib.
    return header + packer.compress(np.ascontiguousarray(cover[::-1])) + packer.flush()


def encode_jpeg(pixels, quality, path):
    """pixels: bottom-up RGBA rows from the GPU. Uses the OpenImageIO Blender bundles,
    whose Python API can only write to a file."""
    import OpenImageIO as oiio
    rgb = np.ascontiguousarray(pixels[::-1, :, :3])
    height, width, _ = rgb.shape
    spec = oiio.ImageSpec(width, height, 3, oiio.UINT8)
    spec.attribute("Compression", f"jpeg:{quality}")
    output = oiio.ImageOutput.create(path)
    if output is None or not output.open(path, spec):
        raise OSError("JPEG encoder unavailable")
    ok = output.write_image(rgb)
    if not (output.close() and ok):
        raise OSError("JPEG encoding failed")
    with open(path, "rb") as f:
        return f.read()
