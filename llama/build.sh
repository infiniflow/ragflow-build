#!/usr/bin/env bash
# Build and package the static archives for the in-process generation-based
# table recognition engine (llama-go / llama.cpp).
#
# Mirrors the layout of the published llama-v0.1.0 archives: a single lib/
# directory containing the .a files linked by build_ee.sh / download_dev_deps_ee.py.
#
# Usage:
#   bash llama/build.sh --target linux-arm64
#   bash llama/build.sh --target osx-arm64
#   bash llama/build.sh --target linux-amd64
#   bash llama/build.sh --target linux-amd64-cuda
#
# The source commits are pinned so every platform builds the exact ABI expected
# by the llama-go version in ragflow_enterprise/go.mod.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
VERSION="$(tr -d '[:space:]' < "$SCRIPT_DIR/LLAMA_VERSION")"

# ragflow_enterprise go.mod: github.com/liminalpurple/llama-go
#   v0.0.0-20261220165453-04d30978c5d5 -> 04d30978c5d56212d76ba693af8534f99a8e0895
#   gitlink llama.cpp -> 9a576d6078994d9aa1af51e33daaa3bba677a5b2
LLAMA_GO_COMMIT="04d30978c5d56212d76ba693af8534f99a8e0895"
LLAMA_CPP_COMMIT="9a576d6078994d9aa1af51e33daaa3bba677a5b2"
LLAMA_GO_REPO="https://github.com/liminalpurple/llama-go"

COMMON_LIBS=(
    libbinding.a
    libserver-context.a
    libmtmd.a
    libvendor-hash.a
    libvendor-wuffs.a
    libllama-common.a
    libllama-common-base.a
    libcpp-httplib.a
    libllama.a
    libggml-cpu.a
    libggml.a
    libggml-base.a
)

usage() {
    cat >&2 <<'EOF'
Usage: bash llama/build.sh --target <target>
Targets: linux-arm64, osx-arm64, linux-amd64, linux-amd64-cuda
EOF
    exit 2
}

target=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --target)
            [ "$#" -ge 2 ] || usage
            target="$2"
            shift 2
            ;;
        *) usage ;;
    esac
done
[ -n "$target" ] || usage

case "$target" in
    linux-amd64)
        pkg="llama"; goos="linux"; goarch="amd64"; build_type="" ;;
    linux-amd64-cuda)
        pkg="llama-gpu"; goos="linux"; goarch="amd64"; build_type="cublas" ;;
    linux-arm64)
        pkg="llama"; goos="linux"; goarch="arm64"; build_type="" ;;
    osx-arm64)
        pkg="llama"; goos="darwin"; goarch="arm64"; build_type="metal" ;;
    *) echo "unknown target: $target" >&2; usage ;;
esac

work="$REPO_ROOT/llama/build/$target"
dist="$REPO_ROOT/llama/dist"
mkdir -p "$dist"

echo "=== llama $VERSION ($pkg) target=$target ==="
if [ ! -d "$work/llama-go/.git" ]; then
    mkdir -p "$work"
    git clone "$LLAMA_GO_REPO" "$work/llama-go"
fi
src="$work/llama-go"
git -C "$src" fetch --tags origin
git -C "$src" checkout --detach "$LLAMA_GO_COMMIT"
git -C "$src" submodule update --init --recursive
git -C "$src/llama.cpp" checkout --detach "$LLAMA_CPP_COMMIT"

# The llama-go Makefile reads BUILD_TYPE / BUILD_LINKAGE / CUDA_ARCHITECTURES.
# CPU builds leave BUILD_TYPE empty (only libggml-cpu.a, no GPU backend).
# Metal builds (Apple Silicon) produce libggml-metal.a + libggml-blas.a.
# CUDA builds use the same arch as the upstream llama-go CI (sm_86).
(
    cd "$src"
    export BUILD_LINKAGE=static
    export BUILD_TYPE="$build_type"
    if [ "$build_type" = "cublas" ]; then
        export CUDA_ARCHITECTURES="86"
    fi
    if [ "$build_type" = "metal" ]; then
        # The pinned llama.cpp builds Metal as a separate libggml-metal.a,
        # while llama-go's Makefile still copies the old-layout object
        # build/CMakeFiles/ggml.dir/ggml-metal.m.o into libbinding.a.
        # Supply an empty object for that copy step; the real Metal symbols
        # come from libggml-metal.a via cgo darwin LDFLAGS.
        mkdir -p build/CMakeFiles/ggml.dir
        printf '' > build/empty_metal_placeholder.c
        cc -c build/empty_metal_placeholder.c -o build/CMakeFiles/ggml.dir/ggml-metal.m.o
    fi
    make libbinding.a
)

stage="$work/stage"
rm -rf "$stage"
mkdir -p "$stage/lib"
for lib in "${COMMON_LIBS[@]}"; do
    [ -s "$src/$lib" ] || { echo "missing or empty $src/$lib" >&2; exit 1; }
    cp "$src/$lib" "$stage/lib/$lib"
done
if [ "$build_type" = "cublas" ]; then
    [ -s "$src/libggml-cuda.a" ] || { echo "missing or empty $src/libggml-cuda.a" >&2; exit 1; }
    cp "$src/libggml-cuda.a" "$stage/lib/libggml-cuda.a"
elif [ "$build_type" = "metal" ]; then
    for lib in libggml-metal.a libggml-blas.a; do
        [ -s "$src/$lib" ] || { echo "missing or empty $src/$lib" >&2; exit 1; }
        cp "$src/$lib" "$stage/lib/$lib"
    done
fi

archive="${pkg}-v${VERSION}-${goos}-${goarch}.tar.gz"
tar -czf "$dist/$archive" -C "$stage" lib
# macOS ships shasum -a 256 instead of GNU sha256sum; both print "<sha>  <name>".
if command -v sha256sum >/dev/null 2>&1; then
    (cd "$dist" && sha256sum "$archive" > "${archive}.sha256")
else
    (cd "$dist" && shasum -a 256 "$archive" > "${archive}.sha256")
fi
echo "=== built $dist/$archive ==="
cat "$dist/${archive}.sha256"
