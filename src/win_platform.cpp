// win_platform.cpp - implementasi khusus Windows untuk llmctl
#ifdef _WIN32

#include "win_platform.hpp"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef UNICODE
#define UNICODE
#endif
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>

#include <dxgi.h>
#include <iphlpapi.h>
#include <pdh.h>
#include <pdhmsg.h>
#include <psapi.h>
#include <fcntl.h>
#include <io.h>
#include <winhttp.h>
#include <wtsapi32.h>

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <type_traits>
#include <utility>
#include <vector>

namespace win {
namespace {

std::wstring widen(const std::string& s) {
  if (s.empty()) return L"";
  int n = MultiByteToWideChar(CP_UTF8, 0, s.data(), int(s.size()), nullptr, 0);
  std::wstring w(size_t(n), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, s.data(), int(s.size()), w.data(), n);
  return w;
}

std::string narrow(const std::wstring& w) {
  if (w.empty()) return "";
  int n = WideCharToMultiByte(CP_UTF8, 0, w.data(), int(w.size()), nullptr, 0, nullptr, nullptr);
  std::string s(size_t(n), '\0');
  WideCharToMultiByte(CP_UTF8, 0, w.data(), int(w.size()), s.data(), n, nullptr, nullptr);
  return s;
}

ULONGLONG u64(const FILETIME& t) { return (ULONGLONG(t.dwHighDateTime) << 32) | t.dwLowDateTime; }

struct Handle {
  HANDLE h = nullptr;
  Handle() = default;
  explicit Handle(HANDLE x) : h(x) {}
  Handle(const Handle&) = delete;
  Handle& operator=(const Handle&) = delete;
  ~Handle() { close(); }
  void close() {
    if (h && h != INVALID_HANDLE_VALUE) CloseHandle(h);
    h = nullptr;
  }
};

// Ctrl+C selama proses anak berjalan: biarkan anak yang menanganinya, llmctl tetap hidup.
// (SetConsoleCtrlHandler(NULL, TRUE) tidak dipakai karena diwariskan ke proses anak.)
BOOL WINAPI ignore_ctrl(DWORD type) { return type == CTRL_C_EVENT || type == CTRL_BREAK_EVENT; }

}  // namespace

std::string home() {
  wchar_t buf[MAX_PATH * 4];
  DWORD n = GetEnvironmentVariableW(L"USERPROFILE", buf, DWORD(std::size(buf)));
  return n > 0 && n < std::size(buf) ? narrow(std::wstring(buf, n)) : "C:\\";
}

std::string exe_path() {
  std::vector<wchar_t> buf(32768);
  DWORD n = GetModuleFileNameW(nullptr, buf.data(), DWORD(buf.size()));
  return narrow(std::wstring(buf.data(), n));
}

std::string powershell() {
  wchar_t dir[MAX_PATH];
  UINT n = GetSystemDirectoryW(dir, MAX_PATH);
  std::wstring p = std::wstring(dir, n) + L"\\WindowsPowerShell\\v1.0\\powershell.exe";
  return GetFileAttributesW(p.c_str()) != INVALID_FILE_ATTRIBUTES ? narrow(p) : "powershell.exe";
}

std::string quote_arg(const std::string& s) {
  if (!s.empty() && s.find_first_of(" \t\n\v\"") == std::string::npos) return s;
  std::string r = "\"";
  size_t slashes = 0;
  for (char c : s) {
    if (c == '\\') {
      ++slashes;
      continue;
    }
    // garis miring terbalik hanya digandakan kalau diikuti tanda kutip
    r.append(c == '"' ? slashes * 2 + 1 : slashes, '\\');
    slashes = 0;
    r += c;
  }
  r.append(slashes * 2, '\\');
  return r + "\"";
}

int run_capture(const std::string& cmdline, bool merge_stderr, std::string& out) {
  SECURITY_ATTRIBUTES sa{sizeof sa, nullptr, TRUE};
  Handle rd, wr;
  if (!CreatePipe(&rd.h, &wr.h, &sa, 0)) return -1;
  SetHandleInformation(rd.h, HANDLE_FLAG_INHERIT, 0);
  Handle nul(CreateFileW(L"NUL", GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &sa, OPEN_EXISTING, 0, nullptr));

  // Hanya tiga handle ini yang diwariskan. Tanpa daftar ini, dua proses yang dimulai bersamaan dari thread
  // berbeda bisa saling mewarisi pipe dan pembacaan menggantung.
  HANDLE inherit[] = {wr.h, nul.h};
  SIZE_T size = 0;
  InitializeProcThreadAttributeList(nullptr, 1, 0, &size);
  std::vector<char> attr(size);
  STARTUPINFOEXW si{};
  si.StartupInfo.cb = sizeof si;
  si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
  si.StartupInfo.hStdInput = nul.h;
  si.StartupInfo.hStdOutput = wr.h;
  si.StartupInfo.hStdError = merge_stderr ? wr.h : nul.h;
  si.lpAttributeList = reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(attr.data());
  if (!InitializeProcThreadAttributeList(si.lpAttributeList, 1, 0, &size)) return -1;
  UpdateProcThreadAttribute(si.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, inherit, sizeof inherit, nullptr, nullptr);

  PROCESS_INFORMATION pi{};
  std::wstring cmd = widen(cmdline);
  // CREATE_NO_WINDOW: anak punya konsol tersembunyi sendiri, jadi tidak mengubah mode konsol TUI
  BOOL ok = CreateProcessW(nullptr, cmd.data(), nullptr, nullptr, TRUE, CREATE_NO_WINDOW | EXTENDED_STARTUPINFO_PRESENT,
                           nullptr, nullptr, &si.StartupInfo, &pi);
  DeleteProcThreadAttributeList(si.lpAttributeList);
  wr.close();
  if (!ok) return -1;
  Handle proc(pi.hProcess), thr(pi.hThread);
  char buf[4096];
  DWORD n = 0;
  while (ReadFile(rd.h, buf, sizeof buf, &n, nullptr) && n > 0) out.append(buf, n);
  WaitForSingleObject(proc.h, INFINITE);
  DWORD code = 1;
  GetExitCodeProcess(proc.h, &code);
  return int(code);
}

int run_tty(const std::string& cmdline) {
  STARTUPINFOW si{};
  si.cb = sizeof si;
  PROCESS_INFORMATION pi{};
  std::wstring cmd = widen(cmdline);
  SetConsoleCtrlHandler(ignore_ctrl, TRUE);
  BOOL ok = CreateProcessW(nullptr, cmd.data(), nullptr, nullptr, FALSE, 0, nullptr, nullptr, &si, &pi);
  DWORD code = DWORD(-1);
  if (ok) {
    Handle proc(pi.hProcess), thr(pi.hThread);
    WaitForSingleObject(proc.h, INFINITE);
    GetExitCodeProcess(proc.h, &code);
  } else {
    std::fprintf(stderr, "Gagal menjalankan PowerShell (kode Windows %lu).\n", GetLastError());
  }
  SetConsoleCtrlHandler(ignore_ctrl, FALSE);
  return int(code);
}

bool set_clipboard(const std::string& utf8) {
  std::wstring w = widen(utf8);
  bool opened = false;
  for (int i = 0; i < 10 && !(opened = OpenClipboard(nullptr)); ++i) Sleep(20);  // bisa sedang dipakai aplikasi lain
  if (!opened) return false;
  bool ok = false;
  EmptyClipboard();
  if (HGLOBAL mem = GlobalAlloc(GMEM_MOVEABLE, (w.size() + 1) * sizeof(wchar_t))) {
    if (void* p = GlobalLock(mem)) {
      memcpy(p, w.c_str(), (w.size() + 1) * sizeof(wchar_t));
      GlobalUnlock(mem);
      ok = SetClipboardData(CF_UNICODETEXT, mem) != nullptr;  // kalau berhasil, memori jadi milik Windows
    }
    if (!ok) GlobalFree(mem);
  }
  CloseClipboard();
  return ok;
}

std::string local_ip() {
  ULONG size = 32 * 1024;
  std::vector<unsigned char> buf(size);
  const ULONG flags = GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER | GAA_FLAG_INCLUDE_GATEWAYS;
  ULONG rc = 0;
  for (int i = 0; i < 3; ++i) {
    rc = GetAdaptersAddresses(AF_INET, flags, nullptr, reinterpret_cast<IP_ADAPTER_ADDRESSES*>(buf.data()), &size);
    if (rc != ERROR_BUFFER_OVERFLOW) break;
    buf.resize(size);
  }
  if (rc != NO_ERROR) return "";
  std::string best;
  ULONG best_metric = ULONG(-1);
  for (auto* a = reinterpret_cast<IP_ADAPTER_ADDRESSES*>(buf.data()); a; a = a->Next) {
    if (a->OperStatus != IfOperStatusUp || a->IfType == IF_TYPE_SOFTWARE_LOOPBACK || !a->FirstGatewayAddress) continue;
    if (!a->FirstUnicastAddress || a->Ipv4Metric >= best_metric) continue;
    auto* sin = reinterpret_cast<sockaddr_in*>(a->FirstUnicastAddress->Address.lpSockaddr);
    char ip[INET_ADDRSTRLEN] = "";
    if (inet_ntop(AF_INET, &sin->sin_addr, ip, sizeof ip)) {
      best = ip;
      best_metric = a->Ipv4Metric;
    }
  }
  return best;
}

int http_get(int port, const std::string& path, const std::string& bearer, int timeout_ms, std::string& body) {
  struct Net {
    HINTERNET h;
    ~Net() {
      if (h) WinHttpCloseHandle(h);
    }
  };
  // Tanpa proxy: alamatnya selalu komputer ini
  Net ses{WinHttpOpen(L"llmctl", WINHTTP_ACCESS_TYPE_NO_PROXY, WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0)};
  if (!ses.h) return 0;
  WinHttpSetTimeouts(ses.h, timeout_ms, timeout_ms, timeout_ms, timeout_ms);
  Net con{WinHttpConnect(ses.h, L"127.0.0.1", INTERNET_PORT(port), 0)};
  if (!con.h) return 0;
  Net req{WinHttpOpenRequest(con.h, L"GET", widen(path).c_str(), nullptr, WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES, 0)};
  if (!req.h) return 0;
  std::wstring hdr = bearer.empty() ? L"" : L"Authorization: Bearer " + widen(bearer);
  if (!WinHttpSendRequest(req.h, hdr.empty() ? WINHTTP_NO_ADDITIONAL_HEADERS : hdr.c_str(), hdr.empty() ? 0 : DWORD(-1),
                          WINHTTP_NO_REQUEST_DATA, 0, 0, 0) ||
      !WinHttpReceiveResponse(req.h, nullptr))
    return 0;
  DWORD status = 0, len = sizeof status;
  WinHttpQueryHeaders(req.h, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, WINHTTP_HEADER_NAME_BY_INDEX, &status,
                      &len, WINHTTP_NO_HEADER_INDEX);
  char buf[4096];
  DWORD n = 0;
  while (WinHttpReadData(req.h, buf, sizeof buf, &n) && n > 0) body.append(buf, n);
  return int(status);
}

std::string server_state(const std::string& pid_file) {
  Handle f(CreateFileW(widen(pid_file).c_str(), GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
                       OPEN_EXISTING, 0, nullptr));
  if (f.h == INVALID_HANDLE_VALUE) return "inactive";
  char buf[32] = "";
  DWORD n = 0;
  if (!ReadFile(f.h, buf, sizeof buf - 1, &n, nullptr)) return "inactive";
  DWORD pid = DWORD(std::strtoul(buf, nullptr, 10));
  if (pid) {
    Handle p(OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE, FALSE, pid));
    if (p.h && WaitForSingleObject(p.h, 0) == WAIT_TIMEOUT) {
      // PID bisa dipakai ulang oleh program lain: cocokkan nama file exe-nya
      std::vector<wchar_t> name(32768);
      DWORD len = DWORD(name.size());
      if (QueryFullProcessImageNameW(p.h, 0, name.data(), &len)) {
        std::wstring s(name.data(), len);
        auto cut = s.find_last_of(L"\\/");
        if (_wcsicmp(s.substr(cut == std::wstring::npos ? 0 : cut + 1).c_str(), L"llama-server.exe") == 0) return "active";
      }
    }
  }
  // Proses sudah tidak ada. Kalau file PID lebih tua dari boot / login terakhir, penyebabnya cuma
  // shutdown atau logout. (Fast Startup tidak mereset GetTickCount64, jadi waktu login ikut dicek.)
  FILETIME wt{}, now{};
  GetFileTime(f.h, nullptr, nullptr, &wt);
  GetSystemTimeAsFileTime(&now);
  ULONGLONG since = u64(now) - GetTickCount64() * 10000ULL;
  LPWSTR raw = nullptr;
  DWORD len = 0;
  if (WTSQuerySessionInformationW(WTS_CURRENT_SERVER_HANDLE, WTS_CURRENT_SESSION, WTSSessionInfo, &raw, &len) && raw) {
    if (len >= sizeof(WTSINFOW))
      since = std::max(since, ULONGLONG(reinterpret_cast<WTSINFOW*>(raw)->LogonTime.QuadPart));
    WTSFreeMemory(raw);
  }
  return u64(wt) < since ? "inactive" : "failed";
}

