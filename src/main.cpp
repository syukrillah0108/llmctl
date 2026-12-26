// llmctl - TUI untuk server LLM lokal (llama.cpp), Linux dan Windows
// Antarmuka semi-GUI di terminal: setup berurutan, monitoring, model, token, server.

#include <ftxui/component/component.hpp>
#include <ftxui/component/component_options.hpp>
#include <ftxui/component/event.hpp>
#include <ftxui/component/screen_interactive.hpp>
#include <ftxui/dom/elements.hpp>
#include <ftxui/screen/screen.hpp>
#include <ftxui/screen/terminal.hpp>

#include <atomic>
#include <chrono>
#include <cmath>
#include <ctime>
#include <deque>
#include <functional>
#include <iostream>
#include <mutex>
#include <set>
#include <string>
#include <thread>
#include <vector>

#include "sysmon.hpp"
#include "util.hpp"

using namespace ftxui;

static const char* kVersion = "1.1.1";
#ifndef _WIN32
static const char* kService = "llama-coder";
#endif

// Konsol Windows lama (conhost) mengirim teks tempel sebagai ketikan biasa, tanpa penanda bracketed paste.
// Karakter yang datang beruntun sangat cepat dianggap tempelan. LLMCTL_BURST_PASTE: untuk menguji di Linux.
#if defined(_WIN32) || defined(LLMCTL_BURST_PASTE)
static constexpr bool kBurstPaste = true;
#else
static constexpr bool kBurstPaste = false;
#endif

// Istilah yang berbeda antar sistem operasi
#ifdef _WIN32
static const char* kPasteKey = "Ctrl+V";
static const char* kSharedMem = "Bersama";  // memori GPU bersama = bagian RAM yang dipakai GPU
static const char* kLogTitle = " Log terakhir (server.log) ";
#else
static const char* kPasteKey = "Ctrl+Shift+V";
static const char* kSharedMem = "GTT";
static const char* kLogTitle = " Log terakhir (journalctl) ";
#endif

// ============================================================================
//  Lokasi file
// ============================================================================
struct Paths {
  std::string home, conf, env, models_conf, key, tokens, state, llama_bin, service_file, backend;
};
static Paths P;

static std::string find_backend(const char* argv0) {
  if (const char* e = std::getenv("LLMCTL_BACKEND")) return e;
#ifdef _WIN32
  (void)argv0;
  std::string dir = std::filesystem::path(win::exe_path()).parent_path().string();
  for (const std::string& c : {dir + "\\llm-backend.ps1", dir + "\\..\\backend\\llm-backend.ps1"})
    if (util::exists(c)) return c;
  return dir + "\\llm-backend.ps1";
#else
  std::error_code ec;
  std::string exe = std::filesystem::read_symlink("/proc/self/exe", ec).string();
  std::string dir = ec ? std::string(argv0) : exe;
  dir = std::filesystem::path(dir).parent_path().string();
  for (const std::string& c : {std::string("/usr/local/share/llmctl/llm-backend.sh"),
                               dir + "/../share/llmctl/llm-backend.sh", dir + "/backend/llm-backend.sh",
                               dir + "/../backend/llm-backend.sh"}) {
    if (util::exists(c)) return std::filesystem::weakly_canonical(c, ec).string();
  }
  return "/usr/local/share/llmctl/llm-backend.sh";
#endif
}

static void init_paths(const char* argv0) {
  P.home = util::home();
  P.conf = P.home + "/.config/llama";
  P.env = P.conf + "/coder.env";
  P.models_conf = P.conf + "/models";
  P.key = P.conf + "/api-key";
  P.tokens = P.conf + "/tokens.tsv";
  P.state = P.home + "/.local/state/llmctl";
  P.backend = find_backend(argv0);
#ifdef _WIN32
  P.llama_bin = P.home + "/llama.cpp/bin/llama-server.exe";
  P.service_file = P.state + "/service.done";  // di Windows "service" = proses latar belakang, tanpa systemd
  for (std::string* s : {&P.conf, &P.env, &P.models_conf, &P.key, &P.tokens, &P.state, &P.llama_bin, &P.service_file})
    *s = std::filesystem::path(*s).make_preferred().string();
#else
  P.llama_bin = P.home + "/llama.cpp/build/bin/llama-server";
  P.service_file = std::string("/etc/systemd/system/") + kService + ".service";
#endif
}

// Penanda server untuk ServerMon: unit systemd, atau file PID di Windows
static std::string server_ref() {
#ifdef _WIN32
  return P.state + "\\server.pid";
#else
  return kService;
#endif
}

static std::string backend_cmd(const std::string& args, const std::string& extra_env = "") {
#ifdef _WIN32
  // Backend membaca pasangan KEY=VALUE di depan perintah sebagai pengaturan
  return util::shq(win::powershell()) + " -NoLogo -NoProfile -ExecutionPolicy Bypass -File " + util::shq(P.backend) +
         " LLMCTL_NAME=llmctl " + (extra_env.empty() ? "" : extra_env + " ") + args;
#else
  return "LLMCTL_NAME=llmctl " + extra_env + " bash " + util::shq(P.backend) + " " + args;
#endif
}

// ============================================================================
//  Data
// ============================================================================
struct CatalogItem {
  std::string id, repo, quant, desc, level, tps, why;
  double size = 0, total = 0, active = 0;
  int ctx = 0;
  bool have = false, is_active = false;
};

struct HwInfo {
  double vram = 0, ram = 0, mts = 0, bw = 0, disk = 0;
  bool ok = false;
};

struct Token {
  std::string name, key, date;
};

struct SearchItem {
  std::string id;
  long long downloads = 0;
  bool trusted = false;
};

struct QuantItem {
  std::string name, level, tps, why;
  double size = 0;
};

struct TuneRow {
  std::string v, status;
  double peak = 0, pps = 0, gps = 0;
};

struct TuneData {
  std::string param, date;
  std::vector<TuneRow> rows;
  std::string best_v;
  double best_pps = 0, best_gps = 0;
  bool has = false;
};

struct StepDef {
  std::string key, title, desc, tip, est;
  bool optional;
};

#ifdef _WIN32
static const std::vector<StepDef> kSteps = {
    {"preflight", "Cek sistem", "Memastikan versi Windows, RAM, CPU, dan ruang disk cukup untuk server LLM.",
     "Butuh Windows 10 versi 1809 atau lebih baru dan sekitar 10 GB disk kosong untuk model kecil.", "< 1 menit", false},
    {"packages", "VC++ Runtime", "Memeriksa Microsoft Visual C++ Runtime yang dibutuhkan llama.cpp, dan memasangnya kalau belum ada.",
     "Kalau perlu dipasang, Windows menampilkan jendela izin (UAC). Pilih Yes.", "< 2 menit", false},
    {"ram", "Cek RAM & XMP", "Membaca kecepatan RAM. Model MoE sangat bergantung pada bandwidth RAM.",
     "Kalau kecepatannya di bawah rating RAM, aktifkan XMP/EXPO di BIOS lalu jalankan langkah ini lagi.", "< 1 menit", false},
    {"gpu", "Cek GPU & driver", "Mencari GPU dan memilih versi llama.cpp: CUDA (NVIDIA), Vulkan (AMD/Intel), atau CPU.",
     "Kalau GPU tidak terdeteksi, perbarui driver dari situs NVIDIA/AMD/Intel lalu ulangi langkah ini.", "< 1 menit", false},
    {"build", "Pasang llama.cpp", "Mengunduh llama.cpp siap pakai dari rilis resmi di GitHub. Tidak perlu compiler.",
     "Versi CUDA sekitar 650-800 MB, Vulkan dan CPU sekitar 30 MB.", "1-10 menit", false},
    {"config", "Konfigurasi & token", "Membuat file konfigurasi dan token API 'admin'.",
     "Token dipakai klien seperti Cline dan Aider. Token lain bisa ditambah di menu Token.", "< 1 menit", false},
    {"service", "Jalan otomatis", "Server dinyalakan di latar belakang setiap kali Anda login ke Windows.",
     "Matikan kapan saja dengan: llmctl autostart off", "< 1 menit", false},
    {"firewall", "Firewall (opsional)", "Mengizinkan port server di Windows Firewall, hanya dari jaringan lokal.",
     "Butuh izin admin (UAC). Lewati kalau server hanya dipakai dari komputer ini.", "< 1 menit", true},
    {"model", "Model default", "Mengunduh model yang cocok untuk komputer ini lalu menyalakan server.",
     "Model lain bisa dipilih nanti di menu Model, lengkap dengan rating AMAN/SEDANG/BAHAYA.",
     "5-40 menit, tergantung internet", false},
    {"tune", "Tuning GPU (opsional)", "Mencoba beberapa pembagian GPU/CPU dan menyimpan yang paling cepat.",
     "Server dimatikan sementara selama tuning. Jangan pakai server saat proses berjalan.", "10-40 menit", true},
};
#else
static const std::vector<StepDef> kSteps = {
    {"preflight", "Cek sistem", "Memastikan OS Ubuntu, RAM, CPU, dan ruang disk cukup untuk server LLM.",
     "Butuh minimal 40 GB disk kosong. RAM harus terbaca sekitar 62 GB.", "< 1 menit", false},
    {"packages", "Paket sistem",
     "Menginstal compiler, CMake, driver Vulkan (Mesa RADV), dan tool pemantau lewat apt.",
     "Butuh internet. Anda akan diminta password sudo di terminal.", "2-5 menit", false},
    {"ram", "Cek RAM & XMP", "Membaca kecepatan RAM. Model MoE sangat bergantung pada bandwidth RAM.",
     "Kalau kecepatannya di bawah rating RAM, aktifkan XMP/EXPO di BIOS lalu jalankan langkah ini lagi.", "< 1 menit", false},
    {"gpu", "Akses GPU & Vulkan",
     "Menambahkan user ke grup render/video dan memastikan Vulkan melihat GPU.",
     "Kalau GPU tidak terlihat, reboot lalu ulangi langkah ini.", "< 1 menit", false},
    {"build", "Build llama.cpp", "Mengunduh source llama.cpp lalu meng-compile-nya dengan backend Vulkan.",
     "Langkah paling berat untuk CPU. Ollama (jika ada) dimatikan supaya tidak berebut VRAM.", "5-15 menit",
     false},
    {"config", "Konfigurasi & token", "Membuat file konfigurasi, token API 'admin', dan script start server.",
     "Token dipakai klien seperti Cline dan Aider. Token lain bisa ditambah di menu Token.", "< 1 menit", false},
    {"service", "Service systemd", "Mendaftarkan llama-coder sebagai service agar jalan otomatis saat boot.",
     "Service baru menyala setelah model dipasang.", "< 1 menit", false},
    {"firewall", "Firewall (opsional)", "Mengaktifkan ufw: SSH dan port server hanya dari jaringan lokal.",
     "Sesi SSH yang sedang dipakai tetap diizinkan. Bisa dilewati kalau firewall diatur di router.",
     "< 1 menit", true},
    {"model", "Model default", "Mengunduh Qwen3.6-35B-A3B (sekitar 21 GiB) lalu menyalakan server.",
     "Model lain bisa dipilih nanti di menu Model, lengkap dengan rating AMAN/SEDANG/BAHAYA.",
     "10-40 menit, tergantung internet", false},
    {"tune", "Tuning GPU (opsional)", "Mencoba beberapa nilai --n-cpu-moe dan menyimpan yang paling cepat.",
     "Server dimatikan sementara selama tuning. Jangan pakai server saat proses berjalan.", "15-40 menit", true},
};
#endif

// ============================================================================
//  Status aplikasi (dibaca ulang dari file secara berkala)
// ============================================================================
struct AppState {
  bool has_env = false, llama_built = false, service_installed = false, has_model = false;
  std::map<std::string, std::string> env, menv;
  std::string active_model;
  int port = 8080;
  std::vector<Token> tokens;
  std::map<std::string, std::string> step_info;  // key -> isi marker
  TuneData tune;
  std::string ip;

  bool step_done(const std::string& k) const {
    if (step_info.count(k)) return true;
    if (k == "preflight" || k == "packages" || k == "ram" || k == "gpu" || k == "build") return llama_built;
    if (k == "config") return has_env;
    if (k == "service") return service_installed;
    if (k == "model") return has_model;
    if (k == "tune") return tune.has && !tune.best_v.empty();
    return false;
  }
  bool setup_complete() const {
    for (auto& s : kSteps)
      if (s.key != "tune" && !step_done(s.key)) return false;
    return true;
  }
  bool needs_tune() const {
    if (!has_model) return false;
    if (menv.count("MODEL_KIND") && menv.at("MODEL_KIND") == "moe")
      return util::to_ll(menv.count("N_CPU_MOE") ? menv.at("N_CPU_MOE") : "0") > 0;
    return util::to_ll(menv.count("NGL") ? menv.at("NGL") : "99") != 99;
  }
  bool no_key() const { return get("NO_API_KEY", "0") == "1"; }
  // Batas token berpikir: 0 = mati, -1 = penuh, N = maks N token
  int think_budget() const {
    if (get("THINKING", "1") == "0") return 0;
    long long b = util::to_ll(get("THINKING_BUDGET", "-1"), -1);
    return b > 0 ? int(b) : -1;
  }
  std::string think_desc() const {
    int b = think_budget();
    return b == 0 ? "mati" : b < 0 ? "penuh" : "maks " + std::to_string(b) + " token";
  }
  // Alamat untuk klien: mode tanpa key hanya mendengarkan di 127.0.0.1
  std::string host() const { return no_key() ? "127.0.0.1" : ip; }
  std::string get(const std::string& k, const std::string& def = "") const {
    auto it = env.find(k);
    return it == env.end() ? def : it->second;
  }
  std::string mget(const std::string& k, const std::string& def = "") const {
    auto it = menv.find(k);
    return it == menv.end() ? def : it->second;
  }
};

