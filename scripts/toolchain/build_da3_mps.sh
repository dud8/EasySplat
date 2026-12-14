#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BUILD_DIR="$ROOT/Toolchains/build/da3_mps"
INSTALL_DIR="$BUILD_DIR/install/da3_mps"
PYTHON_DIR="$INSTALL_DIR/python"
MODELS_DIR="$INSTALL_DIR/models"
APP_DIR="$INSTALL_DIR/app"
BIN_DIR="$INSTALL_DIR/bin"
VENDOR_DIR="$INSTALL_DIR/vendor"
DA3_VENDOR="$VENDOR_DIR/depth-anything-3"
REQUIREMENTS_LOCK="$ROOT/Tools/Da3Sfm/requirements.txt"
DA3_RUNTIME_PATCH="$ROOT/Tools/Da3Sfm/patches/da3-api-lazy-export.patch"
DA3_MODEL_LOCK="$ROOT/scripts/toolchain/da3-model-lock.json"
PIP_INSTALL_REPORT="$INSTALL_DIR/licenses/python-packages-install-report.json"
SUPPLEMENTAL_LICENSE_MANIFEST="$INSTALL_DIR/licenses/python-package-upstream-notices.json"
ANTLR_LICENSE_COMMIT="e4c1a74c66bd5290364ea2b36c97cd724b247357"
ANTLR_LICENSE_URL="https://raw.githubusercontent.com/antlr/antlr4/${ANTLR_LICENSE_COMMIT}/LICENSE.txt"
ANTLR_LICENSE_SHA256="b1b379fcaf3219593a4c433feb1b35c780bed23fafaae440b1ae2771a9521e3a"
ANTLR_LICENSE_CACHE="$BUILD_DIR/licenses/antlr4-python3-runtime-4.9.3-LICENSE.txt"

DA3_SOURCE="${DA3_SOURCE:-$ROOT/ThirdParty/Depth-Anything-3}"
DA3_REPO="https://github.com/ByteDance-Seed/Depth-Anything-3.git"
DA3_REF="41736238f5bced4debf3f2a12375d2466874866d"

PYTHON_STANDALONE_TAG="20260127"
PYTHON_STANDALONE_VERSION="3.13.11"
PYTHON_STANDALONE_ASSET="cpython-${PYTHON_STANDALONE_VERSION}+${PYTHON_STANDALONE_TAG}-aarch64-apple-darwin-install_only_stripped.tar.gz"
PYTHON_STANDALONE_URL="https://github.com/indygreg/python-build-standalone/releases/download/${PYTHON_STANDALONE_TAG}/${PYTHON_STANDALONE_ASSET}"
PYTHON_STANDALONE_TARBALL="$BUILD_DIR/$PYTHON_STANDALONE_ASSET"
PYTHON_STANDALONE_SHA256="718a87bf84d81cb81355488ca37be1f66c2252304be2090721016948de96e7ca"
PYTHON_STANDALONE_FULL_ASSET="cpython-${PYTHON_STANDALONE_VERSION}+${PYTHON_STANDALONE_TAG}-aarch64-apple-darwin-pgo+lto-full.tar.zst"
PYTHON_STANDALONE_FULL_URL="https://github.com/indygreg/python-build-standalone/releases/download/${PYTHON_STANDALONE_TAG}/${PYTHON_STANDALONE_FULL_ASSET}"
PYTHON_STANDALONE_FULL_TARBALL="$BUILD_DIR/$PYTHON_STANDALONE_FULL_ASSET"
PYTHON_STANDALONE_FULL_SHA256="ff7e2bb25f1f29067a0663af42b32980b0da295b948238d5e3fc09d2b27228a6"

[ "$(uname -m)" = "arm64" ] || { echo "requires arm64 macOS" >&2; exit 1; }

download_verified() {
  local url="$1" dest="$2" expected="$3" tmp="$2.tmp.$$"
  if [ -f "$dest" ] && [ "$(shasum -a 256 "$dest" | awk '{print $1}')" = "$expected" ]; then
    return
  fi
  mkdir -p "$(dirname "$dest")"
  rm -f "$dest" "$tmp"
  curl -fL --retry 3 --retry-delay 5 -o "$tmp" "$url"
  [ "$(shasum -a 256 "$tmp" | awk '{print $1}')" = "$expected" ] || { rm -f "$tmp"; echo "Checksum mismatch for $url" >&2; exit 1; }
  mv "$tmp" "$dest"
}

ensure_repo() {
  local repo="$1" url="$2" ref="$3"
  [ -d "$repo/.git" ] || git clone "$url" "$repo"
  git -C "$repo" fetch --tags origin "$ref"
  git -C "$repo" checkout --detach "$ref"
}

