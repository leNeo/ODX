import os
import sys
import shutil
import ctypes
from functools import lru_cache
from modules import log

def _env_flag_enabled(name):
    value = os.environ.get(name, "").strip().lower()
    return value not in ("", "0", "false", "no")

def gpu_disabled_by_user_env():
    return _env_flag_enabled('ODM_NO_GPU') or _env_flag_enabled('ODX_NO_GPU')

def metal_disabled_by_user_env():
    return _env_flag_enabled('OPENMVS_DISABLE_METAL')

@lru_cache(maxsize=None)
def get_cuda_compute_version(device_id = 0):
    cuda_lib = "libcuda.so"
    if sys.platform == 'win32':
        cuda_lib = os.path.join(os.environ.get('SYSTEMROOT'), 'system32', 'nvcuda.dll')
        if not os.path.isfile(cuda_lib):
            cuda_lib = "nvcuda.dll"

    nvcuda = ctypes.cdll.LoadLibrary(cuda_lib)

    nvcuda.cuInit.argtypes = (ctypes.c_uint32, )
    nvcuda.cuInit.restypes = (ctypes.c_int32)

    if nvcuda.cuInit(0) != 0:
        raise Exception("Cannot initialize CUDA")

    nvcuda.cuDeviceGetCount.argtypes = (ctypes.POINTER(ctypes.c_int32), )
    nvcuda.cuDeviceGetCount.restypes = (ctypes.c_int32)
    
    device_count = ctypes.c_int32()
    if nvcuda.cuDeviceGetCount(ctypes.byref(device_count)) != 0:
        raise Exception("Cannot get device count")

    if device_count.value == 0:
        raise Exception("No devices")

    nvcuda.cuDeviceComputeCapability.argtypes = (ctypes.POINTER(ctypes.c_int32), ctypes.POINTER(ctypes.c_int32), ctypes.c_int32)
    nvcuda.cuDeviceComputeCapability.restypes = (ctypes.c_int32)
    compute_major = ctypes.c_int32()
    compute_minor = ctypes.c_int32()

    if nvcuda.cuDeviceComputeCapability(ctypes.byref(compute_major), ctypes.byref(compute_minor), device_id) != 0:
        raise Exception("Cannot get CUDA compute version")

    return (compute_major.value, compute_minor.value)

def has_gpu(args):
    if gpu_disabled_by_user_env():
        log.INFO("Disabling GPU features (ODX_NO_GPU is set)")
        return False
    if args.no_gpu:
        log.INFO("Disabling GPU features (--no-gpu is set)")
        return False

    if sys.platform == 'win32':
        nvcuda_path = os.path.join(os.environ.get('SYSTEMROOT'), 'system32', 'nvcuda.dll')
        if os.path.isfile(nvcuda_path):
            log.INFO("CUDA drivers detected")
            return True
        else:
            log.INFO("No CUDA drivers detected")
            return False
    else:
        if shutil.which('nvidia-smi') is not None:
            log.INFO("nvidia-smi detected")
            return True
        else:
            log.INFO("No nvidia-smi detected")
            return False

def has_metal_gpu(args):
    if gpu_disabled_by_user_env():
        log.INFO("Disabling Metal GPU features (ODM_NO_GPU/ODX_NO_GPU is set)")
        return False
    if getattr(args, 'no_gpu', False):
        log.INFO("Disabling Metal GPU features (--no-gpu is set)")
        return False
    if metal_disabled_by_user_env():
        log.INFO("Disabling Metal GPU features (OPENMVS_DISABLE_METAL is set)")
        return False

    if sys.platform == 'darwin' and os.path.exists('/System/Library/Frameworks/Metal.framework'):
        log.INFO("Apple Metal GPU detected")
        return True

    return False


def _has_odx_metal_backend(args):
    """Check for the ODX Metal library without initializing the GPU."""
    if not has_metal_gpu(args):
        return False
    if _env_flag_enabled('ODX_DISABLE_METAL'):
        log.INFO("Disabling ODX Metal OpenSfM features (ODX_DISABLE_METAL is set)")
        return False
    try:
        from modules import metal as odx_metal
        return odx_metal.library_exists()
    except Exception:
        return False


def has_odx_metal_matcher(args):
    """Return whether OpenSfM may use the ODX Metal matcher."""
    if _env_flag_enabled('ODX_DISABLE_METAL_MATCHER'):
        log.INFO("Disabling ODX Metal OpenSfM matcher (ODX_DISABLE_METAL_MATCHER is set)")
        return False
    return _has_odx_metal_backend(args)


def has_odx_metal_sift(args):
    """Return True when Apple Metal SIFT extraction (SIFT_METAL) is available (fork-safe)."""
    if _env_flag_enabled('ODX_DISABLE_METAL_SIFT'):
        log.INFO("Disabling ODX Metal SIFT extractor (ODX_DISABLE_METAL_SIFT is set)")
        return False
    return _has_odx_metal_backend(args)
