# SPDX-License-Identifier: GPL-3.0-or-later
"""Wire format shared with the iOS app. See docs/protocol.md. No bpy imports."""
import hashlib
import hmac
import json
import struct

VERSION = 2

JSON = 1   # both ways: UTF-8 object with a "t" key
POSE = 2   # app -> Blender
VIDEO = 3  # Blender -> app
ACK = 4    # app -> Blender
CHUNK = 5  # app -> Blender: part of a take. Blender -> app, empty: ready for more

HEADER = struct.Struct(">IB")          # length of (type + payload), type
POSE_FMT = struct.Struct("<d8fB")      # time, x y z, qw qx qy qz, lens or 0, flags
VIDEO_HEADER = struct.Struct("<Id")    # frame id, time of the pose it shows

FLAG_REALIGN = 1   # tracking restarted: carry on from where the camera is now
FLAG_RECENTER = 2  # user asked to go back to the starting position

MAX_INBOUND = 64 * 1024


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


def recv_message(sock):
    length, kind = HEADER.unpack(recv_exact(sock, HEADER.size))
    if not 1 <= length <= MAX_INBOUND:
        raise ValueError("bad message length")
    return kind, recv_exact(sock, length - 1)


def mac(token, role, first_nonce, second_nonce):
    message = f"{role}|{first_nonce}|{second_nonce}".encode()
    return hmac.new(token.encode(), message, hashlib.sha256).hexdigest()
