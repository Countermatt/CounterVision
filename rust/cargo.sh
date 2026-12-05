#!/bin/sh
# Runs cargo with the build folder outside the iCloud-synced project (one shared folder, like .build-shared).
# Usage: rust/cargo.sh build --release | test | run --release -p countervision
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$HOME/Library/Caches/countervision-rust-target}"
cd "$(dirname "$0")" && exec cargo "$@"
