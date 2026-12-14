#!/usr/bin/env python3

from __future__ import annotations

import argparse
import json
import struct
from pathlib import Path

import numpy as np

CAMERA_PARAM_COUNT = {0: 3, 1: 4, 2: 4, 3: 5, 4: 8}
CAMERA_MODEL_NAME = {0: "SIMPLE_PINHOLE", 1: "PINHOLE", 2: "SIMPLE_RADIAL", 3: "RADIAL", 4: "OPENCV"}

UNDISTORTED_MODELS = ("PINHOLE", "SIMPLE_PINHOLE")

SSIM_WINDOW = 11
SSIM_SIGMA = 1.5


def nerfbaselines_ssim(a: np.ndarray, b: np.ndarray) -> float:
    if a.shape != b.shape or a.ndim != 3:
        raise ValueError(f"SSIM expects matching HWC images, got {a.shape} and {b.shape}")
    if a.shape[0] < SSIM_WINDOW or a.shape[1] < SSIM_WINDOW:
        raise ValueError(
            f"SSIM image dimensions must be at least {SSIM_WINDOW}, got {a.shape[:2]}"
        )

    a = np.clip(np.asarray(a, dtype=np.float32), 0.0, 1.0)
    b = np.clip(np.asarray(b, dtype=np.float32), 0.0, 1.0)
    hw = SSIM_WINDOW // 2
    shift = (2 * hw - SSIM_WINDOW + 1) / 2
    coords = (np.arange(SSIM_WINDOW, dtype=np.float32) - hw + shift) / SSIM_SIGMA
    filt = np.exp(-0.5 * coords**2)
    filt /= np.sum(filt)

    def blur(image: np.ndarray) -> np.ndarray:
        def filter_1d(values: np.ndarray) -> np.ndarray:
            return np.convolve(values, filt, mode="valid")

        return np.apply_along_axis(
            filter_1d,
            0,
            np.apply_along_axis(filter_1d, 1, image),
        )

    mu_a = blur(a)
    mu_b = blur(b)
    sigma_a2 = blur(a**2) - mu_a * mu_a
    sigma_b2 = blur(b**2) - mu_b * mu_b
    sigma_ab = blur(a * b) - mu_a * mu_b

    epsilon = np.finfo(np.float32).eps**2
    sigma_a2 = np.maximum(epsilon, sigma_a2)
    sigma_b2 = np.maximum(epsilon, sigma_b2)
    sigma_ab = np.sign(sigma_ab) * np.minimum(
        np.sqrt(sigma_a2 * sigma_b2), np.abs(sigma_ab)
    )

    c1, c2 = 0.01**2, 0.03**2
    numerator = (2 * mu_a * mu_b + c1) * (2 * sigma_ab + c2)
    denominator = (mu_a * mu_a + mu_b * mu_b + c1) * (sigma_a2 + sigma_b2 + c2)
    return float(np.mean(numerator / denominator))


def read_cameras_bin(path: Path) -> dict[int, dict]:
    cameras: dict[int, dict] = {}
    with open(path, "rb") as handle:
        count = struct.unpack("<Q", handle.read(8))[0]
        for _ in range(count):
            camera_id, model = struct.unpack("<ii", handle.read(8))
            width, height = struct.unpack("<QQ", handle.read(16))
            params = struct.unpack(f"<{CAMERA_PARAM_COUNT[model]}d",
                                   handle.read(8 * CAMERA_PARAM_COUNT[model]))
            cameras[camera_id] = {
                "model": CAMERA_MODEL_NAME[model],
                "width": int(width),
                "height": int(height),
                "params": list(params),
            }
    return cameras