// ------------------------------------------------------------------ konsol
namespace {
DWORD g_in_mode = 0, g_out_mode = 0;
UINT g_in_cp = 0, g_out_cp = 0;
}  // namespace

bool is_terminal() {
  DWORD m = 0;
  return GetConsoleMode(GetStdHandle(STD_INPUT_HANDLE), &m) && GetConsoleMode(GetStdHandle(STD_OUTPUT_HANDLE), &m);
}

void prepare_console() {
  // Mode teks memecah keluaran per 4 KB, sehingga karakter UTF-8 (garis, ikon) bisa terbelah dan tampil rusak
  _setmode(_fileno(stdout), _O_BINARY);
  std::setvbuf(stdout, nullptr, _IOFBF, 64 * 1024);
  g_in_cp = GetConsoleCP();
  g_out_cp = GetConsoleOutputCP();
  SetConsoleCP(CP_UTF8);
  SetConsoleOutputCP(CP_UTF8);
  HANDLE out = GetStdHandle(STD_OUTPUT_HANDLE);
  if (!GetConsoleMode(GetStdHandle(STD_INPUT_HANDLE), &g_in_mode)) g_in_mode = 0;
  if (GetConsoleMode(out, &g_out_mode)) SetConsoleMode(out, g_out_mode | ENABLE_VIRTUAL_TERMINAL_PROCESSING);
}

