import json
import math
import os
import numpy as np
from modules import log

# Make Model (lowercase) --> readout time (ms)
RS_DATABASE = {
    'autel robotics xt701': 25, # Autel Evo II 8k 
    'dji phantom vision fc200': 74, # Phantom 2
    
    'dji fc300s': 33, # Phantom 3 Advanced
    'dji fc300c': 33, # Phantom 3 Standard
    'dji fc300x': 33, # Phantom 3 Professional

    'dji fc330': 33, # Phantom 4
    'dji fc6310': 33, # Phantom 4 Professional

    'dji fc7203': lambda p: 19 if p.get_capture_megapixels() < 10 else 25, # DJI Mavic Mini v1 (at 16:9 => 9MP 19ms, at 4:3 => 12MP 25ms)
    'dji fc2103': 32, # DJI Mavic Air 1
    'dji fc3170': 27, # DJI Mavic Air 2
    'dji fc3411': 32, # DJI Mavic Air 2S
    
    'dji fc220': 64, # DJI Mavic Pro (Platinum)
    'hasselblad l1d-20c': lambda p: 47 if p.get_capture_megapixels() < 17 else 56, # DJI Mavic 2 Pro (at 16:10 => 16.8MP 47ms, at 3:2 => 19.9MP 56ms. 4:3 has 17.7MP with same image height as 3:2 which can be concluded as same sensor readout)
    'hasselblad l2d-20c': 16.6, # DJI Mavic 3 (not enterprise version)

    'dji fc3682': 23, # DJI Mini 3
    'dji fc9589': 18, # DJI Lito X1

    'dji fc3582': lambda p: 26 if p.get_capture_megapixels() < 48 else 60, # DJI Mini 3 pro (at 48MP readout is 60ms, at 12MP it's 26ms) 
    'dji fc8482': lambda p: (
        16 if p.get_capture_megapixels() < 12 else  # 12MP 16:9 mode (actual 9.1MP)
        21 if p.get_capture_megapixels() < 20 else  # 12MP 4:3 mode (actual 12.2MP)
        43 if p.get_capture_megapixels() < 45 else  # 48MP 16:9 mode (actual 36.6MP)
        58                                          # 48MP 4:3 mode (actual 48.8MP)
    ), # DJI Mini 4 Pro (readout varies by resolution and aspect ratio, image heights all different)
    'dji fc9313': lambda p: (
        22 if p.get_capture_megapixels() < 11 else  # 12MP 16:9 (~9.4MP; 3/4 * 29.8ms)
        30 if p.get_capture_megapixels() < 25 else  # 12.5MP 4:3 (29.8ms)
        34 if p.get_capture_megapixels() < 45 else  # 50MP 16:9 (8192x4608 = 37.7MP; 3/4 * 45.2ms = 33.9ms, calibrated 33.7+/-2.8ms)
        45                                          # 50MP 4:3 (8192x6144 = 50.3MP; 45.2ms)
    ), # DJI Mini 5 Pro
    
    'dji fc350': 30, # Inspire 1
    
    'dji mavic2-enterprise-advanced': 31, # DJI Mavic 2 Enterprise Advanced
    'dji zenmuse z30': 8, # DJI Zenmuse Z30
    
    'yuneec e90': 44, # Yuneec E90

    'gopro hero4 black': 30, # GoPro Hero 4 Black
    'gopro hero8 black': 17, # GoPro Hero 8 Black

    'teracube teracube one': 32, # TeraCube TeraCube_One TR1907Q Mobile Phone
    
    'fujifilm x-a5': 186, # FUJIFILM X-A5 Mirrorless Interchangeable Lens Camera

    'fujifilm x-t2': 35, # FUJIFILM X-T2 Mirrorless Interchangeable Lens Camera

    'autel robotics xl724': 29, # Autel Nano+

    'parrot anafi': 39, # Parrot Anafi

    'autel robotics xt705': 30, # Autel EVO II pro

    # Help us add more! 
    # See: https://github.com/WebODM/RSCalibration for instructions
}
DEFAULT_RS_READOUT = 30 # Just a guess

def make_model_key(make, model):
    return ("%s %s" % (make.strip(), model.strip())).lower().strip()

warn_db_missing = {}
info_db_found = {}

