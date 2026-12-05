# EasySplat

Local 3D Gaussian splatting for Apple Silicon Macs (`v0.2.0`, macOS 15+). Drop in photos, a video, or an existing COLMAP / Nerfstudio / Polycam folder and it runs COLMAP SfM, trains natively on Metal via `msplat`, and renders in MetalSplatter!

I threw this together because I got sick of SSHing into a lab box and fighting conda, CUDA, and `gsplat` wheel mismatches just to turn some iPhone photos into a splat. Once you strip out the Linux/OpenGL baggage, unified memory on M-series Macs works really well for this.

## Build and run

Needs macOS 15+, Apple Silicon, Xcode (with the Metal toolchain component), and Homebrew `cmake`, `ninja`, `ripgrep`, and `zstd`:

```bash
xcodebuild -downloadComponent MetalToolchain
brew install cmake ninja ripgrep zstd
./scripts/run.sh
```

The first run compiles the native toolchain into `Toolchains/dev/<version>` and launches `EasySplatApp`. After that, pass `--fast` to skip toolchain checks or `--rebuild` to wipe and recompile the C++ tools.

Download `EasySplat-0.2.0.dmg` from [GitHub Releases](https://github.com/dud8/EasySplat/releases/latest) and drag it into `/Applications` to skip building from source.

## Caveats

This really wants static scenes! Moving people, windy trees, mirrors, or big auto-exposure jumps between frames will throw off COLMAP or leave floaters everywhere (locking exposure on your phone helps a ton). Only one job runs at a time, and on 8 GB Macs stick to Draft quality or shorter clips so macOS doesn't swap-death itself. Saved projects live under `~/Documents/EasySplat Projects/` if you ever want to grab the output files directly.

## License

MIT License; see [LICENSE](LICENSE). Bundled third-party tools keep their own licenses in [NOTICE.md](NOTICE.md).