static TuneData load_tune(const std::string& path) {
  TuneData t;
  auto txt = util::read_file(path);
  if (txt.empty()) return t;
  for (auto& l : util::lines(txt)) {
    if (l.empty()) continue;
    auto f = util::split(l, '\t');
    if (l[0] == '#') {
      t.param = f[0].substr(1);
      if (f.size() > 1) t.date = f[1];
      continue;
    }
    if (f[0] == "BEST" && f.size() >= 4) {
      t.best_v = f[1];
      t.best_pps = util::to_d(f[2]);
      t.best_gps = util::to_d(f[3]);
      continue;
    }
    if (f.size() >= 5) t.rows.push_back({f[0], f[4], util::to_d(f[1]), util::to_d(f[2]), util::to_d(f[3])});
  }
  t.has = !t.rows.empty();
  return t;
}

static void reload_state(AppState& s) {
  s.has_env = util::exists(P.env);
  s.llama_built = util::exists(P.llama_bin);
  s.service_installed = util::exists(P.service_file);
  s.env = s.has_env ? util::read_env(P.env) : std::map<std::string, std::string>{};
  s.active_model = s.get("ACTIVE_MODEL");
  s.port = int(util::to_ll(s.get("PORT", "8080"), 8080));
  std::string mf = P.models_conf + "/" + s.active_model + ".env";
  s.has_model = !s.active_model.empty() && util::exists(mf);
  s.menv = s.has_model ? util::read_env(mf) : std::map<std::string, std::string>{};
  s.tokens.clear();
  for (auto& l : util::lines(util::read_file(P.tokens))) {
    auto f = util::split(l, '\t');
    if (f.size() >= 2 && !f[0].empty()) s.tokens.push_back({f[0], f[1], f.size() > 2 ? f[2] : ""});
  }
  s.step_info.clear();
  for (auto& st : kSteps) {
    std::string m = P.state + "/" + st.key + ".done";
    if (util::exists(m)) s.step_info[st.key] = util::trim(util::read_file(m));
  }
  s.tune = s.has_model ? load_tune(P.models_conf + "/" + s.active_model + ".tune.tsv") : TuneData{};
  if (s.ip.empty()) {
#ifdef _WIN32
    s.ip = win::local_ip();
#else
    s.ip = util::split(util::trim(util::run("hostname -I").out), ' ')[0];
#endif
    if (s.ip.empty()) s.ip = "127.0.0.1";
  }
}

// ============================================================================
//  Elemen tampilan bantu
// ============================================================================
static Color level_color(const std::string& lvl) {
  if (lvl == "AMAN") return Color::GreenLight;
  if (lvl == "SEDANG") return Color::YellowLight;
  return Color::RedLight;
}

static Color ratio_color(double r) {
  if (r < 0.70) return Color::GreenLight;
  if (r < 0.90) return Color::YellowLight;
  return Color::RedLight;
}

static Element badge(const std::string& t, Color c) {
  return text(" " + t + " ") | bold | color(Color::Black) | bgcolor(c);
}

static Element meter(const std::string& label, double ratio, const std::string& value, int label_w = 9) {
  ratio = std::clamp(ratio, 0.0, 1.0);
  return hbox({text(util::pad(label, label_w)) | dim, gauge(float(ratio)) | color(ratio_color(ratio)) | flex,
               text(" " + value)});
}

static Element kv(const std::string& k, const std::string& v, int w = 15) {
  return hbox({text(util::pad(k, w)) | dim, text(v)});
}

static Element kv(const std::string& k, Element v, int w = 15) { return hbox({text(util::pad(k, w)) | dim, v}); }

static Element sparkline(const std::deque<double>& d, double maxv, int width, Color c) {
  static const char* blocks[] = {" ", "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"};
  std::string s;
  int n = int(d.size());
  int start = std::max(0, n - width);
  for (int i = 0; i < width - (n - start); ++i) s += " ";
  for (int i = start; i < n; ++i) {
    double r = maxv > 0 ? std::clamp(d[i] / maxv, 0.0, 1.0) : 0;
    s += blocks[int(std::round(r * 8))];
  }
  return text(s) | color(c);
}

static Element hint_box(const std::string& t) {
  return hbox({text(" 💡 "), paragraph(t)}) | color(Color::Cyan);
}

static std::string clock_str() {
  std::time_t t = std::time(nullptr);
  char b[16];
  std::strftime(b, sizeof b, "%H:%M:%S", std::localtime(&t));
  return b;
}

static std::string mask_key(const std::string& k) {
  if (k.size() < 18) return "****";
  return k.substr(0, 12) + "…" + k.substr(k.size() - 4);
}

// ============================================================================
//  Daftar pilihan terkunci: kursor bebas bergerak, Enter/Spasi/klik = pilih [✔]
// ============================================================================
struct PickList {
  std::vector<std::string> entries;
  int radio = 0, last_radio = 0, cursor = 0;
  bool picked = false, pending = false;

  int index() const { return picked && radio >= 0 && radio < int(entries.size()) ? radio : -1; }
  void reset() {
    radio = last_radio = 0;
    picked = pending = false;
  }
  void set(int i) {
    if (i < 0) {
      reset();
      return;
    }
    radio = last_radio = i;
    picked = true;
  }
  // dipanggil di awal render: proses Enter/Spasi pada item yang sama
  void process(const std::function<void()>& on_pick) {
    if (!pending) return;
    pending = false;
    if (!picked) {
      picked = true;
      last_radio = radio;
      if (on_pick) on_pick();
    }
  }
};

static Component make_picklist(PickList* pl, std::function<Color(int)> colorf, std::function<void()> on_pick) {
  RadioboxOption opt;
  opt.entries = &pl->entries;
  opt.selected = &pl->radio;
  opt.focused_entry = &pl->cursor;
  opt.transform = [pl, colorf](const EntryState& s) {
    bool chk = pl->picked && s.state;
    Element box = text(chk ? " [✔] " : " [ ] ");
    box = chk ? box | bold | color(Color::GreenLight) : box | dim;
    Element lbl = text(s.label) | color(colorf ? colorf(s.index) : Color::White);
    if (chk) lbl = lbl | bold;
    Element e = hbox({box, lbl});
    if (s.focused) e = e | inverted;
    return e;
  };
  opt.on_change = [pl, on_pick] {
    if (pl->radio != pl->last_radio) {  // pilihan berubah lewat Enter/Spasi/klik
      pl->last_radio = pl->radio;
      pl->picked = true;
      if (on_pick) on_pick();
    }
  };
  auto rb = Radiobox(opt);
  return CatchEvent(rb, [pl, rb](Event e) {
    if (rb->Focused() && (e == Event::Return || e == Event::Character(' '))) pl->pending = true;
    return false;
  });
}

// ============================================================================
//  Aplikasi
// ============================================================================
enum Page { WIZARD = 0, DASH, MODEL, SEARCH, TUNE, TOKEN, SERVER, HELP, PAGE_COUNT };
static const char* kPageLabel[] = {"Setup awal", "Dashboard", "Model", "Cari model", "Tuning", "Token", "Server",
                                   "Bantuan"};
static const char* kPageIcon[] = {"◆", "▣", "◈", "⌕", "⚙", "⚿", "⏻", "?"};

static constexpr int kBurstGapMs = 25;              // pengulangan tombol yang ditahan paling cepat ~33 md
static const char* kBurstEnd = "llmctl:burst-end";  // event internal

class App {
 public:
  explicit App(ScreenInteractive& screen) : screen_(screen) {
    reload_state(st_);
    build();
    screen_.SelectionChange([this] {
      auto t = screen_.GetSelection();
      if (!util::trim(t).empty()) sel_text_ = t;
    });
  }

  Component root() { return root_; }
  void set_snapshot_width(int w) { snapshot_w_ = w; }
  void set_page(Page p) { page_ = p; }

  void start_monitor() {
    mon_thread_ = std::thread([this] { monitor_loop(); });
  }
  void stop_monitor() {
    stop_ = true;
    if (mon_thread_.joinable()) mon_thread_.join();
  }
  void prime_monitor() {  // satu sampel sinkron (untuk snapshot)
    auto s1 = sysmon_.sample();
    std::this_thread::sleep_for(std::chrono::milliseconds(200));
    auto s = sysmon_.sample();
    (void)s1;
    auto srv = srvmon_.sample(st_.port, P.key, server_ref());
    std::lock_guard<std::mutex> g(mu_);
    sys_ = s;
    srv_ = srv;
  }

 private:
  ScreenInteractive& screen_;
  AppState st_;
  std::mutex mu_;
  SysSnapshot sys_;
  ServerSnapshot srv_;
  std::deque<double> h_gpu_, h_vram_, h_cpu_, h_tps_;
  SysMon sysmon_;
  ServerMon srvmon_;
  std::thread mon_thread_;
  std::atomic<bool> stop_{false}, paused_{false};
  std::chrono::steady_clock::time_point last_reload_{};
  int snapshot_w_ = 0;
  int frame_ = 0;

  // navigasi
  Page page_ = WIZARD;
  std::vector<Page> visible_;
  std::vector<std::string> side_entries_;
  int side_sel_ = 0;
  int tab_index_ = 0;
  bool force_wizard_ = false;

  // toast
  std::string toast_;
  Color toast_color_ = Color::GreenLight;
  std::chrono::steady_clock::time_point toast_until_{};

  // konfirmasi
  bool confirm_shown_ = false;
  std::string confirm_title_;
  std::vector<std::string> confirm_lines_;
  Color confirm_color_ = Color::YellowLight;
  std::function<void()> confirm_action_;

  // wizard
  std::vector<std::string> wiz_entries_;
  int wiz_sel_ = 0;
  std::string wiz_run_label_, wiz_all_label_;

  // katalog
  std::vector<CatalogItem> catalog_;
  HwInfo hw_;
  bool catalog_loaded_ = false;
  PickList cat_;
  std::string cat_pick_id_;
  bool cat_pick_init_ = false;
  std::string cat_dl_label_;

  // pencarian
  std::string query_;
  int query_cursor_ = 0;
  std::vector<SearchItem> results_;
  PickList res_;
  std::atomic<bool> searching_{false}, checking_{false};
  std::string search_msg_;
  std::string check_repo_, check_arch_, check_total_, check_active_;
  std::vector<QuantItem> quants_;
  PickList qp_;
  std::mutex async_mu_;

  // token
  PickList tok_;
  std::string new_token_;
  bool reveal_ = false;

  // server
  int think_sel_ = 4;
  std::vector<std::string> think_entries_ = {"Mati", "512", "1024", "2048", "Penuh"};
  std::vector<int> think_values_ = {0, 512, 1024, 2048, -1};
  bool nokey_ui_ = false;
  int ctx_sel_ = 2;
  std::vector<std::string> ctx_entries_ = {"16K", "32K", "64K", "128K"};
  const std::vector<int> ctx_values_ = {16384, 32768, 65536, 131072};
  bool server_ui_synced_ = false;
  std::vector<std::string> log_lines_;
  bool log_shown_ = false;

  // benchmark
  std::atomic<bool> benching_{false};
  std::vector<std::string> bench_lines_;

  Component input_query_, input_token_;
  Component root_;

  // salin & tempel
  std::string burst_;        // karakter yang datang beruntun (kBurstPaste)
  size_t burst_n_ = 0;
  std::atomic<long long> burst_last_{0};
  bool replaying_ = false;
  bool pasting_ = false;     // di antara ESC[200~ dan ESC[201~ (bracketed paste)
  std::string paste_buf_;
  std::string sel_text_;     // teks terakhir yang diseleksi dengan mouse

  // --------------------------------------------------------------------------
  //  Monitoring di thread terpisah
  // --------------------------------------------------------------------------
  void monitor_loop() {
    int tick = 0;
    while (!stop_) {
      auto s = sysmon_.sample();
      ServerSnapshot srv;
      bool do_srv = (tick % 2 == 0);
      if (do_srv) srv = srvmon_.sample(st_.port, P.key, server_ref());
      {
        std::lock_guard<std::mutex> g(mu_);
        sys_ = s;
        if (do_srv) srv_ = srv;
        auto push = [](std::deque<double>& d, double v) {
          d.push_back(v);
          while (d.size() > 240) d.pop_front();
        };
        push(h_cpu_, s.cpu_pct);
        push(h_gpu_, std::max(0.0, s.gpu_busy));
        push(h_vram_, s.vram_total_mb > 0 ? 100.0 * s.vram_used_mb / s.vram_total_mb : 0);
        if (do_srv) push(h_tps_, srv_.live_gen_tps);
      }
      if (!paused_) screen_.PostEvent(Event::Custom);
      for (int i = 0; i < 10 && !stop_; ++i) std::this_thread::sleep_for(std::chrono::milliseconds(100));
      ++tick;
    }
  }

