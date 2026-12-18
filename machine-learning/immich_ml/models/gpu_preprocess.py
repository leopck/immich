from collections.abc import Sequence
from typing import Any, cast

import cv2
import numpy as np
from numpy.typing import NDArray

from immich_ml.config import settings


def opencl_available() -> bool:
    if not settings.opencl_preprocess:
        return False
    try:
        if not cv2.ocl.haveOpenCL():
            return False
        if not cv2.ocl.useOpenCL():
            cv2.ocl.setUseOpenCL(True)
        return bool(cv2.ocl.useOpenCL())
    except cv2.error:
        return False


def _to_umat(image: NDArray[np.uint8]) -> Any:
    umat_ctor: Any = cv2.UMat
    return umat_ctor(image)


def letterbox_rgb(image: NDArray[np.uint8], size: int) -> tuple[NDArray[np.uint8], float]:
    height, width = image.shape[:2]
    if height > width:
        new_height, new_width = size, max(1, int(size * width / height))
    else:
        new_width, new_height = size, max(1, int(size * height / width))

    if opencl_available():
        try:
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
        except cv2.error:
            pass

    canvas = np.zeros((size, size, 3), dtype=np.uint8)
    cv2.resize(image, (new_width, new_height), dst=canvas[:new_height, :new_width])
    return canvas, new_height / height


def warp_affine_batch_rgb(
    image: NDArray[np.uint8],
    matrices: Sequence[NDArray[np.float32]],
    size: int,
    dst: NDArray[np.uint8],
) -> None:
    if opencl_available():
        try:
            gpu_src = _to_umat(image)
            for index, matrix in enumerate(matrices):
                gpu_crop: Any = cv2.warpAffine(gpu_src, matrix, (size, size))
                dst[index] = cast(NDArray[np.uint8], gpu_crop.get())
            return
        except cv2.error:
            pass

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
        try:
            gpu_src = _to_umat(image)
            gpu_resized: Any = cv2.resize(gpu_src, (width, height), interpolation=interpolation)
            dst[...] = cast(NDArray[np.uint8], gpu_resized.get())
            return
        except cv2.error:
            pass

    cv2.resize(image, (width, height), dst=dst, interpolation=interpolation)
