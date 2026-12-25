#!/usr/bin/env bash
# Compile standalone PipeWire 1.6.2 libspa-codec-bluez5-aac.so against system libspa-0.2 + libfdk-aac
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${DIR}/libspa-codec-bluez5-aac.so"

SPA_CFLAGS="$(pkg-config --cflags libspa-0.2)"
AAC_CFLAGS="$(pkg-config --cflags fdk-aac)"
AAC_LIBS="$(pkg-config --libs fdk-aac)"

gcc -O2 -fPIC -shared -Wall -Wno-unused-function -DCODEC_PLUGIN \
    -I"${DIR}" -I"${DIR}/compat" ${SPA_CFLAGS} ${AAC_CFLAGS} \
    "${DIR}/a2dp-codec-aac.c" "${DIR}/media-codecs.c" \
    -o "${OUT}" ${AAC_LIBS} -lm

nm -D "${OUT}" | grep -q "spa_handle_factory_enum"
echo "[OK] Built ${OUT} ($(stat -c%s "${OUT}") bytes)"
ldd "${OUT}" | grep -E 'fdk-aac|not found' || true
