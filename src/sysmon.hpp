// sysmon.hpp - pembacaan CPU, RAM, GPU (Linux: sysfs amdgpu; Windows: win_platform) dan status llama-server
#pragma once

#include <chrono>
#include <deque>
#include <string>
#include <vector>

#include "util.hpp"

struct SysSnapshot {
  // CPU & RAM
  double cpu_pct = 0;
  double cpu_temp = -1;
  double load1 = -1;  // -1 = tidak tersedia (Windows)
  double ram_used_gib = 0, ram_total_gib = 0;
  double swap_used_gib = 0, swap_total_gib = 0;
  // GPU
  bool gpu_found = false;
  std::string gpu_name;
  double vram_used_mb = 0, vram_total_mb = 0;
  double gtt_used_mb = 0;
  double gpu_busy = -1;
  double gpu_temp = -1;
  double gpu_power_w = -1;
  double gpu_fan_rpm = -1;
  double gpu_fan_pct = -1;
  double gpu_sclk_mhz = -1;
  // Disk
  double disk_free_gib = 0;
};

struct ServerSnapshot {
  bool service_active = false;
  std::string service_state = "unknown";
  int http_code = 0;          // 200 sehat, 503 sedang memuat, 0 tidak merespons
  bool metrics_ok = false;
  double prompt_total = 0;    // token input sejak start
  double gen_total = 0;       // token output sejak start
  double prompt_tps_avg = 0;  // rata-rata baca
  double gen_tps_avg = 0;     // rata-rata tulis
  double req_processing = 0;
  double req_deferred = 0;
  double live_gen_tps = 0;    // kecepatan tulis permintaan yang selesai 10 detik terakhir
};

class SysMon {
 public:
#ifndef _WIN32
  SysMon() { find_paths(); }
#endif

  SysSnapshot sample() {
    SysSnapshot s;
    read_cpu(s);
    read_mem(s);
    read_gpu(s);
    read_disk(s);
    return s;
  }

 private:
  unsigned long long prev_idle_ = 0, prev_total_ = 0;

  void update_cpu_pct(SysSnapshot& s, unsigned long long idle, unsigned long long total) {
    if (prev_total_ > 0 && total > prev_total_) {
      double dt = double(total - prev_total_);
      double di = double(idle - prev_idle_);
      s.cpu_pct = std::clamp(100.0 * (1.0 - di / dt), 0.0, 100.0);
    }
    prev_idle_ = idle;
    prev_total_ = total;
  }

#ifdef _WIN32
  void read_cpu(SysSnapshot& s) {
    unsigned long long idle = 0, total = 0;
    if (win::cpu_times(idle, total)) update_cpu_pct(s, idle, total);
  }

  void read_mem(SysSnapshot& s) {
    auto m = win::memory();
    s.ram_used_gib = m.ram_used_gib;
    s.ram_total_gib = m.ram_total_gib;
    s.swap_used_gib = m.swap_used_gib;
    s.swap_total_gib = m.swap_total_gib;
  }

  void read_gpu(SysSnapshot& s) {
    auto g = win::gpu();
    s.gpu_found = g.found;
    s.gpu_name = g.name;
    s.vram_used_mb = g.vram_used_mb;
    s.vram_total_mb = g.vram_total_mb;
    s.gtt_used_mb = g.shared_used_mb;
    s.gpu_busy = g.busy;
    s.gpu_temp = g.temp;
    s.gpu_power_w = g.power_w;
    s.gpu_fan_pct = g.fan_pct;
    s.gpu_sclk_mhz = g.clock_mhz;
  }
#else
  std::string gpu_dev_;     // /sys/class/drm/cardN/device
  std::string gpu_hwmon_;   // .../device/hwmon/hwmonM
  std::string cpu_hwmon_;   // /sys/class/hwmon/hwmonK (k10temp)

