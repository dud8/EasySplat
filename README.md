# EasySplat

[![CI](https://github.com/dud8/EasySplat/actions/workflows/ci.yml/badge.svg)](https://github.com/dud8/EasySplat/actions/workflows/ci.yml) [![Release](https://img.shields.io/github/v/release/dud8/EasySplat)](https://github.com/dud8/EasySplat/releases/latest)

Native 3D Gaussian splatting for Apple Silicon Macs. Drop in a video, a folder of photos, or a posed COLMAP, Nerfstudio, or Polycam dataset to calibrate cameras, train on Metal, and export `.ply` or `.spz` splats alongside stills and ProRes 4444 or HEVC renders.

![EasySplat comparing a source photo against a trained 3D Gaussian splat](.github/media/app.png)

Most 3DGS setups on a Mac still mean bouncing footage to a Linux box or fighting Conda and CUDA wheels. Unified memory on M-series chips handles radiance-field training really well once Python is out of the way, so EasySplat ships a self-contained C++ and Metal toolchain: camera poses are solved by a [patched COLMAP 4.1.1](scripts/toolchain/patches/colmap-4.1.1-easysplat.patch) with FAISS retrieval and a custom Metal Direct-Schur bundle adjuster, and training runs in a [modified Metal fork of msplat](Tools/MsplatNative) with second-order Fisher preconditioning (`Cov3`), SfM-curvature initialization, full-optimizer checkpoints, and exact global radix-sort replay when close-up views overflow per-tile splat budgets.

The viewer (built on [MetalSplatter](ThirdParty/MetalSplatter)) renders live sparse geometry and progressive previews during training, lets you wipe between source photos and solved cameras to spot bad views, and includes non-destructive 3D cropping, floater cleanup, and rig auto-leveling. It also opens standalone `.ply`, `.splat`, and `.spz` files.

<p align="center">
  <img src=".github/media/garden.webp" width="49%" alt="Mip-NeRF 360 Garden trained in EasySplat">
  <img src=".github/media/bonsai.webp" width="49%" alt="Mip-NeRF 360 Bonsai trained in EasySplat">
</p>

## Installation

Download `EasySplat-0.2.0.dmg` from [Releases](https://github.com/dud8/EasySplat/releases/latest) and drag `EasySplat.app` to `/Applications` (macOS 15+, Apple Silicon). Builds are Developer ID signed but not notarized yet, so right-click and choose Open on first launch.

## Building

Requires Xcode with the Metal toolchain component and Homebrew `cmake`, `ninja`, `ripgrep`, and `zstd`:

```bash
xcodebuild -downloadComponent MetalToolchain
brew install cmake ninja ripgrep zstd
./scripts/run.sh
```

The first run compiles Ceres, OpenImageIO, COLMAP, and `easysplat-train` from pinned archives into `Toolchains/dev/<version>` and launches the app (`--fast` reuses an existing local build; `--rebuild` recompiles). Run tests with `./scripts/test.sh`, or evaluate the trainer on Mip-NeRF 360 with [`scripts/benchmark/mipnerf360`](scripts/benchmark/mipnerf360).

## Notes

Scenes need to be static; moving people, wind in trees, mirrors, or big auto-exposure jumps between frames will throw off registration or leave floaters (locking exposure and focus on your phone helps a lot). Quality presets scale with unified memory, capping 8 GB Macs at Draft while High requires 24 GB+. Projects live as plain `.easysplatproj` bundles in `~/Documents/EasySplat Projects/` if you want the raw COLMAP model (`SfM/colmap/sparse/0`) or `Output/splat.ply` directly.

## Acknowledgements

Built on [COLMAP](https://github.com/colmap/colmap), Rayan Hatout's [msplat](https://github.com/rayanht/msplat), Sean Cier's [MetalSplatter](https://github.com/scier/MetalSplatter), Niantic's [spz](https://github.com/nianticlabs/spz), and [Ceres Solver](https://github.com/ceres-solver/ceres-solver), following Kerbl et al.'s [3D Gaussian Splatting](https://repo-sam.inria.fr/fungraph/3d-gaussian-splatting/).

## License

MIT. See [LICENSE](LICENSE) and [NOTICE.md](NOTICE.md) for third-party notices.