  // --------------------------------------------------------------------------
  //  Aksi
  // --------------------------------------------------------------------------
  void toast(const std::string& msg, Color c = Color::GreenLight, int secs = 5) {
    toast_ = msg;
    toast_color_ = c;
    toast_until_ = std::chrono::steady_clock::now() + std::chrono::seconds(secs);
  }

  void ask(const std::string& title, std::vector<std::string> lines, Color c, std::function<void()> action) {
    confirm_title_ = title;
    confirm_lines_ = std::move(lines);
    confirm_color_ = c;
    confirm_action_ = std::move(action);
    confirm_shown_ = true;
  }

  // Salin teks ke clipboard. `what` = label untuk notifikasi (jangan isi rahasia).
  void copy_text(const std::string& t, const std::string& what) {
    std::string used = util::copy_to_clipboard(t);
    if (!used.empty())
      toast("📋 Disalin: " + what);
    else
#ifdef _WIN32
      toast("Clipboard sedang dipakai aplikasi lain, coba salin lagi (" + what + ")", Color::YellowLight, 8);
#else
      toast("📋 Dikirim ke clipboard terminal (" + what + "). Belum tersalin? sudo apt install wl-clipboard, "
            "atau tahan Shift saat drag lalu Ctrl+Shift+C",
            Color::YellowLight, 10);
#endif
  }

  static std::string preview(const std::string& t) {
    std::string one = util::clean_paste(t);
    return one.size() > 40 ? one.substr(0, 40) + "…" : one;
  }

  // Teks yang ditempel (kPasteKey / klik kanan > Paste) masuk ke kolom ketik, tidak dibaca sebagai tombol pintas.
  void apply_paste() {
    std::string t = util::clean_paste(paste_buf_);
    paste_buf_.clear();
    if (t.empty()) return;
    if (page_ == TOKEN && input_token_) {
      new_token_ += t;
      input_token_->TakeFocus();
      toast("Ditempel ke nama token");
      return;
    }
    std::string repo = util::hf_repo_from_text(t);
    bool is_url = repo != t;
    if (is_url || !(input_query_ && input_query_->Focused()))
      query_ = repo;
    else
      query_ += t;
    query_cursor_ = int(query_.size());
    page_ = SEARCH;
    if (input_query_) input_query_->TakeFocus();
    if (is_url || (query_.find('/') != std::string::npos && query_.find(' ') == std::string::npos)) {
      toast("Ditempel: " + preview(query_) + " — mencari repo");
      start_search();
    } else {
      toast("Ditempel ke kolom pencarian, tekan Enter untuk mencari");
    }
  }

