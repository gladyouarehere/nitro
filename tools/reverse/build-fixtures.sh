#!/usr/bin/env bash
# Build deterministic C/C++ reverse-engineering fixtures for `zig build test`.
# Usage: build-fixtures.sh ZIG_EXE OUTPUT_DIR
# The output directory is a test artifact (normally .zig-cache/re-fixtures).
set -euo pipefail

zig_exe=${1:?missing zig executable}
out=${2:?missing output directory}
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
src="$script_dir/../../src/reverse/testdata"
mkdir -p "$out"

stamp="$out/.stamp"
if [[ -f "$stamp" && "$stamp" -nt "$src/demo.c" && "$stamp" -nt "$src/demo_cpp.cpp" \
    && "$stamp" -nt "$src/demo_linked.c" && "$stamp" -nt "$src/libfixture.c" \
    && "$stamp" -nt "${BASH_SOURCE[0]}" ]]; then
    exit 0
fi

cc=("$zig_exe" cc)
cxx=("$zig_exe" c++)
common=(-Wall -Wextra -Wno-unused-parameter -fno-omit-frame-pointer)
protections=(-fstack-protector-all -D_FORTIFY_SOURCE=2 -fPIE -pie
             -Wl,-z,relro,-z,now -Wl,-z,noexecstack)
case $(uname -m) in
    x86_64|amd64) protections+=(-fcf-protection=full) ;;
esac

"${cc[@]}" "${common[@]}" -O1 -g "${protections[@]}" "$src/demo.c" -o "$out/demo_debug" -lm
"${cc[@]}" "${common[@]}" -O2 -g0 "${protections[@]}" -s "$src/demo.c" -o "$out/demo_stripped" -lm
"${cc[@]}" "${common[@]}" -O2 -g0 -fno-pie -no-pie -fstack-protector-all -D_FORTIFY_SOURCE=2 \
    -Wl,-z,relro,-z,now -Wl,-z,noexecstack -s "$src/demo.c" -o "$out/demo_nopie" -lm

"${cc[@]}" -Wall -Wextra -O2 -fPIC -fstack-protector-all \
    -Wl,-z,relro,-z,now -Wl,-z,noexecstack -shared "$src/libfixture.c" -o "$out/libfixture.so"
"${cc[@]}" -Wall -Wextra -O2 -fPIC -fstack-protector-all \
    -Wl,-z,relro,-z,now -Wl,-z,noexecstack -shared -s "$src/libfixture.c" -o "$out/libfixture_stripped.so"

"${cc[@]}" "${common[@]}" -O2 -g0 "${protections[@]}" -s "$src/demo_linked.c" \
    -L"$out" -lfixture -Wl,-rpath,'$ORIGIN' -Wl,-z,now -o "$out/demo_linked"

"${cxx[@]}" -Wall -Wextra -O1 -g "${protections[@]}" -std=c++17 \
    "$src/demo_cpp.cpp" -o "$out/demo_cpp"
"${cxx[@]}" -Wall -Wextra -O2 -g0 "${protections[@]}" -s -std=c++17 \
    "$src/demo_cpp.cpp" -o "$out/demo_cpp_stripped"

# A partially stripped binary keeps its symbol table but loses debug info.
cp "$out/demo_debug" "$out/demo_partial"
strip --strip-debug "$out/demo_partial"
touch "$stamp"
