#!/usr/bin/env bash
# =============================================================================
#  llm-backend.sh - backend llmctl (Server LLM lokal untuk generate & analisis kode)
#
#  Engine : llama.cpp (backend Vulkan / Mesa RADV)
#  OS     : Ubuntu Server 24.04 / 26.04 LTS
#  Mesin  : GPU AMD (Vulkan) atau CPU saja; hardware dideteksi otomatis
#  Default: Qwen3.6-35B-A3B (Unsloth UD-Q4_K_M)
#
#  Jalankan sebagai user biasa (BUKAN root):
#    llmctl install                 instal semuanya + model default
#    llmctl model list              katalog model + rating AMAN/SEDANG/BAHAYA
#    llmctl model use <id>          pasang & aktifkan model dari katalog
#    llmctl model search <kata>     cari model GGUF di Hugging Face
#    llmctl model check <repo>      lihat semua kuantisasi + rating
#    llmctl model use-hf <repo> <kuantisasi>   pasang model custom
#    llmctl model installed         model yang sudah diunduh
#    llmctl model remove <id>       hapus file model
#    llmctl tune                    cari pengaturan GPU tercepat
#    llmctl token list|add|revoke|show <nama>   kelola API key per pengguna
#    llmctl usage                   statistik pemakaian token
#    llmctl bench | status | restart | update
#
#  Opsi: LAN_SUBNET=192.168.1.0/24  SKIP_FIREWALL=1  ASSUME_YES=1  FORCE=1
# =============================================================================
set -Eeuo pipefail

# ----------------------------- KONFIGURASI -----------------------------------
DEFAULT_MODEL="qwen3.6-35b"
DEFAULT_THREADS=$(lscpu -p=core 2>/dev/null | grep -v "^#" | sort -u | wc -l)
[[ "$DEFAULT_THREADS" -gt 0 ]] 2>/dev/null || DEFAULT_THREADS=$(( $(nproc) / 2 > 0 ? $(nproc) / 2 : 1 ))
DEFAULT_PORT=8080
DEFAULT_BATCH=2048
DEFAULT_UBATCH=512
TUNE_PROMPT_TOKENS=12000

# Bandwidth memori GPU untuk estimasi kecepatan (GB/s). Ubah lewat GPU_BW sesuai GPU Anda.
GPU_BW="${GPU_BW:-224}"

LLAMA_DIR="$HOME/llama.cpp"
MODELS_ROOT="$HOME/models"
CONF_DIR="$HOME/.config/llama"
ENV_FILE="$CONF_DIR/coder.env"
MODEL_CONF_DIR="$CONF_DIR/models"
KEY_FILE="$CONF_DIR/api-key"
TOKENS_FILE="$CONF_DIR/tokens.tsv"
START_SCRIPT="$HOME/bin/llama-coder.sh"
SERVICE_NAME="llama-coder"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
HF_API="https://huggingface.co/api"
TRUSTED_UPLOADERS="unsloth ggml-org bartowski lmstudio-community mradermacher Qwen microsoft google mistralai openai deepseek-ai moonshotai"

SCRIPT_PATH="$(readlink -f "$0")"
CLI_NAME="${LLMCTL_NAME:-$SCRIPT_PATH}"
STATE_DIR="$HOME/.local/state/llmctl"

# Katalog: id|repo|kuantisasi|ukuran GiB (perkiraan)|param total (B)|param aktif (B, 0=dense)|konteks|sampling|keterangan
CATALOG='qwen3.6-35b|unsloth/Qwen3.6-35B-A3B-GGUF|UD-Q4_K_M|20.6|35|3|65536|qwen|Coding utama (default). MoE, cepat, SWE-bench ~73%
qwen3.6-35b-q8|unsloth/Qwen3.6-35B-A3B-GGUF|Q8_0|34.4|35|3|65536|qwen|Sama seperti di atas, presisi lebih tinggi, lebih lambat
qwen3-coder-next|unsloth/Qwen3-Coder-Next-GGUF|UD-Q4_K_M|45.9|80|3|32768|qwen|Khusus agent coding (Cline/OpenCode), RAM mepet
qwen3-coder-30b|unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF|Q4_K_M|17.3|30.5|3.3|32768|qwen|Coder generasi lama, ringan dan cepat
qwen3.6-27b|unsloth/Qwen3.6-27B-GGUF|Q4_K_M|15.7|27|0|32768|qwen|Dense, lebih tajam untuk analisis, tapi lambat
gpt-oss-20b|unsloth/gpt-oss-20b-GGUF|Q4_K_M|10.8|21|3.6|65536|gptoss|Model terbuka OpenAI, kuat di reasoning
qwen3.5-9b|unsloth/Qwen3.5-9B-GGUF|Q4_K_M|5.3|9|0|32768|qwen|Kecil, muat penuh di GPU, sangat cepat
deepseek-r1-14b|unsloth/DeepSeek-R1-Distill-Qwen-14B-GGUF|Q4_K_M|8.4|14.8|0|32768|default|Distill penalaran gaya DeepSeek-R1, dense
kimi-linear-48b|ymcki/Kimi-Linear-48B-A3B-Instruct-GGUF|Q4_K_M|28.0|48|3|32768|default|Eksperimental, butuh llama.cpp terbaru
kimi-k2.6|unsloth/Kimi-K2.6-GGUF|UD-Q2_K_XL|350|1000|32|32768|default|Contoh model raksasa (1 triliun parameter)'

# ------------------------------ UTILITAS -------------------------------------
c_info() { printf '\e[1;34m[INFO]\e[0m %s\n' "$*"; }
c_ok()   { printf '\e[1;32m[ OK ]\e[0m %s\n' "$*"; }
c_warn() { printf '\e[1;33m[WARN]\e[0m %s\n' "$*"; }
c_err()  { printf '\e[1;31m[FAIL]\e[0m %s\n' "$*" >&2; }
die()    { c_err "$*"; exit 1; }
step()   { printf '\n\e[1;36m==> %s\e[0m\n' "$*"; }
trap 'c_err "Berhenti di baris $LINENO: $BASH_COMMAND"' ERR

confirm() {
    [[ "${ASSUME_YES:-0}" == "1" ]] && return 0
    local ans
    read -rp "$1 [y/N] " ans
    [[ "$ans" =~ ^[Yy]$ ]]
}

load_env() {
    [[ -f "$ENV_FILE" ]] || die "Belum terinstal. Jalankan dulu: $CLI_NAME install"
    # shellcheck source=/dev/null
    source "$ENV_FILE"
}

load_model_env() {
    local f="$MODEL_CONF_DIR/${ACTIVE_MODEL}.env"
    [[ -f "$f" ]] || die "Konfigurasi model '${ACTIVE_MODEL}' tidak ada. Jalankan: $CLI_NAME model use ${DEFAULT_MODEL}"
    # shellcheck source=/dev/null
    source "$f"
}

set_kv() { # file key value
    if grep -q "^$2=" "$1"; then
        sed -i "s|^$2=.*|$2=$3|" "$1"
    else
        echo "$2=$3" >> "$1"
    fi
}

in_render_group() { [[ " $(id -nG) " == *" render "* ]]; }

gpu_run() {
    if in_render_group; then "$@"; else sg render -c "$(printf '%q ' "$@")"; fi
}

vram_sysfs() {
    local f
    for f in /sys/class/drm/card*/device/mem_info_vram_used; do
        [[ -r "$f" ]] && { echo "$f"; return 0; }
    done
    return 1
}

admin_key() { head -1 "$KEY_FILE"; }

thinking_desc() {
    if [[ "${THINKING:-1}" == "0" ]]; then echo "mati"
    elif [[ "${THINKING_BUDGET:--1}" =~ ^[1-9][0-9]*$ ]]; then echo "maks ${THINKING_BUDGET} token"
    else echo "penuh"; fi
}

# Alamat untuk klien: mode tanpa key hanya mendengarkan di 127.0.0.1
server_host() {
    if [[ "${NO_API_KEY:-0}" == "1" ]]; then echo 127.0.0.1; else hostname -I | awk '{ print $1 }'; fi
}

# Minta password sudo di awal lalu jaga tetap aktif, supaya tidak timeout
# saat proses panjang (unduh model, tuning) sudah selesai.
sudo_keepalive() {
    [[ -n "${SUDO_KEEPALIVE_PID:-}" ]] && return 0
    c_info "Butuh akses sudo (untuk menyalakan ulang server). Masukkan password sekarang:"
    sudo -v || die "Akses sudo dibutuhkan."
    ( while kill -0 "$$" 2>/dev/null; do sudo -n true 2>/dev/null; sleep 50; done ) &
    SUDO_KEEPALIVE_PID=$!
    trap 'kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true' EXIT
}

service_installed() { [[ -f "$SERVICE_FILE" ]]; }

wait_health() { # $1 = PID (kosong = service), $2 = batas detik
    local pid="$1" limit="$2" waited=0 bad=0 state r0="" r last
    [[ -z "$pid" ]] && r0=$(systemctl show -p NRestarts --value "$SERVICE_NAME" 2>/dev/null || echo 0)
    while (( waited < limit )); do
        if curl -sf "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1; then printf '\n'; return 0; fi
        if [[ -n "$pid" ]]; then
            kill -0 "$pid" 2>/dev/null || { printf '\n'; return 1; }
        else
            state=$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)
            if [[ "$state" == "failed" || "$state" == "inactive" || "$state" == "unknown" ]]; then
                bad=$((bad + 1))
                if (( bad >= 3 )); then
                    printf '\n'; c_err "Service ${SERVICE_NAME} tidak berjalan (status: ${state})."
                    return 1
                fi
            else
                bad=0
            fi
            r=$(systemctl show -p NRestarts --value "$SERVICE_NAME" 2>/dev/null || echo 0)
            if [[ -n "$r0" && "$r" =~ ^[0-9]+$ && "$r0" =~ ^[0-9]+$ ]] && (( r > r0 )); then
                printf '\n'; c_err "Server crash saat start dan sudah di-restart otomatis $((r - r0))x."
                return 1
            fi
            if (( waited % 6 == 0 )); then
                last=$(svc_log 1 | tail -1 | cut -c1-90)
                [[ -n "$last" ]] && printf '\r\e[K  \e[2m%s\e[0m ' "$last"
            fi
        fi
        printf '.'
        sleep 3
        waited=$((waited + 3))
    done
    printf '\n'
    return 1
}

