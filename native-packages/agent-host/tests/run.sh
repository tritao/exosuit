#!/usr/bin/env bash
set -euo pipefail

package_dir=$(cd "$(dirname "$0")/.." && pwd)
build_dir="$package_dir/tests/build/native"

bash "$package_dir/tools/update-hxi.sh" --check
cmake -S "$package_dir" -B "$build_dir" -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build "$build_dir" -j 4
ctest --test-dir "$build_dir" --output-on-failure
