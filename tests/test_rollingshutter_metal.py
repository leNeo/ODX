import json
import math
import os
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest import mock

import numpy as np

from modules.gpu import has_odx_metal_matcher, has_odx_metal_sift
from modules import metal as odx_metal
from modules.rollingshutter import (
    RollingShutterDeskewer,
    compute_rolling_shutter_pixel_shift,
    get_rolling_shutter_readout,
)


class _DummyPhoto:
    def __init__(self, make, model, width, height):
        self.camera_make = make
        self.camera_model = model
        self.width = width
        self.height = height

    def get_capture_megapixels(self):
        return (self.width * self.height) / 1e6


class TestRollingShutterAndMetal(unittest.TestCase):
    def test_mini5_pro_fc9313_readout_modes(self):
        # 12MP 16:9 (~9.4MP)
        self.assertEqual(get_rolling_shutter_readout(_DummyPhoto("DJI", "FC9313", 4096, 2304)), 22.0)
        # 12.5MP 4:3
        self.assertEqual(get_rolling_shutter_readout(_DummyPhoto("DJI", "FC9313", 4096, 3072)), 30.0)
        # 50MP 16:9 (8192x4608 = 37.7MP)
        self.assertEqual(get_rolling_shutter_readout(_DummyPhoto("DJI", "FC9313", 8192, 4608)), 34.0)
        # 50MP 4:3 (8192x6144 = 50.3MP)
        self.assertEqual(get_rolling_shutter_readout(_DummyPhoto("DJI", "FC9313", 8192, 6144)), 45.0)
        # Explicit override takes precedence
        self.assertEqual(get_rolling_shutter_readout(_DummyPhoto("DJI", "FC9313", 8192, 4608), 35.5), 35.5)

    def test_compute_rolling_shutter_pixel_shift_nadir(self):
        # Nadir camera aligned with ENU: +X_cam=East, +Y_cam=South (-North), +Z_cam=Down (-Up)
        # Rotation matrix diag(1, -1, -1) is 180 deg around X -> rvec = [pi, 0, 0]
        rvec = [math.pi, 0.0, 0.0]
        # Flying North at 5.0 m/s in ENU -> velocity_enu = [0, +5, 0] -> v_cam = [0, -5, 0]
        # f_px = 5500 px at depth 55 m -> GSD = 0.01 m/px; readout = 33 ms -> shift_y = -5 * 0.033 / 0.01 = -16.5 px
        sx, sy = compute_rolling_shutter_pixel_shift(rvec, [0.0, 5.0, 0.0], focal_px=5500.0, depth_m=55.0, readout_ms=33.0)
        self.assertAlmostEqual(sx, 0.0, places=5)
        self.assertAlmostEqual(sy, -16.5, places=5)

    def test_deskewer_loads_topocentric_reconstruction_and_depth(self):
        with tempfile.TemporaryDirectory() as tmp:
            exif_dir = os.path.join(tmp, "exif")
            os.makedirs(exif_dir)
            # Nadir camera at (0, 0, 55) looking down (R = diag(1, -1, -1), t = -R C = (0, 0, 55))
            recon = [{
                "cameras": {
                    "cam1": {"width": 8192, "height": 4608, "focal": 5500.0 / 8192.0}
                },
                "shots": {
                    "img1.dng": {
                        "camera": "cam1",
                        "rotation": [math.pi, 0.0, 0.0],
                        "translation": [0.0, 0.0, 55.0],
                    }
                },
                "points": {
                    str(i): {"coordinates": [float(x), float(y), 0.0]}
                    for i, (x, y) in enumerate([(-10, -10), (0, 0), (10, 5), (-5, 8), (8, -6), (2, 2)])
                },
            }]
            with open(os.path.join(tmp, "reconstruction_topocentric.json"), "w") as f:
                json.dump(recon, f)
            with open(os.path.join(exif_dir, "img1.dng.exif"), "w") as f:
                json.dump({"camera": "cam1", "speed": [0.0, 5.0, 0.0], "rolling_shutter": 33.0}, f)

            deskewer = RollingShutterDeskewer(tmp, use_metal=False)
            self.assertIn("img1.dng", deskewer.shifts)
            sx, sy = deskewer.shifts["img1.dng"]
            self.assertAlmostEqual(sx, 0.0, places=4)
            self.assertAlmostEqual(sy, -16.5, places=4)

    def test_has_odx_metal_matcher_flags(self):
        args_ok = SimpleNamespace(no_gpu=False)
        args_no = SimpleNamespace(no_gpu=True)
        with mock.patch.dict(os.environ, {}, clear=True), \
             mock.patch.object(sys, "platform", "darwin"), \
             mock.patch("os.path.exists", return_value=True), \
             mock.patch.object(odx_metal, "library_exists", return_value=True):
            self.assertTrue(has_odx_metal_matcher(args_ok))
            self.assertFalse(has_odx_metal_matcher(args_no))

        with mock.patch.dict(os.environ, {"ODX_DISABLE_METAL": "1"}, clear=True), \
             mock.patch.object(sys, "platform", "darwin"), \
             mock.patch("os.path.exists", return_value=True), \
             mock.patch.object(odx_metal, "library_exists", return_value=True):
            self.assertFalse(has_odx_metal_matcher(args_ok))
            self.assertFalse(has_odx_metal_sift(args_ok))

        with mock.patch.dict(os.environ, {"ODX_DISABLE_METAL_SIFT": "1"}, clear=True), \
             mock.patch.object(sys, "platform", "darwin"), \
             mock.patch("os.path.exists", return_value=True), \
             mock.patch.object(odx_metal, "library_exists", return_value=True):
            self.assertTrue(has_odx_metal_matcher(args_ok))
            self.assertFalse(has_odx_metal_sift(args_ok))

        with mock.patch.dict(os.environ, {"ODX_DISABLE_METAL_MATCHER": "1"}, clear=True), \
             mock.patch.object(sys, "platform", "darwin"), \
             mock.patch("os.path.exists", return_value=True), \
             mock.patch.object(odx_metal, "library_exists", return_value=True):
            self.assertFalse(has_odx_metal_matcher(args_ok))
            self.assertTrue(has_odx_metal_sift(args_ok))

    def test_metal_live_matching_and_deskew(self):
        if not odx_metal.is_available():
            self.skipTest("Apple Metal library not available in this environment")

        rng = np.random.default_rng(7)
        d1 = rng.uniform(0, 100, size=(600, 128)).astype(np.float32)
        d2 = rng.uniform(0, 100, size=(550, 128)).astype(np.float32)
        for k in range(120):
            d2[k * 3] = d1[k * 4] + rng.normal(0, 2.0, size=128).astype(np.float32)

        # Reference exact L2 symmetric matches
        dist2 = np.maximum(
            np.sum(d1 ** 2, axis=1, keepdims=True) + np.sum(d2 ** 2, axis=1)[None, :] - 2.0 * (d1 @ d2.T),
            0.0,
        )
        ratio2 = 0.8 ** 2
        r_idx = np.argsort(dist2, axis=1)[:, :2]
        c_idx = np.argsort(dist2, axis=0)[:2, :]
        ref_ij = {
            (i, int(r_idx[i, 0]))
            for i in range(len(d1))
            if dist2[i, r_idx[i, 0]] < ratio2 * dist2[i, r_idx[i, 1]]
        }
        ref_ji = {
            (int(c_idx[0, j]), j)
            for j in range(len(d2))
            if dist2[c_idx[0, j], j] < ratio2 * dist2[c_idx[1, j], j]
        }
        self.assertEqual(set(odx_metal.match_l2(d1, d2, 0.8, symmetric=False)), ref_ij)
        self.assertEqual(set(odx_metal.match_l2(d1, d2, 0.8, symmetric=True)), ref_ij & ref_ji)

        # Binary descriptors must signal CPU Hamming fallback
        b1 = rng.integers(0, 256, size=(64, 32), dtype=np.uint8)
        self.assertIsNone(odx_metal.match_l2(b1, b1))

        # Deskew identity & synthetic shear recovery (u8 & u16)
        h, w = 256, 256
        yy, xx = np.mgrid[0:h, 0:w].astype(np.float32)
        # Smooth 2D sine pattern warped by synthetic RS shift (sx=+12, sy=-8)
        sx, sy = 12.0, -8.0
        # Forward RS image: at pixel (x, y_rs), sample GS at (x + (y_rs/h - 0.5)*sx, y_rs + (y_rs/h - 0.5)*sy)
        t_rs = yy / h - 0.5
        gs = (128.0 + 80.0 * np.sin(xx * 0.08) * np.cos(yy * 0.08))
        rs = (128.0 + 80.0 * np.sin((xx + t_rs * sx) * 0.08) * np.cos((yy + t_rs * sy) * 0.08))

        rs_u8 = np.repeat(np.clip(np.rint(rs), 0, 255).astype(np.uint8)[:, :, None], 3, axis=2)
        rec_u8 = odx_metal.deskew_rs(rs_u8, sx, sy)
        # Check interior error away from border clamp
        interior_err = np.mean(np.abs(rec_u8[24:-24, 24:-24, 0].astype(np.float32) - gs[24:-24, 24:-24]))
        self.assertLess(interior_err, 0.6)

        rs_u16 = (rs * 256.0).astype(np.uint16)
        rec_u16 = odx_metal.deskew_rs(rs_u16, sx, sy)
        interior_err16 = np.mean(np.abs(rec_u16[24:-24, 24:-24].astype(np.float32) - (gs * 256.0)[24:-24, 24:-24])) / 256.0
        self.assertLess(interior_err16, 0.3)

        # SIFT_METAL extraction + 90-deg rotation invariance & subpixel alignment check
        h_s, w_s = 320, 320
        ys, xs = np.mgrid[0:h_s, 0:w_s].astype(np.float32)
        tex = np.zeros((h_s, w_s), dtype=np.float32)
        for bx, by, r, amp in [
            (60, 70, 5.0, 120.0), (140, 80, 7.0, -110.0), (230, 90, 6.0, 115.0),
            (80, 170, 8.0, -120.0), (170, 160, 5.5, 125.0), (250, 210, 7.5, -115.0),
            (95, 250, 6.5, 110.0), (195, 255, 5.0, -105.0), (120, 125, 4.5, 100.0),
        ]:
            tex += amp * np.exp(-((xs - bx) ** 2 + (ys - by) ** 2) / (2.0 * r * r))
        tex += 30.0 * np.sin(xs * 0.13) * np.cos(ys * 0.17)
        im_s = np.clip(128.0 + tex, 0, 255).astype(np.uint8)
        pts1, desc1 = odx_metal.extract_sift(im_s, peak_threshold=0.04, min_features=10, root_sift=True)
        self.assertGreater(len(pts1), 10)
        self.assertEqual(pts1.shape[1], 4)
        self.assertEqual(desc1.shape[1], 128)
        self.assertTrue(np.allclose(np.linalg.norm(desc1, axis=1), 1.0, atol=1e-2))

        im_rot = np.ascontiguousarray(np.rot90(im_s, 1))
        pts2, desc2 = odx_metal.extract_sift(im_rot, peak_threshold=0.04, min_features=10, root_sift=True)
        m_rot = odx_metal.match_l2(desc1, desc2, lowes_ratio=0.8, symmetric=True)
        self.assertGreater(len(m_rot), 8)
        p1 = pts1[[a for a, _ in m_rot], :2]
        p2 = pts2[[b for _, b in m_rot], :2]
        err_rot = np.hypot(p2[:, 0] - p1[:, 1], p2[:, 1] - ((w_s - 1) - p1[:, 0]))
        self.assertLess(float(np.median(err_rot)), 0.35)


if __name__ == "__main__":
    unittest.main()
