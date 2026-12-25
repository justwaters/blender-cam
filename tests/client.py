"""A stand-in for the app: pairs with a session and signs messages."""
import json
import socket


class Device:
    def __init__(self, P, session, token=None):
        self.P = P
        self.sock = socket.create_connection(("127.0.0.1", session.server.port), 5)
        self.sock.settimeout(40)  # Blender goes quiet for seconds while it compiles shaders.
        token = token or session.server.token
        hello = json.loads(P.recv_message(self.sock)[1])
        self.nonce = hello["nonce"]
        self.sock.sendall(P.pack_json({
            "t": "auth", "v": P.VERSION, "nonce": "abc", "device": "Test",
            "mac": P.mac(token, "client", self.nonce, "abc")}))
        self.reply = json.loads(P.recv_message(self.sock)[1])
        self.outgoing = P.Signer(token, "app-messages", self.nonce, "abc")
        self.incoming = P.Signer(token, "blender-messages", self.nonce, "abc")

    def send(self, kind, payload=b""):
        self.sock.sendall(self.outgoing.pack(kind, payload))

    def json(self, obj):
        self.sock.sendall(self.outgoing.pack_json(obj))

    def recv(self):
        return self.incoming.recv(self.sock)