svc_log() { # $1 = jumlah baris
    local out
    out=$(journalctl -u "$SERVICE_NAME" --since "${WAIT_SINCE:-10 min ago}" -n "$1" -o cat --no-pager 2>/dev/null || true)
    if [[ -z "$out" || "$out" == *"No entries"* || "$out" == *"not seeing messages"* ]]; then
        out=$(sudo -n journalctl -u "$SERVICE_NAME" --since "${WAIT_SINCE:-10 min ago}" -n "$1" -o cat --no-pager 2>/dev/null || true)
    fi
    echo "$out"
}

diagnose_log() {
    local log
    log=$(svc_log 40)
    printf '\n\e[1;33m--- 15 baris log terakhir ---\e[0m\n'
    echo "$log" | grep -v '^-- ' | tail -15 | sed 's/^/  /'
    printf '\e[1;33m-----------------------------\e[0m\n'
    if echo "$log" | grep -qiE 'address already in use|couldn.t bind|failed to bind'; then
        c_warn "Port ${PORT} sudah dipakai aplikasi lain. Cek: sudo ss -ltnp | grep :${PORT}"
        c_info "Ganti port: ubah PORT= di ${ENV_FILE}, lalu: sudo systemctl restart ${SERVICE_NAME}"
    elif echo "$log" | grep -qiE 'OutOfDeviceMemory|failed to allocate|out of memory|vk::|ErrorDeviceLost'; then
        c_warn "GPU kehabisan memori. Untuk iGPU, jalankan di CPU saja: set NGL=0 di ${MODEL_CONF_DIR}/${ACTIVE_MODEL}.env"
    elif echo "$log" | grep -qiE 'unknown model architecture|unknown architecture|failed to load model'; then
        c_warn "llama.cpp belum mengenali model ini atau file rusak. Coba: ${CLI_NAME} update"
    elif echo "$log" | grep -qiE 'invalid argument|unknown argument|error: unrecognized'; then
        c_warn "Ada parameter yang tidak dikenal llama.cpp versi ini. Coba: ${CLI_NAME} update"
    fi
    c_info "Jalankan manual untuk melihat error lengkap: sudo systemctl stop ${SERVICE_NAME} && ${START_SCRIPT}"
}

restart_service() {
    if ! service_installed; then
        c_warn "Service belum terpasang. Jalankan langkah 'service' di Setup awal dulu."
        return 1
    fi
    WAIT_SINCE=$(date '+%Y-%m-%d %H:%M:%S')
    if ! sudo systemctl restart "$SERVICE_NAME"; then
        c_err "Gagal menyalakan ulang server (sudo ditolak atau timeout)."
        c_info "Coba manual: sudo systemctl restart ${SERVICE_NAME}"
        return 1
    fi
    c_info "Memuat model (1-3 menit)"
    if wait_health "" 600; then c_ok "Server siap"; else diagnose_log; return 1; fi
}

fmt1() { awk -v x="$1" 'BEGIN { printf "%.1f", x }'; }
gt()   { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a > b) }'; }

make_prompt_file() { # $1 = perkiraan token, $2 = path
    local target_bytes=$(( $1 * 4 )) out="$2" i=0
    : > "$out"
    while (( $(stat -c %s "$out") < target_bytes )); do
        cat >> "$out" <<EOF
def proses_data_${i}(items, ambang=${i}):
    """Memfilter item di atas ambang ${i} lalu menjumlahkan hasil kalinya."""
    hasil = []
    for idx, nilai in enumerate(items):
        if nilai > ambang and idx % $(( i % 7 + 2 )) == 0:
            hasil.append(nilai * $(( i % 5 + 1 )))
    if not hasil:
        raise ValueError("tidak ada data di atas ambang ${i}")
    return sum(hasil), len(hasil)

EOF
        i=$((i + 1))
    done
}

request_timings() { # $1 = file prompt, $2 = max token -> "prompt_n prompt_tps gen_n gen_tps"
    jq -n --rawfile code "$1" --arg model "$MODEL_ALIAS" --argjson max "$2" \
        '{model: $model, max_tokens: $max, temperature: 0.6, cache_prompt: false,
          chat_template_kwargs: {enable_thinking: false},
          messages: [{role: "user",
                      content: ("Ringkas apa yang dilakukan kode berikut dalam 5 poin singkat.\n\n" + $code)}]}' \
    | curl -sf --max-time 1800 "http://127.0.0.1:${PORT}/v1/chat/completions" \
        -H "Authorization: Bearer $(admin_key)" -H "Content-Type: application/json" -d @- \
    | jq -r '.timings | "\(.prompt_n) \(.prompt_per_second) \(.predicted_n) \(.predicted_per_second)"'
}

sampling_args() {
    case "$1" in
        qwen)   echo "--temp 0.6 --top-p 0.95 --top-k 20 --min-p 0" ;;
        gptoss) echo "--temp 1.0 --top-p 1.0 --top-k 0" ;;
        *)      echo "--temp 0.6 --top-p 0.95 --min-p 0.01" ;;
    esac
}

# --------------------------- DETEKSI HARDWARE --------------------------------
detect_hw() {
    local f speed
    HW_VRAM_GIB=8
    if f=$(vram_sysfs); then
        HW_VRAM_GIB=$(awk -v b="$(<"${f%used}total")" 'BEGIN { printf "%.1f", b / 1073741824 }')
    fi
    HW_RAM_GIB=$(awk '/MemTotal/ { printf "%.1f", $2 / 1048576 }' /proc/meminfo)
    speed=$(sudo -n dmidecode -t memory 2>/dev/null \
        | awk -F: '/Configured (Memory|Clock) Speed/ && $2 ~ /[0-9]/ { gsub(/[^0-9]/, "", $2); print $2; exit }' || true)
    [[ -n "$speed" ]] || speed=3200
    HW_RAM_MTS="$speed"
    # DDR4 dual channel: MT/s x 8 byte x 2 channel, efisiensi ~75%
    HW_RAM_BW=$(awk -v s="$speed" 'BEGIN { printf "%.1f", s * 16 / 1000 * 0.75 }')
    mkdir -p "$MODELS_ROOT"
    HW_DISK_GIB=$(df -BG --output=avail "$MODELS_ROOT" | tail -1 | tr -dc '0-9')
}

print_hw() {
    c_info "Hardware: VRAM ${HW_VRAM_GIB} GiB | RAM ${HW_RAM_GIB} GiB @ ${HW_RAM_MTS} MT/s (~${HW_RAM_BW} GB/s) | disk kosong ${HW_DISK_GIB} GiB"
}

# Rating model untuk mesin ini.
# $1 ukuran GiB, $2 param total B, $3 param aktif B (0 = dense), $4 sudah diunduh (0/1)
# Keluaran: LEVEL<TAB>perkiraan tok/s<TAB>alasan
rate_model() {
    awk -v s="$1" -v p="$2" -v a="$3" -v have="${4:-0}" \
        -v vram="$HW_VRAM_GIB" -v ram="$HW_RAM_GIB" -v gbw="$GPU_BW" -v rbw="$HW_RAM_BW" -v disk="$HW_DISK_GIB" '
    function add(x, y) { return x == "" ? y : x ", " y }
    BEGIN {
        gpu_avail = vram * 0.9 - 1.5; if (gpu_avail < 0.5) gpu_avail = 0.5
        budget = vram * 0.9 + ram - 6          # sisakan ~6 GiB untuk OS
        need = s + 4                           # + KV cache & buffer
        g = gpu_avail / s; if (g > 1) g = 1
        if (a > 0 && p > 0) { bpt = s * a / p; eff = 0.65 } else { bpt = s; eff = 0.75 }
        t = bpt * g / gbw + bpt * (1 - g) / rbw
        tps = eff / t
        lvl = 0; why = ""
        if (need > budget) { lvl = 2; why = add(why, sprintf("tidak muat: butuh ~%d GiB, tersedia ~%d GiB (akan swap/crash)", need, budget)) }
        else if (need > budget * 0.7) { if (lvl < 1) lvl = 1; why = add(why, "RAM mepet") }
        if (need <= budget) {
            if (tps < 1.5) { lvl = 2; why = add(why, "terlalu lambat untuk dipakai") }
            else if (tps < 10) { if (lvl < 1) lvl = 1; why = add(why, "lambat, cocok untuk tugas yang ditinggal") }
        }
        if (have != 1 && s + 5 > disk) { lvl = 2; why = add(why, sprintf("disk kurang (butuh ~%d GiB)", s + 5)) }
        if (g >= 1 && need <= budget) why = add(why, "muat penuh di GPU")
        if (why == "") why = "muat dengan lega dan cukup cepat"
        name = (lvl == 0 ? "AMAN" : (lvl == 1 ? "SEDANG" : "BAHAYA"))
        printf "%s\t%s\t%s\n", name, (need > budget ? "-" : sprintf(tps < 10 ? "%.1f" : "%.0f", tps)), why
    }'
}

color_level() {
    case "$1" in
        AMAN)   printf '\e[1;32m%-7s\e[0m' "$1" ;;
        SEDANG) printf '\e[1;33m%-7s\e[0m' "$1" ;;
        *)      printf '\e[1;31m%-7s\e[0m' "$1" ;;
    esac
}

