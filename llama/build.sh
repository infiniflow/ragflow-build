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
#   bash llama/build.sh --target osx-universal   (arm64 + x86_64 lipo universal)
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
Usage: bash llama/build.sh --target <target> [--part arm64|x86_64 | --merge]
Targets: linux-arm64, osx-arm64, osx-universal, linux-amd64, linux-amd64-cuda
EOF
    exit 2
}

target=""; part=""; merge=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --target)
            [ "$#" -ge 2 ] || usage
            target="$2"
            shift 2
            ;;
        --part)
            [ "$#" -ge 2 ] || usage
            part="$2"
            shift 2
            ;;
        --merge)
            merge=1
            shift
            ;;
        *) usage ;;
    esac
done
[ -n "$target" ] || usage

universal=0
case "$target" in
    linux-amd64)
        pkg="llama"; goos="linux"; goarch="amd64"; build_type="" ;;
    linux-amd64-cuda)
        pkg="llama-gpu"; goos="linux"; goarch="amd64"; build_type="cublas" ;;
    linux-arm64)
        pkg="llama"; goos="linux"; goarch="arm64"; build_type="" ;;
    osx-arm64)
        pkg="llama"; goos="darwin"; goarch="arm64"; build_type="metal" ;;
    osx-universal)
        # Intel Macs use the universal archive (same convention as ORT):
        # the asset name matches ee_asset_name(darwin, amd64), contents are lipo universal.
        pkg="llama"; goos="darwin"; goarch="amd64"; build_type="metal"; universal=1 ;;
    *) echo "unknown target: $target" >&2; usage ;;
esac

work="$REPO_ROOT/llama/build/$target"
dist="$REPO_ROOT/llama/dist"
mkdir -p "$dist"

echo "=== llama $VERSION ($pkg) target=$target ==="

# Build one arch in its own source tree and stage all required .a files.
build_one() {
    local src="$1" arch="$2" out="$3"
    rm -rf "$out"
    mkdir -p "$out/lib"

    if [ ! -d "$src/llama-go/.git" ]; then
        mkdir -p "$src"
        git clone "$LLAMA_GO_REPO" "$src/llama-go"
    fi
    local llama_go="$src/llama-go"
    git -C "$llama_go" fetch --tags origin
    git -C "$llama_go" checkout --detach "$LLAMA_GO_COMMIT"
    git -C "$llama_go" submodule update --init --recursive
    git -C "$llama_go/llama.cpp" checkout --detach "$LLAMA_CPP_COMMIT"

    # The llama-go Makefile reads BUILD_TYPE / BUILD_LINKAGE / CUDA_ARCHITECTURES
    # and appends to CMAKE_ARGS from the environment. For a non-native arch,
    # CC/CXX wrappers inject -arch because the Makefile overrides CFLAGS/CXXFLAGS.
    (
        cd "$llama_go"
        export BUILD_LINKAGE=static
        export BUILD_TYPE="$build_type"
        if [ -n "$arch" ]; then
            local cc_bin cxx_bin sdk bindir
            # Use the Xcode CLT compilers (/usr/bin/clang*) with an explicit
            # SDK root: xcrun -f clang++ resolves to the full Xcode toolchain,
            # which does not find stdio.h when invoked directly by the Makefile.
            cc_bin="/usr/bin/clang"
            cxx_bin="/usr/bin/clang++"
            sdk="$(xcrun --show-sdk-path)"
            bindir="$src/bin-$arch"
            mkdir -p "$bindir"
            cat > "$bindir/cc" <<EOF
#!/bin/sh
exec "$cc_bin" -arch $arch -isysroot "$sdk" "\$@"
EOF
            cat > "$bindir/cxx" <<EOF
#!/bin/sh
exec "$cxx_bin" -arch $arch -isysroot "$sdk" "\$@"
EOF
            chmod +x "$bindir/cc" "$bindir/cxx"
            export CC="$bindir/cc" CXX="$bindir/cxx"
            export CMAKE_ARGS="-DCMAKE_OSX_ARCHITECTURES=$arch"
        fi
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
            "${CC:-cc}" -c build/empty_metal_placeholder.c \
                -o build/CMakeFiles/ggml.dir/ggml-metal.m.o
        fi
        make libbinding.a
    )

    local lib
    for lib in "${COMMON_LIBS[@]}"; do
        [ -s "$llama_go/$lib" ] || { echo "missing or empty $llama_go/$lib" >&2; exit 1; }
        cp "$llama_go/$lib" "$out/lib/$lib"
    done
    if [ "$build_type" = "cublas" ]; then
        [ -s "$llama_go/libggml-cuda.a" ] || { echo "missing or empty $llama_go/libggml-cuda.a" >&2; exit 1; }
        cp "$llama_go/libggml-cuda.a" "$out/lib/libggml-cuda.a"
    elif [ "$build_type" = "metal" ]; then
        for lib in libggml-metal.a libggml-blas.a; do
            [ -s "$llama_go/$lib" ] || { echo "missing or empty $llama_go/$lib" >&2; exit 1; }
            cp "$llama_go/$lib" "$out/lib/$lib"
        done
    fi
}

stage="$work/stage"
rm -rf "$stage"
mkdir -p "$stage/lib"

if [ "$universal" -eq 1 ]; then
    command -v lipo >/dev/null 2>&1 || { echo "lipo is required for osx-universal" >&2; exit 1; }
    if [ -n "$part" ]; then
        # Split single-arch prep jobs stay under the macOS runner time limit.
        case "$part" in
            arm64|x86_64) ;;
            *) echo "invalid --part: $part" >&2; usage ;;
        esac
        build_one "$work/$part" "$part" "$work/stage-$part"
        part_archive="llama-universal-part-${part}.tar.gz"
        tar -czf "$dist/$part_archive" -C "$work/stage-$part" lib
        echo "=== built $dist/$part_archive ==="
        exit 0
    fi
    if [ "$merge" -eq 1 ]; then
        for arch in arm64 x86_64; do
            part_archive="$dist/llama-universal-part-${arch}.tar.gz"
            [ -s "$part_archive" ] || { echo "missing $part_archive" >&2; exit 1; }
            rm -rf "$work/stage-$arch"
            mkdir -p "$work/stage-$arch"
            tar xzf "$part_archive" -C "$work/stage-$arch"
        done
    else
        build_one "$work/arm64" "arm64" "$work/stage-arm64"
        build_one "$work/x86_64" "x86_64" "$work/stage-x86_64"
    fi
    for lib in "${COMMON_LIBS[@]}" libggml-metal.a libggml-blas.a; do
        [ -s "$work/stage-arm64/lib/$lib" ] && [ -s "$work/stage-x86_64/lib/$lib" ] || {
            echo "missing $lib in one of the arch stages" >&2; exit 1;
        }
        lipo -create "$work/stage-arm64/lib/$lib" "$work/stage-x86_64/lib/$lib" \
            -output "$stage/lib/$lib"
        lipo -archs "$stage/lib/$lib" | grep -q 'arm64' && lipo -archs "$stage/lib/$lib" | grep -q 'x86_64' || {
            echo "$lib is not universal: $(lipo -archs "$stage/lib/$lib")" >&2; exit 1;
        }
    done
else
    build_one "$work" "" "$stage"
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