def read_images_bin(path: Path) -> list[dict]:
    images: list[dict] = []
    names: set[str] = set()
    size = path.stat().st_size
    with open(path, "rb") as handle:
        count = struct.unpack("<Q", handle.read(8))[0]
        for _ in range(count):
            struct.unpack("<I", handle.read(4))
            quaternion = struct.unpack("<4d", handle.read(32))
            translation = struct.unpack("<3d", handle.read(24))
            camera_id = struct.unpack("<I", handle.read(4))[0]
            name = b""
            while True:
                char = handle.read(1)
                if not char:
                    raise SystemExit(f"{path}: truncated image name")
                if char == b"\x00":
                    break
                name += char
            filename = name.decode("utf-8")
            if not filename or filename in names or Path(filename).is_absolute() or ".." in Path(filename).parts:
                raise SystemExit(f"{path}: invalid or repeated image name {filename!r}")
            names.add(filename)
            point_count = struct.unpack("<Q", handle.read(8))[0]
            if point_count > (size - handle.tell()) // 24:
                raise SystemExit(f"{path}: truncated observations for {filename}")
            handle.seek(point_count * 24, 1)
            images.append({
                "name": filename,
                "quaternion": quaternion,
                "translation": translation,
                "camera_id": camera_id,
            })
    return images


def rotation_from_quaternion(q) -> np.ndarray:
    norm = np.linalg.norm(q)
    if not np.isfinite(norm) or norm == 0:
        raise ValueError("Invalid rotation quaternion")
    w, x, y, z = np.array(q, dtype=np.float64) / norm
    return np.array([
        [1 - 2 * (y * y + z * z), 2 * (x * y - w * z), 2 * (x * z + w * y)],
        [2 * (x * y + w * z), 1 - 2 * (x * x + z * z), 2 * (y * z - w * x)],
        [2 * (x * z - w * y), 2 * (y * z + w * x), 1 - 2 * (x * x + y * y)],
    ])


def pinhole_intrinsics(camera: dict) -> tuple[float, float, float, float]:
    params = camera["params"]
    if camera["model"] == "PINHOLE":
        return params[0], params[1], params[2], params[3]
    if camera["model"] in ("SIMPLE_PINHOLE", "SIMPLE_RADIAL", "RADIAL"):
        return params[0], params[0], params[1], params[2]
    if camera["model"] == "OPENCV":
        return params[0], params[1], params[2], params[3]
    raise SystemExit(f"unsupported camera model {camera['model']}")


def held_out_names(names: list[str], holdout_every: int) -> list[str]:
    return [name for index, name in enumerate(sorted(names)) if index % holdout_every == 0]


def view_matrices(
    quaternion,
    translation,
    intrinsics: tuple[float, float, float, float],
    camera_size: tuple[int, int],
    image_size: tuple[int, int],
    near: float,
    far: float,
) -> tuple[np.ndarray, np.ndarray]:
    fx, fy, cx, cy = intrinsics
    image_width, image_height = image_size
    scale_x = image_width / camera_size[0]
    scale_y = image_height / camera_size[1]
    fx, fy, cx, cy = fx * scale_x, fy * scale_y, cx * scale_x, cy * scale_y

    zs = far / (near - far)
    projection = np.zeros((4, 4))
    projection[0, 0] = 2.0 * fx / image_width
    projection[1, 1] = 2.0 * fy / image_height
    projection[0, 2] = 1.0 - 2.0 * cx / image_width
    projection[1, 2] = 2.0 * cy / image_height - 1.0
    projection[2, 2] = zs
    projection[3, 2] = -1.0
    projection[2, 3] = zs * near

    world_to_camera = np.eye(4)
    world_to_camera[:3, :3] = rotation_from_quaternion(quaternion)
    world_to_camera[:3, 3] = translation
    world_to_camera = np.diag([1.0, -1.0, -1.0, 1.0]) @ world_to_camera
    return projection, world_to_camera