# --------------------------- HUGGING FACE ------------------------------------
# Link Hugging Face (mis. hasil salin dari browser) -> "pemilik/repo"; teks lain dikembalikan apa adanya
hf_repo_id() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"
    if [[ "$s" == *huggingface.co/* ]]; then
        s="${s#*huggingface.co/}"; s="${s%%[?#]*}"
        s=$(echo "$s" | cut -d/ -f1-2)
    fi
    printf '%s' "$s"
}

hf_tree() { curl -sf --max-time 60 "${HF_API}/models/$1/tree/main?recursive=true"; }

# File GGUF untuk satu kuantisasi: "path<TAB>bytes" per baris, terurut (part 1 di atas)
# Beberapa repo (mis. Qwen resmi) menyediakan file utuh DAN versi terpecah
# (-00001-of-0000N) untuk kuantisasi yang sama: pakai file utuh saja.
hf_quant_files() { # $1 repo, $2 kuantisasi
    hf_tree "$1" | jq -r --arg q "$2" '
        [ .[] | select(.type == "file") | select(.path | endswith(".gguf"))
          | select(.path | test("mmproj|imatrix\\.gguf$"; "i") | not)
          | select((.path | split("/") | last | test("(?<!UD)[-_.]" + $q + "(-[0-9]{5}-of-[0-9]{5})?\\.gguf$"; "i"))
                   or (.path | ascii_downcase | startswith(($q | ascii_downcase) + "/")))
          | . + {split: (.path | test("-[0-9]{5}-of-[0-9]{5}\\.gguf$"))} ]
        | (map(select(.split | not))) as $whole
        | (if ($whole | length) > 0 then $whole else . end)[]
        | "\(.path)\t\(.size)"' | sort
}

# Semua kuantisasi di repo: "kuantisasi<TAB>bytes"
hf_quant_list() {
    hf_tree "$1" | jq -r '
        [ .[] | select(.type == "file") | select(.path | endswith(".gguf"))
          | select(.path | test("mmproj|imatrix\\.gguf$"; "i") | not)
          | (if (.path | contains("/")) then (.path | split("/")[0])
             else (.path | sub("-[0-9]{5}-of-[0-9]{5}"; "") | sub("\\.gguf$"; "")) end) as $n
          | { q: (($n | capture("(?<q>(UD-)?(IQ[0-9]_[A-Z0-9_]+|Q[0-9]_[A-Z0-9_]+|BF16|F16|F32|MXFP4(_MOE)?|TQ[0-9]_[0-9]))$"; "i") | .q) // $n),
              s: .size, split: (.path | test("-[0-9]{5}-of-[0-9]{5}\\.gguf$")) } ]
        | group_by(.q)[]
        | (map(select(.split | not))) as $whole
        | "\(.[0].q)\t\((if ($whole | length) > 0 then $whole else . end) | map(.s) | add)"' | sort -t$'\t' -k2 -n
}

# Param total (B) dan arsitektur dari metadata GGUF di Hugging Face
hf_model_info() { # -> "total_b<TAB>arch"
    curl -sf --max-time 30 "${HF_API}/models/$1?expand%5B%5D=gguf" \
        | jq -r '"\((.gguf.total // 0) / 1e9)\t\(.gguf.architecture // "")"'
}

guess_active_b() { # $1 repo/nama, $2 total_b, $3 arsitektur -> param aktif B (0 = dense)
    local a
    a=$(echo "$1" | grep -oiE '[-_]A[0-9]+(\.[0-9]+)?B' | head -1 | tr -dc '0-9.' || true)
    if [[ -n "$a" ]]; then echo "$a"; return; fi
    if [[ "$3" =~ (moe|deepseek2|gpt-?oss|kimi|minimax|glm4moe|qwen3next|llama4|mixtral) ]]; then
        awk -v t="$2" 'BEGIN { printf "%.1f", t * 0.1 }'
    else
        echo 0
    fi
}

is_trusted() {
    local owner="${1%%/*}" u
    for u in $TRUSTED_UPLOADERS; do [[ "$owner" == "$u" ]] && return 0; done
    return 1
}

# Baca metadata GGUF lokal (tanpa library tambahan) -> JSON
gguf_inspect() {
    python3 - "$1" <<'PY'
import json, struct, sys
path = sys.argv[1]
SZ = {0: 1, 1: 1, 2: 2, 3: 2, 4: 4, 5: 4, 6: 4, 7: 1, 10: 8, 11: 8, 12: 8}
FM = {0: '<B', 1: '<b', 2: '<H', 3: '<h', 4: '<I', 5: '<i', 6: '<f', 7: '<?', 10: '<Q', 11: '<q', 12: '<d'}
with open(path, 'rb') as f:
    if f.read(4) != b'GGUF':
        sys.exit('bukan file GGUF')
    struct.unpack('<I', f.read(4))
    _, n_kv = struct.unpack('<QQ', f.read(16))
    def rstr():
        n, = struct.unpack('<Q', f.read(8))
        return f.read(n).decode('utf-8', 'replace')
    def rval(t):
        if t in FM:
            return struct.unpack(FM[t], f.read(SZ[t]))[0]
        if t == 8:
            return rstr()
        if t == 9:
            at, = struct.unpack('<I', f.read(4))
            n, = struct.unpack('<Q', f.read(8))
            if at in SZ:
                f.seek(SZ[at] * n, 1)
            elif at == 8:
                for _ in range(n):
                    l, = struct.unpack('<Q', f.read(8))
                    f.seek(l, 1)
            else:
                for _ in range(n):
                    rval(at)
            return None
        raise ValueError('tipe GGUF tidak dikenal: %d' % t)
    meta = {}
    for _ in range(n_kv):
        k = rstr()
        t, = struct.unpack('<I', f.read(4))
        v = rval(t)
        if v is not None:
            meta[k] = v
arch = meta.get('general.architecture', '')
print(json.dumps({
    'arch': arch,
    'block_count': int(meta.get(arch + '.block_count', 0) or 0),
    'expert_count': int(meta.get(arch + '.expert_count', 0) or 0),
    'context_length': int(meta.get(arch + '.context_length', 0) or 0),
}))
PY
}

# --------------------------- MANAJEMEN MODEL ---------------------------------
catalog_get() { echo "$CATALOG" | awk -F'|' -v id="$1" '$1 == id'; }

model_downloaded() { [[ -f "$MODEL_CONF_DIR/$1.env" ]]; }

# Pasang & aktifkan model. Argumen: id repo kuantisasi total_b active_b ctx sampling
model_install() {
    local id="$1" repo="$2" quant="$3" total_b="$4" active_b="$5" ctx="$6" samp="$7"
    local files bytes size_gib rating level tps why dir first info
    detect_hw

    step "Cek model ${id} (${repo}, ${quant})"
    files=$(hf_quant_files "$repo" "$quant" || true)
    if [[ -z "$files" ]]; then
        c_err "Kuantisasi '${quant}' tidak ditemukan di ${repo}."
        c_info "Kuantisasi yang tersedia:"
        hf_quant_list "$repo" | awk -F'\t' '{ printf "   %-16s %6.1f GiB\n", $1, $2 / 1073741824 }' || true
        exit 1
    fi
    bytes=$(echo "$files" | awk -F'\t' '{ s += $2 } END { print s }')
    size_gib=$(awk -v b="$bytes" 'BEGIN { printf "%.1f", b / 1073741824 }')

    dir="$MODELS_ROOT/$id"
    first="$dir/$(echo "$files" | head -1 | cut -f1)"
    local have=0
    [[ -f "$first" ]] && have=1

    rating=$(rate_model "$size_gib" "$total_b" "$active_b" "$have")
    IFS=$'\t' read -r level tps why <<<"$rating"
    print_hw
    printf '  Model   : %s (%s GiB, %s)\n' "$id" "$size_gib" "$( [[ "$active_b" == "0" ]] && echo "dense ${total_b}B" || echo "MoE ${total_b}B, aktif ${active_b}B")"
    printf '  Rating  : '; color_level "$level"; printf ' perkiraan ~%s tok/s | %s\n' "$tps" "$why"

    service_installed && sudo_keepalive
    case "$level" in
        BAHAYA)
            if [[ "${FORCE:-0}" != "1" ]]; then
                die "Model ini berisiko untuk PC ini (bisa swap, sangat lambat, atau crash). Kalau tetap mau, ulangi dengan FORCE=1."
            fi
            c_warn "FORCE=1: tetap dilanjutkan atas risiko sendiri" ;;
        SEDANG)
            confirm "Model ini bisa jalan tapi ada keterbatasan (${why}). Lanjut?" || die "Dibatalkan." ;;
    esac

    if [[ "$have" == "1" ]]; then
        c_ok "File model sudah ada, unduhan dilewati"
    else
        step "Unduh ${size_gib} GiB ke ${dir}"
        is_trusted "$repo" || c_warn "Uploader '${repo%%/*}' tidak ada di daftar terpercaya. Pastikan Anda yakin dengan sumbernya."
        mkdir -p "$dir"
        export PATH="$HOME/.local/bin:$PATH"
        if ! command -v hf >/dev/null && ! command -v huggingface-cli >/dev/null; then
            pipx ensurepath >/dev/null 2>&1 || true
            pipx install "huggingface_hub[cli]"
        fi
        local -a paths
        mapfile -t paths < <(echo "$files" | cut -f1)
        if command -v hf >/dev/null; then
            hf download "$repo" "${paths[@]}" --local-dir "$dir"
        else
            huggingface-cli download "$repo" "${paths[@]}" --local-dir "$dir"
        fi
        [[ -f "$first" ]] || die "Unduhan gagal: $first tidak ada."
    fi

    step "Baca metadata model"
    info=$(gguf_inspect "$first") || die "Gagal membaca metadata GGUF."
    local blocks experts kind ncpu ngl gpu_avail
    blocks=$(echo "$info" | jq -r '.block_count')
    experts=$(echo "$info" | jq -r '.expert_count')
    [[ "$blocks" -gt 0 ]] || blocks=48
    if [[ "$experts" -gt 0 ]]; then kind=moe; else kind=dense; fi
    c_ok "Arsitektur: $(echo "$info" | jq -r '.arch') | layer: ${blocks} | expert: ${experts} | tipe: ${kind}"

    gpu_avail=$(awk -v v="$HW_VRAM_GIB" 'BEGIN { g = v * 0.9 - 1.5; if (g < 0) g = 0; print g }')
    if awk -v v="$HW_VRAM_GIB" 'BEGIN { exit !(v < 2) }'; then
        c_info "VRAM khusus hanya ${HW_VRAM_GIB} GiB (kemungkinan iGPU). Model dijalankan di CPU dulu; jalankan tuning untuk mencoba offload ke iGPU."
    fi
    if [[ "$kind" == "moe" ]]; then
        ngl=99
        ncpu=$(awk -v L="$blocks" -v g="$gpu_avail" -v s="$size_gib" 'BEGIN {
            if (g > 0 && s <= g) { print 0; exit }
            f = (g - 1) / s; if (f < 0) f = 0
            n = L * (1 - f); n = (n == int(n)) ? n : int(n) + 1
            if (n > L) n = L; print n }')
    else
        ncpu=0
        ngl=$(awk -v L="$blocks" -v g="$gpu_avail" -v s="$size_gib" 'BEGIN {
            if (g > 0 && s <= g) { print 99; exit }
            n = int(L * g / s); if (n < 0) n = 0; print n }')
    fi

    mkdir -p "$MODEL_CONF_DIR"
    local mf="$MODEL_CONF_DIR/${id}.env" old_path=""
    if [[ -f "$mf" ]]; then old_path=$(grep '^MODEL_PATH=' "$mf" | cut -d= -f2- | tr -d '"'); fi
    if [[ "$old_path" == "$first" ]]; then
        c_ok "Konfigurasi & hasil tuning lama untuk ${id} dipertahankan"
        if [[ "$(grep '^NGL=' "$mf" | cut -d= -f2)" == -* ]]; then
            set_kv "$mf" NGL 0
            c_warn "NGL negatif di konfigurasi lama diperbaiki menjadi 0"
        fi
    else
        cat > "$mf" <<EOF
# Konfigurasi model ${id}. Setelah mengedit: sudo systemctl restart ${SERVICE_NAME}
MODEL_ID="${id}"
MODEL_REPO="${repo}"
MODEL_QUANT="${quant}"
MODEL_PATH="${first}"
MODEL_ALIAS="${id}"
MODEL_KIND=${kind}
BLOCK_COUNT=${blocks}
SIZE_GIB=${size_gib}
TOTAL_B=${total_b}
ACTIVE_B=${active_b}
# MoE: expert dari N layer pertama di RAM (makin kecil = makin cepat, sampai VRAM habis)
N_CPU_MOE=${ncpu}
# Dense: jumlah layer di GPU (makin besar = makin cepat, sampai VRAM habis)
NGL=${ngl}
CTX_SIZE=${ctx}
SAMPLING="$(sampling_args "$samp")"
EOF
        c_ok "Konfigurasi model: $mf"
    fi

    set_kv "$ENV_FILE" ACTIVE_MODEL "$id"
    c_ok "Model aktif: ${id}"
    write_start_script
    # shellcheck source=/dev/null
    source "$ENV_FILE"
    # shellcheck source=/dev/null
    source "$mf"
    if restart_service; then
        cmd_bench_quick
        if { [[ "$kind" == "moe" ]] && [[ "$N_CPU_MOE" -gt 0 ]]; } || { [[ "$kind" == "dense" ]] && [[ "$NGL" -ne 99 ]]; }; then
            c_info "Disarankan: $CLI_NAME tune   (cari pengaturan GPU tercepat untuk model ini)"
        fi
    fi
}

cmd_model() {
    local sub="${1:-list}"; shift || true
    case "$sub" in
        list)      model_list ;;
        use)       model_use "$@" ;;
        search)    model_search "$@" ;;
        check)     model_check "$@" ;;
        use-hf)    model_use_hf "$@" ;;
        installed) model_installed ;;
        remove)    model_remove "$@" ;;
        *)         die "Subperintah model: list | use [nomor|id] | search <kata> | check <repo> | use-hf <repo> [nomor|kuantisasi] [id] | installed | remove <id>" ;;
    esac
}

model_list() {
    # shellcheck source=/dev/null
    if [[ -f "$ENV_FILE" ]]; then source "$ENV_FILE"; fi
    detect_hw
    step "Katalog model untuk PC ini"
    print_hw
    printf '\n  %3s   %-17s %-8s %7s %8s  %s\n' "NO" "ID" "RATING" "GiB" "~tok/s" "KETERANGAN"
    local id repo quant size total active ctx samp desc rating level tps why mark n=0
    while IFS='|' read -r id repo quant size total active ctx samp desc; do
        n=$((n + 1))
        local have=0; model_downloaded "$id" && have=1
        rating=$(rate_model "$size" "$total" "$active" "$have")
        IFS=$'\t' read -r level tps why <<<"$rating"
        mark=" "
        [[ "$have" == "1" ]] && mark="+"
        [[ "${ACTIVE_MODEL:-}" == "$id" ]] && mark="*"
        printf '%s %3s)  %-17s ' "$mark" "$n" "$id"; color_level "$level"
        printf ' %7s %8s  %s\n' "$size" "$tps" "$desc"
        printf '        %-17s %-8s %7s %8s  \e[2m%s\e[0m\n' "" "" "" "" "$why"
    done <<<"$CATALOG"
    printf '\n  * aktif   + sudah diunduh   (ukuran dan kecepatan adalah perkiraan)\n'
    printf '  AMAN   = muat lega & cukup cepat (>= 10 tok/s)\n'
    printf '  SEDANG = jalan, tapi RAM mepet atau lambat (perlu konfirmasi)\n'
    printf '  BAHAYA = tidak muat / disk kurang / terlalu lambat (ditolak kecuali FORCE=1)\n'
    printf '\n  Pasang: %s model use <nomor|id>   atau cukup: %s model use   (pilih interaktif)\n' "$CLI_NAME" "$CLI_NAME"
}

model_use() {
    load_env
    local sel="${1:-}" line id repo quant size total active ctx samp desc
    if [[ -z "$sel" ]]; then
        model_list
        printf '\n'
        read -rp "Ketik NOMOR atau ID model yang dipilih (kosong = batal): " sel
        [[ -n "$sel" ]] || die "Dibatalkan."
    fi
    if [[ "$sel" =~ ^[0-9]+$ ]]; then
        line=$(echo "$CATALOG" | sed -n "${sel}p")
    else
        line=$(catalog_get "$sel")
    fi
    if [[ -z "$line" && -f "$MODEL_CONF_DIR/$sel.env" ]]; then
        # Model custom (dipasang lewat use-hf): ambil data dari konfigurasinya
        line=$(
            # shellcheck source=/dev/null
            source "$MODEL_CONF_DIR/$sel.env"
            samp=default
            [[ "$MODEL_REPO" =~ [Qq]wen ]] && samp=qwen
            [[ "$MODEL_REPO" =~ gpt-oss ]] && samp=gptoss
            printf '%s|%s|%s|%s|%s|%s|%s|%s|custom' "$MODEL_ID" "$MODEL_REPO" "$MODEL_QUANT" \
                "$SIZE_GIB" "$TOTAL_B" "$ACTIVE_B" "$CTX_SIZE" "$samp"
        )
    fi
    [[ -n "$line" ]] || die "Pilihan '$sel' tidak ada di katalog. Lihat: $CLI_NAME model list"
    IFS='|' read -r id repo quant size total active ctx samp desc <<<"$line"
    printf '\n  \e[1;32m[✔] Dipilih: %s\e[0m\n' "$id"
    model_install "$id" "$repo" "$quant" "$total" "$active" "$ctx" "$samp"
}

model_search() {
    [[ $# -ge 1 ]] || die "Pakai: $CLI_NAME model search <kata kunci>"
    local q; q=$(hf_repo_id "$*" | jq -sRr @uri)
    step "Hasil pencarian GGUF: $*"
    local res
    res=$(curl -sf --max-time 30 "${HF_API}/models?search=${q}&filter=gguf&sort=downloads&direction=-1&limit=20") \
        || die "Gagal menghubungi Hugging Face."
    printf '\n  %-3s %-62s %12s\n' "" "REPO" "DOWNLOAD"
    echo "$res" | jq -r '.[] | "\(.id)\t\(.downloads // 0)"' | while IFS=$'\t' read -r id dl; do
        local tag="   "
        is_trusted "$id" && tag="\e[1;32m[v]\e[0m"
        printf "  %b %-62s %12s\n" "$tag" "$id" "$dl"
    done
    printf '\n  [v] = uploader terpercaya. Hindari repo "uncensored"/"abliterated" atau gabungan aneh dari uploader tak dikenal.\n'
    printf '  Lihat kuantisasi + rating: %s model check <repo>\n' "$CLI_NAME"
}

model_check() {
    [[ $# -ge 1 ]] || die "Pakai: $CLI_NAME model check <repo>"
    local repo info total arch active
    repo=$(hf_repo_id "$1")
    detect_hw
    step "Cek ${repo}"
    is_trusted "$repo" || c_warn "Uploader '${repo%%/*}' tidak ada di daftar terpercaya."
    info=$(hf_model_info "$repo") || die "Repo tidak ditemukan atau Hugging Face tidak bisa dihubungi."
    IFS=$'\t' read -r total arch <<<"$info"
    total=$(fmt1 "$total")
    active=$(guess_active_b "$repo" "$total" "$arch")
    print_hw
    if [[ "$active" == "0" ]]; then
        c_info "Arsitektur: ${arch:-?} | dense ${total}B"
    else
        c_info "Arsitektur: ${arch:-?} | MoE ${total}B, aktif ~${active}B"
    fi
    printf '\n  %3s   %-18s %7s  %-7s %7s  %s\n' "NO" "KUANTISASI" "GiB" "RATING" "~tok/s" "CATATAN"
    local n=0
    hf_quant_list "$repo" | while IFS=$'\t' read -r qn b; do
        local s r level tps why rec=""
        n=$((n + 1))
        [[ "$qn" == "Q4_K_M" || "$qn" == "UD-Q4_K_M" ]] && rec=" ★ disarankan"
        s=$(awk -v b="$b" 'BEGIN { printf "%.1f", b / 1073741824 }')
        r=$(rate_model "$s" "$total" "$active" 0)
        IFS=$'\t' read -r level tps why <<<"$r"
        printf '  %3s)  %-18s %7s  ' "$n" "$qn" "$s"; color_level "$level"; printf ' %7s  %s%s\n' "$tps" "$why" "$rec"
    done
    printf '\n  Pasang: %s model use-hf %s <NOMOR|KUANTISASI> [id]   atau tanpa kuantisasi untuk memilih interaktif\n' "$CLI_NAME" "$repo"
    printf '  Saran: Q4_K_M / UD-Q4_K_M adalah titik seimbang kualitas vs ukuran.\n'
}

model_use_hf() {
    [[ $# -ge 1 ]] || die "Pakai: $CLI_NAME model use-hf <repo> [nomor|kuantisasi] [id]"
    load_env
    local repo quant="${2:-}" id="${3:-}" info total arch active samp=default
    repo=$(hf_repo_id "$1")
    if [[ -z "$quant" ]]; then
        model_check "$repo"
        printf '\n'
        read -rp "Ketik NOMOR kuantisasi yang dipilih (kosong = batal): " quant
        [[ -n "$quant" ]] || die "Dibatalkan."
    fi
    if [[ "$quant" =~ ^[0-9]+$ ]]; then
        quant=$(hf_quant_list "$repo" | sed -n "${quant}p" | cut -f1)
        [[ -n "$quant" ]] || die "Nomor kuantisasi tidak valid."
    fi
    printf '\n  \e[1;32m[✔] Dipilih: %s · %s\e[0m\n' "$repo" "$quant"
    if [[ -z "$id" ]]; then
        id=$(echo "${repo##*/}-${quant}" | tr '[:upper:]' '[:lower:]' | sed -E 's/-gguf//; s/[^a-z0-9.]+/-/g; s/^-|-$//g')
    fi
    info=$(hf_model_info "$repo") || die "Repo tidak ditemukan atau Hugging Face tidak bisa dihubungi."
    IFS=$'\t' read -r total arch <<<"$info"
    total=$(fmt1 "$total")
    active=$(guess_active_b "$repo" "$total" "$arch")
    [[ "$repo" =~ [Qq]wen ]] && samp=qwen
    [[ "$repo" =~ gpt-oss ]] && samp=gptoss
    model_install "$id" "$repo" "$quant" "$total" "$active" 32768 "$samp"
}