if [ -d "$DA3_SOURCE/.git" ]; then
  ensure_repo "$DA3_SOURCE" "$DA3_REPO" "$DA3_REF"
  DA3_SOURCE_COMMIT="$(git -C "$DA3_SOURCE" rev-parse HEAD)"
elif [ -d "$DA3_SOURCE/src/depth_anything_3" ] && [ "${EASYSPLAT_ALLOW_UNPINNED_DA3_SOURCE:-0}" = "1" ]; then
  DA3_SOURCE_COMMIT="unverified-local-snapshot"
else
  DA3_SOURCE="$BUILD_DIR/depth-anything-3-upstream"
  ensure_repo "$DA3_SOURCE" "$DA3_REPO" "$DA3_REF"
  DA3_SOURCE_COMMIT="$(git -C "$DA3_SOURCE" rev-parse HEAD)"
fi

rm -rf "$INSTALL_DIR"
mkdir -p "$INSTALL_DIR" "$MODELS_DIR" "$BIN_DIR" "$BUILD_DIR"

download_verified "$PYTHON_STANDALONE_URL" "$PYTHON_STANDALONE_TARBALL" "$PYTHON_STANDALONE_SHA256"
/usr/bin/tar -xzf "$PYTHON_STANDALONE_TARBALL" -C "$INSTALL_DIR"

mkdir -p "$(dirname "$PIP_INSTALL_REPORT")"
install -m 0644 "$REQUIREMENTS_LOCK" "$INSTALL_DIR/licenses/python-packages-requirements.txt"
PYTHONNOUSERSITE=1 PIP_DISABLE_PIP_VERSION_CHECK=1 "$PYTHON_DIR/bin/python3" -m pip install --no-user \
  --require-hashes --only-binary=:all: --no-binary=antlr4-python3-runtime \
  --force-reinstall --no-cache-dir --report "$PIP_INSTALL_REPORT" -r "$REQUIREMENTS_LOCK"

antlr_dir=("$PYTHON_DIR"/lib/python*/site-packages/antlr4_python3_runtime-4.9.3.dist-info)
download_verified "$ANTLR_LICENSE_URL" "$ANTLR_LICENSE_CACHE" "$ANTLR_LICENSE_SHA256"
mkdir -p "${antlr_dir[0]}/licenses"
install -m 0644 "$ANTLR_LICENSE_CACHE" "${antlr_dir[0]}/licenses/UPSTREAM_LICENSE.txt"
"$PYTHON_DIR/bin/python3" - "$INSTALL_DIR" "$SUPPLEMENTAL_LICENSE_MANIFEST" "${antlr_dir[0]}/licenses/UPSTREAM_LICENSE.txt" "$ANTLR_LICENSE_COMMIT" "$ANTLR_LICENSE_URL" "$ANTLR_LICENSE_SHA256" <<'PY'
import json, sys
from pathlib import Path
root, manifest, lic, commit, url, sha = sys.argv[1:]
rel = f"da3_mps/{Path(lic).resolve().relative_to(Path(root).resolve()).as_posix()}"
Path(manifest).write_text(json.dumps({
    "schemaVersion": 1,
    "notices": [{
        "package": "antlr4-python3-runtime", "version": "4.9.3", "license": "BSD-3-Clause",
        "source": "https://github.com/antlr/antlr4", "sourceCommit": commit,
        "artifact": url, "artifactSha256": sha, "distInfo": "antlr4_python3_runtime-4.9.3.dist-info",
        "filename": "UPSTREAM_LICENSE.txt", "installedPath": rel,
    }],
}, indent=2, sort_keys=True) + "\n")
PY

rm -f "$PYTHON_DIR/bin/pip" "$PYTHON_DIR/bin/pip3" "$PYTHON_DIR/bin/pip3.13"
rm -rf "$PYTHON_DIR/lib/python3.13/ensurepip" "$PYTHON_DIR"/lib/python3.13/site-packages/pip*

mkdir -p "$DA3_VENDOR/src/depth_anything_3"
rsync -a --delete --exclude "__pycache__" --exclude "*.pyc" \
  "$DA3_SOURCE/src/depth_anything_3/" "$DA3_VENDOR/src/depth_anything_3/"
install -m 0644 "$DA3_SOURCE/LICENSE" "$DA3_VENDOR/LICENSE"
/usr/bin/patch -s -p1 -d "$DA3_VENDOR" < "$DA3_RUNTIME_PATCH"

download_verified "$PYTHON_STANDALONE_FULL_URL" "$PYTHON_STANDALONE_FULL_TARBALL" "$PYTHON_STANDALONE_FULL_SHA256"
mkdir -p "$INSTALL_DIR/licenses/python-build-standalone"
/usr/bin/tar --use-compress-program=unzstd -xf "$PYTHON_STANDALONE_FULL_TARBALL" \
  -C "$INSTALL_DIR/licenses/python-build-standalone" --strip-components=1 python/PYTHON.json python/licenses

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR"
cp -R "$ROOT/Tools/Da3Sfm/easysplat_da3_sfm" "$APP_DIR/"
find "$APP_DIR" -type d -name "__pycache__" -prune -exec rm -rf {} +

