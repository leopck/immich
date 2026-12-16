from collections.abc import Sequence
from typing import Any, cast

import cv2
import numpy as np
from numpy.typing import NDArray
from PIL import Image

from immich_ml.config import settings

_CV2_INTERPOLATION: dict[Image.Resampling, int] = {
    Image.Resampling.NEAREST: cv2.INTER_NEAREST,
    Image.Resampling.BOX: cv2.INTER_AREA,
    Image.Resampling.BILINEAR: cv2.INTER_LINEAR,
    Image.Resampling.HAMMING: cv2.INTER_LINEAR,
    Image.Resampling.BICUBIC: cv2.INTER_CUBIC,
    Image.Resampling.LANCZOS: cv2.INTER_LANCZOS4,
}


def opencl_available() -> bool:
    if not settings.opencl_preprocess:
        return False
    if not cv2.ocl.haveOpenCL():
        return False
    if not cv2.ocl.useOpenCL():
        cv2.ocl.setUseOpenCL(True)
    return bool(cv2.ocl.useOpenCL())


def to_cv2_interpolation(resampling: Image.Resampling) -> int:
    return _CV2_INTERPOLATION.get(resampling, cv2.INTER_CUBIC)


def _to_umat(image: NDArray[np.uint8]) -> Any:
    umat_ctor: Any = cv2.UMat
    return umat_ctor(image)


def letterbox_rgb(image: NDArray[np.uint8], size: int) -> tuple[NDArray[np.uint8], float]:
    height, width = image.shape[:2]
    if height > width:
        new_height, new_width = size, int(size * width / height)
    else:
        new_width, new_height = size, int(size * height / width)

    if opencl_available():
        gpu_src = _to_umat(image)
        gpu_resized: Any = cv2.resize(gpu_src, (new_width, new_height))
        gpu_padded: Any = cv2.copyMakeBorder(
            gpu_resized,
            0,
            size - new_height,
            0,
            size - new_width,
            cv2.BORDER_CONSTANT,
            value=(0, 0, 0),
        )
        canvas: NDArray[np.uint8] = np.ascontiguousarray(cast(NDArray[np.uint8], gpu_padded.get()))
        return canvas, new_height / height

    canvas = np.zeros((size, size, 3), dtype=np.uint8)
    cv2.resize(image, (new_width, new_height), dst=canvas[:new_height, :new_width])
    return canvas, new_height / height


def resize_crop_rgb(
    image: NDArray[np.uint8],
    size: int,
    resize_mode: str,
    resampling: Image.Resampling,
) -> NDArray[np.uint8]:
    interpolation = to_cv2_interpolation(resampling)
    height, width = image.shape[:2]

    if resize_mode == "squash":
        target_w, target_h = size, size
    elif resize_mode == "shortest":
        if width < height:
            target_w, target_h = size, int((height / width) * size)
        else:
            target_w, target_h = int((width / height) * size), size
    else:
        raise ValueError(f"Unsupported resize_mode {resize_mode!r}")

    if opencl_available():
        gpu_src = _to_umat(image)
        gpu_resized: Any = cv2.resize(gpu_src, (target_w, target_h), interpolation=interpolation)
        if resize_mode == "shortest":
            left = int((target_w / 2) - (size / 2))
            upper = int((target_h / 2) - (size / 2))
            umat_ctor: Any = cv2.UMat
            gpu_cropped: Any = umat_ctor(gpu_resized, (upper, upper + size), (left, left + size))
            return np.ascontiguousarray(cast(NDArray[np.uint8], gpu_cropped.get()))
        return np.ascontiguousarray(cast(NDArray[np.uint8], gpu_resized.get()))

    resized = cast(NDArray[np.uint8], cv2.resize(image, (target_w, target_h), interpolation=interpolation))
    if resize_mode == "shortest":
        left = int((target_w / 2) - (size / 2))
        upper = int((target_h / 2) - (size / 2))
        return np.ascontiguousarray(resized[upper : upper + size, left : left + size])
    return np.ascontiguousarray(resized)


def warp_affine_batch_rgb(
    image: NDArray[np.uint8],
    matrices: Sequence[NDArray[np.float32]],
    size: int,
    dst: NDArray[np.uint8],
) -> None:
    if opencl_available():
        gpu_src = _to_umat(image)
        for index, matrix in enumerate(matrices):
            gpu_crop: Any = cv2.warpAffine(gpu_src, matrix, (size, size))
            dst[index] = cast(NDArray[np.uint8], gpu_crop.get())
        return

    for index, matrix in enumerate(matrices):
        cv2.warpAffine(image, matrix, (size, size), dst=dst[index])


def resize_rgb_into(
    image: NDArray[np.uint8],
    width: int,
    height: int,
    dst: NDArray[np.uint8],
    interpolation: int = cv2.INTER_LINEAR,
) -> None:
    if opencl_available():
        gpu_src = _to_umat(image)
        gpu_resized: Any = cv2.resize(gpu_src, (width, height), interpolation=interpolation)
        dst[...] = cast(NDArray[np.uint8], gpu_resized.get())
        return

    cv2.resize(image, (width, height), dst=dst, interpolation=interpolation)