void restore_console() {
  if (g_in_mode) SetConsoleMode(GetStdHandle(STD_INPUT_HANDLE), g_in_mode | ENABLE_EXTENDED_FLAGS);
  if (g_out_mode) SetConsoleMode(GetStdHandle(STD_OUTPUT_HANDLE), g_out_mode);
  if (g_in_cp) SetConsoleCP(g_in_cp);
  if (g_out_cp) SetConsoleOutputCP(g_out_cp);
}

void tui_mode(bool on) {
  HANDLE in = GetStdHandle(STD_INPUT_HANDLE), out = GetStdHandle(STD_OUTPUT_HANDLE);
  DWORD m = 0;
  // FTXUI mematikan "kembali ke awal baris" otomatis; program biasa membutuhkannya
  if (!on && GetConsoleMode(out, &m)) SetConsoleMode(out, m & ~DWORD(DISABLE_NEWLINE_AUTO_RETURN));
  if (!GetConsoleMode(in, &m)) return;
  m |= ENABLE_EXTENDED_FLAGS;
  // Quick Edit (jendela konsol lama) membuat klik mouse memblok teks dan membekukan TUI
  if (on)
    m &= ~DWORD(ENABLE_QUICK_EDIT_MODE);
  else if (g_in_mode & ENABLE_QUICK_EDIT_MODE)  // hanya kalau tadinya memang aktif
    m |= ENABLE_QUICK_EDIT_MODE;
  SetConsoleMode(in, m);
}

