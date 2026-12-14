#!/usr/bin/env python3

from __future__ import annotations

import argparse
import hashlib
import json
import os
import resource
import shutil
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
from datetime import datetime, timezone
from pathlib import Path

BENCH = Path(__file__).resolve().parent / "bench.py"

MANAGED_TRAINER_FLAGS = frozenset({
    "--dataset", "--output", "--checkpoint", "--profile", "--holdout-every",
    "--seed", "--memory-budget-bytes", "--events-fd", "--iteration-limit",
    "--plateau-window",
})


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return "sha256:" + digest.hexdigest()


def trainer_arguments(
    trainer: Path,
    dataset: Path,
    ply: Path,
    checkpoint: Path,
    profile: str,
    seed: int,
    holdout_every: int,
    budget: int,
    iterations: int | None,
    plateau_window: int | None,
    extra: list[str],
) -> list[str]:
    for value in extra:
        flag = value.split("=", 1)[0]
        if flag in MANAGED_TRAINER_FLAGS:
            raise SystemExit(f"--trainer-arg {flag} collides with a flag this runner sets")

    arguments = [
        "caffeinate", "-i",
        str(trainer),
        "--dataset", str(dataset),
        "--output", str(ply),
        "--checkpoint", str(checkpoint),
        "--profile", profile,
        "--holdout-every", str(holdout_every),
        "--seed", str(seed),
        "--memory-budget-bytes", str(budget),
        "--events-fd", "1",
    ]
    if iterations is not None:
        arguments += [
            "--iteration-limit", str(iterations),
            "--plateau-window", str(plateau_window if plateau_window is not None else max(1, iterations // 10)),
        ]
    elif plateau_window is not None:
        arguments += ["--plateau-window", str(plateau_window)]
    return arguments + extra


def train(tag: str, arguments: list[str], events_path: Path, checkpoint: Path,
          expected_holdout: list[str] | None = None) -> dict:
    checkpoint.mkdir(parents=True)
    events_path.parent.mkdir(parents=True, exist_ok=True)

    before = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
    spawned = time.monotonic()
    events: list[dict] = []
    with (
        open(events_path, "x", encoding="utf-8") as sink,
        tempfile.TemporaryFile(mode="w+", encoding="utf-8") as stderr_sink,
    ):
        with subprocess.Popen(
            arguments, stdout=subprocess.PIPE, stderr=stderr_sink, text=True
        ) as process:
            for line in process.stdout:
                line = line.strip()
                if not line.startswith("{"):
                    continue
                event = json.loads(line)
                event["_t"] = time.monotonic() - spawned
                events.append(event)
                sink.write(json.dumps(event) + "\n")
                if event["event"] in ("progress", "holdout_eval", "completed"):
                    print(f"    [{event['_t']:7.1f}s] {event['event']:<13s} "
                          f"iter {event.get('iteration', '-')} "
                          f"gaussians {event.get('gaussian_count', '-')} "
                          f"psnr {event.get('holdout_psnr', '-')}", flush=True)
            code = process.wait()
        stderr_sink.seek(0)
        stderr = stderr_sink.read()
    wall = time.monotonic() - spawned
    after = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
    if code != 0:
        raise SystemExit(f"{tag}: trainer exited {code}\n{stderr}")

    def first(name: str) -> dict | None:
        return next((event for event in events if event["event"] == name), None)

    def last(name: str) -> dict | None:
        return next((event for event in reversed(events) if event["event"] == name), None)

    started = first("started")
    final_progress = last("progress")
    holdout = last("holdout_eval")
    completed = last("completed")
    if not started or not completed or not final_progress:
        raise SystemExit(f"{tag}: missing trainer events")
    views = holdout.get("holdout_views", []) if holdout else []
    full_set = (
        holdout and holdout.get("full_set") and holdout.get("status") == "ok"
        and holdout.get("iteration") == completed["iteration"] == completed.get("holdout_psnr_iteration")
        and holdout.get("holdout_evaluated", 0) > 0
        and len(views) == holdout["holdout_evaluated"]
        and holdout["holdout_evaluated"] == holdout.get("holdout_camera_count") == completed.get("holdout_camera_count")
        and holdout.get("holdout_psnr") == completed.get("holdout_psnr")
    )
    # A partial evaluation lists only the cameras that rendered. Keep the
    # diagnostics and let the caller report the incomplete run without a score.
    if full_set and expected_holdout is not None and [v["name"] for v in views] != expected_holdout:
        raise SystemExit(f"{tag}: trainer and viewer used different training splits. See {events_path}")
    shutil.rmtree(checkpoint)

    return {
        "stages": {
            "dataset_load_and_init_seconds": started["_t"],
            "training_seconds": final_progress["_t"] - started["_t"],
            "export_and_holdout_seconds": completed["_t"] - final_progress["_t"],
            "trainer_wall_seconds": wall,
        },
        "trainer_elapsed_seconds": completed["elapsed_seconds"],
        "iterations": completed["iteration"],
        "stop_reason": completed["stop_reason"],
        "gaussian_count": completed["gaussian_count"],
        "peak_resident_bytes": completed["peak_memory_bytes"],
        "child_max_rss_bytes": after if after > before else None,
        "trainer_holdout_psnr": completed.get("holdout_psnr") if full_set else None,
        "holdout_camera_set_sha256": holdout.get("holdout_camera_set_sha256") if holdout else None,
        "input_digest": started.get("input_digest"),
        "geometry_digest": started.get("geometry_digest"),
        "training_camera_count": started["camera_count"],
        "holdout_camera_count": holdout.get("holdout_camera_count") if holdout else None,
        "holdout_evaluated": holdout.get("holdout_evaluated") if holdout else None,
        "ply_bytes": completed["output_bytes"],
        "scene_radius": completed["scene_radius"],
        "raster_fallback_count": completed["raster_fallback_count"],
        "stderr": stderr.strip()[:2000],
    }


def build_tag(arguments: argparse.Namespace) -> str:
    parts = [arguments.scene, arguments.profile]
    if arguments.iterations:
        parts.append(str(arguments.iterations))
    parts.append(arguments.arm)
    parts.append(f"r{arguments.replicate}")
    return "-".join(parts)


def resolve_evaluation_dataset(
    workspace: Path, scene: str, override: Path | None
) -> Path:
    return (override if override is not None else workspace / "datasets" / scene).resolve()


def resolve_checkpoint_path(workspace: Path, tag: str, root: Path | None) -> Path:
    return (root if root is not None else workspace / "ckpt") / tag


@contextmanager
def training_input(dataset: Path, workspace: Path):
    sparse = Path("sparse/0")
    orientation = sparse / "easysplat_orientation.json"
    if os.path.lexists(dataset / orientation):
        yield dataset
        return

    # A stock COLMAP scene has no EasySplat rotation. Leave the source untouched.
    with tempfile.TemporaryDirectory(dir=workspace) as folder:
        staged = Path(folder)
        (staged / sparse).mkdir(parents=True)
        for name in ("cameras.bin", "images.bin", "points3D.bin", "points3D_fisher.bin"):
            source = dataset / sparse / name
            if name != "points3D_fisher.bin" or source.exists():
                shutil.copyfile(source, staged / sparse / name, follow_symlinks=False)
        shutil.copytree(dataset / "images", staged / "images", symlinks=True,
                        ignore=shutil.ignore_patterns(".DS_Store", "._*"))
        (staged / orientation).write_text(
            '{"schema_version":1,"source_to_canonical_wxyz":[1,0,0,0]}\n', encoding="utf-8"
        )
        yield staged


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scene", required=True)
    parser.add_argument("--profile", required=True)
    parser.add_argument("--workspace", required=True,
                        help="directory holding datasets/, out/, logs/, results/")
    parser.add_argument("--eval-dataset", type=Path,
                        help="score every photo in this dataset absent from training, matched by filename")
    parser.add_argument("--checkpoint-root", type=Path,
                        help="root for transient checkpoints; defaults under --workspace")
    parser.add_argument("--arm", default="baseline",
                        help="which side of a comparison this run belongs to")
    parser.add_argument("--replicate", type=int, default=1,
                        help="which repeat of this arm; replicates must not share a tag")
    parser.add_argument("--iterations", type=int)
    parser.add_argument("--plateau-window", type=int)
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--holdout-every", type=int, default=8,
                        help="0 disables holdout; the trainer rejects 1")
    parser.add_argument("--budget", type=int, default=36_000_000_000)
    toolchains = Path(__file__).resolve().parents[3] / "Toolchains"
    local = Path(os.environ.get("EASYSPLAT_LOCAL_TOOLCHAIN_ROOT", toolchains / "dev/2.0.0"))
    trainer = local / "bin/easysplat-train"
    parser.add_argument("--trainer", type=Path,
                        default=trainer if trainer.is_file() else toolchains / "build/msplat/native-build/msplat")
    parser.add_argument("--renderer", type=Path,
                        help="also render the exported PLY and measure PSNR, SSIM and LPIPS")
    parser.add_argument("--checkout", type=Path, default=Path(__file__).resolve().parents[3],
                        help="EasySplat source used to build the renderer")
    parser.add_argument("--trainer-arg", action="append", default=[],
                        help="passed to the trainer verbatim; repeatable")
    parser.add_argument("--keep-renders", action="store_true")
    arguments = parser.parse_args()

    for value in (arguments.scene, arguments.profile, arguments.arm):
        if not value or value in (".", "..") or Path(value).name != value:
            parser.error("scene, profile and arm must be single names")
    workspace = Path(arguments.workspace).resolve()
    renderer = arguments.renderer.resolve() if arguments.renderer else None
    arguments.trainer = arguments.trainer.resolve()
    if arguments.holdout_every and not 2 <= arguments.holdout_every <= 1000:
        parser.error("--holdout-every must be 0 or between 2 and 1000")
    if not renderer and (arguments.eval_dataset or arguments.keep_renders):
        parser.error("--eval-dataset and --keep-renders require --renderer")
    for tool in (arguments.trainer, renderer):
        if tool and (not tool.is_file() or not os.access(tool, os.X_OK)):
            parser.error(f"cannot run {tool}")
    tag = build_tag(arguments)
    dataset = workspace / "datasets" / arguments.scene
    eval_dataset = resolve_evaluation_dataset(workspace, arguments.scene, arguments.eval_dataset)
    checkpoint = resolve_checkpoint_path(workspace, tag, arguments.checkpoint_root)
    ply = workspace / "out" / f"{tag}.ply"
    result_path = workspace / "results" / f"{tag}.json"
    result_path.parent.mkdir(parents=True, exist_ok=True)
    ply.parent.mkdir(parents=True, exist_ok=True)
    logs = workspace / "logs"
    request = logs / f"{tag}.request.json"
    manifest = logs / f"{tag}.manifest.json"
    events = logs / f"{tag}.events.jsonl"
    renders = workspace / "renders" / tag
    metrics_path = workspace / "results" / f"{tag}.metrics.json"
    outputs = (ply, result_path, checkpoint, events, request, manifest, renders, metrics_path)
    if any(path.exists() or path.is_symlink() for path in outputs):
        parser.error(f"{tag} already exists. Choose a different --arm or --replicate.")

    started_at = datetime.now(timezone.utc).isoformat(timespec="seconds")
    logs.mkdir(exist_ok=True)
    selection = None
    if renderer:
        subprocess.run([
            sys.executable, str(BENCH), "cameras",
            "--dataset", str(eval_dataset),
            "--training-dataset", str(dataset),
            "--ply", str(ply),
            "--output-dir", str(renders),
            "--output", str(request),
            "--holdout-every", str(arguments.holdout_every),
        ], check=True)
        selection = json.loads(request.read_text(encoding="utf-8"))
    with training_input(dataset, workspace) as training_dataset:
        command = trainer_arguments(
            trainer=arguments.trainer,
            dataset=training_dataset,
            ply=ply,
            checkpoint=checkpoint,
            profile=arguments.profile,
            seed=arguments.seed,
            holdout_every=arguments.holdout_every,
            budget=arguments.budget,
            iterations=arguments.iterations,
            plateau_window=arguments.plateau_window,
            extra=arguments.trainer_arg,
        )
        print(f"[{tag}] training", flush=True)
        training = train(tag, command, events, checkpoint, selection["trainer_holdout"] if selection else None)
    record = {
        "scene": arguments.scene,
        "profile": arguments.profile,
        "arm": arguments.arm,
        "replicate": arguments.replicate,
        "started_at": started_at,
        "iteration_override": arguments.iterations,
        "seed": arguments.seed,
        "holdout_every": arguments.holdout_every,
        "memory_budget_bytes": arguments.budget,
        "training_dataset": str(dataset.resolve()),
        "identity_orientation_added": training_dataset != dataset,
        "evaluation_dataset": str(eval_dataset),
        "checkpoint_root": str(checkpoint.parent.resolve()),
        "trainer_argv": command,
        "trainer_environment": {
            key: value for key, value in sorted(os.environ.items())
            if key == "EASYSPLAT_SFM_FISHER_PATH"
        },
        "trainer_sha256": sha256(arguments.trainer),
        "training": training,
    }
    score = training["trainer_holdout_psnr"]
    if not renderer or (arguments.holdout_every and score is None):
        result_path.write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")
        if arguments.holdout_every and score is None:
            raise SystemExit(f"{tag}: incomplete held-out evaluation. See {events}")
        summary = f"held-out PSNR {score:.3f} dB" if score is not None else "no holdout"
        print(f"[{tag}] {summary}, {training['iterations']} iterations")
        return 0

    print(f"[{tag}] rendering views", flush=True)
    render_start = time.monotonic()
    subprocess.run([
        str(renderer), "render-views",
        "--request", str(request),
        "--checkout", str(arguments.checkout.resolve()),
        "--manifest", str(manifest),
    ], check=True)
    render_wall = time.monotonic() - render_start

    print(f"[{tag}] scoring", flush=True)
    score_start = time.monotonic()
    subprocess.run([
        sys.executable, str(BENCH), "metrics",
        "--manifest", str(manifest),
        "--ground-truth", str(eval_dataset / "images"),
        "--output", str(metrics_path),
    ], check=True)
    score_wall = time.monotonic() - score_start

    metrics = json.loads(metrics_path.read_text(encoding="utf-8"))
    first_view = selection["views"][0]
    if sorted(view["name"] for view in metrics["views"]) != sorted(view["name"] for view in selection["views"]):
        raise SystemExit(f"{tag}: scored views differ from requested views")
    if metrics["splat_count"] != training["gaussian_count"]:
        raise SystemExit(f"{tag}: renderer and trainer disagree on the number of splats")
    training["stages"]["render_heldout_seconds"] = render_wall
    training["stages"]["scoring_seconds"] = score_wall
    record.update({
        "metrics_sha256": sha256(metrics_path),
        "image_source": os.path.basename(os.path.realpath(eval_dataset / "images")),
        "resolution": [first_view["width"], first_view["height"]],
        "quality": {
            "psnr": metrics["psnr"],
            "ssim": metrics["ssim"],
            "lpips_vgg": metrics["lpips_vgg"],
            "lpips_squeeze": metrics["lpips_squeeze"],
            "trainer_rasterizer_psnr": training["trainer_holdout_psnr"],
            "view_count": metrics["view_count"],
            "training_views_scored": selection["training_views_scored"],
        },
        "rendering": {
            "splat_count": metrics["splat_count"],
            "ply_load_seconds": metrics["ply_load_seconds"],
            "mean_render_seconds": metrics["render_seconds_mean"],
            "peak_metal_allocated_bytes": metrics["peak_metal_allocated_bytes"],
            "provenance": metrics.get("renderer", {}),
        },
    })
    result_path.write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")

    if not arguments.keep_renders:
        shutil.rmtree(renders, ignore_errors=True)
    print(f"[{tag}] {metrics['view_count']} views ({selection['training_views_scored']} used for training), "
          f"psnr {metrics['psnr']:.2f} ssim {metrics['ssim']:.4f} "
          f"lpips {metrics['lpips_vgg']:.4f} "
          f"train {training['stages']['training_seconds']:.0f}s "
          f"peak {training['peak_resident_bytes'] / 1e9:.1f} GB", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
