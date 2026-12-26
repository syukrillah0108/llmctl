// util.hpp - fungsi bantu umum untuk llmctl
#pragma once

#ifdef _WIN32
#include "win_platform.hpp"
#else
#include <sys/wait.h>
#include <unistd.h>
#endif

#include <algorithm>
#include <array>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <map>
#include <sstream>
#include <string>
#include <vector>

namespace util {

namespace fs = std::filesystem;

inline std::string home() {
#ifdef _WIN32
  return win::home();
#else
  const char* h = std::getenv("HOME");
  return h ? h : "/root";
#endif
}

inline bool exists(const std::string& p) {
  std::error_code ec;
  return fs::exists(p, ec);
}

inline std::string read_file(const std::string& p) {
  std::ifstream f(p);
  if (!f) return "";
  std::stringstream ss;
  ss << f.rdbuf();
  return ss.str();
}

inline std::string trim(const std::string& s) {
  size_t a = s.find_first_not_of(" \t\r\n");
  if (a == std::string::npos) return "";
  size_t b = s.find_last_not_of(" \t\r\n");
  return s.substr(a, b - a + 1);
}

inline std::vector<std::string> split(const std::string& s, char sep) {
  std::vector<std::string> out;
  std::string cur;
  for (char c : s) {
    if (c == sep) {
      out.push_back(cur);
      cur.clear();
    } else {
      cur += c;
    }
  }
  out.push_back(cur);
  return out;
}

inline std::vector<std::string> lines(const std::string& s) {
  std::vector<std::string> out;
  std::stringstream ss(s);
  std::string l;
  while (std::getline(ss, l)) {
    if (!l.empty() && l.back() == '\r') l.pop_back();
    out.push_back(l);
  }
  return out;
}

inline double to_d(const std::string& s, double def = 0) {
  try {
    size_t idx = 0;
    double v = std::stod(s, &idx);
    return idx > 0 ? v : def;
  } catch (...) {
    return def;
  }
}

inline long long to_ll(const std::string& s, long long def = 0) {
  try {
    return std::stoll(trim(s));
  } catch (...) {
    return def;
  }
}

// Kutip aman untuk shell: 'isi' dengan ' di-escape.
// Di Windows perintah dijalankan langsung (tanpa cmd.exe), jadi cukup aturan kutip CreateProcess.
inline std::string shq(const std::string& s) {
#ifdef _WIN32
  return win::quote_arg(s);
#else
  std::string r = "'";
  for (char c : s) {
    if (c == '\'')
      r += "'\\''";
    else
      r += c;
  }
  return r + "'";
#endif
}

struct CmdResult {
  int code = -1;
  std::string out;
};

// Jalankan perintah dan ambil stdout. stderr ikut kalau merge_stderr, selain itu dibuang.
inline CmdResult run(const std::string& cmd, bool merge_stderr = false) {
  CmdResult r;
#ifdef _WIN32
  r.code = win::run_capture(cmd, merge_stderr, r.out);
  return r;
#else
  FILE* p = popen((cmd + (merge_stderr ? " 2>&1" : " 2>/dev/null")).c_str(), "r");
  if (!p) return r;
  std::array<char, 4096> buf{};
  size_t n;
  while ((n = fread(buf.data(), 1, buf.size(), p)) > 0) r.out.append(buf.data(), n);
  int st = pclose(p);
  r.code = WIFEXITED(st) ? WEXITSTATUS(st) : -1;
  return r;
#endif
}

// Baca file KEY=VALUE (format .env sederhana)
inline std::map<std::string, std::string> read_env(const std::string& path) {
  std::map<std::string, std::string> m;
  for (auto& raw : lines(read_file(path))) {
    std::string l = trim(raw);
    if (l.empty() || l[0] == '#') continue;
    auto eq = l.find('=');
    if (eq == std::string::npos) continue;
    std::string k = trim(l.substr(0, eq));
    std::string v = trim(l.substr(eq + 1));
    if (v.size() >= 2 && ((v.front() == '"' && v.back() == '"') || (v.front() == '\'' && v.back() == '\'')))
      v = v.substr(1, v.size() - 2);
    m[k] = v;
  }
  return m;
}

// Ganti / tambah satu KEY=VALUE di file .env, baris lain dipertahankan
inline bool set_env_value(const std::string& path, const std::string& key, const std::string& value) {
  auto ls = lines(read_file(path));
  bool found = false;
  for (auto& l : ls) {
    if (l.rfind(key + "=", 0) == 0) {
      l = key + "=" + value;
      found = true;
    }
  }
  if (!found) ls.push_back(key + "=" + value);
  std::ofstream f(path, std::ios::trunc | std::ios::binary);  // binary: selalu LF, juga di Windows
  if (!f) return false;
  for (auto& l : ls) f << l << "\n";
  return true;
}

inline std::string fmt(double v, int prec = 1) {
  char b[64];
  std::snprintf(b, sizeof b, "%.*f", prec, v);
  return b;
}

inline std::string pad(const std::string& s, size_t w) {
  // hitung lebar kasar (UTF-8: hitung byte awal karakter)
  size_t len = 0;
  for (unsigned char c : s)
    if ((c & 0xC0) != 0x80) ++len;
  if (len >= w) return s;
  return s + std::string(w - len, ' ');
}

inline std::string human_count(double v) {
  if (v >= 1e9) return fmt(v / 1e9, 2) + " M";   // miliar
  if (v >= 1e6) return fmt(v / 1e6, 2) + " jt";  // juta
  if (v >= 1e3) return fmt(v / 1e3, 1) + " rb";  // ribu
  return fmt(v, 0);
}

inline std::string first_line(const std::string& s) {
  auto p = s.find('\n');
  return trim(p == std::string::npos ? s : s.substr(0, p));
}

// ---------------------------------------------------------------- salin & tempel

// Teks hasil tempel: baris baru/tab jadi spasi, spasi ganda dirapatkan, ujung dipangkas.
inline std::string clean_paste(const std::string& in) {
  std::string out;
  bool space = false;
  for (char c : in) {
    if (c == '\r' || c == '\n' || c == '\t' || c == ' ') {
      space = true;
      continue;
    }
    if (static_cast<unsigned char>(c) < 0x20) continue;  // karakter kontrol lain dibuang
    if (space && !out.empty()) out += ' ';
    space = false;
    out += c;
  }
  return out;
}

// "https://huggingface.co/Qwen/Qwen2.5-Coder-3B-Instruct-GGUF/tree/main" -> "Qwen/Qwen2.5-Coder-3B-Instruct-GGUF".
// Teks yang bukan URL Hugging Face dikembalikan apa adanya.
inline std::string hf_repo_from_text(const std::string& in) {
  std::string s = trim(in);
  auto p = s.find("huggingface.co/");
  if (p == std::string::npos) return s;
  s = s.substr(p + std::string("huggingface.co/").size());
  auto cut = s.find_first_of("?# ");
  if (cut != std::string::npos) s = s.substr(0, cut);
  auto a = s.find('/');
  if (a == std::string::npos) return s;
  auto b = s.find('/', a + 1);
  return b == std::string::npos ? s : s.substr(0, b);
}

inline std::string base64(const std::string& in) {
  static const char* tbl = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  std::string out;
  size_t i = 0;
  for (; i + 2 < in.size(); i += 3) {
    unsigned v = (unsigned char)in[i] << 16 | (unsigned char)in[i + 1] << 8 | (unsigned char)in[i + 2];
    out += tbl[v >> 18 & 63];
    out += tbl[v >> 12 & 63];
    out += tbl[v >> 6 & 63];
    out += tbl[v & 63];
  }
  if (i + 1 == in.size()) {
    unsigned v = (unsigned char)in[i] << 16;
    out += tbl[v >> 18 & 63];
    out += tbl[v >> 12 & 63];
    out += "==";
  } else if (i + 2 == in.size()) {
    unsigned v = (unsigned char)in[i] << 16 | (unsigned char)in[i + 1] << 8;
    out += tbl[v >> 18 & 63];
    out += tbl[v >> 12 & 63];
    out += tbl[v >> 6 & 63];
    out += '=';
  }
  return out;
}

#ifndef _WIN32
inline bool has_command(const std::string& name) {
  return run("command -v " + name + " >/dev/null").code == 0;
}
#endif

// Salin ke clipboard. Alat clipboard desktop dipakai kalau ada (wl-copy, xclip, xsel);
// OSC 52 selalu dikirim ke terminal (juga jalan lewat SSH di terminal yang mendukungnya).
// Kembalian: nama alat yang dipakai, atau "" kalau hanya OSC 52.
inline std::string copy_to_clipboard(const std::string& text) {
#ifdef _WIN32
  if (win::set_clipboard(text)) return "Windows";
#endif
  std::string used;
#ifndef _WIN32
  struct Tool { const char* env; const char* name; const char* cmd; };
  const Tool tools[] = {
      {"WAYLAND_DISPLAY", "wl-copy", "wl-copy 2>/dev/null"},
      {"DISPLAY", "xclip", "xclip -selection clipboard 2>/dev/null"},
      {"DISPLAY", "xsel", "xsel --clipboard --input 2>/dev/null"},
  };
  for (auto& t : tools) {
    if (!std::getenv(t.env) || !has_command(t.name)) continue;
    if (FILE* f = popen(t.cmd, "w")) {
      std::fwrite(text.data(), 1, text.size(), f);
      if (pclose(f) == 0) {
        used = t.name;
        break;
      }
    }
  }
#endif
  std::fputs(("\033]52;c;" + base64(text) + "\a").c_str(), stdout);
  std::fflush(stdout);
  return used;
}

}  // namespace util