model_installed() {
    load_env
    step "Model terpasang"
    local f
    shopt -s nullglob
    for f in "$MODEL_CONF_DIR"/*.env; do
        (
            # shellcheck source=/dev/null
            source "$f"
            local mark=" " tuning
            [[ "$ACTIVE_MODEL" == "$MODEL_ID" ]] && mark="*"
            if [[ "$MODEL_KIND" == "moe" ]]; then tuning="n-cpu-moe=${N_CPU_MOE}"; else tuning="ngl=${NGL}"; fi
            printf '%s %-24s %6s GiB  %-5s  %-14s ctx=%s\n' "$mark" "$MODEL_ID" "$SIZE_GIB" "$MODEL_KIND" "$tuning" "$CTX_SIZE"
        )
    done
    printf '\n  * aktif. Ganti model: %s model use <id>\n' "$CLI_NAME"
}

model_remove() {
    [[ $# -ge 1 ]] || die "Pakai: $CLI_NAME model remove <id>"
    load_env
    local id="$1"
    [[ "$id" != "$ACTIVE_MODEL" ]] || die "Model '${id}' sedang aktif. Aktifkan model lain dulu."
    [[ -d "$MODELS_ROOT/$id" ]] || die "Folder $MODELS_ROOT/$id tidak ada."
    confirm "Hapus $MODELS_ROOT/$id ($(du -sh "$MODELS_ROOT/$id" | cut -f1))?" || die "Dibatalkan."
    rm -rf "${MODELS_ROOT:?}/${id:?}"
    rm -f "$MODEL_CONF_DIR/${id}.env"
    c_ok "Model ${id} dihapus"
}

# --------------------------- MANAJEMEN TOKEN ---------------------------------
tokens_sync() {
    (umask 077; cut -f2 "$TOKENS_FILE" > "$KEY_FILE.tmp")
    mv "$KEY_FILE.tmp" "$KEY_FILE"
}

tokens_init() {
    if [[ ! -s "$TOKENS_FILE" ]]; then
        local key
        if [[ -s "$KEY_FILE" ]]; then key=$(head -1 "$KEY_FILE"); else key="sk-local-$(openssl rand -hex 24)"; fi
        (umask 077; printf 'admin\t%s\t%s\n' "$key" "$(date +%F)" > "$TOKENS_FILE")
        c_ok "Token 'admin' dibuat"
    fi
    tokens_sync
}

token_table() {
    printf '  %3s   %-20s %-22s %s\n' "NO" "NAMA" "KUNCI" "DIBUAT"
    local n=0 tn k d
    while IFS=$'\t' read -r tn k d; do
        n=$((n + 1))
        printf '  %3s)  %-20s %-22s %s\n' "$n" "$tn" "${k:0:12}...${k: -4}" "$d"
    done < "$TOKENS_FILE"
}

token_pick() { # $1 = kata kerja untuk pertanyaan -> cetak nama token
    local sel nm
    token_table >&2
    read -rp "Ketik NOMOR atau NAMA token yang akan $1 (kosong = batal): " sel
    [[ -n "$sel" ]] || die "Dibatalkan."
    if [[ "$sel" =~ ^[0-9]+$ ]]; then nm=$(sed -n "${sel}p" "$TOKENS_FILE" | cut -f1); else nm="$sel"; fi
    [[ -n "$nm" ]] || die "Pilihan tidak valid."
    printf '\e[1;32m[✔] Dipilih: %s\e[0m\n' "$nm" >&2
    echo "$nm"
}

cmd_token() {
    load_env
    local sub="${1:-list}" name="${2:-}" key
    case "$sub" in
        list)
            step "Daftar token (API key)"
            token_table ;;
        add)
            [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || die "Pakai: $CLI_NAME token add <nama>  (huruf, angka, . _ -)"
            if cut -f1 "$TOKENS_FILE" | grep -qx "$name"; then die "Token '${name}' sudah ada."; fi
            key="sk-local-$(openssl rand -hex 24)"
            printf '%s\t%s\t%s\n' "$name" "$key" "$(date +%F)" >> "$TOKENS_FILE"
            tokens_sync
            c_ok "Token untuk '${name}':"
            printf '\n  %s\n\n' "$key"
            c_info "Berikan ke pengguna lewat jalur aman. Server di-restart supaya token aktif."
            restart_service || true ;;
        revoke)
            [[ -n "$name" ]] || name=$(token_pick "dicabut")
            cut -f1 "$TOKENS_FILE" | grep -qx "$name" || die "Token '${name}' tidak ada."
            [[ $(wc -l < "$TOKENS_FILE") -gt 1 ]] || die "Tidak bisa mencabut token terakhir."
            awk -F'\t' -v n="$name" '$1 != n' "$TOKENS_FILE" > "$TOKENS_FILE.tmp" && mv "$TOKENS_FILE.tmp" "$TOKENS_FILE"
            chmod 600 "$TOKENS_FILE"
            tokens_sync
            c_ok "Token '${name}' dicabut"
            restart_service || true ;;
        show)
            [[ -n "$name" ]] || name=$(token_pick "ditampilkan")
            key=$(awk -F'\t' -v n="$name" '$1 == n { print $2 }' "$TOKENS_FILE")
            [[ -n "$key" ]] || die "Token '${name}' tidak ada."
            echo "$key" ;;
        *) die "Subperintah token: list | add <nama> | revoke <nama> | show <nama>" ;;
    esac
}

cmd_usage() {
    load_env
    load_model_env
    local m
    m=$(curl -sf -H "Authorization: Bearer $(admin_key)" "http://127.0.0.1:${PORT}/metrics") \
        || die "Metrics tidak bisa dibaca. Pastikan server jalan."
    step "Pemakaian token sejak server terakhir dinyalakan (model: ${MODEL_ALIAS})"
    echo "$m" | awk '
        /^llamacpp:prompt_tokens_total/     { p = $2 }
        /^llamacpp:tokens_predicted_total/  { g = $2 }
        /^llamacpp:prompt_tokens_seconds/   { ps = $2 }
        /^llamacpp:predicted_tokens_seconds/{ gs = $2 }
        /^llamacpp:requests_processing/     { r = $2 }
        END {
            printf "  Token input (dibaca)  : %d\n", p
            printf "  Token output (ditulis): %d\n", g
            printf "  Total token           : %d\n", p + g
            if (ps > 0) printf "  Rata-rata baca        : %.1f tok/s\n", ps
            if (gs > 0) printf "  Rata-rata tulis       : %.1f tok/s\n", gs
            printf "  Request sedang jalan  : %d\n", r
        }'
    c_info "Server lokal tidak ditagih per token. Angka ini untuk memantau beban dan membandingkan dengan biaya API cloud."
}

# ------------------------------ TAHAP INSTAL ---------------------------------
preflight() {
    step "Cek sistem"
    [[ $EUID -ne 0 ]] || die "Jalankan sebagai user biasa (bukan root). Script memakai sudo saat perlu."
    command -v sudo >/dev/null || die "sudo tidak ditemukan."
    sudo -v
    # shellcheck source=/dev/null
    . /etc/os-release
    [[ "${ID:-}" == "ubuntu" ]] || c_warn "OS: ${PRETTY_NAME:-tidak diketahui}. Script ini dibuat untuk Ubuntu."
    c_ok "OS: ${PRETTY_NAME:-?}"
    local mem_gb free_gb
    mem_gb=$(awk '/MemTotal/ { printf "%d", $2 / 1024 / 1024 }' /proc/meminfo)
    (( mem_gb >= 56 )) || c_warn "RAM terbaca ${mem_gb} GB (harusnya sekitar 62 GB). Cek pemasangan RAM."
    c_ok "RAM: ${mem_gb} GB | CPU thread: $(nproc)"
    free_gb=$(df -BG --output=avail "$HOME" | tail -1 | tr -dc '0-9')
    (( free_gb >= 40 )) || die "Ruang disk kosong ${free_gb} GB, butuh minimal 40 GB."
    c_ok "Disk kosong di $HOME: ${free_gb} GB"
}

install_packages() {
    step "Instal paket sistem"
    sudo apt-get update -y
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y \
        build-essential cmake git curl jq pipx pciutils openssl ufw dmidecode python3 \
        libvulkan-dev glslc libcurl4-openssl-dev mesa-vulkan-drivers vulkan-tools \
        radeontop htop
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y spirv-headers >/dev/null 2>&1 || true
    c_ok "Paket terpasang"
}

check_ram() {
    step "Cek RAM (XMP)"
    local speed modules
    speed=$(sudo dmidecode -t memory 2>/dev/null \
        | awk -F: '/Configured (Memory|Clock) Speed/ && $2 ~ /[0-9]/ { gsub(/[^0-9]/, "", $2); print $2; exit }' || true)
    modules=$(sudo dmidecode -t memory 2>/dev/null | grep -cE '^[[:space:]]+Size: [0-9]+ (GB|MB)' || true)
    if [[ -n "$speed" ]]; then
        if (( speed < 3000 )); then
            c_warn "RAM berjalan di ${speed} MT/s. Kalau di bawah rating RAM Anda, aktifkan XMP/EXPO di BIOS (model bisa jauh lebih cepat)."
        else
            c_ok "Kecepatan RAM: ${speed} MT/s"
        fi
    else
        c_warn "Kecepatan RAM tidak terbaca. Pastikan XMP aktif di BIOS."
    fi
    [[ -n "$modules" ]] && c_ok "Jumlah keping RAM: ${modules} (pastikan berjalan dual channel)"
}

setup_groups() {
    step "Akses GPU untuk user $USER"
    sudo usermod -aG render,video "$USER"
    c_ok "User $USER masuk grup render dan video"
}

check_gpu() {
    step "Cek GPU dan Vulkan"
    local gpu vk
    gpu=$(lspci | grep -Ei 'vga|display|3d' | grep -Ei 'amd|ati' | head -1 || true)
    [[ -n "$gpu" ]] || die "GPU AMD tidak terdeteksi oleh lspci."
    c_ok "GPU: $(echo "$gpu" | cut -d: -f3- | xargs)"
    vk=$(gpu_run vulkaninfo --summary 2>/dev/null | grep -i 'deviceName' | grep -vi 'llvmpipe' | head -1 | cut -d= -f2 | xargs || true)
    [[ -n "$vk" ]] || die "Vulkan tidak melihat GPU. Cek driver: 'lsmod | grep amdgpu', lalu reboot dan coba lagi."
    c_ok "Vulkan: $vk"
}

disable_ollama() {
    if systemctl cat ollama.service >/dev/null 2>&1; then
        step "Matikan Ollama (supaya tidak berebut VRAM)"
        sudo systemctl disable --now ollama >/dev/null 2>&1 || true
        c_ok "Ollama dimatikan (tidak dihapus)"
    fi
}

build_llama() {
    step "Build llama.cpp dengan Vulkan (5-15 menit)"
    if [[ -d "$LLAMA_DIR/.git" ]]; then
        git -C "$LLAMA_DIR" pull --ff-only
    else
        git clone --depth 1 https://github.com/ggml-org/llama.cpp "$LLAMA_DIR"
    fi
    cmake -S "$LLAMA_DIR" -B "$LLAMA_DIR/build" -DGGML_VULKAN=ON -DCMAKE_BUILD_TYPE=Release
    cmake --build "$LLAMA_DIR/build" --config Release -j "$(nproc)" --target llama-server
    [[ -x "$LLAMA_DIR/build/bin/llama-server" ]] || die "Build llama.cpp gagal."
    local ver dev
    ver=$("$LLAMA_DIR/build/bin/llama-server" --version 2>&1 | head -1 || true)
    c_ok "llama.cpp: ${ver:-terpasang}"
    dev=$(gpu_run "$LLAMA_DIR/build/bin/llama-server" --list-devices 2>&1 | grep -i 'vulkan' | head -1 || true)
    if [[ -n "$dev" ]]; then c_ok "Device: $(echo "$dev" | xargs)"; else c_warn "llama.cpp belum melihat GPU Vulkan. Coba reboot."; fi
}

write_base_config() {
    step "Tulis konfigurasi dasar"
    mkdir -p "$CONF_DIR" "$MODEL_CONF_DIR" "$HOME/bin" "$MODELS_ROOT"
    chmod 700 "$CONF_DIR"
    if [[ -f "$ENV_FILE" ]] && ! grep -q '^ACTIVE_MODEL=' "$ENV_FILE"; then
        mv "$ENV_FILE" "$ENV_FILE.v1.bak"
        c_info "Konfigurasi versi lama dicadangkan ke $ENV_FILE.v1.bak"
    fi
    if [[ ! -f "$ENV_FILE" ]]; then
        cat > "$ENV_FILE" <<EOF
# Konfigurasi global llama-coder. Setelah mengedit: sudo systemctl restart ${SERVICE_NAME}
# Pengaturan per model ada di ${MODEL_CONF_DIR}/<id>.env
ACTIVE_MODEL=${DEFAULT_MODEL}
THREADS=${DEFAULT_THREADS}
PORT=${DEFAULT_PORT}
BATCH=${DEFAULT_BATCH}
UBATCH=${DEFAULT_UBATCH}
# 1 = mode thinking menyala (analisis/review), 0 = mati (generate lebih cepat)
THINKING=1
# Batas token berpikir saat THINKING=1: -1 = tanpa batas, mis. 512 = berpikir maks 512 token
THINKING_BUDGET=-1
# 1 = tanpa API key, server hanya bisa diakses dari komputer ini (bukan dari container Docker)
# 0 = wajib API key (token), server bisa diakses dari jaringan
NO_API_KEY=0
EOF
        c_ok "Dibuat: $ENV_FILE"
    fi
    tokens_init

    write_start_script
}

# Script start ditulis ulang tiap kali model dipasang / llama.cpp di-update,
# supaya selalu cocok dengan versi llama.cpp yang terpasang.
write_start_script() {
    mkdir -p "$HOME/bin"
    cat > "$START_SCRIPT" <<'EOF'
#!/usr/bin/env bash
# Dibuat oleh llmctl. Jangan diedit; ubah ~/.config/llama/coder.env dan models/<id>.env
set -euo pipefail
C="$HOME/.config/llama"
BIN="$HOME/llama.cpp/build/bin/llama-server"
# shellcheck source=/dev/null
source "$C/coder.env"
# shellcheck source=/dev/null
source "$C/models/${ACTIVE_MODEL}.env"

# Deteksi opsi yang didukung llama.cpp versi ini (nama opsi bisa berubah antar versi)
HELP="$C/.server-help.txt"
if [[ ! -s "$HELP" || "$BIN" -nt "$HELP" ]]; then "$BIN" --help > "$HELP" 2>&1 || true; fi
has() { grep -q -- "$1" "$HELP"; }

ARGS=(-m "$MODEL_PATH" --alias "$MODEL_ALIAS"
      -c "$CTX_SIZE" -np 1
      -b "$BATCH" -ub "$UBATCH" -t "$THREADS"
      --jinja --metrics
      --port "$PORT")

# NO_API_KEY=1: tanpa API key, tapi server hanya bisa diakses dari komputer ini
if [[ "${NO_API_KEY:-0}" == "1" ]]; then
    ARGS+=(--host 127.0.0.1)
else
    ARGS+=(--host 0.0.0.0 --api-key-file "$C/api-key")
fi

# flash attention + KV cache 8-bit
if has "--flash-attn"; then ARGS+=(-fa on --cache-type-k q8_0 --cache-type-v q8_0); fi
# muat model penuh ke RAM (tanpa mmap)
if has "--load-mode"; then ARGS+=(--load-mode none); elif has "--no-mmap"; then ARGS+=(--no-mmap); fi

if [[ "$MODEL_KIND" == "moe" ]]; then
    ARGS+=(-ngl 99 --n-cpu-moe "${OVERRIDE_N_CPU_MOE:-$N_CPU_MOE}")
else
    NGL_EFF="${OVERRIDE_NGL:-$NGL}"
    ARGS+=(-ngl "$NGL_EFF")
    # NGL=0: jalankan murni di CPU, GPU tidak dipakai untuk apa pun
    if [[ "$NGL_EFF" == "0" ]] && has "--device"; then ARGS+=(--device none); fi
fi
read -r -a SAMP <<<"$SAMPLING"
ARGS+=("${SAMP[@]}")
# Thinking: 0 = mati; THINKING_BUDGET = batas token berpikir (-1 = tanpa batas)
if has "--reasoning-budget"; then
    if [[ "${THINKING:-1}" == "0" ]]; then
        ARGS+=(--reasoning-budget 0)
    elif [[ "${THINKING_BUDGET:--1}" =~ ^[1-9][0-9]*$ ]]; then
        ARGS+=(--reasoning-budget "$THINKING_BUDGET")
    fi
fi
echo "llmctl: menjalankan llama-server ${ARGS[*]}" >&2
exec "$BIN" "${ARGS[@]}"
EOF
    chmod +x "$START_SCRIPT"
    c_ok "Script start: $START_SCRIPT"
}

install_service() {
    step "Pasang service systemd"
    sudo tee "$SERVICE_FILE" >/dev/null <<EOF
[Unit]
Description=llama.cpp coder server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${USER}
Group=$(id -gn)
SupplementaryGroups=render video
Environment=HOME=${HOME}
ExecStart=${START_SCRIPT}
Restart=on-failure
RestartSec=10
LimitMEMLOCK=infinity

[Install]
WantedBy=multi-user.target
EOF
    sudo systemctl daemon-reload
    sudo systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
    c_ok "Service ${SERVICE_NAME} terpasang dan otomatis jalan saat boot"
}

setup_firewall() {
    if [[ "${SKIP_FIREWALL:-0}" == "1" ]]; then c_warn "SKIP_FIREWALL=1, ufw tidak diubah"; return 0; fi
    step "Firewall (ufw)"
    local subnet="${LAN_SUBNET:-}" ifc client_ip
    if [[ -z "$subnet" ]]; then
        ifc=$(ip route show default 2>/dev/null | awk '{ print $5; exit }')
        [[ -n "$ifc" ]] && subnet=$(ip -4 route show dev "$ifc" scope link 2>/dev/null | awk '{ print $1; exit }')
    fi
    [[ -n "$subnet" ]] || die "Subnet LAN tidak terdeteksi. Ulangi dengan: LAN_SUBNET=192.168.1.0/24 $CLI_NAME install"
    sudo ufw default deny incoming >/dev/null
    sudo ufw default allow outgoing >/dev/null
    sudo ufw allow from "$subnet" to any port 22 proto tcp comment 'SSH LAN' >/dev/null
    sudo ufw allow from "$subnet" to any port "$PORT" proto tcp comment 'llama-coder' >/dev/null
    if [[ -n "${SSH_CONNECTION:-}" ]]; then
        client_ip="${SSH_CONNECTION%% *}"
        sudo ufw allow from "$client_ip" to any port 22 proto tcp comment 'SSH sesi setup' >/dev/null
    fi
    sudo ufw --force enable >/dev/null
    c_ok "Firewall aktif: SSH dan port ${PORT} hanya dari ${subnet}"
}

print_summary() {
    local ip
    ip=$(server_host)
    printf '\n\e[1;32m%s\e[0m\n' "================= SERVER SIAP ================="
    printf '  Web UI   : http://%s:%s\n' "$ip" "$PORT"
    printf '  Base URL : http://%s:%s/v1\n' "$ip" "$PORT"
    printf '  Model    : %s\n' "${ACTIVE_MODEL}"
    if [[ "${NO_API_KEY:-0}" == "1" ]]; then
        printf '  API key  : tidak perlu (mode tanpa key, hanya dari komputer ini)\n'
    else
        printf '  API key  : %s   (token "admin")\n' "$(admin_key)"
    fi
    printf '  Log      : journalctl -u %s -f\n' "$SERVICE_NAME"
    printf '\e[1;32m%s\e[0m\n' "==============================================="
    printf '\nBerikutnya:\n  %s tune         cari pengaturan GPU tercepat\n  %s model list   lihat model lain + rating\n' "$CLI_NAME" "$CLI_NAME"
}

# ------------------------------ PERINTAH -------------------------------------
ALL_STEPS="preflight packages ram gpu build config service firewall model"

mark_done() { mkdir -p "$STATE_DIR"; date '+%F %H:%M' > "$STATE_DIR/$1.done"; }

run_step() { # $1 = nama langkah, $2 = argumen opsional (id model)
    case "$1" in
        preflight) preflight ;;
        packages)  install_packages ;;
        ram)       check_ram ;;
        gpu)       setup_groups; check_gpu ;;
        build)     disable_ollama; build_llama ;;
        config)    write_base_config ;;
        service)   load_env; install_service ;;
        firewall)  load_env; setup_firewall ;;
        model)     load_env; model_use "${2:-$DEFAULT_MODEL}" ;;
        *)         die "Langkah tidak dikenal: $1 (pilihan: $ALL_STEPS)" ;;
    esac
    mark_done "$1"
    c_ok "Langkah '$1' selesai"
}

cmd_run_steps() {
    [[ $# -ge 1 ]] || die "Pakai: $CLI_NAME run-steps <langkah...>  (pilihan: $ALL_STEPS)"
    [[ $EUID -ne 0 ]] && sudo_keepalive
    local s
    for s in "$@"; do
        step "LANGKAH: ${s}"
        run_step "$s"
    done
}

cmd_install() {
    cat <<EOF
Instalasi lengkap akan menjalankan langkah berikut secara berurutan:
  preflight  cek OS, RAM, CPU, disk
  packages   paket sistem (driver Vulkan, compiler, tool)
  ram        cek kecepatan RAM / XMP
  gpu        akses GPU untuk user ${USER} + cek Vulkan
  build      build llama.cpp di ${LLAMA_DIR}
  config     konfigurasi + token API
  service    service systemd '${SERVICE_NAME}'
  firewall   ufw: SSH dan port ${DEFAULT_PORT} hanya dari LAN
  model      unduh & nyalakan model default '${DEFAULT_MODEL}' (~21 GiB)
Perkiraan waktu: 20-60 menit, tergantung kecepatan internet.
EOF
    confirm "Lanjut?" || die "Dibatalkan."
    # shellcheck disable=SC2086
    cmd_run_steps $ALL_STEPS
    load_env
    print_summary
}

# ---------------------- OUTPUT MESIN (dipakai TUI llmctl) --------------------
cmd_catalog_tsv() {
    # shellcheck source=/dev/null
    if [[ -f "$ENV_FILE" ]]; then source "$ENV_FILE"; fi
    detect_hw
    printf '#hw\t%s\t%s\t%s\t%s\t%s\n' "$HW_VRAM_GIB" "$HW_RAM_GIB" "$HW_RAM_MTS" "$HW_RAM_BW" "$HW_DISK_GIB"
    local id repo quant size total active ctx samp desc level tps why have act
    while IFS='|' read -r id repo quant size total active ctx samp desc; do
        have=0; model_downloaded "$id" && have=1
        act=0; [[ "${ACTIVE_MODEL:-}" == "$id" ]] && act=1
        IFS=$'\t' read -r level tps why <<<"$(rate_model "$size" "$total" "$active" "$have")"
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$id" "$repo" "$quant" "$size" "$total" "$active" "$ctx" "$desc" "$level" "$tps" "$why" "$have" "$act"
    done <<<"$CATALOG"
    # Model custom yang sudah terpasang (lewat use-hf) tapi tidak ada di katalog
    local f
    shopt -s nullglob
    for f in "$MODEL_CONF_DIR"/*.env; do
        id=$(basename "$f" .env)
        [[ -n "$(catalog_get "$id")" ]] && continue
        (
            # shellcheck source=/dev/null
            source "$f"
            act=0; [[ "${ACTIVE_MODEL:-}" == "$MODEL_ID" ]] && act=1
            IFS=$'\t' read -r level tps why <<<"$(rate_model "$SIZE_GIB" "$TOTAL_B" "$ACTIVE_B" 1)"
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                "$MODEL_ID" "$MODEL_REPO" "$MODEL_QUANT" "$SIZE_GIB" "$TOTAL_B" "$ACTIVE_B" "$CTX_SIZE" \
                "Model custom dari Hugging Face (sudah terpasang)" "$level" "$tps" "$why" 1 "$act"
        )
    done
}

cmd_search_tsv() {
    [[ $# -ge 1 ]] || die "kata kunci kosong"
    local q; q=$(hf_repo_id "$*" | jq -sRr @uri)
    curl -sf --max-time 30 "${HF_API}/models?search=${q}&filter=gguf&sort=downloads&direction=-1&limit=30" \
        | jq -r '.[] | "\(.id)\t\(.downloads // 0)"' | while IFS=$'\t' read -r id dl; do
            if is_trusted "$id"; then printf '%s\t%s\t1\n' "$id" "$dl"; else printf '%s\t%s\t0\n' "$id" "$dl"; fi
        done
}

cmd_check_tsv() {
    [[ $# -ge 1 ]] || die "repo kosong"
    local repo info total arch active
    repo=$(hf_repo_id "$1")
    detect_hw
    info=$(hf_model_info "$repo") || die "Repo tidak ditemukan atau Hugging Face tidak bisa dihubungi."
    IFS=$'\t' read -r total arch <<<"$info"
    total=$(fmt1 "$total")
    active=$(guess_active_b "$repo" "$total" "$arch")
    printf '#info\t%s\t%s\t%s\n' "${arch:-?}" "$total" "$active"
    hf_quant_list "$repo" | while IFS=$'\t' read -r qn b; do
        local s level tps why
        s=$(awk -v b="$b" 'BEGIN { printf "%.1f", b / 1073741824 }')
        IFS=$'\t' read -r level tps why <<<"$(rate_model "$s" "$total" "$active" 0)"
        printf '%s\t%s\t%s\t%s\t%s\n' "$qn" "$s" "$level" "$tps" "$why"
    done
}

cmd_bench_tsv() {
    load_env; load_model_env
    curl -sf "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1 || die "Server tidak merespons."
    local tmp size t
    tmp=$(mktemp -d)
    for size in 1500 "$TUNE_PROMPT_TOKENS"; do
        make_prompt_file "$size" "$tmp/p.txt"
        if t=$(request_timings "$tmp/p.txt" 256) && [[ -n "$t" ]]; then
            printf '%s\t%s\n' "$size" "$(echo "$t" | tr ' ' '\t')"
        else
            printf '%s\tGAGAL\n' "$size"
        fi
    done
    rm -rf "$tmp"
}

cmd_bench_quick() {
    local tmp t pn pps gn gps
    tmp=$(mktemp -d)
    make_prompt_file 1500 "$tmp/p.txt"
    if t=$(request_timings "$tmp/p.txt" 200) && [[ -n "$t" ]]; then
        read -r pn pps gn gps <<<"$t"
        c_ok "Tes cepat: baca ${pn} token @ $(fmt1 "$pps") tok/s | tulis ${gn} token @ $(fmt1 "$gps") tok/s"
    else
        c_warn "Tes cepat gagal. Cek: $CLI_NAME status"
    fi
    rm -rf "$tmp"
}

cmd_bench() {
    load_env; load_model_env
    step "Benchmark ${MODEL_ALIAS}"
    systemctl is-active --quiet "$SERVICE_NAME" || die "Service tidak aktif. Jalankan: sudo systemctl start ${SERVICE_NAME}"
    wait_health "" 300 || die "Server tidak merespons."
    local tmp size t pn pps gn gps
    tmp=$(mktemp -d)
    for size in 1500 "$TUNE_PROMPT_TOKENS"; do
        make_prompt_file "$size" "$tmp/p.txt"
        c_info "Prompt sekitar ${size} token..."
        if t=$(request_timings "$tmp/p.txt" 256) && [[ -n "$t" ]]; then
            read -r pn pps gn gps <<<"$t"
            c_ok "Baca ${pn} token @ $(fmt1 "$pps") tok/s | tulis ${gn} token @ $(fmt1 "$gps") tok/s"
        else
            c_warn "Request gagal"
        fi
    done
    rm -rf "$tmp"
}

cmd_tune() {
    load_env; load_model_env
    if ! in_render_group; then
        c_info "Mengaktifkan grup render untuk sesi ini..."
        exec sg render -c "$(printf '%q ' "$SCRIPT_PATH" tune)"
    fi
    local vram_used_f total_mb param values start
    vram_used_f=$(vram_sysfs) || die "Data VRAM di /sys tidak ditemukan."
    total_mb=$(( $(<"${vram_used_f%used}total") / 1048576 ))

    if [[ "$MODEL_KIND" == "moe" ]]; then
        [[ "$N_CPU_MOE" -gt 0 ]] || { c_ok "Model ${MODEL_ID} sudah muat penuh di GPU, tidak perlu tuning."; return 0; }
        param=N_CPU_MOE
        start=$((N_CPU_MOE + 6)); (( start <= BLOCK_COUNT )) || start=$BLOCK_COUNT
        values=$(seq "$start" -2 0 | tr '\n' ' ')
    else
        [[ "$NGL" -ne 99 ]] || { c_ok "Model ${MODEL_ID} sudah muat penuh di GPU, tidak perlu tuning."; return 0; }
        param=NGL
        start=$((NGL - 6)); (( start >= 0 )) || start=0
        values=$(seq "$start" 2 "$BLOCK_COUNT" | tr '\n' ' ')
    fi

    sudo_keepalive
    write_start_script >/dev/null
    step "Tuning ${param} untuk ${MODEL_ID} (15-40 menit, jangan pakai server selama proses)"
    c_info "VRAM total: ${total_mb} MB | nilai yang dicoba: ${values}"
    sudo systemctl stop "$SERVICE_NAME" || true

    local tmp
    tmp=$(mktemp -d)
    make_prompt_file "$TUNE_PROMPT_TOKENS" "$tmp/prompt.txt"
    printf '\n%-10s %-10s %-12s %-10s %s\n' "$param" "VRAM MB" "baca t/s" "tulis t/s" "status"

    local v pid spid t pn pps gn gps peak_mb best_v="" best_gen=0 best_pps=0
    local tune_file="$MODEL_CONF_DIR/${MODEL_ID}.tune.tsv"
    printf '#%s\t%s\t%s\n' "$param" "$(date '+%F %H:%M')" "$total_mb" > "$tune_file"
    for v in $values; do
        env "OVERRIDE_${param}=${v}" "$START_SCRIPT" >"$tmp/server-$v.log" 2>&1 &
        pid=$!
        if ! wait_health "$pid" 420; then
            printf '%-10s %-10s %-12s %-10s %s\n' "$v" "-" "-" "-" "GAGAL MUAT (VRAM penuh?)"
            printf '%s\t0\t0\t0\tGAGAL\n' "$v" >> "$tune_file"
            kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
            break
        fi
        echo 0 > "$tmp/peak"
        (
            peak=0
            while kill -0 "$pid" 2>/dev/null; do
                cur=$(<"$vram_used_f")
                if (( cur > peak )); then peak=$cur; echo "$peak" > "$tmp/peak"; fi
                sleep 0.5
            done
        ) &
        spid=$!
        t=$(request_timings "$tmp/prompt.txt" 128 || true)
        peak_mb=$(( $(<"$tmp/peak") / 1048576 ))
        kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
        kill "$spid" 2>/dev/null || true; wait "$spid" 2>/dev/null || true
        if [[ -z "$t" ]]; then
            printf '%-10s %-10s %-12s %-10s %s\n' "$v" "$peak_mb" "-" "-" "GAGAL saat request"
            printf '%s\t%s\t0\t0\tGAGAL\n' "$v" "$peak_mb" >> "$tune_file"
            break
        fi
        read -r pn pps gn gps <<<"$t"
        printf '%-10s %-10s %-12s %-10s %s\n' "$v" "$peak_mb" "$(fmt1 "$pps")" "$(fmt1 "$gps")" "OK"
        printf '%s\t%s\t%s\t%s\tOK\n' "$v" "$peak_mb" "$pps" "$gps" >> "$tune_file"
        if gt "$gps" "$best_gen" || { ! gt "$best_gen" "$gps" && gt "$pps" "$best_pps"; }; then
            best_v="$v"; best_gen="$gps"; best_pps="$pps"
        elif gt "$(awk -v b="$best_gen" 'BEGIN { print b * 0.85 }')" "$gps"; then
            c_info "Kecepatan turun jauh (VRAM kemungkinan meluap ke RAM), tuning dihentikan."
            break
        fi
    done

    if [[ -z "$best_v" ]]; then
        c_err "Tidak ada nilai yang berhasil. Log ada di $tmp"
        sudo systemctl start "$SERVICE_NAME" || true
        exit 1
    fi
    set_kv "$MODEL_CONF_DIR/${MODEL_ID}.env" "$param" "$best_v"
    printf 'BEST\t%s\t%s\t%s\n' "$best_v" "$best_pps" "$best_gen" >> "$tune_file"
    c_ok "Terbaik untuk ${MODEL_ID}: ${param}=${best_v} ($(fmt1 "$best_gen") tok/s tulis, $(fmt1 "$best_pps") tok/s baca)"
    restart_service || true
    rm -rf "$tmp"
}

cmd_status() {
    load_env; load_model_env
    step "Status"
    if systemctl is-active --quiet "$SERVICE_NAME"; then c_ok "Service aktif"; else c_warn "Service tidak aktif"; fi
    local f used total gtt_f ip models tuning
    if f=$(vram_sysfs); then
        used=$(( $(<"$f") / 1048576 )); total=$(( $(<"${f%used}total") / 1048576 ))
        c_ok "VRAM: ${used} / ${total} MB"
        gtt_f="${f%vram_used}gtt_used"
        [[ -r "$gtt_f" ]] && c_info "GTT (memori GPU yang meluap ke RAM): $(( $(<"$gtt_f") / 1048576 )) MB"
    fi
    models=$(curl -sf -H "Authorization: Bearer $(admin_key)" "http://127.0.0.1:${PORT}/v1/models" | jq -r '.data[].id' 2>/dev/null || true)
    if [[ -n "$models" ]]; then c_ok "Model dimuat: ${models}"; else c_warn "API belum merespons"; fi
    if [[ "$MODEL_KIND" == "moe" ]]; then tuning="n-cpu-moe=${N_CPU_MOE}"; else tuning="ngl=${NGL}"; fi
    ip=$(server_host)
    c_info "Base URL: http://${ip}:${PORT}/v1 | model: ${MODEL_ID} (${MODEL_KIND}, ${tuning}) | konteks: ${CTX_SIZE} | thinking: $(thinking_desc)"
    if [[ "${NO_API_KEY:-0}" == "1" ]]; then
        c_info "Mode tanpa API key: hanya bisa diakses dari komputer ini (NO_API_KEY=1 di ${ENV_FILE})"
    else
        c_info "Token aktif: $(wc -l < "$TOKENS_FILE") (lihat: $CLI_NAME token list)"
    fi
}

cmd_update() {
    load_env
    sudo_keepalive
    build_llama
    rm -f "$CONF_DIR/.server-help.txt"
    write_start_script
    restart_service || true
}

# Start / restart dari TUI atau CLI: tulis ulang script start dulu supaya opsi
# selalu cocok dengan llama.cpp terpasang, lalu tunggu sampai server siap.
cmd_restart() {
    load_env
    [[ -n "${ACTIVE_MODEL:-}" && -f "$MODEL_CONF_DIR/${ACTIVE_MODEL}.env" ]] \
        || die "Belum ada model aktif. Pasang model dulu: $CLI_NAME model use"
    step "Nyalakan ulang server (model: ${ACTIVE_MODEL})"
    write_start_script
    restart_service || exit 1
}

usage() { sed -n '3,24p' "$SCRIPT_PATH" | sed 's/^# \{0,1\}//'; }

case "${1:-}" in
    install) cmd_install ;;
    run-steps)   shift; cmd_run_steps "$@" ;;
    catalog-tsv) cmd_catalog_tsv ;;
    search-tsv)  shift; cmd_search_tsv "$@" ;;
    check-tsv)   shift; cmd_check_tsv "$@" ;;
    bench-tsv)   cmd_bench_tsv ;;
    model)   shift; cmd_model "$@" ;;
    tune)    cmd_tune ;;
    token)   shift; cmd_token "$@" ;;
    usage)   cmd_usage ;;
    bench)   cmd_bench ;;
    status)  cmd_status ;;
    restart) cmd_restart ;;
    update)  cmd_update ;;
    *)       usage ;;
esac