def build_cameras(arguments: argparse.Namespace) -> int:
    from PIL import Image

    sparse = Path(arguments.dataset) / "sparse" / "0"
    image_dir = Path(arguments.dataset) / "images"
    cameras = read_cameras_bin(sparse / "cameras.bin")
    images = sorted(read_images_bin(sparse / "images.bin"), key=lambda entry: entry["name"])
    if not images or (arguments.holdout_every and not 2 <= arguments.holdout_every <= 1000):
        raise SystemExit("Provide cameras and a holdout interval of 0 or between 2 and 1000.")
    training = Path(arguments.training_dataset or arguments.dataset) / "sparse" / "0"
    same_model = training.resolve() == sparse.resolve()
    training_images = images if same_model else read_images_bin(training / "images.bin")
    trained = {entry["name"] for entry in training_images}
    withheld = held_out_names(list(trained), arguments.holdout_every) if arguments.holdout_every else []
    trained.difference_update(withheld)
    if not trained:
        raise SystemExit("No training photos remain after holding out views.")
    # The PLY is in the training model's upright coordinates, even for a separate evaluation set.
    orientation = training / "easysplat_orientation.json"
    canonical_to_source = np.eye(3)
    if orientation.is_file():
        overlay = json.loads(orientation.read_text(encoding="utf-8"))
        canonical_to_source = rotation_from_quaternion(overlay["source_to_canonical_wxyz"]).T

    for entry in images:
        camera = cameras[entry["camera_id"]]
        if camera["model"] not in UNDISTORTED_MODELS:
            raise SystemExit(
                f"{arguments.dataset}: camera model {camera['model']} carries distortion; "
                "the renderer expects an undistorted pinhole camera"
            )

    # A separate evaluation set may contain just one photo.
    centers = []
    for entry in training_images:
        rotation = rotation_from_quaternion(entry["quaternion"])
        centers.append(-rotation.T @ np.array(entry["translation"]))
    centers = np.array(centers)
    radius = float(np.max(np.linalg.norm(centers - centers.mean(axis=0), axis=1)))
    near = arguments.near_fraction * radius
    far = arguments.far_multiple * radius
    if not 0 < near < far < float("inf"):
        raise SystemExit("The camera span and clipping distances must define a finite, positive depth range.")

    # Apply the interval once, to training. A separate set can already contain
    # only the withheld cameras, or list them in a different order.
    available = {entry["name"] for entry in images}
    selected = available - trained
    if not selected:
        if arguments.holdout_every or not same_model:
            raise SystemExit("Every evaluation photo was used for training.")
        # Preserve the in-sample preview when holdout is explicitly disabled.
        selected = set(held_out_names(list(available), 8))
    views = []
    for entry in images:
        if entry["name"] not in selected:
            continue
        camera = cameras[entry["camera_id"]]
        with Image.open(image_dir / entry["name"]) as handle:
            image_size = handle.size
        projection, world_to_camera = view_matrices(
            entry["quaternion"],
            entry["translation"],
            pinhole_intrinsics(camera),
            (camera["width"], camera["height"]),
            image_size,
            near,
            far,
        )
        world_to_camera[:3, :3] = world_to_camera[:3, :3] @ canonical_to_source
        views.append({
            "name": entry["name"],
            "width": image_size[0],
            "height": image_size[1],
            "projection_matrix_column_major": projection.T.flatten().tolist(),
            "world_to_camera_matrix_column_major": world_to_camera.T.flatten().tolist(),
        })

    request = {
        "ply": str(Path(arguments.ply).resolve()),
        "output_dir": str(Path(arguments.output_dir).resolve()),
        "trainer_holdout": withheld,
        "training_views_scored": len(selected & trained),
        "views": views,
    }
    Path(arguments.output).write_text(json.dumps(request, indent=2) + "\n", encoding="utf-8")
    print(f"{len(images)} cameras, {len(views)} selected ({len(selected & trained)} used for training), radius {radius:.3f}, "
          f"near {near:.4f}, far {far:.1f}")
    return 0


def load_rgb(path: Path) -> np.ndarray:
    from PIL import Image

    with Image.open(path) as handle:
        return np.asarray(handle.convert("RGB"), dtype=np.float32) / 255.0