for model in DA3-BASE DA3-SMALL; do
  target="$MODELS_DIR/$model"
  mkdir -p "$target"
  HF_HUB_DISABLE_TELEMETRY=1 DO_NOT_TRACK=1 PYTHONNOUSERSITE=1 \
    "$PYTHON_DIR/bin/python3" - "$DA3_MODEL_LOCK" "$model" "$target" <<'PY'
import hashlib, json, sys
from pathlib import Path
from huggingface_hub import snapshot_download

lock = json.loads(Path(sys.argv[1]).read_text())
expected = lock["models"][sys.argv[2]]
target = Path(sys.argv[3])
snapshot_download(repo_id=expected["repo_id"], revision=expected["resolved_sha"], local_dir=target, allow_patterns=["config.json", "model.safetensors"])
for fn in ("config.json", "model.safetensors"):
    p = target / fn
    assert hashlib.sha256(p.read_bytes()).hexdigest() == expected["artifacts"][fn]["sha256"], f"sha256 mismatch: {p}"
(target / "easysplat_model_info.json").write_text(json.dumps(expected, indent=2, sort_keys=True) + "\n")
PY
  install -m 0644 "$DA3_SOURCE/LICENSE" "$target/LICENSE"
  rm -rf "$target/.cache"
done

PYTHONNOUSERSITE=1 "$PYTHON_DIR/bin/python3" - "$INSTALL_DIR" "$MODELS_DIR" "$DA3_REPO" "$DA3_REF" "$DA3_SOURCE_COMMIT" <<'PY'
import json, platform, sys
from pathlib import Path
import torch, torchvision, huggingface_hub

inst, models, repo, ref, commit = sys.argv[1:]
base_info = json.loads((Path(models) / "DA3-BASE/easysplat_model_info.json").read_text())
small_info = json.loads((Path(models) / "DA3-SMALL/easysplat_model_info.json").read_text())
(Path(inst) / "build_info.json").write_text(json.dumps({
    "toolchain_name": "da3_mps",
    "source_repo": repo,
    "source_ref": ref,
    "source_commit": commit,
    "source_path": f"git:{repo}@{commit}",
    "source_provenance": "pinned-git" if commit != "unverified-local-snapshot" else "unverified-local-snapshot",
    "base_checkpoint_repo": base_info["repo_id"],
    "base_checkpoint_commit": base_info["resolved_sha"],
    "small_checkpoint_repo": small_info["repo_id"],
    "small_checkpoint_commit": small_info["resolved_sha"],
    "python_version": platform.python_version(),
    "torch_version": torch.__version__,
    "torchvision_version": torchvision.__version__,
    "huggingface_hub_version": huggingface_hub.__version__,
}, indent=2) + "\n")
PY

cat >"$BIN_DIR/easysplat_da3_sfm" <<'SCRIPT'
#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
unset PYTHONHOME PYTHONUSERBASE PYTHONSTARTUP PYTHONINSPECT
export PYTHONNOUSERSITE=1 PYTHONSAFEPATH=1 PYTHONDONTWRITEBYTECODE=1
export PYTHONPATH="$ROOT/app:$ROOT/vendor/depth-anything-3/src"
export EASYSPLAT_DA3_MODELS_DIR="$ROOT/models"
CACHE_ROOT="${EASYSPLAT_DA3_CACHE_DIR:-${TMPDIR:-/tmp}/EasySplat/DA3Cache}"
export TORCH_HOME="$CACHE_ROOT/torch" HF_HOME="$CACHE_ROOT/huggingface"
export HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 HF_HUB_DISABLE_TELEMETRY=1 DO_NOT_TRACK=1
export KMP_DUPLICATE_LIB_OK=TRUE TOKENIZERS_PARALLELISM=false PYTORCH_ENABLE_MPS_FALLBACK=1
exec "$ROOT/python/bin/python3" -m easysplat_da3_sfm.run "$@"
SCRIPT
chmod +x "$BIN_DIR/easysplat_da3_sfm"

python3 - "$INSTALL_DIR" <<'PY'
import os, shutil, sys
from pathlib import Path
root = Path(sys.argv[1]).resolve(strict=True)
for idx, path in enumerate(sorted(root.rglob("*"))):
    if path.is_symlink():
        target = path.resolve(strict=True)
        tmp = path.with_name(f".{path.name}.mat-{os.getpid()}-{idx}")
        shutil.copy2(target, tmp, follow_symlinks=True)
        os.replace(tmp, path)
PY

"$BIN_DIR/easysplat_da3_sfm" --help >/dev/null
echo "da3_mps ready at $INSTALL_DIR"
