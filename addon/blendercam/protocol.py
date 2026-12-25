# SPDX-License-Identifier: GPL-3.0-or-later
"""Wire format shared with the iOS app. See docs/protocol.md. No bpy imports."""
import hashlib
import hmac
import json
import struct

VERSION = 4

JSON = 1   # both ways: UTF-8 object with a "t" key
POSE = 2   # app -> Blender
VIDEO = 3  # Blender -> app
ACK = 4    # app -> Blender
VIEW = 6   # Blender -> app: goes with the next video frame, while the app films a person
CHUNK = 5  # app -> Blender: part of a take. Blender -> app, empty: ready for more

HEADER = struct.Struct(">IB")          # length of (type + payload), type
POSE_FMT = struct.Struct("<d10fB")     # time, x y z, qw qx qy qz, lens, focus, f-stop, flags
VIDEO_HEADER = struct.Struct("<Id")    # frame id, time of the pose it shows

VIEW_HEADER = struct.Struct("<IfHH")   # frame id, view width per metre of distance, mask width and height

FLAG_REALIGN = 1   # tracking restarted: carry on from where the camera is now
FLAG_RECENTER = 2  # user asked to go back to the starting position

MAX_INBOUND = 64 * 1024
MAX_HANDSHAKE = 1024
TAG_SIZE = 16


def pack(kind, payload=b""):
    return HEADER.pack(len(payload) + 1, kind) + payload


def pack_json(obj):
    return pack(JSON, json.dumps(obj, separators=(",", ":")).encode())


def recv_exact(sock, count):
    data = bytearray()
    while len(data) < count:
        chunk = sock.recv(count - len(data))
        if not chunk:
            raise ConnectionError("closed")
        data += chunk
    return bytes(data)


def recv_message(sock, limit=None):
    length, kind = HEADER.unpack(recv_exact(sock, HEADER.size))
    if not 1 <= length <= (limit or MAX_INBOUND):
        raise ValueError("bad message length")
    return kind, recv_exact(sock, length - 1)


def mac(token, role, first_nonce, second_nonce):
    message = f"{role}|{first_nonce}|{second_nonce}".encode()
    return hmac.new(token.encode(), message, hashlib.sha256).hexdigest()


class Signer:
    """Signs or checks one direction of a session. The counter makes a changed, dropped, repeated
    or reordered message fail, so nobody on the network can alter a paired connection."""

    def __init__(self, token, role, server_nonce, client_nonce):
        self.key = bytes.fromhex(mac(token, role, server_nonce, client_nonce))
        self.counter = 0

    def _tag(self, kind, payload):
        prefix = struct.pack(">QB", self.counter, kind)
        self.counter += 1
        return hmac.digest(self.key, prefix + payload, "sha256")[:TAG_SIZE]

    def pack(self, kind, payload=b""):
        return pack(kind, payload + self._tag(kind, payload))

    def pack_json(self, obj):
        return self.pack(JSON, json.dumps(obj, separators=(",", ":")).encode())

    def recv(self, sock):
        kind, data = recv_message(sock)
        payload, tag = data[:-TAG_SIZE], data[-TAG_SIZE:]
        if not hmac.compare_digest(self._tag(kind, payload), tag):
            raise ValueError("bad signature")
        return kind, payload
