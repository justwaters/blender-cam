# SPDX-License-Identifier: GPL-3.0-or-later
"""Maps device poses to camera transforms."""
from math import atan2, pi

from mathutils import Matrix, Quaternion, Vector

# ARKit's world is Y-up and Blender's is Z-up. Both cameras look down local -Z with +Y up.
Y_UP_TO_Z_UP = Matrix.Rotation(pi / 2, 4, "X")


def pose_matrix(x, y, z, qw, qx, qy, qz):
    rotation = Quaternion((qw, qx, qy, qz)).normalized().to_matrix().to_4x4()
    return Y_UP_TO_Z_UP @ Matrix.Translation((x, y, z)) @ rotation


def heading(matrix):
    """Compass direction the camera faces, also valid looking straight up or down."""
    rotation = matrix.to_3x3()
    forward = rotation @ Vector((0, 0, -1))
    if forward.xy.length < 0.2 * forward.length:
        up = rotation @ Vector((0, 1, 0))
        forward = up if forward.z < 0 else -up
    return atan2(forward.y, forward.x)


class Aligner:
    """Places the user's room in the scene. Only heading and position are matched, so
    pitch and roll always follow gravity and the horizon stays level."""

    def __init__(self):
        self.offset = None

    def align(self, camera, pose, units_per_meter):
        turn = Matrix.Rotation(heading(camera) - heading(pose), 4, "Z")
        start = turn @ (pose.translation * units_per_meter)
        self.offset = Matrix.Translation(camera.translation - start) @ turn

    def apply(self, pose, units_per_meter):
        scaled = pose.copy()
        scaled.translation = pose.translation * units_per_meter
        return self.offset @ scaled