  void find_paths() {
    namespace fs = std::filesystem;
    std::error_code ec;
    for (int i = 0; i < 8; ++i) {
      std::string d = "/sys/class/drm/card" + std::to_string(i) + "/device";
      if (util::exists(d + "/mem_info_vram_total") &&
          util::trim(util::read_file(d + "/vendor")) == "0x1002") {
        gpu_dev_ = d;
        break;
      }
    }
    if (!gpu_dev_.empty() && util::exists(gpu_dev_ + "/hwmon")) {
      for (auto& e : fs::directory_iterator(gpu_dev_ + "/hwmon", ec)) {
        gpu_hwmon_ = e.path().string();
        break;
      }
    }
    if (util::exists("/sys/class/hwmon")) {
      for (auto& e : fs::directory_iterator("/sys/class/hwmon", ec)) {
        std::string n = util::trim(util::read_file(e.path().string() + "/name"));
        if (n == "k10temp" || n == "zenpower" || n == "coretemp") {
          cpu_hwmon_ = e.path().string();
          break;
        }
      }
    }
  }

  static double read_num(const std::string& p, double def = -1) {
    std::string v = util::trim(util::read_file(p));
    return v.empty() ? def : util::to_d(v, def);
  }

  void read_cpu(SysSnapshot& s) {
    std::string l = util::first_line(util::read_file("/proc/stat"));
    std::stringstream ss(l);
    std::string cpu;
    unsigned long long v[10] = {0};
    ss >> cpu;
    for (auto& x : v) ss >> x;
    unsigned long long idle = v[3] + v[4];
    unsigned long long total = 0;
    for (int i = 0; i < 8; ++i) total += v[i];
    update_cpu_pct(s, idle, total);
    s.load1 = util::to_d(util::read_file("/proc/loadavg"), 0);
    if (!cpu_hwmon_.empty()) {
      double t = read_num(cpu_hwmon_ + "/temp1_input");
      if (t > 0) s.cpu_temp = t / 1000.0;
    }
  }

  void read_mem(SysSnapshot& s) {
    double total = 0, avail = 0, stotal = 0, sfree = 0;
    for (auto& l : util::lines(util::read_file("/proc/meminfo"))) {
      std::stringstream ss(l);
      std::string k;
      double v = 0;
      ss >> k >> v;
      if (k == "MemTotal:") total = v;
      else if (k == "MemAvailable:") avail = v;
      else if (k == "SwapTotal:") stotal = v;
      else if (k == "SwapFree:") sfree = v;
    }
    const double gib = 1024.0 * 1024.0;
    s.ram_total_gib = total / gib;
    s.ram_used_gib = (total - avail) / gib;
    s.swap_total_gib = stotal / gib;
    s.swap_used_gib = (stotal - sfree) / gib;
  }

  void read_gpu(SysSnapshot& s) {
    if (gpu_dev_.empty()) return;
    s.gpu_found = true;
    const double mb = 1024.0 * 1024.0;
    s.vram_total_mb = read_num(gpu_dev_ + "/mem_info_vram_total", 0) / mb;
    s.vram_used_mb = read_num(gpu_dev_ + "/mem_info_vram_used", 0) / mb;
    s.gtt_used_mb = read_num(gpu_dev_ + "/mem_info_gtt_used", 0) / mb;
    s.gpu_busy = read_num(gpu_dev_ + "/gpu_busy_percent");
    if (!gpu_hwmon_.empty()) {
      double t = read_num(gpu_hwmon_ + "/temp1_input");
      if (t > 0) s.gpu_temp = t / 1000.0;
      double p = read_num(gpu_hwmon_ + "/power1_average");
      if (p < 0) p = read_num(gpu_hwmon_ + "/power1_input");
      if (p >= 0) s.gpu_power_w = p / 1e6;
      s.gpu_fan_rpm = read_num(gpu_hwmon_ + "/fan1_input");
    }
    for (auto& l : util::lines(util::read_file(gpu_dev_ + "/pp_dpm_sclk"))) {
      if (l.find('*') != std::string::npos) {
        auto c = l.find(':');
        if (c != std::string::npos) s.gpu_sclk_mhz = util::to_d(util::trim(l.substr(c + 1)), -1);
      }
    }
  }
#endif

