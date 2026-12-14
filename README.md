# EasySplat

[![CI](https://github.com/dud8/EasySplat/actions/workflows/ci.yml/badge.svg)](https://github.com/dud8/EasySplat/actions/workflows/ci.yml) [![Release](https://img.shields.io/github/v/release/dud8/EasySplat)](https://github.com/dud8/EasySplat/releases/latest)

Native 3D Gaussian splatting for Apple Silicon Macs. Drop in a video or a folder of photos and fly through the scene while it's still training.

![EasySplat comparing a photograph of the Mip-NeRF 360 Garden scene with its reconstruction](.github/media/app.png)
*Left of the divider is one of the 185 original photos. To the right is the view from the same camera, rendered entirely from splats.*

EasySplat estimates camera poses with a [modified version of COLMAP](scripts/toolchain/patches/colmap-4.1.1-easysplat.patch) with a custom Metal solver for bundle adjustment. The trainer is a [C++ and Metal fork of msplat](Tools/MsplatNative). If you already have camera poses from COLMAP, Nerfstudio or Polycam, you can skip straight to training.

The [viewer](ThirdParty/MetalSplatter) lets you line up the reconstruction with any of the original photos, crop the scene and clean up stray splats. Export to `.ply` or `.spz`, or render a flythrough in ProRes 4444 or HEVC.

<p align="center">
  <img src=".github/media/garden.webp" width="49%" alt="Mip-NeRF 360 Garden trained in EasySplat">
  <img src=".github/media/bonsai.webp" width="49%" alt="Mip-NeRF 360 Bonsai trained in EasySplat">
</p>

## Installation

[Download EasySplat](https://github.com/dud8/EasySplat/releases/latest) for macOS 15 or later. Drag EasySplat to Applications. On 8 GB Macs, training is limited to Draft quality. High requires 24 GB or more.

The app is signed but hasn't been notarized by Apple yet. If macOS blocks it, follow [Apple's instructions for opening it](https://support.apple.com/guide/mac-help/open-a-mac-app-from-an-unknown-developer-mh40616/mac).

## Building

With Xcode and Homebrew installed, run the following from the repository root.

```bash
xcodebuild -downloadComponent MetalToolchain
brew install cmake ninja ripgrep zstd
./scripts/run.sh
```

The first run builds COLMAP and the trainer, then launches EasySplat. Use `./scripts/run.sh --fast` to reuse the build, `./scripts/test.sh` to run the tests and [scripts/benchmark/mipnerf360](scripts/benchmark/mipnerf360) to benchmark the trainer.

## Acknowledgements

Built on [COLMAP](https://github.com/colmap/colmap), Rayan Hatout's [msplat](https://github.com/rayanht/msplat), Sean Cier's [MetalSplatter](https://github.com/scier/MetalSplatter), Niantic's [spz](https://github.com/nianticlabs/spz), and [Ceres Solver](https://github.com/ceres-solver/ceres-solver), following Kerbl et al.'s [3D Gaussian Splatting](https://repo-sam.inria.fr/fungraph/3d-gaussian-splatting/).

## License

MIT. See [LICENSE](LICENSE) and [NOTICE.md](NOTICE.md) for third-party notices.
