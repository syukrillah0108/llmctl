// win_platform.hpp - fungsi khusus Windows (implementasi di win_platform.cpp).
// Sengaja tidak meng-include <windows.h> supaya makronya tidak bentrok dengan FTXUI.
#pragma once

#include <string>

namespace win {

std::string home();        // %USERPROFILE%
std::string exe_path();    // path lengkap llmctl.exe
std::string powershell();  // path lengkap powershell.exe (Windows PowerShell 5.1, selalu ada di Windows 10/11)

// Kutip satu argumen untuk CreateProcess (aturan CommandLineToArgvW), tidak lewat cmd.exe
std::string quote_arg(const std::string& s);

// Jalankan tanpa jendela, ambil stdout (dan stderr kalau merge_stderr). Kembalian: exit code, -1 kalau gagal start.
int run_capture(const std::string& cmdline, bool merge_stderr, std::string& out);
// Jalankan di terminal yang sama dan tunggu selesai. Ctrl+C hanya menghentikan proses anak.
int run_tty(const std::string& cmdline);

bool set_clipboard(const std::string& utf8);
std::string local_ip();  // IPv4 adapter yang punya gateway, "" kalau tidak ada

// GET http://127.0.0.1:<port><path>. Kembalian: status HTTP, 0 kalau tidak merespons.
int http_get(int port, const std::string& path, const std::string& bearer, int timeout_ms, std::string& body);

// Status server dari file PID: "active", "failed" (proses hilang tanpa di-Stop), atau "inactive"
std::string server_state(const std::string& pid_file);

bool is_terminal();        // stdin & stdout terhubung ke konsol
void prepare_console();    // UTF-8, urutan ANSI, stdout biner dengan buffer besar; pengaturan lama disimpan
void restore_console();    // kembalikan pengaturan lama
void tui_mode(bool on);    // on = klik mouse diteruskan ke TUI; off = perilaku konsol biasa (blok teks, baris baru)

struct Mem {
  double ram_used_gib = 0, ram_total_gib = 0, swap_used_gib = 0, swap_total_gib = 0;
};
Mem memory();
bool cpu_times(unsigned long long& idle, unsigned long long& total);

struct Gpu {
  bool found = false;
  std::string name;
  double vram_used_mb = 0, vram_total_mb = 0, shared_used_mb = 0;
  double busy = -1, temp = -1, power_w = -1, fan_pct = -1, clock_mhz = -1;
};
Gpu gpu();  // NVIDIA lewat NVML; AMD/Intel lewat DXGI + performance counter Windows

}  // namespace win