  void read_disk(SysSnapshot& s) {
    std::error_code ec;
    auto sp = std::filesystem::space(util::home(), ec);
    if (!ec) s.disk_free_gib = double(sp.available) / (1024.0 * 1024.0 * 1024.0);
  }
};

class ServerMon {
 public:
  // service: nama unit systemd (Linux) atau file PID server (Windows)
  ServerSnapshot sample(int port, const std::string& key_file, const std::string& service) {
    ServerSnapshot s;
#ifdef _WIN32
    s.service_state = win::server_state(service);
    std::string ignored;
    s.http_code = win::http_get(port, "/health", "", 1000, ignored);
#else
    s.service_state = util::first_line(util::run("systemctl is-active " + service).out);
    if (s.service_state.empty()) s.service_state = "unknown";
    std::string base = "http://127.0.0.1:" + std::to_string(port);
    s.http_code = int(util::to_ll(util::run("curl -s -o /dev/null -w '%{http_code}' --max-time 1 " + base + "/health").out, 0));
#endif
    s.service_active = (s.service_state == "active");
    double gen_sec = 0;

    if (s.http_code == 200) {
      std::string key = util::first_line(util::read_file(key_file));
      util::CmdResult m;
#ifdef _WIN32
      m.code = win::http_get(port, "/metrics", key, 2000, m.out) == 200 ? 0 : 1;
#else
      m = util::run("curl -sf --max-time 2 -H " + util::shq("Authorization: Bearer " + key) + " " + base + "/metrics");
#endif
      if (m.code == 0 && !m.out.empty()) {
        s.metrics_ok = true;
        // Rata-rata dihitung dari total kumulatif. Gauge prompt_tokens_seconds /
        // predicted_tokens_seconds direset tiap /metrics dibaca, jadi hampir selalu 0.
        double prompt_sec = 0;
        for (auto& l : util::lines(m.out)) {
          if (l.empty() || l[0] == '#') continue;
          auto sp = l.rfind(' ');
          if (sp == std::string::npos) continue;
          std::string k = l.substr(0, sp);
          double v = util::to_d(l.substr(sp + 1), 0);
          if (k == "llamacpp:prompt_tokens_total") s.prompt_total = v;
          else if (k == "llamacpp:tokens_predicted_total") s.gen_total = v;
          else if (k == "llamacpp:prompt_seconds_total") prompt_sec = v;
          else if (k == "llamacpp:tokens_predicted_seconds_total") gen_sec = v;
          else if (k == "llamacpp:requests_processing") s.req_processing = v;
          else if (k == "llamacpp:requests_deferred") s.req_deferred = v;
        }
        if (prompt_sec > 0) s.prompt_tps_avg = s.prompt_total / prompt_sec;
        if (gen_sec > 0) s.gen_tps_avg = s.gen_total / gen_sec;
      }
    }

    // Kecepatan tulis dari permintaan yang selesai dalam 10 detik terakhir. Penghitung token baru naik saat
    // permintaan selesai, jadi dibagi waktu tulis dari server, bukan jarak antar-sampel. /metrics bisa gagal
    // sesaat ketika server sibuk; riwayat hanya dibuang kalau server mati atau baru dinyalakan ulang.
    if (s.metrics_ok) {
      auto now = std::chrono::steady_clock::now();
      if (!hist_.empty() && s.gen_total < hist_.back().tokens) hist_.clear();
      hist_.push_back({now, s.gen_total, gen_sec});
      while (hist_.size() > 2 && now - hist_[1].time > std::chrono::seconds(10)) hist_.pop_front();
      double dt = hist_.back().seconds - hist_.front().seconds;
      if (dt > 0) s.live_gen_tps = (hist_.back().tokens - hist_.front().tokens) / dt;
    } else if (s.http_code != 200) {
      hist_.clear();
    }
    return s;
  }

 private:
  struct GenSample {
    std::chrono::steady_clock::time_point time;
    double tokens, seconds;
  };
  std::deque<GenSample> hist_;
};