  static long long now_ms() {
    return std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now().time_since_epoch()).count();
  }

  // Tahan karakter sebentar: tombol tunggal diteruskan, rentetan cepat dianggap tempelan
  void burst_add(const std::string& ch) {
    burst_ += ch;
    ++burst_n_;
    burst_last_ = now_ms();
    if (burst_n_ > 1) return;
    std::thread([this] {
      do std::this_thread::sleep_for(std::chrono::milliseconds(8));
      while (now_ms() - burst_last_ < kBurstGapMs);
      screen_.PostEvent(Event::Special(kBurstEnd));
    }).detach();
  }

  void burst_flush() {
    std::string b;
    b.swap(burst_);
    size_t n = burst_n_;
    burst_n_ = 0;
    bool same = b.find_first_not_of(b.empty() ? ' ' : b[0]) == std::string::npos;  // tombol yang ditahan
    if (n > 3 && !same) {
      paste_buf_ = b;
      if (!confirm_shown_) apply_paste();
      return;
    }
    replaying_ = true;
    for (size_t i = 0; i < b.size();) {
      size_t len = 1;
      while (i + len < b.size() && (static_cast<unsigned char>(b[i + len]) & 0xC0) == 0x80) ++len;
      root_->OnEvent(Event::Character(b.substr(i, len)));
      i += len;
    }
    replaying_ = false;
  }

  // Jalankan perintah di terminal biasa (keluar sementara dari TUI)
  void run_in_terminal(const std::string& title, const std::string& cmd) {
    paused_ = true;
    int rc = 0;
    screen_.WithRestoredIO([&] {
#ifdef _WIN32
      win::tui_mode(false);
#endif
      std::printf("\033[?2004l\033[2J\033[H");
      std::printf("\033[1;36m━━━ llmctl: %s ━━━\033[0m\n\n", title.c_str());
      std::fflush(stdout);
#ifdef _WIN32
      rc = win::run_tty(cmd);
      std::cin.clear();
#else
      rc = std::system(cmd.c_str());
      if (WIFEXITED(rc)) rc = WEXITSTATUS(rc);
#endif
      if (rc == 0)
        std::printf("\n\033[1;32m✔ Selesai.\033[0m ");
      else
        std::printf("\n\033[1;31m✘ Gagal (kode %d).\033[0m Baca pesan di atas. ", rc);
      std::printf("Tekan Enter untuk kembali ke llmctl...");
      std::fflush(stdout);
      std::string dummy;
      std::getline(std::cin, dummy);
#ifdef _WIN32
      win::tui_mode(true);
#endif
      std::printf("\033[?2004h");
      std::fflush(stdout);
    })();
    paused_ = false;
    reload_state(st_);
    catalog_loaded_ = false;
    server_ui_synced_ = false;
    if (rc == 0)
      toast("✔ " + title + " selesai");
    else
      toast("✘ " + title + " gagal (kode " + std::to_string(rc) + ")", Color::RedLight, 8);
  }

  // Perintah singkat tanpa keluar dari TUI
  void run_quiet(const std::string& title, const std::string& cmd) {
    auto r = util::run(cmd, true);
    reload_state(st_);
    if (r.code == 0)
      toast("✔ " + title);
    else
      toast("✘ " + title + ": " + util::first_line(r.out), Color::RedLight, 8);
  }

  void stop_server() {
#ifdef _WIN32
    run_quiet("Stop server", backend_cmd("stop"));
#else
    std::string cmd = std::string("systemctl stop ") + kService;
    if (util::run("sudo -n true").code == 0)
      run_quiet("Stop server", "sudo -n " + cmd);
    else
      run_in_terminal("Stop server", "sudo " + cmd);  // sudo minta password
#endif
  }

  // Start/restart lewat backend: script start ditulis ulang dulu (opsi llama.cpp bisa
  // berubah antar versi), lalu tunggu sampai /health siap. Kalau gagal, backend
  // menampilkan log terakhir dan petunjuk perbaikan.
  void restart_server(const std::string& title) { run_in_terminal(title, backend_cmd("restart")); }

  void load_catalog() {
    auto r = util::run(backend_cmd("catalog-tsv"));
    catalog_.clear();
    hw_ = HwInfo{};
    for (auto& l : util::lines(r.out)) {
      auto f = util::split(l, '\t');
      if (f.empty() || f[0].empty()) continue;
      if (f[0] == "#hw" && f.size() >= 6) {
        hw_ = {util::to_d(f[1]), util::to_d(f[2]), util::to_d(f[3]), util::to_d(f[4]), util::to_d(f[5]), true};
        continue;
      }
      if (f.size() < 13) continue;
      CatalogItem c;
      c.id = f[0];
      c.repo = f[1];
      c.quant = f[2];
      c.size = util::to_d(f[3]);
      c.total = util::to_d(f[4]);
      c.active = util::to_d(f[5]);
      c.ctx = int(util::to_ll(f[6]));
      c.desc = f[7];
      c.level = f[8];
      c.tps = f[9];
      c.why = f[10];
      c.have = f[11] == "1";
      c.is_active = f[12] == "1";
      catalog_.push_back(c);
    }
    catalog_loaded_ = true;
    if (catalog_.empty()) toast("Katalog tidak bisa dibaca dari backend: " + P.backend, Color::RedLight, 8);
  }

  void start_search() {
    query_ = util::hf_repo_from_text(util::clean_paste(query_));
    query_cursor_ = std::min<int>(query_cursor_, int(query_.size()));
    if (searching_ || util::trim(query_).empty()) return;
    searching_ = true;
    search_msg_ = "Mencari \"" + query_ + "\" di Hugging Face...";
    std::string q = query_;
    std::thread([this, q] {
      auto r = util::run(backend_cmd("search-tsv " + util::shq(q)));
      std::vector<SearchItem> out;
      for (auto& l : util::lines(r.out)) {
        auto f = util::split(l, '\t');
        if (f.size() >= 3 && !f[0].empty()) out.push_back({f[0], util::to_ll(f[1]), f[2] == "1"});
      }
      {
        std::lock_guard<std::mutex> g(async_mu_);
        results_ = out;
        res_.reset();
        quants_.clear();
        check_repo_.clear();
        search_msg_ = out.empty() ? (r.code == 0 ? "Tidak ada hasil." : "Gagal menghubungi Hugging Face.")
                                  : std::to_string(out.size()) + " hasil. Pilih repo lalu tekan \"Lihat kuantisasi\".";
      }
      searching_ = false;
      screen_.PostEvent(Event::Custom);
    }).detach();
  }

  void start_check() {
    std::string repo;
    {
      std::lock_guard<std::mutex> g(async_mu_);
      int i = res_.index();
      if (checking_ || results_.empty() || i < 0 || i >= int(results_.size())) return;
      repo = results_[i].id;
      quants_.clear();
    }
    checking_ = true;
    std::thread([this, repo] {
      auto r = util::run(backend_cmd("check-tsv " + util::shq(repo)));
      std::vector<QuantItem> qs;
      std::string arch, total, active;
      for (auto& l : util::lines(r.out)) {
        auto f = util::split(l, '\t');
        if (f.empty()) continue;
        if (f[0] == "#info" && f.size() >= 4) {
          arch = f[1];
          total = f[2];
          active = f[3];
        } else if (f.size() >= 5) {
          qs.push_back({f[0], f[2], f[3], f[4], util::to_d(f[1])});
        }
      }
      {
        std::lock_guard<std::mutex> g(async_mu_);
        check_repo_ = repo;
        check_arch_ = arch;
        check_total_ = total;
        check_active_ = active;
        quants_ = qs;
        qp_.reset();
        if (qs.empty()) search_msg_ = "Tidak ada file GGUF yang bisa dibaca di " + repo;
      }
      checking_ = false;
      screen_.PostEvent(Event::Custom);
    }).detach();
  }

  void start_bench() {
    if (benching_) return;
    benching_ = true;
    bench_lines_.clear();
    std::thread([this] {
      auto r = util::run(backend_cmd("bench-tsv"), true);
      std::vector<std::string> out;
      for (auto& l : util::lines(r.out)) {
        auto f = util::split(l, '\t');
        if (f.size() >= 5)
          out.push_back("Prompt " + f[1] + " token: baca " + util::fmt(util::to_d(f[2])) + " tok/s · tulis " +
                        f[3] + " token @ " + util::fmt(util::to_d(f[4])) + " tok/s");
        else if (f.size() >= 2 && f[1] == "GAGAL")
          out.push_back("Prompt ~" + f[0] + " token: gagal");
      }
      if (out.empty()) out.push_back("Benchmark gagal: " + util::first_line(r.out));
      {
        std::lock_guard<std::mutex> g(async_mu_);
        bench_lines_ = out;
      }
      benching_ = false;
      screen_.PostEvent(Event::Custom);
    }).detach();
  }

  void load_log() {
#ifdef _WIN32
    log_lines_ = util::lines(util::read_file(P.state + "\\server.log"));
    if (log_lines_.size() > 30) log_lines_.erase(log_lines_.begin(), log_lines_.end() - 30);
    if (log_lines_.empty()) log_lines_.push_back("(Log masih kosong: server belum pernah dinyalakan)");
#else
    auto r = util::run(std::string("journalctl -u ") + kService + " -n 30 --no-pager -o cat", true);
    log_lines_ = util::lines(r.out);
    if (log_lines_.empty() || r.out.find("No journal files") != std::string::npos ||
        r.out.find("not seeing messages") != std::string::npos)
      log_lines_.push_back("(Log kosong atau butuh izin: jalankan 'sudo usermod -aG adm $USER' lalu login ulang)");
#endif
    log_shown_ = true;
  }

  // --------------------------------------------------------------------------
  //  Navigasi adaptif
  // --------------------------------------------------------------------------
  bool page_visible(Page p) const {
    switch (p) {
      case WIZARD: return force_wizard_ || !st_.setup_complete();
      case DASH: return st_.has_env;
      case MODEL: return true;
      case SEARCH: return true;
      case TUNE: return st_.has_model && (st_.needs_tune() || st_.tune.has);
      case TOKEN: return st_.has_env;
      case SERVER: return st_.service_installed;
      case HELP: return true;
      default: return false;
    }
  }

  void refresh_nav() {
    visible_.clear();
    for (int i = 0; i < PAGE_COUNT; ++i)
      if (page_visible(Page(i))) visible_.push_back(Page(i));
    if (std::find(visible_.begin(), visible_.end(), page_) == visible_.end()) page_ = visible_.front();
    bool compact = term_width() < 100;
    side_entries_.clear();
    for (size_t i = 0; i < visible_.size(); ++i) {
      Page p = visible_[i];
      std::string num = std::to_string(i + 1);
      std::string lbl = compact ? std::string(kPageIcon[p]) + " " + num
                                : " " + num + " " + kPageIcon[p] + "  " + kPageLabel[p];
      if (p == WIZARD && !st_.setup_complete()) lbl += compact ? "" : "  •";
      side_entries_.push_back(lbl);
    }
    side_sel_ = int(std::find(visible_.begin(), visible_.end(), page_) - visible_.begin());
    tab_index_ = int(page_);
  }

  int term_width() const { return snapshot_w_ > 0 ? snapshot_w_ : Terminal::Size().dimx; }

  void maybe_reload() {
    auto now = std::chrono::steady_clock::now();
    if (now - last_reload_ > std::chrono::seconds(2)) {
      reload_state(st_);
      last_reload_ = now;
    }
    if (!server_ui_synced_ && st_.has_env) {
      int tb = st_.think_budget();
      think_sel_ = -1;
      for (size_t i = 0; i < think_values_.size(); ++i)
        if (think_values_[i] == tb) think_sel_ = int(i);
      if (think_sel_ < 0) {  // nilai custom dari coder.env: tampilkan juga
        think_entries_.insert(think_entries_.end() - 1, std::to_string(tb));
        think_values_.insert(think_values_.end() - 1, tb);
        think_sel_ = int(think_values_.size()) - 2;
      }
      nokey_ui_ = st_.no_key();
      int ctx = int(util::to_ll(st_.mget("CTX_SIZE", "65536")));
      ctx_sel_ = 2;
      for (size_t i = 0; i < ctx_values_.size(); ++i)
        if (ctx_values_[i] == ctx) ctx_sel_ = int(i);
      server_ui_synced_ = true;
    }
  }

  bool server_dirty() const {
    if (!st_.has_env || !st_.has_model) return false;
    bool th = st_.think_budget() != think_values_[think_sel_];
    int ctx = int(util::to_ll(st_.mget("CTX_SIZE", "65536")));
    return th || st_.no_key() != nokey_ui_ || ctx != ctx_values_[ctx_sel_];
  }

  // --------------------------------------------------------------------------
  //  Pembangunan komponen
  // --------------------------------------------------------------------------
  static void focus_visible(Component c) {
    while (c) {
      Component next = c->ActiveChild();
      if (next && !next->Focusable()) {
        next = nullptr;
        for (size_t i = 0; i < c->ChildCount() && !next; ++i)
          if (c->ChildAt(i)->Focusable()) next = c->ChildAt(i);
        if (next) c->SetActiveChild(next);
      }
      c = next;
    }
  }

  void build() {
    // ---------------- Sidebar ----------------
    auto side_opt = MenuOption::Vertical();
    side_opt.on_change = [this] {
      if (side_sel_ >= 0 && side_sel_ < int(visible_.size())) page_ = visible_[side_sel_];
    };
    side_opt.entries_option.transform = [](const EntryState& s) {
      Element e = text(s.label);
      if (s.active) e = e | bold | color(Color::Cyan);
      if (s.focused) e = e | inverted;
      return e;
    };
    auto sidebar = Menu(&side_entries_, &side_sel_, side_opt);

    // ---------------- Halaman ----------------
    Components pages(PAGE_COUNT);
    pages[WIZARD] = build_wizard();
    pages[DASH] = build_dashboard();
    pages[MODEL] = build_model();
    pages[SEARCH] = build_search();
    pages[TUNE] = build_tune();
    pages[TOKEN] = build_token();
    pages[SERVER] = build_server();
    pages[HELP] = build_help();
    auto tabs = Container::Tab(pages, &tab_index_);

    auto layout = Container::Horizontal({sidebar, tabs});

    // Setelah tombol navigasi, fokus tidak boleh berhenti di tombol yang sedang disembunyikan (Enter jadi tidak berefek).
    // Enter/Spasi tidak ikut: setelah Start ditekan, fokus tidak boleh pindah sendiri ke Stop.
    auto nav = CatchEvent(layout, [layout, tabs](Event e) {
      if (e.is_mouse() || e == Event::Custom || e == Event::Return || e == Event::Character(' ')) return false;
      layout->OnEvent(e);
      focus_visible(tabs->ActiveChild());
      return true;
    });

    auto main_view = Renderer(nav, [this, sidebar, tabs] {
      ++frame_;
      maybe_reload();
      refresh_nav();
      bool compact = term_width() < 100;
      auto side = vbox({text(compact ? " MENU" : " MENU") | bold | dim, separatorLight(), sidebar->Render() | flex,
                        separatorLight(), text(compact ? " v" + std::string(kVersion) : " llmctl v" + std::string(kVersion)) | dim}) |
                  size(WIDTH, EQUAL, compact ? 7 : 22);
      return vbox({header(), separator(), hbox({side, separator(), tabs->Render() | flex}) | flex, separator(),
                   footer()});
    });

    // ---------------- Modal konfirmasi ----------------
    auto yes = Button(" Ya, lanjutkan ", [this] {
      confirm_shown_ = false;
      if (confirm_action_) confirm_action_();
    }, ButtonOption::Border());
    auto no = Button(" Batal ", [this] { confirm_shown_ = false; }, ButtonOption::Border());
    auto modal_box = Container::Horizontal({yes, no});
    auto modal = Renderer(modal_box, [this, modal_box] {
      Elements ls;
      for (auto& l : confirm_lines_) ls.push_back(paragraph(l));
      return vbox({text(" " + confirm_title_ + " ") | bold | color(confirm_color_) | hcenter, separator(),
                   vbox(ls) | size(WIDTH, LESS_THAN, 70), separator(), modal_box->Render() | hcenter}) |
             borderDouble | color(Color::White) | clear_under | center;
    });

    auto with_modal = Modal(main_view, modal, &confirm_shown_);

    root_ = CatchEvent(with_modal, [this](Event e) {
      // Tempel: semua karakter di antara ESC[200~ dan ESC[201~ dikumpulkan, bukan dibaca sebagai tombol pintas
      if (e == Event::Special("\x1b[200~")) {
        pasting_ = true;
        paste_buf_.clear();
        return true;
      }
      if (pasting_) {
        if (e == Event::Special("\x1b[201~")) {
          pasting_ = false;
          if (!confirm_shown_) apply_paste();
          return true;
        }
        if (e.is_character()) paste_buf_ += e.character();
        else if (e == Event::Return || e == Event::Tab) paste_buf_ += ' ';
        return true;
      }
      bool typing = (input_query_ && input_query_->Focused()) || (input_token_ && input_token_->Focused());
      if (kBurstPaste && !replaying_) {
        if (e == Event::Special(kBurstEnd)) {
          burst_flush();
          return true;
        }
        if (e.is_character() && (burst_n_ > 0 || ((!typing || confirm_shown_) && e.character() != " "))) {
          burst_add(e.character());
          return true;
        }
        if (burst_n_ > 0 && (e == Event::Return || e == Event::Tab)) {  // baris baru di dalam tempelan
          burst_add(" ");
          return true;
        }
      }
      // Salin: drag mouse di atas teks, lepas tombol = tersalin
      if (e.is_mouse() && e.mouse().button == Mouse::Left) {
        if (e.mouse().motion == Mouse::Pressed) sel_text_.clear();
        if (e.mouse().motion == Mouse::Released && !sel_text_.empty()) {
          std::string t = sel_text_;
          sel_text_.clear();
          copy_text(t, "\"" + preview(t) + "\"");
        }
      }
      if (confirm_shown_) {
        if (e == Event::Escape) {
          confirm_shown_ = false;
          return true;
        }
        return false;
      }
      if (!typing) {
        if (e == Event::Character('q')) {
          screen_.Exit();
          return true;
        }
        if (e.is_character() && e.character().size() == 1 && e.character()[0] >= '1' && e.character()[0] <= '9') {
          size_t idx = size_t(e.character()[0] - '1');
          if (idx < visible_.size()) {
            page_ = visible_[idx];
            return true;
          }
        }
        if (e == Event::Character('r')) {
          reload_state(st_);
          catalog_loaded_ = false;
          toast("Data dimuat ulang");
          return true;
        }
      }
      return false;
    });
  }

  // ---------------- Header & footer ----------------
  Element header() {
    ServerSnapshot srv;
    {
      std::lock_guard<std::mutex> g(mu_);
      srv = srv_;
    }
    Element status;
    if (!st_.service_installed)
      status = badge("BELUM TERPASANG", Color::GrayLight);
    else if (srv.http_code == 200)
      status = badge("● ONLINE", Color::GreenLight);
    else if (srv.http_code == 503)
      status = hbox({badge("◌ MEMUAT MODEL", Color::YellowLight), text(" "),
                     spinner(2, size_t(frame_ / 2)) | color(Color::YellowLight)});
    else if (srv.service_state == "failed")
      status = badge("✘ GAGAL", Color::RedLight);
    else if (srv.service_active)
      status = badge("◌ STARTING", Color::YellowLight);
    else
      status = badge("○ MATI", Color::GrayLight);

    Elements parts = {text(" ⚡ llmctl ") | bold | color(Color::Cyan), text("Server LLM Lokal ") | dim, status};
    if (st_.has_model) parts.push_back(text("  ◈ " + st_.active_model) | color(Color::White));
    if (st_.has_env && term_width() >= 100)
      parts.push_back(text("  ⇄ http://" + st_.host() + ":" + std::to_string(st_.port) + "/v1") | dim);
    parts.push_back(filler());
    parts.push_back(text(clock_str() + " ") | dim);
    return hbox(parts);
  }

  Element footer() {
    std::string hint;
    switch (page_) {
      case WIZARD: hint = "↑↓ pilih langkah · → ke tombol · Enter jalankan"; break;
      case DASH: hint = "Tampilan diperbarui tiap detik · → ke tombol aksi"; break;
      case MODEL: hint = "↑↓ gerak kursor · Enter/Spasi/klik pilih [✔] · → ke tombol aksi"; break;
      case SEARCH: hint = "Ketik lalu Enter · pilih repo [✔] · pilih kuantisasi [✔] · Pasang"; break;
      case TUNE: hint = "Tuning mencoba beberapa pengaturan lalu menyimpan yang tercepat"; break;
      case TOKEN: hint = "Enter/Spasi/klik pilih token [✔] · ketik nama lalu Tambah"; break;
      case SERVER: hint = "Start/Stop/Restart · ubah thinking & konteks lalu Simpan"; break;
      case HELP: hint = "Panduan singkat & cara menyambungkan klien"; break;
      default: break;
    }
    Elements f = {text(" " + hint) | dim, filler(), text("1-9 menu · r muat ulang · q keluar ") | dim};
    Element bar = hbox(f);
    if (!toast_.empty() && std::chrono::steady_clock::now() < toast_until_)
      return vbox({hbox({text(" " + toast_ + " ") | bold | color(toast_color_)}), bar});
    return bar;
  }

  // ---------------- 1. Wizard ----------------
  Component build_wizard() {
    auto opt = MenuOption::Vertical();
    opt.entries_option.transform = [this](const EntryState& s) {
      Element e = text(s.label);
      if (s.index >= 0 && s.index < int(kSteps.size())) {
        const auto& k = kSteps[s.index].key;
        if (st_.step_done(k))
          e = e | color(Color::GreenLight);
        else if (s.index == next_step())
          e = e | color(Color::YellowLight) | bold;
        else
          e = e | dim;
      }
      if (s.focused) e = e | inverted;
      return e;
    };
    auto steps = Menu(&wiz_entries_, &wiz_sel_, opt);

    auto run_one = Button(&wiz_run_label_, [this] {
      const auto& s = kSteps[wiz_sel_];
      if (s.key == "tune") {
        run_in_terminal("Tuning GPU", backend_cmd("tune"));
      } else {
        run_in_terminal("Langkah " + std::to_string(wiz_sel_ + 1) + ": " + s.title,
                        backend_cmd("run-steps " + s.key, "ASSUME_YES=1"));
      }
    }, ButtonOption::Border());

    auto run_all = Button(&wiz_all_label_, [this] {
      auto rest = remaining_steps();
      if (rest.empty()) return;
      std::vector<std::string> ls = {"Langkah berikut akan dijalankan berurutan di terminal:"};
      std::string args;
      for (auto& k : rest) {
        for (size_t i = 0; i < kSteps.size(); ++i)
          if (kSteps[i].key == k) ls.push_back("  " + std::to_string(i + 1) + ". " + kSteps[i].title + "  (" + kSteps[i].est + ")");
        args += " " + k;
      }
#ifdef _WIN32
      ls.push_back("Windows bisa menampilkan jendela izin (UAC). Proses bisa berjalan 10-60 menit, tergantung internet.");
#else
      ls.push_back("Anda akan diminta password sudo di awal. Proses bisa berjalan 20-60 menit.");
#endif
      ask("Jalankan semua langkah tersisa?", ls, Color::YellowLight, [this, args] {
        run_in_terminal("Setup lengkap", backend_cmd("run-steps" + args, "ASSUME_YES=1"));
      });
    }, ButtonOption::Border());

    auto skip_fw = Button(" Lewati firewall ", [this] {
      std::filesystem::create_directories(P.state);
      std::ofstream(P.state + "/firewall.done") << "dilewati\n";
      reload_state(st_);
      toast("Firewall dilewati. Pastikan port 8080 tidak terbuka ke internet.", Color::YellowLight, 6);
    }, ButtonOption::Border());

    auto finish = Button(" ✔ Buka Dashboard ", [this] {
      force_wizard_ = false;
      page_ = DASH;
    }, ButtonOption::Border());

    auto buttons = Container::Horizontal({
        run_one,
        Maybe(run_all, [this] { return remaining_steps().size() > 1; }),
        Maybe(skip_fw, [this] { return kSteps[wiz_sel_].key == "firewall" && !st_.step_done("firewall"); }),
        Maybe(finish, [this] { return st_.setup_complete(); }),
    });
    auto container = Container::Horizontal({steps, buttons});

    return Renderer(container, [this, steps, buttons] {
      wiz_entries_.clear();
      for (size_t i = 0; i < kSteps.size(); ++i) {
        const auto& s = kSteps[i];
        std::string icon = st_.step_done(s.key) ? "✔" : (int(i) == next_step() ? "➤" : "○");
        wiz_entries_.push_back(" " + icon + " " + std::to_string(i + 1) + ". " + s.title);
      }
      wiz_sel_ = std::clamp(wiz_sel_, 0, int(kSteps.size()) - 1);
      const auto& s = kSteps[wiz_sel_];
      bool done = st_.step_done(s.key);
      wiz_run_label_ = done ? " ↻ Ulangi langkah ini " : " ▶ Jalankan langkah ini ";
      auto rest = remaining_steps();
      wiz_all_label_ = " ⏩ Jalankan semua sisa (" + std::to_string(rest.size()) + ") ";

      int done_n = 0;
      for (auto& x : kSteps)
        if (x.key != "tune" && st_.step_done(x.key)) ++done_n;
      int req_n = int(kSteps.size()) - 1;
      double prog = double(done_n) / req_n;

      std::string status;
      Color sc;
      if (done) {
        auto it = st_.step_info.find(s.key);
        status = "✔ Selesai" + (it != st_.step_info.end() && !it->second.empty() ? " (" + it->second + ")" : "");
        sc = Color::GreenLight;
      } else if (int(wiz_sel_) == next_step()) {
        status = "➤ Langkah berikutnya";
        sc = Color::YellowLight;
      } else {
        status = "○ Belum dijalankan";
        sc = Color::GrayLight;
      }

      auto detail = vbox({
          text("Langkah " + std::to_string(wiz_sel_ + 1) + " dari " + std::to_string(kSteps.size())) | dim,
          text(s.title) | bold | color(Color::Cyan),
          text(status) | color(sc),
          separatorLight(),
          paragraph(s.desc),
          text(""),
          kv("Perkiraan", s.est, 11),
          kv("Sifat", s.optional ? "opsional" : "wajib", 11),
          text(""),
          hint_box(s.tip),
          filler(),
      });

      Element intro = st_.setup_complete()
                          ? text("Setup sudah lengkap. Semua langkah bisa diulang kapan saja.") | color(Color::GreenLight)
                          : paragraph("Ikuti langkah dari atas ke bawah. Langkah berikutnya ditandai ➤. "
                                      "Tiap langkah menjalankan perintah di terminal, lalu kembali ke sini.") | dim;

      return vbox({
                 hbox({text(" Setup awal ") | bold, text("  " + std::to_string(done_n) + "/" + std::to_string(req_n) + " langkah wajib  ") | dim,
                       gauge(float(prog)) | color(Color::GreenLight) | flex}),
                 intro,
                 separator(),
                 hbox({steps->Render() | size(WIDTH, EQUAL, 30) | yframe, separator(), detail | flex}) | flex,
                 separator(),
                 buttons->Render(),
             }) |
             flex;
    });
  }

  int next_step() const {
    for (size_t i = 0; i < kSteps.size(); ++i)
      if (!st_.step_done(kSteps[i].key)) return int(i);
    return -1;
  }

  std::vector<std::string> remaining_steps() const {
    std::vector<std::string> r;
    for (auto& s : kSteps)
      if (s.key != "tune" && !st_.step_done(s.key)) r.push_back(s.key);
    return r;
  }

  // ---------------- 2. Dashboard ----------------
  Component build_dashboard() {
    auto bench = Button(" ⏱ Benchmark ", [this] { start_bench(); }, ButtonOption::Border());
    auto restart = Button(" ↻ Restart server ", [this] { restart_server("Restart server"); },
                          ButtonOption::Border());
    auto tune = Button(" ⚙ Buka Tuning ", [this] { page_ = TUNE; }, ButtonOption::Border());
    auto buttons = Container::Horizontal({
        Maybe(bench, [this] { return st_.has_model && !benching_; }),
        Maybe(restart, [this] { return st_.service_installed; }),
        Maybe(tune, [this] { return st_.needs_tune() && !st_.tune.has; }),
    });

    return Renderer(buttons, [this, buttons] {
      SysSnapshot s;
      ServerSnapshot v;
      std::deque<double> hg, hv, hc, ht;
      {
        std::lock_guard<std::mutex> g(mu_);
        s = sys_;
        v = srv_;
        hg = h_gpu_;
        hv = h_vram_;
        hc = h_cpu_;
        ht = h_tps_;
      }
      bool wide = term_width() >= 120;
      int spark_w = wide ? 40 : 30;

      // --- Server
      std::string state_txt = v.http_code == 200 ? "Online, siap menerima request"
                              : v.http_code == 503 ? "Sedang memuat model ke memori"
                              : v.service_state == "failed" ? "Service gagal, lihat log di menu Server"
                              : v.service_active ? "Service jalan, menunggu respons"
                                                 : "Mati";
      std::string tuning = st_.mget("MODEL_KIND") == "moe" ? "n-cpu-moe " + st_.mget("N_CPU_MOE")
                                                             : "ngl " + st_.mget("NGL");
      double maxt = 1;
      for (double x : ht) maxt = std::max(maxt, x);
      auto server = window(text(" Server ") | bold, vbox({
          kv("Status", text(state_txt) | color(v.http_code == 200 ? Color::GreenLight : Color::YellowLight)),
          kv("Model", st_.has_model ? st_.active_model + " (" + st_.mget("MODEL_KIND") + ", " + tuning + ")" : "-"),
          kv("Konteks", st_.mget("CTX_SIZE", "-") + " token · thinking " + st_.think_desc()),
          kv("Endpoint", "http://" + st_.host() + ":" + std::to_string(st_.port) + "/v1"),
          separatorLight(),
          kv("Sedang proses", util::fmt(v.req_processing, 0) + " request" + (v.req_deferred > 0 ? " (+" + util::fmt(v.req_deferred, 0) + " antre)" : "")),
          kv("Tulis (10 dtk)", text(util::fmt(v.live_gen_tps) + " tok/s") | bold | color(Color::Cyan)),
          kv("Rata-rata", "baca " + util::fmt(v.prompt_tps_avg) + " · tulis " + util::fmt(v.gen_tps_avg) + " tok/s"),
          kv("Token total", "masuk " + util::human_count(v.prompt_total) + " · keluar " + util::human_count(v.gen_total)),
          kv("Throughput", sparkline(ht, maxt, spark_w, Color::Cyan)),
      }));

      // --- GPU
      Element gpu;
      if (s.gpu_found) {
        double vr = s.vram_total_mb > 0 ? s.vram_used_mb / s.vram_total_mb : 0;
        Elements info;
        if (s.gpu_temp >= 0) info.push_back(text("🌡 " + util::fmt(s.gpu_temp, 0) + "°C  ") | color(s.gpu_temp > 85 ? Color::RedLight : Color::White));
        if (s.gpu_power_w >= 0) info.push_back(text("⚡ " + util::fmt(s.gpu_power_w, 0) + " W  "));
        if (s.gpu_fan_rpm >= 0) info.push_back(text("✇ " + util::fmt(s.gpu_fan_rpm, 0) + " rpm  "));
        if (s.gpu_fan_pct >= 0) info.push_back(text("✇ " + util::fmt(s.gpu_fan_pct, 0) + "%  "));
        if (s.gpu_sclk_mhz >= 0) info.push_back(text("⏲ " + util::fmt(s.gpu_sclk_mhz, 0) + " MHz"));
        gpu = window(text(" GPU (" + (s.gpu_name.empty() ? "amdgpu" : s.gpu_name) + ") ") | bold, vbox({
            meter("VRAM", vr, util::fmt(s.vram_used_mb / 1024, 1) + "/" + util::fmt(s.vram_total_mb / 1024, 1) + " GiB"),
            meter("Beban", std::max(0.0, s.gpu_busy) / 100.0, util::fmt(std::max(0.0, s.gpu_busy), 0) + "%"),
            kv(kSharedMem, util::fmt(s.gtt_used_mb, 0) + " MB" + std::string(s.gtt_used_mb > 1024 ? "  (meluap ke RAM)" : ""), 9),
            hbox(info),
            separatorLight(),
            kv("Beban", sparkline(hg, 100, spark_w, Color::GreenLight), 9),
            kv("VRAM", sparkline(hv, 100, spark_w, Color::Magenta), 9),
        }));
      } else {
#ifdef _WIN32
        const char* none = "GPU tidak terdeteksi. Perbarui driver GPU; tanpa GPU, model berjalan di CPU.";
#else
        const char* none = "GPU AMD tidak terdeteksi di /sys/class/drm. Pastikan driver amdgpu aktif.";
#endif
        gpu = window(text(" GPU ") | bold, paragraph(none) | color(Color::YellowLight));
      }

      // --- CPU & RAM
      double rr = s.ram_total_gib > 0 ? s.ram_used_gib / s.ram_total_gib : 0;
      Elements cpu_info;
      if (s.load1 >= 0) cpu_info.push_back(text("Load " + util::fmt(s.load1, 2) + "  "));
      if (s.cpu_temp >= 0) cpu_info.push_back(text("🌡 " + util::fmt(s.cpu_temp, 0) + "°C") | color(s.cpu_temp > 90 ? Color::RedLight : Color::White));
      auto cpu = window(text(" CPU & RAM ") | bold, vbox({
          meter("CPU", s.cpu_pct / 100.0, util::fmt(s.cpu_pct, 0) + "%"),
          meter("RAM", rr, util::fmt(s.ram_used_gib, 1) + "/" + util::fmt(s.ram_total_gib, 1) + " GiB"),
          kv("Swap", util::fmt(s.swap_used_gib, 1) + "/" + util::fmt(s.swap_total_gib, 1) + " GiB", 9),
          kv("Disk", util::fmt(s.disk_free_gib, 0) + " GiB kosong", 9),
          hbox(cpu_info),
          separatorLight(),
          kv("CPU", sparkline(hc, 100, spark_w, Color::YellowLight), 9),
      }));

      // --- Peringatan (hanya muncul kalau ada)
      std::vector<std::pair<std::string, Color>> alerts;
      if (st_.service_installed && v.service_state == "failed")
        alerts.push_back({"Service gagal start. Buka menu Server → Lihat log.", Color::RedLight});
      if (s.gpu_found && s.vram_total_mb > 0 && s.vram_used_mb / s.vram_total_mb > 0.97 && s.gtt_used_mb > 1024)
        alerts.push_back({"VRAM penuh dan meluap ke RAM (" + std::string(kSharedMem) + " " + util::fmt(s.gtt_used_mb, 0) + " MB). Jalankan Tuning atau naikkan n-cpu-moe.", Color::RedLight});
      if (s.swap_used_gib > 1.0)
        alerts.push_back({"Swap terpakai " + util::fmt(s.swap_used_gib, 1) + " GiB: model mungkin terlalu besar, server bisa sangat lambat.", Color::YellowLight});
      if (s.gpu_temp > 85) alerts.push_back({"Suhu GPU tinggi (" + util::fmt(s.gpu_temp, 0) + "°C). Cek airflow casing.", Color::YellowLight});
      if (s.cpu_temp > 90) alerts.push_back({"Suhu CPU tinggi (" + util::fmt(s.cpu_temp, 0) + "°C). Cek cooler.", Color::YellowLight});
      if (s.disk_free_gib > 0 && s.disk_free_gib < 10) alerts.push_back({"Disk tinggal " + util::fmt(s.disk_free_gib, 0) + " GiB.", Color::YellowLight});
      if (hw_.ok && hw_.mts > 0 && hw_.mts < 3000)
        alerts.push_back({"RAM berjalan di " + util::fmt(hw_.mts, 0) + " MT/s. Aktifkan XMP di BIOS supaya lebih cepat.", Color::YellowLight});
      if (st_.needs_tune() && !st_.tune.has)
        alerts.push_back({"Model aktif belum di-tuning. Tuning biasanya menambah kecepatan.", Color::Cyan});
      if (!st_.service_installed) alerts.push_back({"Server belum terpasang. Selesaikan menu Setup awal.", Color::Cyan});

      Elements body;
      if (!alerts.empty()) {
        Elements al;
        for (auto& [t, c] : alerts) al.push_back(hbox({text(c == Color::RedLight ? " ✘ " : (c == Color::Cyan ? " ℹ " : " ⚠ ")) | color(c), paragraph(t) | color(c)}));
        body.push_back(window(text(" Perhatian ") | bold, vbox(al)));
      }
      auto minw = size(WIDTH, GREATER_THAN, 34);
      if (wide)
        body.push_back(hbox({server | minw | flex, gpu | minw | flex, cpu | minw | flex}));
      else
        body.push_back(vbox({server, hbox({gpu | minw | flex, cpu | minw | flex})}));

      Elements bench_el;
      if (benching_) bench_el.push_back(hbox({spinner(5, size_t(frame_)), text(" Mengukur kecepatan (sekitar 1 menit)...")}) | color(Color::Cyan));
      {
        std::lock_guard<std::mutex> g(async_mu_);
        for (auto& l : bench_lines_) bench_el.push_back(text(" ⏱ " + l) | color(Color::Cyan));
      }
      if (!bench_el.empty()) body.push_back(vbox(bench_el));
      body.push_back(filler());
      body.push_back(buttons->Render());
      return vbox(body) | flex;
    });
  }

  // ---------------- 3. Model ----------------
  Component build_model() {
    auto list = make_picklist(
        &cat_,
        [this](int i) { return i >= 0 && i < int(catalog_.size()) ? level_color(catalog_[i].level) : Color::White; },
        [this] {
          int i = cat_.index();
          if (i >= 0 && i < int(catalog_.size())) {
            cat_pick_id_ = catalog_[i].id;
            toast("Dipilih: " + cat_pick_id_ + "  → tekan → lalu pilih tombol aksi", Color::Cyan, 4);
          }
        });

    auto activate = Button(" ▶ Aktifkan model ini ", [this] {
      auto c = cur_model();
      if (c.id.empty()) return;
      run_in_terminal("Aktifkan " + c.id, backend_cmd("model use " + util::shq(c.id), "ASSUME_YES=1"));
    }, ButtonOption::Border());

    auto download = Button(&cat_dl_label_, [this] {
      auto c = cur_model();
      if (c.id.empty()) return;
      auto go = [this, c] {
        run_in_terminal("Unduh & aktifkan " + c.id, backend_cmd("model use " + util::shq(c.id), "ASSUME_YES=1"));
      };
      if (c.level == "SEDANG")
        ask("Model berstatus SEDANG", {c.id + " bisa jalan di PC ini, tapi: " + c.why + ".", "Ukuran unduhan sekitar " + util::fmt(c.size) + " GiB. Lanjutkan?"},
            Color::YellowLight, go);
      else
        ask("Unduh model?", {c.id + " (" + util::fmt(c.size) + " GiB) akan diunduh lalu diaktifkan.", "Server akan restart dengan model ini."},
            Color::GreenLight, go);
    }, ButtonOption::Border());

    auto force = Button(" ⚠ Paksa pasang (berisiko) ", [this] {
      auto c = cur_model();
      if (c.id.empty()) return;
      ask("PERINGATAN: model BAHAYA", {c.id + ": " + c.why + ".", "Server bisa sangat lambat, memakai swap, atau crash. Disk dan RAM bisa penuh.",
           "Yakin tetap memasang?"}, Color::RedLight, [this, c] {
            run_in_terminal("Paksa pasang " + c.id, backend_cmd("model use " + util::shq(c.id), "ASSUME_YES=1 FORCE=1"));
          });
    }, ButtonOption::Border());

    auto remove = Button(" 🗑 Hapus file model ", [this] {
      auto c = cur_model();
      if (c.id.empty()) return;
      ask("Hapus file model?", {"File " + c.id + " (" + util::fmt(c.size) + " GiB) akan dihapus dari disk.", "Bisa diunduh ulang kapan saja."},
          Color::YellowLight, [this, c] {
            run_in_terminal("Hapus " + c.id, backend_cmd("model remove " + util::shq(c.id), "ASSUME_YES=1"));
          });
    }, ButtonOption::Border());

    auto unpick = Button(" ✕ Batal pilih ", [this] {
      cat_.reset();
      cat_pick_id_.clear();
    }, ButtonOption::Border());
    auto reload = Button(" ↻ Hitung ulang rating ", [this] { catalog_loaded_ = false; }, ButtonOption::Border());

    auto ready = [this] { return st_.llama_built && st_.has_env; };
    auto buttons = Container::Horizontal({
        Maybe(activate, [this, ready] { auto c = cur_model(); return ready() && !c.id.empty() && c.have && !c.is_active; }),
        Maybe(download, [this, ready] { auto c = cur_model(); return ready() && !c.id.empty() && !c.have && c.level != "BAHAYA"; }),
        Maybe(force, [this, ready] { auto c = cur_model(); return ready() && !c.id.empty() && !c.have && c.level == "BAHAYA"; }),
        Maybe(remove, [this] { auto c = cur_model(); return !c.id.empty() && c.have && !c.is_active; }),
        Maybe(unpick, [this] { return cat_.index() >= 0; }),
        reload,
    });
    auto container = Container::Horizontal({list, buttons});

    return Renderer(container, [this, list, buttons] {
      if (!catalog_loaded_) {
        load_catalog();
        int idx = -1;
        for (size_t i = 0; i < catalog_.size(); ++i)
          if (!cat_pick_id_.empty() && catalog_[i].id == cat_pick_id_) idx = int(i);
        if (idx < 0 && !cat_pick_init_)
          for (size_t i = 0; i < catalog_.size(); ++i)
            if (catalog_[i].is_active) idx = int(i);
        cat_.set(idx);
        if (idx >= 0) cat_pick_id_ = catalog_[idx].id;
        cat_pick_init_ = true;
      }
      cat_.entries.clear();
      for (auto& c : catalog_) {
        std::string mark = c.is_active ? "★" : (c.have ? "✚" : " ");
        // ID panjang (model custom) dipotong supaya tidak menempel ke kolom rating
        std::string id = c.id.size() > 19 ? c.id.substr(0, 18) + "…" : c.id;
        cat_.entries.push_back(mark + " " + util::pad(id, 20) + util::pad(c.level, 7));
      }
      cat_.process([this] {
        int i = cat_.index();
        if (i >= 0 && i < int(catalog_.size())) cat_pick_id_ = catalog_[i].id;
      });
      auto c = cur_model();
      cat_dl_label_ = " ⬇ Unduh & aktifkan (~" + util::fmt(c.size) + " GiB) ";

      Element hw = hw_.ok ? text("PC ini: VRAM " + util::fmt(hw_.vram) + " GiB · RAM " + util::fmt(hw_.ram) + " GiB @ " +
                                 util::fmt(hw_.mts, 0) + " MT/s · disk kosong " + util::fmt(hw_.disk, 0) + " GiB") | dim
                          : text("Hardware belum terbaca") | dim;

      // posisi kursor (berbeda dengan pilihan)
      std::string cursor_id;
      if (cat_.cursor >= 0 && cat_.cursor < int(catalog_.size())) cursor_id = catalog_[cat_.cursor].id;

      Element detail;
      if (catalog_.empty()) {
        detail = paragraph("Katalog tidak tersedia. Pastikan backend ada di " + P.backend);
      } else if (c.id.empty()) {
        detail = vbox({
            text("Belum ada model yang dipilih") | bold | color(Color::YellowLight),
            separatorLight(),
            paragraph("Gerakkan kursor dengan ↑ ↓, lalu tekan Enter atau Spasi (atau klik) untuk memilih. "
                      "Model yang dipilih ditandai [✔] dan tidak berubah walau kursor dipindah."),
            text(""),
            cursor_id.empty() ? text("") : kv("Kursor di", cursor_id, 12),
        });
      } else {
        std::string type = c.active > 0 ? "MoE " + util::fmt(c.total, 0) + "B, aktif " + util::fmt(c.active, 1) + "B"
                                        : "Dense " + util::fmt(c.total, 1) + "B";
        std::string status = c.is_active ? "★ Sedang aktif" : (c.have ? "✚ Sudah diunduh" : "Belum diunduh");
        Elements d = {
            hbox({text("[✔] ") | bold | color(Color::GreenLight), text(c.id) | bold | color(Color::Cyan)}),
            paragraph(c.desc),
            separatorLight(),
            kv("Rating", hbox({badge(c.level, level_color(c.level)), text(c.tps == "-" ? "  kecepatan tidak dihitung" : "  ~" + c.tps + " tok/s")}), 12),
            kv("Alasan", paragraph(c.why), 12),
            kv("Status", status, 12),
            kv("Ukuran", "~" + util::fmt(c.size) + " GiB (" + c.quant + ")", 12),
            kv("Tipe", type, 12),
            kv("Konteks", std::to_string(c.ctx) + " token", 12),
            kv("Sumber", c.repo, 12),
        };
        if (!cursor_id.empty() && cursor_id != c.id)
          d.push_back(text("Kursor di " + cursor_id + " · tekan Enter/Spasi untuk mengganti pilihan") | dim);
        if (!st_.llama_built || !st_.has_env)
          d.push_back(hint_box("Selesaikan Setup awal dulu (sampai langkah konfigurasi) sebelum memasang model."));
        else if (c.level == "BAHAYA" && !c.have)
          d.push_back(hint_box("Model BAHAYA tidak disarankan untuk PC ini. Tombol paksa tersedia kalau Anda tetap ingin mencoba."));
        else if (c.is_active)
          d.push_back(hint_box("Model ini sedang aktif. Pilih model lain untuk mengganti."));
        else
          d.push_back(hint_box("Tekan → untuk pindah ke tombol aksi di bawah, lalu Enter."));
        detail = vbox(d);
      }

      Element legend = hbox({text(" [✔] dipilih  ★ aktif  ✚ terunduh   ") | dim, badge("AMAN", Color::GreenLight), text(" lega  ") | dim,
                             badge("SEDANG", Color::YellowLight), text(" mepet/lambat  ") | dim, badge("BAHAYA", Color::RedLight),
                             text(" tidak muat") | dim});
      return vbox({
                 hbox({text(" Model ") | bold, text("  "), hw}),
                 legend,
                 separator(),
                 hbox({list->Render() | size(WIDTH, EQUAL, 35) | yframe | vscroll_indicator, separator(), detail | flex}) | flex,
                 separator(),
                 buttons->Render(),
             }) |
             flex;
    });
  }

  CatalogItem cur_model() const {
    int i = cat_.index();
    if (i < 0 || i >= int(catalog_.size())) return {};
    return catalog_[i];
  }

  // ---------------- 4. Cari model ----------------
  Component build_search() {
    InputOption iopt;
    iopt.multiline = false;
    iopt.on_enter = [this] { start_search(); };
    iopt.cursor_position = &query_cursor_;
    input_query_ = Input(&query_, "contoh: qwen coder, gemma 4, deepseek", iopt);
    auto btn_search = Button(" ⌕ Cari ", [this] { start_search(); }, ButtonOption::Border());

    // memilih repo langsung memuat daftar kuantisasinya
    auto rlist = make_picklist(
        &res_,
        [this](int i) { return i >= 0 && i < int(results_.size()) && results_[i].trusted ? Color::GreenLight : Color::White; },
        [this] { start_check(); });

    auto qlist = make_picklist(
        &qp_, [this](int i) { return i >= 0 && i < int(quants_.size()) ? level_color(quants_[i].level) : Color::White; }, nullptr);

    auto btn_install = Button(" ⬇ Pasang kuantisasi ini ", [this] {
      QuantItem q;
      std::string repo;
      bool trusted = false;
      {
        std::lock_guard<std::mutex> g(async_mu_);
        int i = qp_.index();
        if (i < 0 || i >= int(quants_.size())) return;
        q = quants_[i];
        repo = check_repo_;
        for (auto& r : results_)
          if (r.id == repo) trusted = r.trusted;
      }
      std::vector<std::string> ls = {repo + " · " + q.name + " (" + util::fmt(q.size) + " GiB)", "Rating: " + q.level + " — " + q.why};
      if (!trusted) ls.push_back("⚠ Uploader tidak ada di daftar terpercaya. Pastikan Anda yakin dengan sumbernya.");
      std::string env = "ASSUME_YES=1";
      Color c = Color::GreenLight;
      if (q.level == "BAHAYA") {
        env += " FORCE=1";
        c = Color::RedLight;
        ls.push_back("Model ini BAHAYA untuk PC ini: bisa sangat lambat, swap, atau crash.");
      } else if (q.level == "SEDANG") {
        c = Color::YellowLight;
      }
      ls.push_back("Model akan diunduh lalu diaktifkan. Lanjutkan?");
      ask("Pasang model dari Hugging Face?", ls, c, [this, repo, q, env] {
        run_in_terminal("Pasang " + repo, backend_cmd("model use-hf " + util::shq(repo) + " " + util::shq(q.name), env));
      });
    }, ButtonOption::Border());

    auto left = Container::Vertical({
        Container::Horizontal({input_query_, btn_search}),
        rlist,
    });
    auto right = Container::Vertical({
        Maybe(qlist, [this] { return !quants_.empty(); }),
        Maybe(btn_install, [this] { return qp_.index() >= 0 && st_.llama_built && st_.has_env; }),
    });
    auto container = Container::Horizontal({left, right});

    return Renderer(container, [this, rlist, qlist, btn_install, btn_search] {
      // proses pilihan dulu (bisa memicu start_check yang mengunci async_mu_)
      res_.process([this] { start_check(); });
      qp_.process(nullptr);

      std::lock_guard<std::mutex> g(async_mu_);
      res_.entries.clear();
      for (auto& r : results_)
        res_.entries.push_back(std::string(r.trusted ? "✔ " : "  ") + util::pad(r.id.size() > 46 ? r.id.substr(0, 45) + "…" : r.id, 47) +
                               util::human_count(double(r.downloads)));
      qp_.entries.clear();
      for (auto& q : quants_) {
        bool rec = q.name == "Q4_K_M" || q.name == "UD-Q4_K_M";
        qp_.entries.push_back(util::pad(q.name, 13) + util::pad(util::fmt(q.size) + " GiB", 10) + util::pad(q.level, 7) +
                              util::pad("~" + q.tps + " t/s", 10) + (rec ? "★ disarankan" : ""));
      }

      Elements left_el = {
          hbox({text(" Kata kunci: ") | dim, input_query_->Render() | border | flex, btn_search->Render()}),
          text(" " + std::string(kPasteKey) + " = tempel (juga link HF) · drag = salin") | dim,
      };
      if (searching_) left_el.push_back(hbox({spinner(5, size_t(frame_)), text(" " + search_msg_)}) | color(Color::Cyan));
      else if (!search_msg_.empty()) left_el.push_back(text(" " + search_msg_) | dim);
      if (!results_.empty()) {
        left_el.push_back(text(" ↑↓ gerak · Enter/Spasi/klik pilih repo [✔] → kuantisasi muncul di kanan") | dim);
        left_el.push_back(rlist->Render() | yframe | vscroll_indicator | flex);
      } else {
        left_el.push_back(paragraph("Cari model GGUF di Hugging Face. Hasil diurutkan menurut jumlah download. "
                                    "✔ hijau = uploader terpercaya (unsloth, ggml-org, bartowski, dll).") | dim);
        left_el.push_back(filler());
      }

      Elements right_el;
      if (checking_) {
        right_el.push_back(hbox({spinner(5, size_t(frame_)), text(" Membaca daftar file & menghitung rating...")}) | color(Color::Cyan));
      } else if (!quants_.empty()) {
        std::string type = check_active_ == "0" ? "dense " + check_total_ + "B" : "MoE " + check_total_ + "B, aktif ~" + check_active_ + "B";
        right_el.push_back(text(check_repo_) | bold | color(Color::Cyan));
        right_el.push_back(text("Arsitektur " + check_arch_ + " · " + type) | dim);
        right_el.push_back(text("Pilih satu kuantisasi dengan Enter/Spasi/klik") | dim);
        right_el.push_back(separatorLight());
        right_el.push_back(qlist->Render() | yframe | vscroll_indicator | flex);
        right_el.push_back(separatorLight());
        int qi = qp_.index();
        if (qi >= 0 && qi < int(quants_.size())) {
          auto q = quants_[qi];
          right_el.push_back(kv("Dipilih", hbox({text("[✔] " + q.name + "  ") | bold | color(Color::GreenLight), badge(q.level, level_color(q.level))}), 9));
          right_el.push_back(kv("Alasan", paragraph(q.why), 9));
          if (st_.llama_built && st_.has_env) right_el.push_back(btn_install->Render());
        } else {
          right_el.push_back(hint_box("Q4_K_M / UD-Q4_K_M (★) biasanya titik seimbang kualitas vs ukuran. Hindari repo \"uncensored\" dari uploader tak dikenal."));
        }
      } else {
        right_el.push_back(paragraph("Pilih repo di kiri (Enter/Spasi/klik). Daftar kuantisasi beserta ukuran "
                                     "dan rating AMAN/SEDANG/BAHAYA untuk PC ini akan muncul di sini.") | dim);
      }

      return vbox({
                 text(" Cari model ") | bold,
                 separator(),
                 hbox({vbox(left_el) | flex, separator(), vbox(right_el) | size(WIDTH, GREATER_THAN, 48) | flex}) | flex,
             }) |
             flex;
    });
  }

  // ---------------- 5. Tuning ----------------
  Component build_tune() {
    auto start = Button(" ▶ Mulai tuning ", [this] {
      ask("Mulai tuning?", {"Server akan dimatikan sementara selama 15-40 menit.",
                            "Beberapa pengaturan dicoba satu per satu, lalu yang tercepat disimpan otomatis."},
          Color::YellowLight, [this] { run_in_terminal("Tuning GPU", backend_cmd("tune")); });
    }, ButtonOption::Border());
    auto buttons = Container::Horizontal({Maybe(start, [this] { return st_.has_model && st_.needs_tune(); })});

    return Renderer(buttons, [this, buttons] {
      bool moe = st_.mget("MODEL_KIND") == "moe";
      std::string param = moe ? "N_CPU_MOE" : "NGL";
      std::string cur = st_.mget(param, "-");
      Elements body = {
          text(" Tuning GPU ") | bold,
          separator(),
          kv("Model", st_.active_model + " (" + st_.mget("MODEL_KIND") + ", " + st_.mget("BLOCK_COUNT") + " layer)"),
          kv("Parameter", param + " = " + cur),
          paragraph(moe ? "Model MoE: N_CPU_MOE menentukan berapa layer yang expert-nya disimpan di RAM. Makin kecil, makin banyak di GPU dan makin cepat, sampai VRAM habis."
                        : "Model dense: NGL menentukan berapa layer yang dimuat ke GPU. Makin besar makin cepat, sampai VRAM habis.") | dim,
          separatorLight(),
      };
      if (!st_.needs_tune()) body.push_back(text("✔ Model ini sudah muat penuh di GPU. Tuning tidak diperlukan.") | color(Color::GreenLight));
      const auto& t = st_.tune;
      if (t.has) {
        body.push_back(text("Hasil tuning terakhir" + (t.date.empty() ? "" : " (" + t.date + ")")) | bold);
        double maxg = 1;
        for (auto& r : t.rows) maxg = std::max(maxg, r.gps);
        body.push_back(hbox({text(util::pad(param, 11)) | dim, text(util::pad("VRAM", 10)) | dim, text(util::pad("baca t/s", 10)) | dim,
                             text(util::pad("tulis t/s", 10)) | dim, text("grafik kecepatan tulis") | dim}));
        for (auto& r : t.rows) {
          bool best = r.v == t.best_v;
          Element row = hbox({text(util::pad((best ? "★ " : "  ") + r.v, 11)), text(util::pad(util::fmt(r.peak, 0) + " MB", 10)),
                              text(util::pad(util::fmt(r.pps), 10)), text(util::pad(util::fmt(r.gps), 10)),
                              r.status == "OK" ? gauge(float(r.gps / maxg)) | color(best ? Color::GreenLight : Color::Cyan) | flex
                                               : text("GAGAL (VRAM penuh)") | color(Color::RedLight)});
          body.push_back(best ? row | bold : row);
        }
        if (!t.best_v.empty())
          body.push_back(text("Terbaik: " + param + "=" + t.best_v + " → tulis " + util::fmt(t.best_gps) + " tok/s, baca " + util::fmt(t.best_pps) + " tok/s") | color(Color::GreenLight));
      } else if (st_.needs_tune()) {
        body.push_back(hint_box("Belum pernah di-tuning. Biasanya tuning menaikkan kecepatan 10-40% dibanding nilai awal."));
      }
      body.push_back(filler());
      body.push_back(buttons->Render());
      return vbox(body) | flex;
    });
  }

  // ---------------- 6. Token ----------------
  Component build_token() {
    auto list = make_picklist(&tok_, [](int) { return Color::White; }, [this] { reveal_ = false; });
    InputOption iopt;
    iopt.multiline = false;
    input_token_ = Input(&new_token_, "nama, mis. dosen-budi", iopt);
    auto add = Button(" ✚ Tambah token ", [this] {
      std::string n = util::trim(new_token_);
      bool ok = !n.empty() && std::all_of(n.begin(), n.end(), [](char c) { return std::isalnum((unsigned char)c) || c == '.' || c == '_' || c == '-'; });
      if (!ok) {
        toast("Nama token hanya boleh huruf, angka, titik, garis bawah, dan strip.", Color::RedLight);
        return;
      }
      new_token_.clear();
      run_in_terminal("Tambah token " + n, backend_cmd("token add " + util::shq(n)));
    }, ButtonOption::Border());
    auto revoke = Button(" ✘ Cabut token yang dipilih ", [this] {
      int i = tok_.index();
      if (i < 0 || i >= int(st_.tokens.size())) return;
      auto t = st_.tokens[i];
      ask("Cabut token '" + t.name + "'?", {"Klien yang memakai token ini tidak bisa mengakses server lagi.", "Server akan restart."},
          Color::YellowLight, [this, t] {
            tok_.reset();
            run_in_terminal("Cabut token " + t.name, backend_cmd("token revoke " + util::shq(t.name)));
          });
    }, ButtonOption::Border());
    auto reveal = Button(" 👁 Tampilkan / sembunyikan kunci ", [this] { reveal_ = !reveal_; }, ButtonOption::Border());
    auto copy_key = Button(" 📋 Salin kunci ", [this] {
      int i = tok_.index();
      if (i < 0 || i >= int(st_.tokens.size())) return;
      copy_text(st_.tokens[i].key, "kunci token " + st_.tokens[i].name);
    }, ButtonOption::Border());

    auto has_pick = [this] { return tok_.index() >= 0; };
    auto container = Container::Vertical({
        list,
        Container::Horizontal({Maybe(copy_key, has_pick), Maybe(reveal, has_pick), Maybe(revoke, [this, has_pick] { return has_pick() && st_.tokens.size() > 1; })}),
        Container::Horizontal({input_token_, add}),
    });

    return Renderer(container, [this, list, add, revoke, reveal, copy_key] {
      tok_.entries.clear();
      for (auto& t : st_.tokens) tok_.entries.push_back(util::pad(t.name, 18) + util::pad(mask_key(t.key), 22) + t.date);
      tok_.process([this] { reveal_ = false; });
      int i = tok_.index();
      Elements sel;
      Elements act;
      if (i >= 0 && i < int(st_.tokens.size())) {
        auto& t = st_.tokens[i];
        sel.push_back(kv("Dipilih", text("[✔] " + t.name) | bold | color(Color::GreenLight), 10));
        sel.push_back(kv("Kunci", reveal_ ? text(t.key) | color(Color::YellowLight) : text(mask_key(t.key)), 10));
        if (reveal_) sel.push_back(text("Tutup tampilan kunci setelah disalin. Bagikan lewat jalur aman.") | dim);
        act.push_back(copy_key->Render());
        act.push_back(reveal->Render());
        if (st_.tokens.size() > 1) act.push_back(revoke->Render());
      } else {
        sel.push_back(text("Pilih token dengan Enter/Spasi/klik untuk melihat kunci atau mencabutnya.") | dim);
      }
      return vbox({
                 text(" Token API ") | bold,
                 paragraph("Setiap pengguna atau aplikasi bisa punya token sendiri. Token dipakai sebagai API key di Cline, Aider, OpenCode, dll. "
                           "Mencabut satu token tidak mengganggu pengguna lain.") | dim,
                 st_.no_key() ? paragraph("⚠ Mode tanpa API key aktif (menu Server): token tidak dipakai, server hanya bisa diakses dari komputer ini.") |
                                    color(Color::YellowLight)
                              : text(""),
                 separator(),
                 hbox({text("      "), text(util::pad("NAMA", 18)) | dim, text(util::pad("KUNCI", 22)) | dim, text("DIBUAT") | dim}),
                 st_.tokens.empty() ? text("   (belum ada token)") | dim : list->Render() | yframe | size(HEIGHT, LESS_THAN, 12),
                 separatorLight(),
                 vbox(sel),
                 hbox(act),
                 separatorLight(),
                 hbox({text(" Token baru: ") | dim, input_token_->Render() | border | size(WIDTH, EQUAL, 30), add->Render()}),
                 filler(),
             }) |
             flex;
    });
  }

  // ---------------- 7. Server ----------------
  Component build_server() {
    auto start = Button(" ▶ Start ", [this] { restart_server("Start server"); }, ButtonOption::Border());
    auto stop = Button(" ⏹ Stop ", [this] { stop_server(); }, ButtonOption::Border());
    auto restart = Button(" ↻ Restart ", [this] { restart_server("Restart server"); }, ButtonOption::Border());
    auto think = Toggle(&think_entries_, &think_sel_);
    auto nokey = Checkbox(" Tanpa API key (hanya dari komputer ini; aplikasi di Docker tidak bisa tersambung)", &nokey_ui_);
    auto ctx = Toggle(&ctx_entries_, &ctx_sel_);
    auto save = Button(" 💾 Simpan & restart ", [this] {
      int tb = think_values_[think_sel_];
      util::set_env_value(P.env, "THINKING", tb == 0 ? "0" : "1");
      util::set_env_value(P.env, "THINKING_BUDGET", std::to_string(tb > 0 ? tb : -1));
      util::set_env_value(P.env, "NO_API_KEY", nokey_ui_ ? "1" : "0");
      util::set_env_value(P.models_conf + "/" + st_.active_model + ".env", "CTX_SIZE", std::to_string(ctx_values_[ctx_sel_]));
      reload_state(st_);
      restart_server("Simpan pengaturan & restart");
    }, ButtonOption::Border());
    auto log = Button(" ☰ Lihat log ", [this] { load_log(); }, ButtonOption::Border());
    auto hide_log = Button(" Tutup log ", [this] { log_shown_ = false; }, ButtonOption::Border());
    auto update = Button(" ⬆ Update llama.cpp ", [this] {
#ifdef _WIN32
      const char* how = "Rilis terbaru llama.cpp diunduh dari GitHub (30-800 MB, tergantung GPU).";
#else
      const char* how = "Source llama.cpp ditarik dari GitHub lalu di-compile ulang (5-15 menit).";
#endif
      ask("Update llama.cpp?", {how, "Server restart setelah selesai."},
          Color::YellowLight, [this] { run_in_terminal("Update llama.cpp", backend_cmd("update")); });
    }, ButtonOption::Border());
    auto rerun = Button(" ◆ Tampilkan Setup awal ", [this] {
      force_wizard_ = true;
      page_ = WIZARD;
    }, ButtonOption::Border());

    auto container = Container::Vertical({
        Container::Horizontal({
            Maybe(start, [this] { std::lock_guard<std::mutex> g(mu_); return !srv_.service_active; }),
            Maybe(stop, [this] { std::lock_guard<std::mutex> g(mu_); return srv_.service_active; }),
            Maybe(restart, [this] { std::lock_guard<std::mutex> g(mu_); return srv_.service_active; }),
        }),
        Maybe(think, [this] { return st_.has_model; }),
        Maybe(nokey, [this] { return st_.has_model; }),
        Maybe(ctx, [this] { return st_.has_model; }),
        Container::Horizontal({
            Maybe(save, [this] { return server_dirty(); }),
            Maybe(log, [this] { return !log_shown_; }),
            Maybe(hide_log, [this] { return log_shown_; }),
            update,
            Maybe(rerun, [this] { return !force_wizard_ && st_.setup_complete(); }),
        }),
    });

    return Renderer(container, [this, container, start, stop, restart, think, nokey, ctx, save, log, hide_log, update, rerun] {
      ServerSnapshot v;
      {
        std::lock_guard<std::mutex> g(mu_);
        v = srv_;
      }
      Elements ctl;
      if (!v.service_active) ctl.push_back(start->Render());
      if (v.service_active) {
        ctl.push_back(stop->Render());
        ctl.push_back(restart->Render());
      }
      Elements act;
      if (server_dirty()) act.push_back(save->Render() | color(Color::YellowLight));
      act.push_back(log_shown_ ? hide_log->Render() : log->Render());
      act.push_back(update->Render());
      if (!force_wizard_ && st_.setup_complete()) act.push_back(rerun->Render());

      Elements body = {
          text(" Server ") | bold,
          separator(),
          kv("Service", v.service_state, 12),
          kv("HTTP", v.http_code == 0 ? "tidak merespons" : std::to_string(v.http_code) + (v.http_code == 200 ? " (sehat)" : v.http_code == 503 ? " (memuat model)" : ""), 12),
          kv("Port", std::to_string(st_.port) + " · thread " + st_.get("THREADS", "8") + " · batch " + st_.get("BATCH", "2048") + "/" + st_.get("UBATCH", "512"), 12),
          kv("Konfigurasi", P.env, 12),
          hbox(ctl),
          separatorLight(),
      };
      if (st_.has_model) {
        body.push_back(text("Pengaturan model aktif") | bold);
        body.push_back(hbox({text(" Thinking: ") | dim, think->Render(), text("  token berpikir") | dim}));
        body.push_back(paragraph("Thinking = model menalar dulu sebelum menjawab: lebih tepat untuk soal sulit, tapi lebih lambat. "
                                 "Batas terlalu kecil (di bawah ~512) memotong penalaran di tengah dan jarang membantu.") | dim);
        body.push_back(nokey->Render());
        body.push_back(hbox({text(" Panjang konteks: ") | dim, ctx->Render(), text("  token") | dim}));
        body.push_back(paragraph("Konteks lebih panjang = bisa membaca lebih banyak kode sekaligus, tapi butuh lebih banyak memori dan prompt lebih lama diproses.") | dim);
        if (server_dirty()) body.push_back(text("● Ada perubahan yang belum disimpan") | color(Color::YellowLight));
        body.push_back(separatorLight());
      }
      body.push_back(hbox(act));
      if (log_shown_) {
        Elements ll;
        for (auto& l : log_lines_) ll.push_back(text(l));
        body.push_back(window(text(kLogTitle) | bold, vbox(ll) | yframe | size(HEIGHT, LESS_THAN, 16)));
      }
      body.push_back(filler());
      return vbox(body) | flex;
    });
  }

  // ---------------- 8. Bantuan ----------------
  Component build_help() {
    return Renderer([this] {
      std::string base = "http://" + st_.host() + ":" + std::to_string(st_.port) + "/v1";
      std::string model = st_.active_model.empty() ? "qwen3.6-35b" : st_.active_model;
      auto section = [](const std::string& t) { return text(t) | bold | color(Color::Cyan); };
      auto line = [](const std::string& t) { return text("  " + t); };
      return vbox({
                 text(" Bantuan ") | bold,
                 separator(),
                 section("Navigasi"),
                 line("↑ ↓ gerak kursor · Enter / Spasi / klik = pilih [✔] (terkunci, tidak ikut kursor)"),
                 line("← → pindah antara menu kiri, daftar, dan tombol · Enter pada tombol = jalankan"),
                 line("Tab / Shift+Tab pindah fokus · 1-9 lompat ke menu · r muat ulang · q keluar · Esc tutup dialog"),
                 text(""),
                 section("Salin & tempel"),
                 line("Tempel  : " + std::string(kPasteKey) + " (atau klik kanan > Paste). Di mana pun, teks masuk ke kolom Cari model"),
                 line("          (di menu Token: ke nama token). Link huggingface.co otomatis jadi nama repo lalu dicari."),
                 line("Salin   : drag mouse di atas teks lalu lepas = tersalin. Kunci token: tombol 📋 Salin kunci."),
                 line("Cadangan: tahan Shift saat drag lalu Ctrl+Shift+C (seleksi bawaan terminal)."),
                 text(""),
                 section("Menyambungkan klien"),
                 line("Base URL : " + base),
                 line(st_.no_key() ? "API key  : tidak perlu (mode tanpa key; kalau klien wajib diisi, tulis apa saja)"
                                   : "API key  : token dari menu Token (tampilkan kunci di sana)"),
                 line("Model ID : " + model),
                 line("Cline    : Provider OpenAI Compatible, isi Base URL, API key, Model ID, context window " + st_.mget("CTX_SIZE", "65536")),
                 line("Aider    : OPENAI_API_BASE=" + base + " OPENAI_API_KEY=" + std::string(st_.no_key() ? "x" : "<token>") + " aider --model openai/" + model),
                 line("Web UI   : http://" + st_.host() + ":" + std::to_string(st_.port) + " di browser"),
                 text(""),
                 section("Perintah CLI (bisa dari direktori mana saja)"),
                 line("llmctl                    buka tampilan ini"),
                 line("llmctl model list         katalog + rating di terminal biasa"),
                 line("llmctl model use          ganti model (pilih nomor dari daftar)"),
#ifdef _WIN32
                 line("llmctl start | stop | restart | status | autostart on|off"),
                 line("llmctl tune | bench | usage | update"),
#else
                 line("llmctl tune | bench | status | restart | usage | update"),
#endif
                 line("llmctl token add <nama>   buat token baru · token revoke (pilih nomor)"),
                 text(""),
                 section("Arti rating"),
                 hbox({text("  "), badge("AMAN", Color::GreenLight), text(" muat dengan lega dan cukup cepat (≥ 10 tok/s)")}),
                 hbox({text("  "), badge("SEDANG", Color::YellowLight), text(" jalan, tapi RAM mepet atau lambat. Perlu konfirmasi")}),
                 hbox({text("  "), badge("BAHAYA", Color::RedLight), text(" tidak muat / disk kurang / terlalu lambat. Ditolak kecuali dipaksa")}),
                 text(""),
                 text("  Backend: " + P.backend) | dim,
                 filler(),
             }) |
             flex;
    });
  }
};

