"""Apple Metal acceleration backend for OpenSfM matching and rolling-shutter deskewing.

Lazy-loads libodx_metal.dylib so importing this module never initializes Metal
before a process fork().
"""
import ctypes
import os
import sys
from typing import List, Optional, Tuple

import numpy as np

_LIB = None
_LIB_LOAD_ATTEMPTED = False


def _env_flag_enabled(name: str) -> bool:
    return os.environ.get(name, "").strip().lower() not in ("", "0", "false", "no")


def metal_disabled_by_env() -> bool:
    return (
        _env_flag_enabled("ODM_NO_GPU")
        or _env_flag_enabled("ODX_NO_GPU")
        or _env_flag_enabled("ODX_DISABLE_METAL")
    )


def _candidate_library_paths() -> List[str]:
    paths: List[str] = []
    override = os.environ.get("ODX_METAL_LIB", "").strip()
    if override:
        paths.append(override)
    here = os.path.dirname(os.path.abspath(__file__))
    odx_root = os.path.abspath(os.path.join(here, "..", ".."))
    paths.append(os.path.join(here, "libodx_metal.dylib"))
    paths.append(os.path.join(odx_root, "SuperBuild", "install", "lib", "libodx_metal.dylib"))
    return paths


def _load_lib():
    global _LIB, _LIB_LOAD_ATTEMPTED
    if _LIB_LOAD_ATTEMPTED:
        return _LIB
    _LIB_LOAD_ATTEMPTED = True

    if sys.platform != "darwin" or metal_disabled_by_env():
        return None

    for path in _candidate_library_paths():
        if not os.path.isfile(path):
            continue
        try:
            lib = ctypes.CDLL(path)
            lib.odx_metal_available.argtypes = []
            lib.odx_metal_available.restype = ctypes.c_int

            lib.odx_metal_device_name.argtypes = [ctypes.c_char_p, ctypes.c_int]
            lib.odx_metal_device_name.restype = ctypes.c_int

            lib.odx_metal_match_l2.argtypes = [
                ctypes.POINTER(ctypes.c_float),
                ctypes.c_int,
                ctypes.POINTER(ctypes.c_float),
                ctypes.c_int,
                ctypes.c_int,
                ctypes.c_float,
                ctypes.c_int,
                ctypes.POINTER(ctypes.c_int),
                ctypes.POINTER(ctypes.c_int),
                ctypes.c_int,
            ]
            lib.odx_metal_match_l2.restype = ctypes.c_int

            lib.odx_metal_deskew_rs_u8.argtypes = [
                ctypes.POINTER(ctypes.c_uint8),
                ctypes.POINTER(ctypes.c_uint8),
                ctypes.c_int,
                ctypes.c_int,
                ctypes.c_int,
                ctypes.c_float,
                ctypes.c_float,
            ]
            lib.odx_metal_deskew_rs_u8.restype = ctypes.c_int

            lib.odx_metal_deskew_rs_u16.argtypes = [
                ctypes.POINTER(ctypes.c_uint16),
                ctypes.POINTER(ctypes.c_uint16),
                ctypes.c_int,
                ctypes.c_int,
                ctypes.c_int,
                ctypes.c_float,
                ctypes.c_float,
            ]
            lib.odx_metal_deskew_rs_u16.restype = ctypes.c_int

            lib.odx_metal_remap_u8.argtypes = [
                ctypes.POINTER(ctypes.c_uint8),
                ctypes.c_int,
                ctypes.c_int,
                ctypes.POINTER(ctypes.c_float),
                ctypes.POINTER(ctypes.c_float),
                ctypes.POINTER(ctypes.c_uint8),
                ctypes.c_int,
                ctypes.c_int,
                ctypes.c_int,
                ctypes.c_float,
                ctypes.c_float,
            ]
            lib.odx_metal_remap_u8.restype = ctypes.c_int

            lib.odx_metal_remap_u16.argtypes = [
                ctypes.POINTER(ctypes.c_uint16),
                ctypes.c_int,
                ctypes.c_int,
                ctypes.POINTER(ctypes.c_float),
                ctypes.POINTER(ctypes.c_float),
                ctypes.POINTER(ctypes.c_uint16),
                ctypes.c_int,
                ctypes.c_int,
                ctypes.c_int,
                ctypes.c_float,
                ctypes.c_float,
            ]
            lib.odx_metal_remap_u16.restype = ctypes.c_int

            lib.odx_metal_sift_extract.argtypes = [
                ctypes.POINTER(ctypes.c_uint8),
                ctypes.c_int,
                ctypes.c_int,
                ctypes.c_float,
                ctypes.c_float,
                ctypes.c_int,
                ctypes.c_float,
                ctypes.c_int,
                ctypes.c_int,
                ctypes.c_int,
                ctypes.POINTER(ctypes.c_float),
                ctypes.POINTER(ctypes.c_float),
                ctypes.c_int,
            ]
            lib.odx_metal_sift_extract.restype = ctypes.c_int

            if lib.odx_metal_available() == 1:
                _LIB = lib
                return _LIB
        except OSError:
            continue
    return None


