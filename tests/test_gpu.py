import os
import sys
from types import SimpleNamespace
from unittest import mock

from modules.gpu import has_metal_gpu, metal_disabled_by_user_env


def test_metal_detected_on_macos():
    args = SimpleNamespace(no_gpu=False)
    with mock.patch.dict(os.environ, {}, clear=True), \
         mock.patch.object(sys, "platform", "darwin"), \
         mock.patch("os.path.exists", return_value=True):
        assert has_metal_gpu(args) is True


def test_metal_not_detected_on_linux():
    args = SimpleNamespace(no_gpu=False)
    with mock.patch.dict(os.environ, {}, clear=True), \
         mock.patch.object(sys, "platform", "linux"):
        assert has_metal_gpu(args) is False


def test_metal_disabled_by_no_gpu_flag():
    args = SimpleNamespace(no_gpu=True)
    with mock.patch.dict(os.environ, {}, clear=True), \
         mock.patch.object(sys, "platform", "darwin"), \
         mock.patch("os.path.exists", return_value=True):
        assert has_metal_gpu(args) is False


def test_metal_disabled_by_odm_no_gpu_env():
    args = SimpleNamespace(no_gpu=False)
    with mock.patch.dict(os.environ, {"ODM_NO_GPU": "1"}, clear=True), \
         mock.patch.object(sys, "platform", "darwin"), \
         mock.patch("os.path.exists", return_value=True):
        assert has_metal_gpu(args) is False


def test_metal_disabled_by_odx_no_gpu_env():
    args = SimpleNamespace(no_gpu=False)
    with mock.patch.dict(os.environ, {"ODX_NO_GPU": "1"}, clear=True), \
         mock.patch.object(sys, "platform", "darwin"), \
         mock.patch("os.path.exists", return_value=True):
        assert has_metal_gpu(args) is False


def test_metal_disable_env_handles_zero_and_one():
    args = SimpleNamespace(no_gpu=False)
    with mock.patch.dict(os.environ, {"OPENMVS_DISABLE_METAL": "0"}, clear=True), \
         mock.patch.object(sys, "platform", "darwin"), \
         mock.patch("os.path.exists", return_value=True):
        assert metal_disabled_by_user_env() is False
        assert has_metal_gpu(args) is True

    with mock.patch.dict(os.environ, {"OPENMVS_DISABLE_METAL": "1"}, clear=True), \
         mock.patch.object(sys, "platform", "darwin"), \
         mock.patch("os.path.exists", return_value=True):
        assert metal_disabled_by_user_env() is True
        assert has_metal_gpu(args) is False
