# EasySplat

[![CI](https://github.com/dud8/EasySplat/actions/workflows/ci.yml/badge.svg)](https://github.com/dud8/EasySplat/actions/workflows/ci.yml) [![Release](https://img.shields.io/github/v/release/dud8/EasySplat)](https://github.com/dud8/EasySplat/releases/latest)

Native 3D Gaussian splatting for Apple Silicon.

![EasySplat comparing a source photo against a trained 3D Gaussian splat](.github/media/app.png)
*Left: original photo. Right: reconstruction.*

EasySplat reconstructs 3D scenes from video or photos using a [modified COLMAP](scripts/toolchain/patches/colmap-4.1.1-easysplat.patch) with a custom Metal bundle-adjustment solver and a [C++/Metal fork of msplat](Tools/MsplatNative). It also imports existing COLMAP, Nerfstudio, and Polycam datasets.

The [viewer](ThirdParty/MetalSplatter) renders live previews during training, compares against source photos, crops in 3D, and cleans up floaters. Export to `.ply` or `.spz`, or render a flythrough in ProRes 4444 or HEVC.

<p align="center">
  <img src=".github/media/garden.webp" width="49%" alt="Mip-NeRF 360 Garden trained in EasySplat">
  <img src=".github/media/bonsai.webp" width="49%" alt="Mip-NeRF 360 Bonsai trained in EasySplat">
</p>

## Benchmarks

Mip-NeRF 360 (7 public scenes), M4 Max, Standard quality (30K iterations).

| Method | Hardware | Time ↓ | PSNR ↑ | SSIM ↑ | LPIPS ↓ |
|---|---|---:|---:|---:|---:|
| **EasySplat** | **M4 Max** | **4m 21s** | **28.95** | **0.867** | **0.200** |
| [Taming 3DGS](https://nerfbaselines.github.io/mipnerf360) | A100 | 6m 15s | 28.69 | 0.852 | 0.266 |
| [LichtFeld-Studio](https://github.com/nvs-bench/nvs-bench) | L40S | 6m 25s | 29.29 | 0.876 | 0.223 |
| [brush](https://github.com/nvs-bench/nvs-bench) | L40S | 19m 22s | 29.48 | 0.883 | 0.205 |
| [Gaussian Splatting](https://nerfbaselines.github.io/mipnerf360) | A100 | 24m 08s | 28.98 | 0.870 | 0.224 |
| [Scaffold-GS](https://nerfbaselines.github.io/mipnerf360) | A100 | 24m 22s | 29.26 | 0.870 | 0.230 |
| [gsplat](https://nerfbaselines.github.io/mipnerf360) | A100 | 30m 28s | 28.94 | 0.870 | 0.223 |
| [EDGS](https://github.com/nvs-bench/nvs-bench) | L40S | 41m 53s | 29.43 | 0.886 | 0.182 |
| [3DGS-MCMC](https://nerfbaselines.github.io/mipnerf360) | A100 | 42m 13s | 29.55 | 0.887 | 0.198 |

### Per-scene

| Scene | Resolution | Time ↓ | Gaussians | Peak RAM | PSNR ↑ | SSIM ↑ | LPIPS ↓ |
|---|---|---:|---:|---:|---:|---:|---:|
| bicycle | 1237×822 | 4m 17s | 1.40M | 2.79 GB | 25.38 | 0.779 | 0.234 |
| garden | 1297×840 | 5m 57s | 1.21M | 2.33 GB | 27.43 | 0.861 | 0.128 |
| stump | 1245×825 | 2m 58s | 1.28M | 2.26 GB | 26.96 | 0.790 | 0.244 |
| bonsai | 1559×1039 | 3m 38s | 0.47M | 1.79 GB | 31.67 | 0.927 | 0.193 |
| counter | 1558×1038 | 4m 07s | 0.39M | 1.60 GB | 28.69 | 0.893 | 0.222 |
| kitchen | 1558×1039 | 5m 31s | 0.56M | 2.08 GB | 31.19 | 0.914 | 0.143 |
| room | 1557×1038 | 4m 03s | 0.57M | 1.94 GB | 31.35 | 0.903 | 0.235 |
| **Mean** | | **4m 21s** | **0.84M** | **2.11 GB** | **28.95** | **0.867** | **0.200** |

## Installation

[Download EasySplat](https://github.com/dud8/EasySplat/releases/latest) and drag it to Applications. Requires macOS 15 or later on Apple Silicon (8 GB Macs are capped at Draft quality; High requires 24 GB+).

The app is signed but hasn't been notarized by Apple yet. If macOS blocks it, follow [Apple's instructions for opening it](https://support.apple.com/guide/mac-help/open-a-mac-app-from-an-unknown-developer-mh40616/mac).

## Building

Xcode and Homebrew are required.

```bash
xcodebuild -downloadComponent MetalToolchain
brew install cmake ninja ripgrep zstd
./scripts/run.sh
```

The first run will build COLMAP and the trainer before launching EasySplat. Use `./scripts/run.sh --fast` to reuse the build, `./scripts/test.sh` to run the tests, and [scripts/benchmark/mipnerf360](scripts/benchmark/mipnerf360) to benchmark the trainer.

## Acknowledgements

Built on [COLMAP](https://github.com/colmap/colmap), Rayan Hatout's [msplat](https://github.com/rayanht/msplat), Sean Cier's [MetalSplatter](https://github.com/scier/MetalSplatter), Niantic's [spz](https://github.com/nianticlabs/spz), and [Ceres Solver](https://github.com/ceres-solver/ceres-solver), following Kerbl et al.'s [3D Gaussian Splatting](https://repo-sam.inria.fr/fungraph/3d-gaussian-splatting/).

## License

MIT. See [LICENSE](LICENSE) and [NOTICE.md](NOTICE.md) for third-party notices.