// ------------------------------------------------------------------ CPU & RAM
bool cpu_times(unsigned long long& idle, unsigned long long& total) {
  FILETIME i, k, u;
  if (!GetSystemTimes(&i, &k, &u)) return false;
  idle = u64(i);
  total = u64(k) + u64(u);  // waktu kernel sudah termasuk idle
  return true;
}

Mem memory() {
  Mem m;
  const double gib = 1024.0 * 1024.0 * 1024.0;
  MEMORYSTATUSEX ms{};
  ms.dwLength = sizeof ms;
  if (GlobalMemoryStatusEx(&ms)) {
    m.ram_total_gib = double(ms.ullTotalPhys) / gib;
    m.ram_used_gib = double(ms.ullTotalPhys - ms.ullAvailPhys) / gib;
  }
  SYSTEM_INFO si{};
  GetSystemInfo(&si);
  struct Acc {
    double total = 0, used = 0;
  } acc;
  EnumPageFilesW(
      [](LPVOID ctx, PENUM_PAGE_FILE_INFORMATION p, LPCWSTR) -> BOOL {
        auto* a = static_cast<Acc*>(ctx);
        a->total += double(p->TotalSize);
        a->used += double(p->TotalInUse);
        return TRUE;
      },
      &acc);
  m.swap_total_gib = acc.total * si.dwPageSize / gib;
  m.swap_used_gib = acc.used * si.dwPageSize / gib;
  return m;
}