def get_rolling_shutter_readout(photo, override_value=0):
    global warn_db_missing
    global info_db_found

    make, model = photo.camera_make, photo.camera_model

    if override_value > 0:
        return override_value
    
    key = make_model_key(make, model)
    if key in RS_DATABASE:
        rsd = RS_DATABASE[key]
        val = DEFAULT_RS_READOUT

        if isinstance(rsd, int) or isinstance(rsd, float):
            val = float(rsd)
        elif callable(rsd):
            val = float(rsd(photo))
        else:
            log.WARNING("Invalid rolling shutter calibration entry, returning default of %sms" % DEFAULT_RS_READOUT)

        if not key in info_db_found:
            log.INFO("Rolling shutter profile for \"%s %s\" selected, using %sms as --rolling-shutter-readout." % (make, model, val))
            info_db_found[key] = True
        
        return val
    else:
        # Warn once
        if not key in warn_db_missing:
            log.WARNING("Rolling shutter readout time for \"%s %s\" is not in our database, using default of %sms which might be incorrect. Use --rolling-shutter-readout to set an actual value (see https://github.com/WebODM/RSCalibration for instructions on how to calculate this value)" % (make, model, DEFAULT_RS_READOUT))
            warn_db_missing[key] = True
        return float(DEFAULT_RS_READOUT)


def _rodrigues_matrix(rvec):
    r = np.asarray(rvec, dtype=np.float64)
    theta = float(np.linalg.norm(r))
    if theta < 1e-12:
        return np.eye(3, dtype=np.float64)
    k = r / theta
    K = np.array([
        [0.0, -k[2], k[1]],
        [k[2], 0.0, -k[0]],
        [-k[1], k[0], 0.0],
    ], dtype=np.float64)
    return np.eye(3, dtype=np.float64) + math.sin(theta) * K + (1.0 - math.cos(theta)) * (K @ K)


def compute_rolling_shutter_pixel_shift(rotation_rvec, velocity_enu, focal_px, depth_m, readout_ms):
    """Compute top-to-bottom rolling shutter pixel shift (shift_x, shift_y) in image pixels.

    Uses OpenSfM's camera convention (+x right, +y down, +z forward) and top-to-bottom
    electronic shutter scan (positive readout_ms).
    """
    if depth_m <= 1e-3 or readout_ms <= 0.0 or focal_px <= 0.0:
        return (0.0, 0.0)
    R = _rodrigues_matrix(rotation_rvec)
    v_cam = R @ np.asarray(velocity_enu, dtype=np.float64)
    t_s = float(readout_ms) / 1000.0
    scale = (t_s * float(focal_px)) / float(depth_m)
    return (float(v_cam[0] * scale), float(v_cam[1] * scale))


def deskew_image_rolling_shutter(image, shift_x, shift_y, use_metal=True):
    """Deskew a single image for rolling shutter using Metal GPU (macOS) or cv2.remap fallback."""
    if image is None or (abs(shift_x) < 0.05 and abs(shift_y) < 0.05):
        return image

    if use_metal:
        try:
            from modules import metal as odx_metal
            out = odx_metal.deskew_rs(image, shift_x, shift_y)
            if out is not None:
                return out
        except Exception as e:
            log.WARNING("Metal rolling shutter deskew failed, falling back to CPU: %s" % str(e))

    import cv2
    h, w = image.shape[:2]
    H = float(h)
    denom = 1.0 + float(shift_y) / H
    if abs(denom) < 1e-3:
        return image
    yy = np.arange(h, dtype=np.float32)
    t_rs = (yy / H - 0.5) / denom
    xx = np.arange(w, dtype=np.float32)[None, :]
    map_x = np.broadcast_to(xx, (h, w)) - (t_rs * float(shift_x))[:, None]
    map_y = np.broadcast_to((yy - t_rs * float(shift_y))[:, None], (h, w))
    return cv2.remap(
        image,
        np.ascontiguousarray(map_x, dtype=np.float32),
        np.ascontiguousarray(map_y, dtype=np.float32),
        interpolation=cv2.INTER_CUBIC,
        borderMode=cv2.BORDER_REPLICATE,
    )


