#!/bin/bash
# Builds librime-nova-lm.dylib and librime-wubi-lm.dylib (arm64) into
# lib/rime-plugins/, next to the other Rime plugins.
# Needs Homebrew ggml and boost (header-only parts), and lib/librime.1.dylib.
set -euo pipefail
cd "$(dirname "$0")"
ROOT=..
BREW=$(brew --prefix)
# ggml is keg-only on Homebrew: headers/libs live under opt/ggml, not the
# public include/lib. Include both so this works whether or not ggml is keg-only.
GGML_INC="$BREW/opt/ggml/include"
GGML_LIB="$BREW/opt/ggml/lib"
[ -d "$GGML_INC" ] || GGML_INC="$BREW/include"
[ -d "$GGML_LIB" ] || GGML_LIB="$BREW/lib"
CXXFLAGS="-O3 -std=c++17 -arch arm64 -dynamiclib -fPIC -I include -I $ROOT/librime/src -I $ROOT/librime/include -I $BREW/include -I $GGML_INC"

build() {
  local src="$1" out="$2"
  clang++ $CXXFLAGS "$src" -o "$ROOT/lib/rime-plugins/$out" \
    -install_name "@rpath/$out" \
    "$ROOT/lib/librime.1.dylib" -L "$GGML_LIB" -lggml -lggml-base -framework Accelerate
  echo "built $ROOT/lib/rime-plugins/$out"
}

build nova_lm.cc librime-nova-lm.dylib
build wubi_lm.cc librime-wubi-lm.dylib

# ggml picks its CPU backend at run time; the plugin looks for it in rime-plugins/nova-lm/.
mkdir -p "$ROOT/lib/rime-plugins/nova-lm"
cp "$BREW/opt/ggml/libexec/"libggml-cpu-apple_m*.so "$ROOT/lib/rime-plugins/nova-lm/"
echo "copied ggml CPU backends to $ROOT/lib/rime-plugins/nova-lm/"