// ------------------------------------------------------------------ GPU
namespace {

// Bagian kecil NVML (driver NVIDIA) yang dipakai; dimuat saat jalan supaya tidak wajib ada
struct Nvml {
  struct Memory { unsigned long long total, free, used; };
  struct Util { unsigned gpu, memory; };
  using Dev = void*;
  int (*init)() = nullptr;
  int (*by_index)(unsigned, Dev*) = nullptr;
  int (*name)(Dev, char*, unsigned) = nullptr;
  int (*mem)(Dev, Memory*) = nullptr;
  int (*util)(Dev, Util*) = nullptr;
  int (*temp)(Dev, int, unsigned*) = nullptr;
  int (*power)(Dev, unsigned*) = nullptr;
  int (*fan)(Dev, unsigned*) = nullptr;
  int (*clock)(Dev, int, unsigned*) = nullptr;
  Dev dev = nullptr;
  std::string dev_name;

  Nvml() {
    HMODULE lib = LoadLibraryExW(L"nvml.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!lib) return;
    auto get = [lib](auto& fn, const char* sym) {
      fn = reinterpret_cast<std::remove_reference_t<decltype(fn)>>(reinterpret_cast<void*>(GetProcAddress(lib, sym)));
      return fn != nullptr;
    };
    if (!get(init, "nvmlInit_v2") || !get(by_index, "nvmlDeviceGetHandleByIndex_v2") || !get(mem, "nvmlDeviceGetMemoryInfo")) return;
    get(name, "nvmlDeviceGetName");
    get(util, "nvmlDeviceGetUtilizationRates");
    get(temp, "nvmlDeviceGetTemperature");
    get(power, "nvmlDeviceGetPowerUsage");
    get(fan, "nvmlDeviceGetFanSpeed");
    get(clock, "nvmlDeviceGetClockInfo");
    if (init() != 0 || by_index(0, &dev) != 0) {
      dev = nullptr;
      return;
    }
    char b[128] = "";
    if (name && name(dev, b, sizeof b) == 0) dev_name = b;
  }
};

// Adapter dengan VRAM khusus terbesar (AMD, Intel, NVIDIA)
struct Adapter {
  bool found = false;
  std::string name;
  double vram_mb = 0;
  std::wstring luid;  // awalan nama instance di performance counter

  Adapter() {
    IDXGIFactory1* f = nullptr;
    if (FAILED(CreateDXGIFactory1(__uuidof(IDXGIFactory1), reinterpret_cast<void**>(&f))) || !f) return;
    IDXGIAdapter1* a = nullptr;
    for (UINT i = 0; f->EnumAdapters1(i, &a) == S_OK; ++i) {
      DXGI_ADAPTER_DESC1 d{};
      if (SUCCEEDED(a->GetDesc1(&d)) && !(d.Flags & DXGI_ADAPTER_FLAG_SOFTWARE)) {
        double mb = double(d.DedicatedVideoMemory) / (1024.0 * 1024.0);
        if (!found || mb > vram_mb) {
          found = true;
          vram_mb = mb;
          name = narrow(d.Description);
          wchar_t b[64];
          swprintf(b, std::size(b), L"luid_0x%08lX_0x%08lX", static_cast<unsigned long>(d.AdapterLuid.HighPart),
                   static_cast<unsigned long>(d.AdapterLuid.LowPart));
          luid = b;
        }
      }
      a->Release();
    }
    f->Release();
  }
};

// Counter yang sama dengan Task Manager. Nama Inggris dipakai supaya jalan di Windows bahasa apa pun.
struct Counters {
  PDH_HQUERY q = nullptr;
  PDH_HCOUNTER engine = nullptr, dedicated = nullptr, shared = nullptr;