class RollingShutterDeskewer:
    """Computes per-shot rolling shutter pixel shifts from OpenSfM reconstruction & EXIFs
    and deskews images during undistortion (fork-safe: Metal is initialized lazily in workers).
    """

    def __init__(self, opensfm_project_path, use_metal=True, max_shift_px=250.0):
        self.use_metal = bool(use_metal)
        self.shifts = {}
        self._load_shifts(opensfm_project_path, max_shift_px)

    def _load_shifts(self, opensfm_project_path, max_shift_px):
        # Prefer topocentric ENU reconstruction so shot rotations match EXIF ENU velocity exactly
        topo_path = os.path.join(opensfm_project_path, "reconstruction_topocentric.json")
        recon_path = topo_path if os.path.isfile(topo_path) else os.path.join(opensfm_project_path, "reconstruction.json")
        exif_dir = os.path.join(opensfm_project_path, "exif")
        if not os.path.isfile(recon_path) or not os.path.isdir(exif_dir):
            return

        try:
            with open(recon_path, "r") as f:
                recons = json.load(f)
        except Exception as e:
            log.WARNING("RollingShutterDeskewer: cannot read %s: %s" % (recon_path, str(e)))
            return

        for recon in recons:
            cameras = recon.get("cameras", {})
            shots = recon.get("shots", {})
            points_dict = recon.get("points", {})
            if not shots or not points_dict:
                continue

            pts_list = [p["coordinates"] for p in points_dict.values() if "coordinates" in p]
            if not pts_list:
                continue
            pts = np.asarray(pts_list, dtype=np.float64)
            # Subsample uniformly if huge so per-shot depth lookup stays instant
            if len(pts) > 8000:
                step = max(1, len(pts) // 8000)
                pts = pts[::step]

            # Preload EXIFs and compute fallback velocities from poses if EXIF speed is missing
            exifs = {}
            missing_speed = False
            for shot_id in shots:
                ep = os.path.join(exif_dir, "%s.exif" % shot_id)
                if not os.path.isfile(ep):
                    continue
                try:
                    with open(ep, "r") as ef:
                        exifs[shot_id] = json.load(ef)
                except Exception:
                    continue
                if "speed" not in exifs[shot_id]:
                    missing_speed = True

            if missing_speed and exifs:
                ordered = sorted(
                    exifs.keys(),
                    key=lambda s: (exifs[s].get("capture_time", 0.0), s.lower()),
                )
                prev_origin = None
                prev_time = None
                prev_cam = None
                for sid in ordered:
                    sh = shots[sid]
                    R = _rodrigues_matrix(sh["rotation"])
                    origin = -R.T @ np.asarray(sh["translation"], dtype=np.float64)
                    t_cap = exifs[sid].get("capture_time", 0.0)
                    cam_id = exifs[sid].get("camera")
                    if "speed" not in exifs[sid]:
                        if prev_origin is not None and cam_id == prev_cam and t_cap > prev_time:
                            exifs[sid]["speed"] = ((origin - prev_origin) / (t_cap - prev_time)).tolist()
                        else:
                            exifs[sid]["speed"] = [0.0, 0.0, 0.0]
                    prev_origin, prev_time, prev_cam = origin, t_cap, cam_id

            for shot_id, sh in shots.items():
                ex = exifs.get(shot_id)
                if not ex:
                    continue
                readout_ms = float(ex.get("rolling_shutter", 0.0) or 0.0)
                speed = ex.get("speed")
                if readout_ms <= 0.0 or not speed:
                    continue

                cam = cameras.get(sh.get("camera"))
                if not cam:
                    continue
                w = float(cam.get("width", 0))
                h = float(cam.get("height", 0))
                if w <= 0 or h <= 0:
                    continue
                focal_norm = float(cam.get("focal", cam.get("focal_x", 0.85)))
                focal_px = focal_norm * max(w, h)

                R = _rodrigues_matrix(sh["rotation"])
                t_vec = np.asarray(sh["translation"], dtype=np.float64)
                pts_cam = (pts @ R.T) + t_vec
                z = pts_cam[:, 2]
                valid = z > 1.0
                if np.any(valid):
                    u = pts_cam[valid, 0] / z[valid]
                    v = pts_cam[valid, 1] / z[valid]
                    in_fov = (np.abs(u) <= 0.55 * w / focal_px) & (np.abs(v) <= 0.55 * h / focal_px)
                    z_in = z[valid][in_fov]
                    depth_m = float(np.median(z_in)) if len(z_in) >= 5 else float(np.median(z[valid]))
                else:
                    continue

                sx, sy = compute_rolling_shutter_pixel_shift(
                    sh["rotation"], speed, focal_px, depth_m, readout_ms
                )
                if math.hypot(sx, sy) <= max_shift_px:
                    self.shifts[shot_id] = (sx, sy)

        if self.shifts:
            mags = [math.hypot(sx, sy) for sx, sy in self.shifts.values()]
            log.INFO(
                "RollingShutterDeskewer ready for %d shots (median shift %.1f px, max %.1f px, metal=%s)"
                % (len(self.shifts), float(np.median(mags)), max(mags), self.use_metal)
            )

    def __call__(self, shot_id, image):
        shift = self.shifts.get(shot_id)
        if shift is None:
            return image
        return deskew_image_rolling_shutter(image, shift[0], shift[1], use_metal=self.use_metal)