def score(arguments: argparse.Namespace) -> int:
    import torch
    import lpips

    manifest = json.loads(Path(arguments.manifest).read_text(encoding="utf-8"))
    if not manifest["views"]:
        raise SystemExit("The renderer returned no views to score.")
    ground_truth_dir = Path(arguments.ground_truth)
    device = torch.device("mps" if arguments.device == "mps" and torch.backends.mps.is_available()
                          else "cpu")
    backbones = {
        "lpips_vgg": lpips.LPIPS(net="vgg").to(device),
        "lpips_squeeze": lpips.LPIPS(net="squeeze").to(device),
    }

    rows = []
    for view in manifest["views"]:
        rendered = load_rgb(Path(view["path"]))
        truth = load_rgb(ground_truth_dir / view["name"])
        if rendered.shape != truth.shape:
            raise SystemExit(
                f"{view['name']}: rendered {rendered.shape} does not match "
                f"ground truth {truth.shape}"
            )
        mse = float(np.mean((rendered - truth) ** 2))
        psnr = float("inf") if mse == 0 else 10.0 * float(np.log10(1.0 / mse))

        a = torch.from_numpy(rendered).permute(2, 0, 1)[None].to(device)
        b = torch.from_numpy(truth).permute(2, 0, 1)[None].to(device)
        with torch.no_grad():
            structural = nerfbaselines_ssim(rendered, truth)
            perceptual = {
                name: float(metric(a * 2 - 1, b * 2 - 1).item())
                for name, metric in backbones.items()
            }
        rows.append({
            "name": view["name"],
            "psnr": psnr,
            "ssim": structural,
            "render_seconds": view["render_seconds"],
            **perceptual,
        })
        print(f"  {view['name']:<20s} psnr {psnr:6.3f}  ssim {structural:.4f}  "
              f"lpips {perceptual['lpips_vgg']:.4f}/{perceptual['lpips_squeeze']:.4f}")

    def mean(key: str) -> float:
        return float(np.mean([row[key] for row in rows]))

    summary = {
        "view_count": len(rows),
        "psnr": mean("psnr"),
        "ssim": mean("ssim"),
        "lpips_vgg": mean("lpips_vgg"),
        "lpips_squeeze": mean("lpips_squeeze"),
        "render_seconds_mean": mean("render_seconds"),
        "splat_count": manifest["splat_count"],
        "peak_metal_allocated_bytes": manifest["peak_metal_allocated_bytes"],
        "ply_load_seconds": manifest["load_seconds"],
        "protocol": {
            "psnr": "float32 rgb in [0,1]",
            "ssim": (
                f"NerfBaselines dmpix_ssim: valid gaussian window {SSIM_WINDOW}, "
                "sigma 1.5, k1 0.01, k2 0.03, variance/covariance clipping"
            ),
            "lpips_vgg": "lpips package, vgg backbone, calibration v0.1",
            "lpips_squeeze": "lpips package, squeezenet backbone, calibration v0.1",
            "gating_backbone": "lpips_squeeze",
        },
        "renderer": manifest.get("provenance", {}),
        "views": rows,
    }
    Path(arguments.output).write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print(f"mean psnr {summary['psnr']:.3f}  ssim {summary['ssim']:.4f}  "
          f"lpips(vgg) {summary['lpips_vgg']:.4f}  lpips(squeeze) {summary['lpips_squeeze']:.4f}")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)

    cameras = subparsers.add_parser("cameras")
    cameras.add_argument("--dataset", required=True)
    cameras.add_argument("--training-dataset")
    cameras.add_argument("--ply", required=True)
    cameras.add_argument("--output-dir", required=True)
    cameras.add_argument("--output", required=True)
    cameras.add_argument("--holdout-every", type=int, default=8)
    cameras.add_argument("--near-fraction", type=float, default=0.02)
    cameras.add_argument("--far-multiple", type=float, default=100.0)
    cameras.set_defaults(func=build_cameras)

    metrics = subparsers.add_parser("metrics")
    metrics.add_argument("--manifest", required=True)
    metrics.add_argument("--ground-truth", required=True)
    metrics.add_argument("--output", required=True)
    metrics.add_argument("--device", default="cpu")
    metrics.set_defaults(func=score)

    arguments = parser.parse_args()
    return arguments.func(arguments)


if __name__ == "__main__":
    raise SystemExit(main())