  Counters() {
    if (PdhOpenQueryW(nullptr, 0, &q) != ERROR_SUCCESS) {
      q = nullptr;
      return;
    }
    PdhAddEnglishCounterW(q, L"\\GPU Engine(*)\\Utilization Percentage", 0, &engine);
    PdhAddEnglishCounterW(q, L"\\GPU Adapter Memory(*)\\Dedicated Usage", 0, &dedicated);
    PdhAddEnglishCounterW(q, L"\\GPU Adapter Memory(*)\\Shared Usage", 0, &shared);
    PdhCollectQueryData(q);
  }

  std::vector<std::pair<std::wstring, double>> read(PDH_HCOUNTER c) const {
    std::vector<std::pair<std::wstring, double>> out;
    if (!c) return out;
    DWORD size = 0, count = 0;
    if (PdhGetFormattedCounterArrayW(c, PDH_FMT_DOUBLE, &size, &count, nullptr) != PDH_STATUS(PDH_MORE_DATA)) return out;
    std::vector<char> buf(size);
    auto* it = reinterpret_cast<PDH_FMT_COUNTERVALUE_ITEM_W*>(buf.data());
    if (PdhGetFormattedCounterArrayW(c, PDH_FMT_DOUBLE, &size, &count, it) != ERROR_SUCCESS) return out;
    for (DWORD i = 0; i < count; ++i)
      if (it[i].FmtValue.CStatus == PDH_CSTATUS_VALID_DATA || it[i].FmtValue.CStatus == PDH_CSTATUS_NEW_DATA)
        out.emplace_back(it[i].szName, it[i].FmtValue.doubleValue);
    return out;
  }
};

bool contains_i(const std::wstring& s, const std::wstring& sub) {
  auto it = std::search(s.begin(), s.end(), sub.begin(), sub.end(),
                        [](wchar_t a, wchar_t b) { return towlower(a) == towlower(b); });
  return it != s.end();
}

}  // namespace

Gpu gpu() {
  // Dipanggil dari satu thread pemantau; dibuat sekali lalu dipakai ulang
  static Nvml nv;
  static Adapter ad;
  static Counters pc;
  Gpu g;
  if (pc.q && ad.found) {
    PdhCollectQueryData(pc.q);
    for (auto& [n, v] : pc.read(pc.dedicated))
      if (contains_i(n, ad.luid)) g.vram_used_mb += v / (1024.0 * 1024.0);
    for (auto& [n, v] : pc.read(pc.shared))
      if (contains_i(n, ad.luid)) g.shared_used_mb += v / (1024.0 * 1024.0);
    std::map<std::wstring, double> per_engine;  // jumlah semua proses per engine, lalu ambil yang tersibuk
    for (auto& [n, v] : pc.read(pc.engine)) {
      auto p = n.find(L"_eng_");
      if (p != std::wstring::npos && contains_i(n, ad.luid)) per_engine[n.substr(p)] += v;
    }
    for (auto& [n, v] : per_engine) g.busy = std::max(g.busy, std::min(v, 100.0));
  }
  if (ad.found) {
    g.found = true;
    g.name = ad.name;
    g.vram_total_mb = ad.vram_mb;
  }
  if (nv.dev) {
    g.found = true;
    if (!nv.dev_name.empty()) g.name = nv.dev_name;
    Nvml::Memory m{};
    if (nv.mem(nv.dev, &m) == 0) {
      g.vram_total_mb = double(m.total) / (1024.0 * 1024.0);
      g.vram_used_mb = double(m.used) / (1024.0 * 1024.0);
    }
    Nvml::Util u{};
    unsigned v = 0;
    if (nv.util && nv.util(nv.dev, &u) == 0) g.busy = u.gpu;
    if (nv.temp && nv.temp(nv.dev, 0, &v) == 0) g.temp = v;
    if (nv.power && nv.power(nv.dev, &v) == 0) g.power_w = v / 1000.0;
    if (nv.fan && nv.fan(nv.dev, &v) == 0) g.fan_pct = v;
    if (nv.clock && nv.clock(nv.dev, 0, &v) == 0) g.clock_mhz = v;
  }
  return g;
}

}  // namespace win

#endif  // _WIN32