// ============================================================================
//  main
// ============================================================================
static void print_help() {
  std::cout << "llmctl " << kVersion << " - pengelola server LLM lokal (llama.cpp)\n\n"
            << "Pemakaian:\n"
            << "  llmctl                 buka antarmuka interaktif (TUI)\n"
            << "  llmctl <perintah>      jalankan perintah backend langsung, misalnya:\n"
            << "      install | model list | model use <id> | model search <kata>\n"
            << "      tune | bench | status | restart | usage | update | token list|add|revoke|show\n"
#ifdef _WIN32
            << "      start | stop | serve | autostart on|off|status\n"
#endif
            << "  llmctl --version       tampilkan versi\n";
}

#ifdef _WIN32
struct ConsoleGuard {  // kembalikan code page dan mode konsol pengguna saat keluar
  ConsoleGuard() { win::prepare_console(); }
  ~ConsoleGuard() { win::restore_console(); }
};
#endif

int main(int argc, char** argv) {
#ifdef _WIN32
  ConsoleGuard console;
#endif
  init_paths(argv[0]);

  if (argc > 1) {
    std::string a = argv[1];
    if (a == "--version" || a == "-v") {
      std::cout << "llmctl " << kVersion << "\nbackend: " << P.backend << "\n";
      return 0;
    }
    if (a == "--help" || a == "-h") {
      print_help();
      return 0;
    }
    if (a == "--snapshot") {  // render satu halaman ke stdout (untuk pengujian)
      int page = argc > 2 ? std::atoi(argv[2]) : 1;
      int w = argc > 3 ? std::atoi(argv[3]) : 130, h = argc > 4 ? std::atoi(argv[4]) : 40;
      auto screen = ScreenInteractive::Fullscreen();
      App app(screen);
      app.set_snapshot_width(w);
      app.set_page(Page(std::clamp(page, 0, int(PAGE_COUNT) - 1)));
      app.prime_monitor();
      auto comp = app.root();
      auto scr = Screen::Create(Dimension::Fixed(w), Dimension::Fixed(h));
      Render(scr, comp->Render());
      Render(scr, comp->Render());  // render kedua: navigasi sudah tersinkron
      // tombol simulasi (pengujian): d=bawah u=atas l=kiri r=kanan e=Enter s=Spasi t=Tab
      std::string keys = argc > 5 ? argv[5] : "";
      for (char k : keys) {
        Event ev = k == 'd' ? Event::ArrowDown : k == 'u' ? Event::ArrowUp : k == 'l' ? Event::ArrowLeft
                 : k == 'r' ? Event::ArrowRight : k == 'e' ? Event::Return : k == 't' ? Event::Tab
                 : Event::Character(' ');
        comp->OnEvent(ev);
        Render(scr, comp->Render());
      }
      scr = Screen::Create(Dimension::Fixed(w), Dimension::Fixed(h));
      Render(scr, comp->Render());
      std::cout << scr.ToString() << "\n";
      return 0;
    }
    // Teruskan ke backend shell
    if (!util::exists(P.backend)) {
      std::cerr << "Backend tidak ditemukan: " << P.backend << "\n";
      return 1;
    }
#ifdef _WIN32
    std::string rest;
    for (int i = 1; i < argc; ++i) rest += (i > 1 ? " " : "") + util::shq(argv[i]);
    return win::run_tty(backend_cmd(rest));
#else
    setenv("LLMCTL_NAME", "llmctl", 1);
    std::vector<char*> args;
    std::string bash = "bash";
    args.push_back(bash.data());
    args.push_back(P.backend.data());
    for (int i = 1; i < argc; ++i) args.push_back(argv[i]);
    args.push_back(nullptr);
    execvp("bash", args.data());
    std::perror("execvp");
    return 1;
#endif
  }

#ifdef _WIN32
  bool tty = win::is_terminal();
  if (tty) win::tui_mode(true);
#else
  bool tty = isatty(STDIN_FILENO) && isatty(STDOUT_FILENO);
#endif
  if (!tty) {
    std::cerr << "llmctl butuh terminal interaktif. Untuk mode skrip gunakan: llmctl <perintah>\n";
#ifdef _WIN32
    std::cerr << "Di Git Bash / MSYS2 jalankan: winpty llmctl (atau pakai Windows Terminal, PowerShell, cmd).\n";
#endif
    return 1;
  }

  auto screen = ScreenInteractive::Fullscreen();
  App app(screen);
  app.start_monitor();
  std::fputs("\033[?2004h", stdout);  // bracketed paste: teks tempel ditandai, tidak dianggap tombol pintas
  std::fflush(stdout);
  screen.Loop(app.root());
  std::fputs("\033[?2004l", stdout);
  std::fflush(stdout);
  app.stop_monitor();
  return 0;
}
