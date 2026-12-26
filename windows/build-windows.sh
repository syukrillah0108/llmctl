#!/usr/bin/env bash
# Membuat paket llmctl untuk Windows x64 dari Linux: dist/llmctl-<versi>-windows-x64.zip
#   MINGW_ROOT=/path/ke/llvm-mingw ./windows/build-windows.sh
# llvm-mingw: https://github.com/mstorsjo/llvm-mingw/releases (paket ...-ucrt-ubuntu-...-x86_64.tar.xz, cukup diekstrak)
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

MINGW_ROOT="${MINGW_ROOT:-}"
for c in cmake zip sed; do
  command -v "$c" >/dev/null || { echo "[FAIL] $c belum terpasang (sudo apt install $c)" >&2; exit 1; }
done
if [ ! -x "${MINGW_ROOT:+$MINGW_ROOT/bin/}x86_64-w64-mingw32-g++" ] &&
   { [ -n "$MINGW_ROOT" ] || ! command -v x86_64-w64-mingw32-g++ >/dev/null; }; then
  echo "[FAIL] Compiler Windows tidak ditemukan. Unduh llvm-mingw (alamat di awal script ini), ekstrak, lalu:" >&2
  echo "       MINGW_ROOT=/path/ke/llvm-mingw $0" >&2
  exit 1
fi

VERSION="$(sed -n 's/^project(llmctl VERSION \([0-9.]*\).*/\1/p' CMakeLists.txt)"
cmake -S . -B build-win -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_TOOLCHAIN_FILE="$PWD/windows/toolchain-mingw.cmake" -DMINGW_ROOT="$MINGW_ROOT" >/dev/null
cmake --build build-win -j"$(nproc)"

NAME="llmctl-$VERSION-windows-x64"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PKG="$TMP/$NAME"
mkdir -p "$PKG" dist
cp build-win/llmctl.exe backend/llm-backend.ps1 windows/install.ps1 windows/install.cmd "$PKG/"
# Teks untuk Notepad: UTF-8 dengan BOM, akhir baris CRLF
{ printf '\xef\xbb\xbf'; sed 's/\r$//; s/$/\r/' windows/README.md; } >"$PKG/BACA-DULU.txt"
sed 's/\r$//; s/$/\r/' third_party/ftxui/LICENSE >"$PKG/LICENSE-FTXUI.txt"
# PowerShell 5.1 membaca file tanpa BOM sebagai ANSI, jadi teksnya rusak
for f in llm-backend.ps1 install.ps1; do
  [ "$(head -c3 "$PKG/$f" | od -An -tx1 | tr -d ' \n')" = efbbbf ] || { echo "[FAIL] $f harus UTF-8 dengan BOM" >&2; exit 1; }
done
rm -f "dist/$NAME.zip"
(cd "$TMP" && zip -qr -X "$OLDPWD/dist/$NAME.zip" "$NAME")
echo "[ OK ] dist/$NAME.zip ($(du -h "dist/$NAME.zip" | cut -f1))"
