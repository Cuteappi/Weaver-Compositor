#!/usr/bin/env bash
# Stress run: WC built with AddressSanitizer, under Vulkan validation (sync checks on),
# with the protocol tests, GPU and shmem clients, and clients killed mid-frame.
#
#   tools/chaos.sh            (VVL=/path/to/validation/layer/root if not installed)
# Prints the protocol test results, validation messages and leaks found in WC's code.
set -uo pipefail
cd "$(dirname "$0")/.."
odin run build_wc.odin -file -- asan >/dev/null || exit 1
OUT=${OUT:-/tmp/wc-chaos}
mkdir -p "$OUT"; rm -f "$OUT"/*
if [[ -n "${VVL:-}" ]]; then
	export VK_ADD_LAYER_PATH="$VVL/usr/share/vulkan/explicit_layer.d" LD_LIBRARY_PATH="$VVL/usr/lib"
fi
export VK_VALIDATION_VALIDATE_SYNC=1 ASAN_OPTIONS=detect_leaks=1 LSAN_OPTIONS=suppressions=tools/lsan.supp
T="python3 tools/wltest"
timeout 120 ./build/wc \
	--exec "$T/test_subsurface.py $OUT/subsurface" \
	--exec "sleep 2; $T/test_robustness.py $OUT/robustness" \
	--exec "sleep 4; NO_SPLIT=1 HOLD=2 $T/test_dmabuf.py $OUT/dmabuf" \
	--exec 'foot' --exec 'vkcube --wsi wayland' --exec 'eglgears_wayland' \
	--exec "sleep 9; for i in 1 2 3 4 5 6; do foot -e true & vkcube --wsi wayland & eglgears_wayland & sleep 0.7; pkill -9 -n vkcube; pkill -9 -n eglgears; done" \
	--exec "sleep 10; for i in 1 2 3; do echo chaos-\$i | wl-copy; wl-paste -n; done" \
	--at 16 'type:echo hi\n' --at 18 shot:"$OUT/shot.png" --exit-after 22 > "$OUT/wc.log" 2>&1
echo "exit $?"
cat "$OUT"/subsurface "$OUT"/robustness "$OUT"/dmabuf 2>/dev/null | grep -c PASS | sed 's/^/protocol checks passed: /'
cat "$OUT"/subsurface "$OUT"/robustness "$OUT"/dmabuf 2>/dev/null | grep FAIL
echo "validation messages: $(grep -c 'VUID\|SYNC-HAZARD' "$OUT/wc.log")"
grep -m5 'VUID\|SYNC-HAZARD' "$OUT/wc.log" | cut -c1-300
grep -A12 'ERROR: AddressSanitizer\|ERROR: LeakSanitizer' "$OUT/wc.log" | grep -E '#[0-9]+ .* in wc::|#[0-9]+ .* in wl::|ERROR|SUMMARY' | head -30
