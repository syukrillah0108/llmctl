# llmctl

Pengelola server LLM lokal berbasis **llama.cpp + Vulkan** dengan tampilan interaktif di terminal (TUI). Dibuat untuk Ubuntu (Server maupun desktop) dengan GPU AMD lewat Vulkan, atau CPU saja. Ada juga versi untuk Windows 10/11 dan Google Colab. Rating model dan pengaturannya menyesuaikan hardware yang terdeteksi.

## Instalasi

### Ubuntu

Di server (Ubuntu Server baru pun bisa), sebagai user biasa:

```bash
tar xzf llmctl-1.1.1.tar.gz
cd llmctl
./install.sh
llmctl
```

`install.sh` hanya memasang compiler dasar, meng-compile llmctl, lalu memasangnya ke `/usr/local/bin`. Driver Vulkan, llama.cpp, dan model dipasang dari menu **Setup awal** di dalam llmctl.

### Windows 10/11

Dari clone atau unduhan repo ini, buka PowerShell atau cmd di folder proyek, lalu:

```powershell
.\windows\install.cmd
```

Tanpa repo: cukup ekstrak `dist/llmctl-1.1.1-windows-x64.zip`, lalu jalankan `.\install.cmd` di folder hasilnya.

Buka terminal baru, ketik `llmctl`, lalu pilih **Jalankan semua sisa** di menu Setup awal. Tidak butuh hak admin, kecuali untuk firewall dan Visual C++ Runtime (lewat jendela UAC). llama.cpp diambil dari rilis resmi: CUDA untuk NVIDIA, Vulkan untuk AMD/Intel, atau CPU. Panduan lengkap: [windows/README.md](windows/README.md).

Membuat ZIP-nya dari Linux (butuh [llvm-mingw](https://github.com/mstorsjo/llvm-mingw/releases), cukup diekstrak); hasilnya di `dist/`:

```bash
MINGW_ROOT=/path/ke/llvm-mingw ./windows/build-windows.sh
```

## Menu

| Menu | Kapan tampil | Isi |
| --- | --- | --- |
| Setup awal | Sampai setup lengkap (bisa dimunculkan lagi dari menu Server) | 10 langkah berurutan dengan status, keterangan, perkiraan waktu, dan petunjuk |
| Dashboard | Setelah konfigurasi dibuat | Status server, token/detik, VRAM, GTT, beban dan suhu GPU, CPU, RAM, grafik riwayat, panel peringatan yang muncul hanya saat ada masalah |
| Model | Selalu | Katalog dengan rating AMAN / SEDANG / BAHAYA untuk PC ini, tombol aktifkan / unduh / hapus yang muncul sesuai kondisi model |
| Cari model | Selalu | Cari GGUF di Hugging Face, lihat semua kuantisasi beserta rating, pasang langsung |
| Tuning | Saat model aktif perlu tuning atau sudah punya hasil | Mulai tuning, tabel dan grafik hasil per nilai |
| Token | Setelah konfigurasi dibuat | API key per pengguna: tambah, cabut, tampilkan |
| Server | Setelah service terpasang | Start / Stop / Restart, mode thinking, panjang konteks, log, update llama.cpp |
| Bantuan | Selalu | Tombol, cara menyambungkan Cline / Aider / Web UI, arti rating |

Tombol: `↑↓` gerak kursor, `Enter`/`Spasi`/klik memilih item (ditandai **[✔]** dan terkunci, tidak ikut kursor), `←→` pindah panel, `Enter` pada tombol menjalankan aksi, `Tab` pindah fokus, `1-9` lompat menu, `r` muat ulang, `q` keluar, `Esc` tutup dialog.

Langkah yang butuh sudo atau berjalan lama (instalasi, unduh model, tuning) dijalankan di terminal biasa supaya password dan progres terlihat, lalu otomatis kembali ke llmctl setelah Enter.

## Mode teks

Semua fungsi juga bisa dipanggil langsung, cocok untuk skrip:

```bash
llmctl model list
llmctl model use                 # tampilkan daftar bernomor, lalu ketik nomornya
llmctl model use 3               # atau langsung nomor / ID
llmctl model use-hf unsloth/Qwen3.5-9B-GGUF   # pilih kuantisasi dari daftar bernomor
llmctl model search qwen coder
llmctl tune
llmctl token add dosen-budi
llmctl token revoke             # pilih nomor token
llmctl usage
llmctl status
```

## Lokasi file (Linux)

| Path | Isi |
| --- | --- |
| `/usr/local/bin/llmctl` | Aplikasi |
| `/usr/local/share/llmctl/llm-backend.sh` | Backend shell (instalasi, model, tuning, token) |
| `~/.config/llama/coder.env` | Konfigurasi global (port, thread, thinking, model aktif) |
| `~/.config/llama/models/<id>.env` | Pengaturan per model, termasuk hasil tuning |
| `~/.config/llama/tokens.tsv` | Daftar token |
| `~/models/<id>/` | File model GGUF |
| `~/llama.cpp/` | Source dan hasil build llama.cpp |
| `~/.local/state/llmctl/` | Penanda langkah setup yang sudah selesai |

## Google Colab

`colab/llmctl_colab.ipynb` adalah versi notebook untuk Google Colab (GPU NVIDIA, mis. T4). Unggah lewat
**File → Upload notebook** di colab.research.google.com, pilih runtime **T4 GPU**, lalu jalankan sel berurutan:
Persiapan → Pasang llama.cpp → Cari model → Pasang model → Mulai server. Sel "Mulai server" membuka alamat
`https://….trycloudflare.com/v1` (Cloudflare tunnel, selalu dengan API key) untuk Continue, ARTEX, atau aplikasi
lain yang mendukung API OpenAI. Pengaturan, token, dan daftar model disimpan di Google Drive (`MyDrive/llmctl`);
file model bisa diunduh langsung ke Drive (sel 4, `SIMPAN_DI`) supaya sesi berikutnya tidak perlu unduh lagi.
Mendukung GPU T4, L4, A100 40/80 GB, H100 (opsi `PARALEL` untuk melayani beberapa aplikasi sekaligus).

## Hapus

```bash
./install.sh --uninstall
```

Di Windows: `.\install.cmd -Uninstall`. Konfigurasi, model, dan llama.cpp tidak ikut terhapus.
