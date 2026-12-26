#!/usr/bin/env bash
# =============================================================================
#  install.sh - pasang llmctl di Ubuntu Server (termasuk yang baru diinstal)
#
#  Yang dilakukan:
#    1. Instal compiler & tool dasar lewat apt
#    2. Compile llmctl (C++17 + FTXUI, sudah disertakan di third_party/)
#    3. Pasang ke /usr/local/bin/llmctl dan backend ke /usr/local/share/llmctl/
#  Setelah itu cukup ketik:  llmctl   (dari direktori mana saja)
#
#  Pemakaian:
#    ./install.sh              instal / perbarui
#    ./install.sh --uninstall  hapus llmctl (model & konfigurasi tidak disentuh)
# =============================================================================
set -Eeuo pipefail

PREFIX="/usr/local"
SRC_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
BUILD_DIR="$SRC_DIR/build"

c_ok()   { printf '\e[1;32m[ OK ]\e[0m %s\n' "$*"; }
c_info() { printf '\e[1;34m[INFO]\e[0m %s\n' "$*"; }
c_warn() { printf '\e[1;33m[WARN]\e[0m %s\n' "$*"; }
die()    { printf '\e[1;31m[FAIL]\e[0m %s\n' "$*" >&2; exit 1; }
step()   { printf '\n\e[1;36m==> %s\e[0m\n' "$*"; }
trap 'die "Berhenti di baris $LINENO: $BASH_COMMAND"' ERR

[[ $EUID -ne 0 ]] || die "Jalankan sebagai user biasa (bukan root). Script akan memakai sudo saat perlu."
command -v sudo >/dev/null || die "sudo tidak ditemukan."

if [[ "${1:-}" == "--uninstall" ]]; then
    step "Hapus llmctl"
    sudo rm -f "$PREFIX/bin/llmctl"
    sudo rm -rf "${PREFIX:?}/share/llmctl"
    c_ok "llmctl dihapus. Konfigurasi (~/.config/llama), model (~/models), dan llama.cpp tetap ada."
    exit 0
fi

cat <<'EOF'

   ⚡ llmctl - pengelola server LLM lokal
   ---------------------------------------
   Script ini meng-compile dan memasang aplikasi llmctl.
   Driver, llama.cpp, dan model dipasang nanti dari menu "Setup awal" di dalam llmctl.

EOF

step "1/3 Instal tool dasar"
sudo -v
# shellcheck source=/dev/null
. /etc/os-release
[[ "${ID:-}" == "ubuntu" ]] || c_warn "OS terdeteksi: ${PRETTY_NAME:-?}. llmctl dibuat untuk Ubuntu Server."
sudo apt-get update -y
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y build-essential cmake git curl jq python3 pciutils
# Desktop: alat clipboard supaya fitur salin di TUI llmctl langsung masuk ke clipboard.
# (Lewat SSH tidak perlu: TUI memakai OSC 52 ke terminal di komputer Anda.)
if [[ -n "${WAYLAND_DISPLAY:-}" ]]; then
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y wl-clipboard || c_warn "wl-clipboard gagal dipasang (salin tetap lewat OSC 52)"
elif [[ -n "${DISPLAY:-}" ]]; then
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y xclip || c_warn "xclip gagal dipasang (salin tetap lewat OSC 52)"
fi
c_ok "Compiler: $(g++ --version | head -1)"

step "2/3 Compile llmctl"
cmake -S "$SRC_DIR" -B "$BUILD_DIR" -DCMAKE_BUILD_TYPE=Release
cmake --build "$BUILD_DIR" -j "$(nproc)"
[[ -x "$BUILD_DIR/llmctl" ]] || die "Compile gagal."
c_ok "Binary: $BUILD_DIR/llmctl ($(du -h "$BUILD_DIR/llmctl" | cut -f1))"

step "3/3 Pasang ke $PREFIX"
sudo cmake --install "$BUILD_DIR" --prefix "$PREFIX"
sudo chmod 755 "$PREFIX/share/llmctl/llm-backend.sh"
# Supaya menu Server > Lihat log bisa membaca journal tanpa sudo
if ! id -nG "$USER" | grep -qw adm; then
    sudo usermod -aG adm "$USER"
    c_info "User $USER ditambahkan ke grup adm (untuk membaca log). Berlaku setelah login ulang."
fi
c_ok "Terpasang: $(command -v llmctl || echo "$PREFIX/bin/llmctl")"
"$PREFIX/bin/llmctl" --version | sed 's/^/       /'

cat <<'EOF'

   Selesai. Jalankan dari direktori mana saja:

       llmctl                 buka tampilan interaktif
       llmctl --help          daftar perintah mode teks

   Pertama kali dibuka, llmctl menampilkan menu "Setup awal" yang memandu
   instalasi driver, llama.cpp, dan model langkah demi langkah.

EOF