def library_exists() -> bool:
    """Check if libodx_metal.dylib is present on disk without initializing Metal (fork-safe)."""
    if sys.platform != "darwin" or metal_disabled_by_env():
        return False
    return any(os.path.isfile(p) for p in _candidate_library_paths())


def is_available() -> bool:
    if sys.platform != "darwin" or metal_disabled_by_env():
        return False
    return _load_lib() is not None


def device_name() -> Optional[str]:
    lib = _load_lib()
    if lib is None:
        return None
    buf = ctypes.create_string_buffer(256)
    if lib.odx_metal_device_name(buf, 256) == 0:
        return buf.value.decode("utf-8", errors="replace")
    return None


def match_l2(
    d1: np.ndarray,
    d2: np.ndarray,
    lowes_ratio: float = 0.8,
    symmetric: bool = True,
) -> Optional[List[Tuple[int, int]]]:
    """Exact L2 descriptor matching on Metal GPU with Lowe's ratio test.

    Returns None if Metal is unavailable or descriptors are not float32-compatible,
    signalling the caller to fall back to CPU.
    """
    lib = _load_lib()
    if lib is None:
        return None
    if d1 is None or d2 is None or d1.ndim != 2 or d2.ndim != 2:
        return []
    if d1.dtype == np.uint8 or d2.dtype == np.uint8:
        # Binary descriptors use Hamming distance, not L2
        return None
    n1, dim1 = d1.shape
    n2, dim2 = d2.shape
    if n1 < 2 or n2 < 2 or dim1 != dim2 or dim1 <= 0:
        return []

    a = np.ascontiguousarray(d1, dtype=np.float32)
    b = np.ascontiguousarray(d2, dtype=np.float32)
    max_out = min(n1, n2) if symmetric else n1
    out_i = np.empty(max_out, dtype=np.int32)
    out_j = np.empty(max_out, dtype=np.int32)

    count = lib.odx_metal_match_l2(
        a.ctypes.data_as(ctypes.POINTER(ctypes.c_float)),
        n1,
        b.ctypes.data_as(ctypes.POINTER(ctypes.c_float)),
        n2,
        dim1,
        float(lowes_ratio),
        1 if symmetric else 0,
        out_i.ctypes.data_as(ctypes.POINTER(ctypes.c_int)),
        out_j.ctypes.data_as(ctypes.POINTER(ctypes.c_int)),
        max_out,
    )
    if count < 0:
        return None
    if count == 0:
        return []
    return list(zip(out_i[:count].tolist(), out_j[:count].tolist()))


def deskew_rs(image: np.ndarray, shift_x: float, shift_y: float) -> Optional[np.ndarray]:
    """Rolling-shutter deskewing on Metal GPU using Catmull-Rom bicubic sampling.

    Returns None if Metal is unavailable or dtype/channels are unsupported.
    """
    lib = _load_lib()
    if lib is None or image is None:
        return None
    if image.dtype not in (np.uint8, np.uint16):
        return None

    was_2d = image.ndim == 2
    if was_2d:
        h, w = image.shape
        c = 1
        src = np.ascontiguousarray(image[:, :, None])
    elif image.ndim == 3 and 1 <= image.shape[2] <= 4:
        h, w, c = image.shape
        src = np.ascontiguousarray(image)
    else:
        return None

    dst = np.empty_like(src)
    if src.dtype == np.uint8:
        rc = lib.odx_metal_deskew_rs_u8(
            src.ctypes.data_as(ctypes.POINTER(ctypes.c_uint8)),
            dst.ctypes.data_as(ctypes.POINTER(ctypes.c_uint8)),
            w, h, c, float(shift_x), float(shift_y),
        )
    else:
        rc = lib.odx_metal_deskew_rs_u16(
            src.ctypes.data_as(ctypes.POINTER(ctypes.c_uint16)),
            dst.ctypes.data_as(ctypes.POINTER(ctypes.c_uint16)),
            w, h, c, float(shift_x), float(shift_y),
        )
    if rc != 0:
        return None
    return dst[:, :, 0] if was_2d else dst


def remap_bicubic(
    image: np.ndarray,
    map_x: np.ndarray,
    map_y: np.ndarray,
    shift_x: float = 0.0,
    shift_y: float = 0.0,
) -> Optional[np.ndarray]:
    """GPU bicubic remap with optional fused rolling-shutter deskewing."""
    lib = _load_lib()
    if lib is None or image is None:
        return None
    if image.dtype not in (np.uint8, np.uint16):
        return None

    was_2d = image.ndim == 2
    if was_2d:
        src_h, src_w = image.shape
        c = 1
        src = np.ascontiguousarray(image[:, :, None])
    elif image.ndim == 3 and 1 <= image.shape[2] <= 4:
        src_h, src_w, c = image.shape
        src = np.ascontiguousarray(image)
    else:
        return None

    mx = np.ascontiguousarray(map_x, dtype=np.float32)
    my = np.ascontiguousarray(map_y, dtype=np.float32)
    if mx.ndim != 2 or mx.shape != my.shape:
        return None
    dst_h, dst_w = mx.shape
    dst = np.empty((dst_h, dst_w, c), dtype=src.dtype)

    if src.dtype == np.uint8:
        rc = lib.odx_metal_remap_u8(
            src.ctypes.data_as(ctypes.POINTER(ctypes.c_uint8)),
            src_w, src_h,
            mx.ctypes.data_as(ctypes.POINTER(ctypes.c_float)),
            my.ctypes.data_as(ctypes.POINTER(ctypes.c_float)),
            dst.ctypes.data_as(ctypes.POINTER(ctypes.c_uint8)),
            dst_w, dst_h, c, float(shift_x), float(shift_y),
        )
    else:
        rc = lib.odx_metal_remap_u16(
            src.ctypes.data_as(ctypes.POINTER(ctypes.c_uint16)),
            src_w, src_h,
            mx.ctypes.data_as(ctypes.POINTER(ctypes.c_float)),
            my.ctypes.data_as(ctypes.POINTER(ctypes.c_float)),
            dst.ctypes.data_as(ctypes.POINTER(ctypes.c_uint16)),
            dst_w, dst_h, c, float(shift_x), float(shift_y),
        )
    if rc != 0:
        return None
    return dst[:, :, 0] if was_2d else dst


def extract_sift(
    gray: np.ndarray,
    peak_threshold: float = 0.04,
    edge_threshold: float = 10.0,
    octave_layers: int = 3,
    sigma: float = 1.6,
    min_features: int = 0,
    max_features: int = 0,
    root_sift: bool = True,
    max_out: int = 65536,
) -> Optional[Tuple[np.ndarray, np.ndarray]]:
    """Extract SIFT keypoints and 128-D descriptors on Apple Metal GPU.

    Args:
        gray: 2D (H, W) or 3D (H, W, 1) uint8 grayscale image.
        peak_threshold: OpenCV-equivalent contrast threshold (e.g. 0.04 or 0.066).
        edge_threshold: Principal curvature ratio threshold (default 10.0).
        octave_layers: Intervals per octave (default 3).
        sigma: Base Gaussian sigma (default 1.6).
        min_features: Adaptive threshold reduction target (OpenSfM feature_min_frames).
        max_features: Optional top-K cap by response (0 = unlimited up to max_out).
        root_sift: Apply RootSIFT normalization on GPU.
        max_out: Output buffer capacity.

    Returns:
        (points, descriptors) where points is (N, 4) float32 (x, y, size, angle_deg)
        and descriptors is (N, 128) float32, or None if Metal is unavailable.
    """
    lib = _load_lib()
    if lib is None or gray is None:
        return None
    if gray.ndim == 3 and gray.shape[2] == 1:
        img = gray[:, :, 0]
    elif gray.ndim == 2:
        img = gray
    else:
        return None
    h, w = img.shape
    if h < 16 or w < 16:
        return np.zeros((0, 4), dtype=np.float32), np.zeros((0, 128), dtype=np.float32)

    img_u8 = np.ascontiguousarray(img, dtype=np.uint8)
    cap = max(int(max_out), int(max_features), 1024)
    out_pts = np.empty((cap, 4), dtype=np.float32)
    out_desc = np.empty((cap, 128), dtype=np.float32)

    count = lib.odx_metal_sift_extract(
        img_u8.ctypes.data_as(ctypes.POINTER(ctypes.c_uint8)),
        w,
        h,
        float(peak_threshold),
        float(edge_threshold),
        int(octave_layers),
        float(sigma),
        int(min_features),
        int(max_features),
        1 if root_sift else 0,
        out_pts.ctypes.data_as(ctypes.POINTER(ctypes.c_float)),
        out_desc.ctypes.data_as(ctypes.POINTER(ctypes.c_float)),
        cap,
    )
    if count < 0:
        return None
    if count == 0:
        return np.zeros((0, 4), dtype=np.float32), np.zeros((0, 128), dtype=np.float32)
    return out_pts[:count].copy(), out_desc[:count].copy()
