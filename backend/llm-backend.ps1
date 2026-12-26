# =============================================================================
#  llm-backend.ps1 - backend llmctl untuk Windows (Server LLM lokal)
#
#  Engine : llama.cpp, paket rilis resmi (CUDA untuk NVIDIA, Vulkan untuk AMD/Intel, atau CPU)
#  OS     : Windows 10 (1809) / Windows 11, Windows PowerShell 5.1 atau PowerShell 7
#
#  Jalankan sebagai pengguna biasa (tidak perlu "Run as administrator"):
#    llmctl install                 pasang semuanya + model yang cocok untuk PC ini
#    llmctl start | stop | restart  nyalakan / matikan server
#    llmctl status                  keadaan server, GPU, dan model
#    llmctl model list              katalog model + rating AMAN/SEDANG/BAHAYA
#    llmctl model use <id>          pasang & aktifkan model dari katalog
#    llmctl model search <kata>     cari model GGUF di Hugging Face
#    llmctl model check <repo>      lihat semua kuantisasi + rating
#    llmctl model use-hf <repo> <kuantisasi>   pasang model custom
#    llmctl model installed         model yang sudah diunduh
#    llmctl model remove <id>       hapus file model
#    llmctl tune                    cari pengaturan GPU tercepat
#    llmctl token list|add|revoke|show <nama>   kelola API key per pengguna
#    llmctl usage | bench           statistik token | uji kecepatan
#    llmctl autostart on|off|status server menyala otomatis saat login
#    llmctl serve                   jalankan server di jendela ini (melihat error)
#    llmctl update                  perbarui llama.cpp
#
#  Opsi (tulis di depan perintah): FORCE=1  ASSUME_YES=1  LLAMA_BACKEND=cuda|vulkan|cpu  GPU_BW=<GB/s>
#  Contoh: llmctl LLAMA_BACKEND=vulkan update
# =============================================================================
Set-StrictMode -Version 1
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$ProgressPreference = 'SilentlyContinue'   # progress bar bawaan memperlambat unduhan di PowerShell 5.1

$INV = [Globalization.CultureInfo]::InvariantCulture
$UTF8 = New-Object Text.UTF8Encoding $false
try { [Console]::OutputEncoding = $UTF8 } catch { }   # gagal kalau tidak ada konsol sama sekali
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

# ----------------------------- OPSI & ARGUMEN --------------------------------
$OPT = @{}
foreach ($k in 'ASSUME_YES', 'FORCE', 'LLMCTL_NAME', 'LLAMA_BACKEND', 'GPU_BW', 'SKIP_FIREWALL') {
    $OPT[$k] = [string][Environment]::GetEnvironmentVariable($k)
}
$ARGV = New-Object 'System.Collections.Generic.List[string]'
foreach ($a in $args) { $ARGV.Add([string]$a) }
while ($ARGV.Count -gt 0 -and $ARGV[0] -cmatch '^([A-Z_]+)=(.*)$' -and $OPT.ContainsKey($Matches[1])) {
    $OPT[$Matches[1]] = $Matches[2]
    $ARGV.RemoveAt(0)
}
$CLI = if ($OPT.LLMCTL_NAME) { $OPT.LLMCTL_NAME } else { 'llmctl' }

# ----------------------------- KONFIGURASI -----------------------------------
$DEFAULT_PORT = 8080
$DEFAULT_BATCH = 2048
$DEFAULT_UBATCH = 512
$LONG_PROMPT_TOKENS = 12000
$MIN_BUILD = 17763                  # Windows 10 1809: curl.exe dan urutan ANSI di konsol

$HOMEDIR = [string]$env:USERPROFILE
$LLAMA_DIR = Join-Path $HOMEDIR 'llama.cpp'
$LLAMA_BIN_DIR = Join-Path $LLAMA_DIR 'bin'
$LLAMA_BIN = Join-Path $LLAMA_BIN_DIR 'llama-server.exe'
$LLAMA_MARK = Join-Path $LLAMA_BIN_DIR 'llmctl-build.env'   # versi & jenis paket yang dipasang llmctl
$MODELS_ROOT = Join-Path $HOMEDIR 'models'
$CONF_DIR = Join-Path $HOMEDIR '.config\llama'
$ENV_FILE = Join-Path $CONF_DIR 'coder.env'
$MODEL_CONF_DIR = Join-Path $CONF_DIR 'models'
$KEY_FILE = Join-Path $CONF_DIR 'api-key'
$TOKENS_FILE = Join-Path $CONF_DIR 'tokens.tsv'
$HELP_FILE = Join-Path $CONF_DIR '.server-help.txt'
$STATE_DIR = Join-Path $HOMEDIR '.local\state\llmctl'
$PID_FILE = Join-Path $STATE_DIR 'server.pid'
$LOG_FILE = Join-Path $STATE_DIR 'server.log'
$SYS32 = [Environment]::GetFolderPath('System')
$CURL = Join-Path $SYS32 'curl.exe'
$LLAMA_REPO_API = 'https://api.github.com/repos/ggml-org/llama.cpp/releases?per_page=10'
$HF_API = 'https://huggingface.co/api'
$FW_RULE = 'llmctl llama-server'
$TRUSTED = 'unsloth ggml-org bartowski lmstudio-community mradermacher Qwen microsoft google mistralai openai deepseek-ai moonshotai' -split ' '

# id|repo|kuantisasi|ukuran GiB (perkiraan)|param total (B)|param aktif (B, 0=dense)|konteks|sampling|keterangan
$CATALOG = @'
qwen3.6-35b|unsloth/Qwen3.6-35B-A3B-GGUF|UD-Q4_K_M|20.6|35|3|65536|qwen|Coding utama. MoE, cepat, SWE-bench ~73%
qwen3.6-35b-q8|unsloth/Qwen3.6-35B-A3B-GGUF|Q8_0|34.4|35|3|65536|qwen|Sama seperti di atas, presisi lebih tinggi, lebih lambat
qwen3-coder-next|unsloth/Qwen3-Coder-Next-GGUF|UD-Q4_K_M|45.9|80|3|32768|qwen|Khusus agent coding (Cline/OpenCode), RAM mepet
qwen3-coder-30b|unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF|Q4_K_M|17.3|30.5|3.3|32768|qwen|Coder generasi lama, ringan dan cepat
qwen3.6-27b|unsloth/Qwen3.6-27B-GGUF|Q4_K_M|15.7|27|0|32768|qwen|Dense, lebih tajam untuk analisis, tapi lambat
gpt-oss-20b|unsloth/gpt-oss-20b-GGUF|Q4_K_M|10.8|21|3.6|65536|gptoss|Model terbuka OpenAI, kuat di reasoning
qwen3.5-9b|unsloth/Qwen3.5-9B-GGUF|Q4_K_M|5.3|9|0|32768|qwen|Kecil, muat penuh di GPU 8 GB, sangat cepat
qwen2.5-coder-14b|Qwen/Qwen2.5-Coder-14B-Instruct-GGUF|Q4_K_M|8.4|14.8|0|32768|default|Khusus kode, untuk GPU 12 GB ke atas
qwen2.5-coder-7b|Qwen/Qwen2.5-Coder-7B-Instruct-GGUF|Q4_K_M|4.4|7.6|0|32768|default|Khusus kode, untuk GPU 6-8 GB
qwen2.5-coder-3b|Qwen/Qwen2.5-Coder-3B-Instruct-GGUF|Q4_K_M|2.0|3.1|0|32768|default|Khusus kode, ringan, jalan di laptop tanpa GPU
qwen2.5-coder-1.5b|Qwen/Qwen2.5-Coder-1.5B-Instruct-GGUF|Q4_K_M|1.0|1.5|0|32768|default|Paling ringan, untuk PC dengan RAM 8 GB
deepseek-r1-14b|unsloth/DeepSeek-R1-Distill-Qwen-14B-GGUF|Q4_K_M|8.4|14.8|0|32768|default|Distill penalaran gaya DeepSeek-R1, dense
kimi-linear-48b|ymcki/Kimi-Linear-48B-A3B-Instruct-GGUF|Q4_K_M|28.0|48|3|32768|default|Eksperimental, butuh llama.cpp terbaru
'@ -split "`r?`n" | Where-Object { $_ } | ForEach-Object {
    $f = $_ -split '\|'
    [pscustomobject]@{
        Id = $f[0]; Repo = $f[1]; Quant = $f[2]; Size = [double]$f[3]; Total = [double]$f[4]; Active = [double]$f[5]
        Ctx = [int]$f[6]; Samp = $f[7]; Desc = $f[8]
    }
}
# Urutan model default: yang pertama berating AMAN dipakai
$DEFAULT_ORDER = 'qwen3.6-35b', 'qwen3-coder-30b', 'qwen2.5-coder-14b', 'qwen3.5-9b', 'qwen2.5-coder-7b', 'qwen2.5-coder-3b', 'qwen2.5-coder-1.5b'

# Bandwidth memori GPU (GB/s) untuk perkiraan kecepatan. Timpa dengan GPU_BW=<angka>.
$GPU_BANDWIDTH = @(
    @('5090', 1792), @('5080', 960), @('5070 Ti', 896), @('5070', 672), @('5060', 448),
    @('4090', 1008), @('4080', 717), @('4070 Ti SUPER', 672), @('4070', 504), @('4060', 272),
    @('3090', 936), @('3080', 760), @('3070', 448), @('3060', 360), @('3050', 224),
    @('2080 Ti', 616), @('20[678]0', 400), @('1660', 192), @('1650', 128), @('1080 Ti', 484), @('10[78]0', 256), @('10[56]0', 150),
    @('A100', 1555), @('H100', 2000), @('RTX [56]000', 700), @('RTX A[2-6]000', 400), @('T4', 320),
    @('9070', 640), @('7900', 800), @('7800', 624), @('7700', 432), @('7600', 288),
    @('6[89][05]0', 512), @('67[05]0', 384), @('6[56]\d0', 200), @('B5[78]0', 420), @('A7[57]0', 512), @('A3[158]0', 150)
)

# ------------------------------ UTILITAS -------------------------------------
function Info($m) { Write-Host '[INFO] ' -ForegroundColor Blue -NoNewline; Write-Host $m }
function Ok($m) { Write-Host '[ OK ] ' -ForegroundColor Green -NoNewline; Write-Host $m }
function Warn($m) { Write-Host '[WARN] ' -ForegroundColor Yellow -NoNewline; Write-Host $m }
function Err($m) { [Console]::Error.WriteLine("[FAIL] $m") }
function Step($m) { Write-Host ''; Write-Host "==> $m" -ForegroundColor Cyan }
function Die($m) { Err $m; exit 1 }
# Angka selalu memakai titik desimal, juga di Windows berbahasa Indonesia (yang memakai koma)
function Tsv { [Console]::Out.WriteLine((@($args | ForEach-Object { [Convert]::ToString($_, $INV) }) -join "`t")) }
function F1($x) { ([double]$x).ToString('0.0', $INV) }
function F0($x) { ([double]$x).ToString('0', $INV) }

function Confirm-Yes($question) {
    if ($OPT.ASSUME_YES -eq '1') { return $true }
    return (Read-Host "$question [y/N]") -match '^[Yy]$'
}

function Write-Text($path, [string]$text) {
    $dir = Split-Path $path -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [IO.File]::WriteAllText($path, $text, $UTF8)   # tanpa BOM, baris LF: sama dengan versi Linux
}
function Read-Lines($path) {
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    return @([IO.File]::ReadAllLines($path, $UTF8))
}

function Read-Env($path) {
    $m = @{}
    foreach ($raw in (Read-Lines $path)) {
        $l = $raw.Trim()
        if (-not $l -or $l[0] -eq '#') { continue }
        $eq = $l.IndexOf('=')
        if ($eq -lt 1) { continue }
        $v = $l.Substring($eq + 1).Trim()
        if ($v.Length -ge 2 -and (($v[0] -eq '"' -and $v[-1] -eq '"') -or ($v[0] -eq "'" -and $v[-1] -eq "'"))) {
            $v = $v.Substring(1, $v.Length - 2)
        }
        $m[$l.Substring(0, $eq).Trim()] = $v
    }
    return $m
}
function Set-Kv($path, $key, $value) {
    $found = $false
    $out = @(foreach ($l in (Read-Lines $path)) {
            if ($l.StartsWith("$key=")) { $found = $true; "$key=$value" } else { $l }
        })
    if (-not $found) { $out += "$key=$value" }
    Write-Text $path (($out -join "`n") + "`n")
}
function Val($map, $key, $default) { if ($map.ContainsKey($key) -and $map[$key] -ne '') { $map[$key] } else { $default } }

# Program luar: gabungkan stdout+stderr tanpa menganggap stderr sebagai error PowerShell
function Invoke-Native([string]$exe, [string[]]$arguments) {
    $ErrorActionPreference = 'Continue'
    $out = @(); $code = -1
    try {
        $out = @(& $exe @arguments 2>&1 | ForEach-Object { "$_" })
        $code = $LASTEXITCODE
    }
    catch { $out = @("$($_.Exception.Message)") }
    return [pscustomobject]@{ Code = $code; Out = $out }
}
# Kutip satu argumen sesuai aturan Windows (Start-Process tidak melakukannya sendiri)
function Quote-Arg([string]$s) {
    if ($s -ne '' -and $s -notmatch '[\s"]') { return $s }
    $s = [regex]::Replace($s, '(\\*)"', '$1$1\"')
    $s = [regex]::Replace($s, '(\\+)$', '$1$1')
    return '"' + $s + '"'
}

# HTTP kecil untuk API. -Local: ke server di komputer ini, tanpa proxy. Kembalian: Status (0 = gagal), Body.
function Invoke-Http([string]$url, [string]$body, [string]$bearer, [int]$timeoutSec = 30, [switch]$Local) {
    $res = [pscustomobject]@{ Status = 0; Body = ''; Error = '' }
    $resp = $null
    try {
        $req = [Net.HttpWebRequest][Net.WebRequest]::Create($url)
        $req.UserAgent = 'llmctl'
        $req.Timeout = $timeoutSec * 1000
        $req.ReadWriteTimeout = $timeoutSec * 1000
        $req.AutomaticDecompression = [Net.DecompressionMethods]'GZip, Deflate'
        if ($Local) { $req.Proxy = $null }
        if ($bearer) { $req.Headers.Add('Authorization', "Bearer $bearer") }
        if ($body) {
            $bytes = $UTF8.GetBytes($body)
            $req.Method = 'POST'
            $req.ContentType = 'application/json'
            $req.ContentLength = $bytes.Length
            $s = $req.GetRequestStream()
            $s.Write($bytes, 0, $bytes.Length)
            $s.Close()
        }
        $resp = $req.GetResponse()
    }
    catch {
        $e = $_.Exception
        $res.Error = $e.Message
        while ($e -and -not ($e -is [Net.WebException])) { $e = $e.InnerException }
        if ($e) { $res.Error = $e.Message; $resp = $e.Response }
    }
    if ($resp) {
        try {
            $res.Status = [int]$resp.StatusCode
            $rd = New-Object IO.StreamReader($resp.GetResponseStream(), $UTF8)
            $res.Body = $rd.ReadToEnd()
            $rd.Close()
        }
        catch { $res.Status = 0; $res.Error = $_.Exception.Message }
        finally { $resp.Close() }
    }
    return $res
}

# Unduh dengan curl.exe bawaan Windows: bisa dilanjutkan kalau terputus, ukuran diperiksa di akhir
function Save-Url([string]$url, [string]$dest, [long]$size) {
    $part = "$dest.part"
    $dir = Split-Path $dest -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    for ($try = 1; $try -le 5; $try++) {
        $have = if (Test-Path -LiteralPath $part) { (Get-Item -LiteralPath $part).Length } else { 0 }
        if ($size -gt 0 -and $have -gt $size) { Remove-Item -LiteralPath $part -Force; $have = 0 }
        if ($size -le 0 -or $have -lt $size) {
            if ($have -gt 0) { Info "Melanjutkan unduhan dari $(F1 ($have / 1MB)) MB" }
            & $CURL --fail --location --continue-at - --connect-timeout 30 --speed-limit 1000 --speed-time 60 --output $part $url
            $code = $LASTEXITCODE
        }
        else { $code = 0 }
        $have = if (Test-Path -LiteralPath $part) { (Get-Item -LiteralPath $part).Length } else { 0 }
        if ($code -eq 0 -and ($size -le 0 -or $have -eq $size)) {
            Move-Item -LiteralPath $part -Destination $dest -Force
            return $true
        }
        if ($code -eq 22) { break }   # HTTP 4xx/5xx: mengulang tidak membantu
        Warn "Unduhan terputus (curl kode $code), percobaan $try dari 5"
        Start-Sleep -Seconds 3
    }
    return $false
}

function Load-Env {
    if (-not (Test-Path -LiteralPath $ENV_FILE)) { Die "Belum terpasang. Jalankan dulu: $CLI install" }
    $script:CFG = Read-Env $ENV_FILE
    $script:PORT = [int](Val $CFG 'PORT' $DEFAULT_PORT)
    $script:ACTIVE_ID = [string](Val $CFG 'ACTIVE_MODEL' '')
}
function Load-ModelEnv {
    $f = Join-Path $MODEL_CONF_DIR "$ACTIVE_ID.env"
    if (-not $ACTIVE_ID -or -not (Test-Path -LiteralPath $f)) { Die "Belum ada model aktif. Pasang dulu: $CLI model use" }
    $script:MENV = Read-Env $f
}
function Admin-Key { [string](Read-Lines $KEY_FILE | Select-Object -First 1) }
function No-Key { (Val $CFG 'NO_API_KEY' '0') -eq '1' }
function Thinking-Desc {
    if ((Val $CFG 'THINKING' '1') -eq '0') { return 'mati' }
    $b = [string](Val $CFG 'THINKING_BUDGET' '-1')
    if ($b -match '^[1-9]\d*$') { return "maks $b token" }
    return 'penuh'
}
function Get-LanIp {
    try {
        $c = [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() | Where-Object {
            $_.OperationalStatus -eq 'Up' -and $_.NetworkInterfaceType -ne 'Loopback' -and @($_.GetIPProperties().GatewayAddresses).Count -gt 0
        }
        foreach ($n in $c) {
            foreach ($u in $n.GetIPProperties().UnicastAddresses) {
                if ($u.Address.AddressFamily -eq 'InterNetwork') { return $u.Address.ToString() }
            }
        }
    }
    catch { }
    return '127.0.0.1'
}
# Alamat untuk klien: mode tanpa key hanya mendengarkan di 127.0.0.1
function Server-Host { if (No-Key) { '127.0.0.1' } else { Get-LanIp } }

# --------------------------- DETEKSI HARDWARE --------------------------------
function Cim($class) { try { @(Get-CimInstance -ClassName $class -ErrorAction Stop) } catch { @() } }

function Nvidia-Smi {
    foreach ($p in (Join-Path $SYS32 'nvidia-smi.exe'), (Join-Path $env:ProgramFiles 'NVIDIA Corporation\NVSMI\nvidia-smi.exe')) {
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return $null
}

# GPU dengan VRAM terbesar. Vendor: nvidia | lain | '' (tidak ada GPU sungguhan)
function Get-Gpu {
    $g = [pscustomobject]@{ Name = ''; VramGib = 0.0; Vendor = ''; Cuda = 0.0; ComputeCap = 0.0; Driver = '' }
    $smi = Nvidia-Smi
    if ($smi) {
        $r = Invoke-Native $smi @('--query-gpu=name,memory.total,driver_version', '--format=csv,noheader,nounits')
        if ($r.Code -eq 0) {
            foreach ($l in $r.Out) {
                $f = $l -split '\s*,\s*'
                if ($f.Count -ge 3 -and $f[1] -match '^\d+$' -and [double]$f[1] / 1024 -gt $g.VramGib) {
                    $g.Name = $f[0]; $g.VramGib = [double]$f[1] / 1024; $g.Driver = $f[2]; $g.Vendor = 'nvidia'
                }
            }
        }
        if ($g.Vendor) {
            if (((Invoke-Native $smi @()).Out -join "`n") -match 'CUDA Version:\s*(\d+\.\d+)') { $g.Cuda = [double]$Matches[1] }
            $cc = (Invoke-Native $smi @('--query-gpu=compute_cap', '--format=csv,noheader')).Out | Select-Object -First 1
            if ("$cc" -match '^\s*(\d+\.\d+)') { $g.ComputeCap = [double]$Matches[1] }
            return $g
        }
    }
    # AMD / Intel: ukuran VRAM asli ada di registry (AdapterRAM di WMI mentok di 4 GB)
    $reg = @{}
    $class = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
    foreach ($k in @(Get-ChildItem $class -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match '^\d{4}$' })) {
        try {
            $p = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction Stop
            $v = $p.PSObject.Properties['HardwareInformation.qwMemorySize']
            if ($v -and $p.DriverDesc) { $reg[[string]$p.DriverDesc] = [double]$v.Value / 1GB }
        }
        catch { }
    }
    foreach ($c in (Cim 'Win32_VideoController')) {
        $n = [string]$c.Name
        if (-not $n -or $n -match 'Microsoft|Remote|Virtual|Mirror|Parsec|DisplayLink|VMware|VirtualBox|QXL|Hyper-V') { continue }
        $v = if ($reg.ContainsKey($n)) { $reg[$n] } else { [double]$c.AdapterRAM / 1GB }
        if (-not $g.Name -or $v -gt $g.VramGib) {
            $g.Name = $n; $g.VramGib = $v; $g.Driver = [string]$c.DriverVersion
            $g.Vendor = if ($n -match 'NVIDIA|GeForce') { 'nvidia' } else { 'lain' }
        }
    }
    return $g
}

function Detect-Hw {
    if (Get-Variable HW -Scope Script -ErrorAction SilentlyContinue) { return }
    $gpu = Get-Gpu
    $ram = 0.0
    try {
        Add-Type -AssemblyName Microsoft.VisualBasic
        $ram = [double](New-Object Microsoft.VisualBasic.Devices.ComputerInfo).TotalPhysicalMemory / 1GB
    }
    catch { foreach ($c in (Cim 'Win32_ComputerSystem')) { $ram = [double]$c.TotalPhysicalMemory / 1GB } }
    # Tiap keping RAM: kecepatan sebenarnya (ConfiguredClockSpeed) dan bentuknya (8 = DIMM, 12 = SODIMM)
    $mods = @(Cim 'Win32_PhysicalMemory')
    $mts = 0
    foreach ($m in $mods) {
        $s = [int]$m.ConfiguredClockSpeed
        if ($s -le 0) { $s = [int]$m.Speed }
        if ($s -gt 0 -and ($mts -eq 0 -or $s -lt $mts)) { $mts = $s }
    }
    $known = $mts -gt 0
    if (-not $known) { $mts = 3200 }
    $chan = if ($mods.Count -eq 1 -and @(8, 12) -contains [int]$mods[0].FormFactor) { 1 } else { 2 }
    $disk = 0.0
    try { $disk = [double](New-Object IO.DriveInfo ([IO.Path]::GetPathRoot($MODELS_ROOT))).AvailableFreeSpace / 1GB } catch { }
    $rbw = $mts * 8 * $chan / 1000 * 0.75   # MT/s x 8 byte x channel, efisiensi ~75%
    $gbw = 224.0
    if ($OPT.GPU_BW -match '^\d+(\.\d+)?$') { $gbw = [double]$OPT.GPU_BW }
    elseif ($gpu.VramGib -lt 2) { $gbw = $rbw }   # iGPU memakai RAM yang sama
    else { foreach ($e in $GPU_BANDWIDTH) { if ($gpu.Name -match $e[0]) { $gbw = [double]$e[1]; break } } }
    $script:HW = [pscustomobject]@{
        Gpu = $gpu; Vram = [Math]::Round($gpu.VramGib, 1); Ram = [Math]::Round($ram, 1); Mts = $mts; MtsKnown = $known
        Modules = $mods.Count; Channels = $chan; RamBw = $rbw; GpuBw = $gbw; Disk = [Math]::Floor($disk)
    }
}
function Print-Hw {
    $n = if ($HW.Gpu.Name) { "$($HW.Gpu.Name), VRAM $(F1 $HW.Vram) GiB" } else { 'tanpa GPU' }
    Info "Hardware: $n | RAM $(F1 $HW.Ram) GiB @ $($HW.Mts) MT/s (~$(F0 $HW.RamBw) GB/s) | disk kosong $(F0 $HW.Disk) GiB"
}
function Get-VramUsedMb {
    $smi = Nvidia-Smi
    if ($smi) {
        $r = Invoke-Native $smi @('--query-gpu=memory.used', '--format=csv,noheader,nounits')
        $v = @($r.Out | Where-Object { $_ -match '^\s*\d+\s*$' } | ForEach-Object { [int]$_ })
        if ($r.Code -eq 0 -and $v.Count) { return ($v | Measure-Object -Maximum).Maximum }
    }
    $u = @(Cim 'Win32_PerfFormattedData_GPUPerformanceCounters_GPUAdapterMemory' | ForEach-Object { [double]$_.DedicatedUsage })
    if ($u.Count) { return [int](($u | Measure-Object -Maximum).Maximum / 1MB) }
    return 0
}

# Rating model untuk PC ini. $active = 0 untuk model dense.
function Rate-Model([double]$size, [double]$total, [double]$active, [bool]$have) {
    $gpuAvail = [Math]::Max($HW.Vram * 0.9 - 1.5, 0)
    # Sisakan RAM untuk Windows dan aplikasi lain: 6 GiB, atau 40% di PC dengan RAM kecil
    $budget = $HW.Vram * 0.9 + $HW.Ram - [Math]::Min(6, $HW.Ram * 0.4)
    $need = $size + [Math]::Min(4, 1 + $size * 0.25)   # + KV cache & buffer
    $g = [Math]::Min($gpuAvail / $size, 1)
    if ($active -gt 0 -and $total -gt 0) { $bpt = $size * $active / $total; $eff = 0.65 } else { $bpt = $size; $eff = 0.75 }
    $tps = $eff / ($bpt * $g / $HW.GpuBw + $bpt * (1 - $g) / $HW.RamBw)
    $lvl = 0
    $why = @()
    if ($need -gt $budget) { $lvl = 2; $why += "tidak muat: butuh ~$([int]$need) GiB, tersedia ~$([int]$budget) GiB (akan sangat lambat/crash)" }
    elseif ($need -gt $budget * 0.7) { $lvl = 1; $why += 'RAM mepet' }
    if ($need -le $budget) {
        if ($tps -lt 1.5) { $lvl = 2; $why += 'terlalu lambat untuk dipakai' }
        elseif ($tps -lt 10) { if ($lvl -lt 1) { $lvl = 1 }; $why += 'lambat, cocok untuk tugas yang ditinggal' }
    }
    if (-not $have -and $size + 5 -gt $HW.Disk) { $lvl = 2; $why += "disk kurang (butuh ~$([int]($size + 5)) GiB)" }
    if ($g -ge 1 -and $need -le $budget) { $why += 'muat penuh di GPU' }
    if (-not $why.Count) { $why += 'muat dengan lega dan cukup cepat' }
    $t = if ($need -gt $budget) { '-' } elseif ($tps -lt 10) { F1 $tps } else { F0 $tps }
    return [pscustomobject]@{ Level = ('AMAN', 'SEDANG', 'BAHAYA')[$lvl]; Tps = $t; Why = ($why -join ', ') }
}
function Write-Level($lvl) {
    $c = switch ($lvl) { 'AMAN' { 'Green' } 'SEDANG' { 'Yellow' } default { 'Red' } }
    Write-Host $lvl.PadRight(7) -ForegroundColor $c -NoNewline
}

# --------------------------- HUGGING FACE ------------------------------------
# Link Hugging Face (mis. hasil salin dari browser) -> "pemilik/repo"; teks lain dikembalikan apa adanya
function Hf-RepoId([string]$text) {
    $s = $text.Trim()
    if ($s -match 'huggingface\.co/([^?#\s]+)') { $s = (($Matches[1] -split '/') | Select-Object -First 2) -join '/' }
    return $s
}
function Assert-Repo($repo) { if ($repo -notmatch '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$') { Die "Nama repo tidak valid: '$repo' (contoh: Qwen/Qwen2.5-Coder-3B-Instruct-GGUF)" } }

function Hf-Json([string]$path, [int]$timeout = 60) {
    $r = Invoke-Http -url "$HF_API/$path" -timeoutSec $timeout
    if ($r.Status -ne 200) { return $null }
    $j = ConvertFrom-Json $r.Body
    if ($null -eq $j) { $j = @() }
    return , $j   # koma: array kosong tetap array, bukan $null
}
# Semua file GGUF di repo (tanpa mmproj dan data *imatrix.gguf), ditandai utuh atau terpecah (-0000N-of-0000N)
function Hf-Gguf($repo) {
    $tree = Hf-Json "models/$repo/tree/main?recursive=true"
    foreach ($f in @($tree)) {
        if ($null -eq $f -or $f.type -ne 'file' -or $f.path -notmatch '\.gguf$' -or $f.path -match 'mmproj|imatrix\.gguf$') { continue }
        [pscustomobject]@{ Path = [string]$f.path; Size = [long]$f.size; Split = ($f.path -match '-\d{5}-of-\d{5}\.gguf$') }
    }
}
# Beberapa repo menyediakan file utuh DAN versi terpecah untuk kuantisasi yang sama: pakai yang utuh saja
function Prefer-Whole($files) {
    $whole = @($files | Where-Object { -not $_.Split })
    if ($whole.Count) { return $whole }
    return $files
}
function Hf-QuantFiles($repo, $quant) {
    $re = '(?<!UD)[-_.]' + [regex]::Escape($quant) + '(-\d{5}-of-\d{5})?\.gguf$'
    $hit = @(Hf-Gguf $repo | Where-Object {
            ($_.Path -split '/')[-1] -match $re -or $_.Path.StartsWith("$quant/", [StringComparison]::OrdinalIgnoreCase)
        })
    return @(Prefer-Whole $hit | Sort-Object Path)
}
function Hf-QuantList($repo) {
    $re = '((UD-)?(IQ\d_[A-Z0-9_]+|Q\d_[A-Z0-9_]+|BF16|F16|F32|MXFP4(_MOE)?|TQ\d_\d))$'
    $groups = Hf-Gguf $repo | Group-Object {
        $n = if ($_.Path.Contains('/')) { ($_.Path -split '/')[0] } else { $_.Path -replace '-\d{5}-of-\d{5}', '' -replace '\.gguf$', '' }
        if ($n -match $re) { $Matches[1] } else { $n }
    }
    return @($groups | ForEach-Object {
            [pscustomobject]@{ Quant = $_.Name; Bytes = [long](@(Prefer-Whole $_.Group) | Measure-Object Size -Sum).Sum }
        } | Sort-Object Bytes)
}
function Hf-Info($repo) {
    $j = Hf-Json "models/${repo}?expand%5B%5D=gguf" 30
    if ($null -eq $j) { return $null }
    $total = 0.0; $arch = ''
    if ($j.PSObject.Properties['gguf'] -and $j.gguf) {
        if ($j.gguf.PSObject.Properties['total']) { $total = [double]$j.gguf.total / 1e9 }
        if ($j.gguf.PSObject.Properties['architecture']) { $arch = [string]$j.gguf.architecture }
    }
    $total = [Math]::Round($total, 1)
    # Parameter aktif (B): dari nama (mis. -A3B), atau perkiraan 10% untuk arsitektur MoE. 0 = dense.
    $active = 0.0
    if ($repo -match '[-_]A(\d+(\.\d+)?)B') { $active = [double]$Matches[1] }
    elseif ($arch -match 'moe|deepseek2|gpt-?oss|kimi|minimax|qwen3next|llama4|mixtral') { $active = [Math]::Round($total * 0.1, 1) }
    return [pscustomobject]@{ Total = $total; Arch = $arch; Active = $active }
}
function Is-Trusted($repo) { $TRUSTED -contains ($repo -split '/')[0] }
function Samp-Of($repo) { if ($repo -match 'gpt-oss') { 'gptoss' } elseif ($repo -match 'qwen' -and $repo -notmatch 'qwen2') { 'qwen' } else { 'default' } }
function Sampling-Args($s) {
    switch ($s) {
        'qwen' { '--temp 0.6 --top-p 0.95 --top-k 20 --min-p 0' }
        'gptoss' { '--temp 1.0 --top-p 1.0 --top-k 0' }
        default { '--temp 0.6 --top-p 0.95 --min-p 0.01' }
    }
}

# Metadata GGUF lokal. Berhenti begitu masuk bagian tokenizer (ratusan ribu string yang tidak dibutuhkan).
function Read-Gguf($path) {
    $fixed = @{ 0 = 1; 1 = 1; 2 = 2; 3 = 2; 4 = 4; 5 = 4; 6 = 4; 7 = 1; 10 = 8; 11 = 8; 12 = 8 }
    $fs = [IO.File]::Open($path, 'Open', 'Read', 'Read')
    $br = New-Object IO.BinaryReader $fs
    try {
        if ($UTF8.GetString($br.ReadBytes(4)) -ne 'GGUF') { throw 'bukan file GGUF' }
        [void]$br.ReadUInt32(); [void]$br.ReadUInt64()
        $n = $br.ReadUInt64()
        $meta = @{}
        for ($i = 0; $i -lt $n; $i++) {
            $key = $UTF8.GetString($br.ReadBytes([int]$br.ReadUInt64()))
            $type = [int]$br.ReadUInt32()
            if ($key.StartsWith('tokenizer.') -and $meta.ContainsKey('general.architecture') -and
                $meta.ContainsKey("$($meta['general.architecture']).block_count")) { break }
            if ($type -eq 8) { $meta[$key] = $UTF8.GetString($br.ReadBytes([int]$br.ReadUInt64())) }
            elseif ($type -eq 9) {
                $at = [int]$br.ReadUInt32(); $cnt = [long]$br.ReadUInt64()
                if ($fixed.ContainsKey($at)) { [void]$fs.Seek($fixed[$at] * $cnt, 'Current') }
                elseif ($at -eq 8) { for ($k = 0; $k -lt $cnt; $k++) { [void]$fs.Seek([long]$br.ReadUInt64(), 'Current') } }
                else { throw "array GGUF tipe $at tidak dikenal" }
            }
            elseif ($type -eq 4) { $meta[$key] = $br.ReadUInt32() }
            elseif ($type -eq 5) { $meta[$key] = $br.ReadInt32() }
            elseif ($type -eq 10) { $meta[$key] = $br.ReadUInt64() }
            elseif ($fixed.ContainsKey($type)) { [void]$fs.Seek($fixed[$type], 'Current') }
            else { throw "tipe GGUF tidak dikenal: $type" }
        }
        $arch = [string]$meta['general.architecture']
        $num = { param($k) if ($meta.ContainsKey("$arch.$k")) { [int]$meta["$arch.$k"] } else { 0 } }
        return [pscustomobject]@{ Arch = $arch; Blocks = (& $num 'block_count'); Experts = (& $num 'expert_count') }
    }
    finally { $br.Close() }
}

# ------------------------------ SERVER ---------------------------------------
function Server-Has($name) {
    if (-not (Get-Variable HELPTXT -Scope Script -ErrorAction SilentlyContinue)) {
        $fresh = (Test-Path -LiteralPath $HELP_FILE) -and (Get-Item -LiteralPath $HELP_FILE).Length -gt 0 -and
            (Get-Item -LiteralPath $HELP_FILE).LastWriteTimeUtc -gt (Get-Item -LiteralPath $LLAMA_BIN).LastWriteTimeUtc
        if (-not $fresh) { Write-Text $HELP_FILE ((Invoke-Native $LLAMA_BIN @('--help')).Out -join "`n") }
        $script:HELPTXT = [IO.File]::ReadAllText($HELP_FILE, $UTF8)
    }
    return $HELPTXT.Contains($name)
}

# Argumen llama-server dari coder.env + models\<id>.env. $over: nilai percobaan saat tuning.
function Server-Args($over = @{}) {
    $a = @('-m', $MENV.MODEL_PATH, '--alias', $MENV.MODEL_ALIAS, '-c', $MENV.CTX_SIZE, '-np', '1',
        '-b', (Val $CFG 'BATCH' $DEFAULT_BATCH), '-ub', (Val $CFG 'UBATCH' $DEFAULT_UBATCH), '-t', (Val $CFG 'THREADS' '4'),
        '--jinja', '--metrics', '--port', "$PORT")
    # NO_API_KEY=1: tanpa API key, tapi server hanya bisa diakses dari komputer ini
    if (No-Key) { $a += '--host', '127.0.0.1' } else { $a += '--host', '0.0.0.0', '--api-key-file', $KEY_FILE }
    if (Server-Has '--flash-attn') { $a += '-fa', 'on', '--cache-type-k', 'q8_0', '--cache-type-v', 'q8_0' }
    if (Server-Has '--load-mode') { $a += '--load-mode', 'none' } elseif (Server-Has '--no-mmap') { $a += '--no-mmap' }
    if ((Val (Read-Env $LLAMA_MARK) 'BACKEND' '') -like 'cpu*') { $a += '-ngl', '0' }
    elseif ($MENV.MODEL_KIND -eq 'moe') {
        $n = if ($over.ContainsKey('N_CPU_MOE')) { $over.N_CPU_MOE } else { $MENV.N_CPU_MOE }
        $a += '-ngl', '99', '--n-cpu-moe', "$n"
    }
    else {
        $n = if ($over.ContainsKey('NGL')) { $over.NGL } else { $MENV.NGL }
        $a += '-ngl', "$n"
        if ("$n" -eq '0' -and (Server-Has '--device')) { $a += '--device', 'none' }   # murni CPU
    }
    $a += @([string]$MENV.SAMPLING -split '\s+' | Where-Object { $_ })
    if (Server-Has '--reasoning-budget') {
        if ((Val $CFG 'THINKING' '1') -eq '0') { $a += '--reasoning-budget', '0' }
        elseif ([string](Val $CFG 'THINKING_BUDGET' '-1') -match '^[1-9]\d*$') { $a += '--reasoning-budget', $CFG.THINKING_BUDGET }
    }
    return @($a | ForEach-Object { "$_" })
}

# Proses server yang dinyalakan llmctl, atau $null. Nama proses dicek karena PID bisa dipakai ulang Windows.
function Get-ServerProc {
    $id = Read-Lines $PID_FILE | Select-Object -First 1
    if ("$id" -notmatch '^\d+$') { return $null }
    $p = Get-Process -Id ([int]$id) -ErrorAction SilentlyContinue
    if ($p -and $p.ProcessName -eq 'llama-server') { return $p }
    return $null
}
function Start-Hidden([string[]]$arguments, [string]$log) {
    if (Test-Path -LiteralPath $log) { Move-Item -LiteralPath $log -Destination "$log.1" -Force }
    $all = $arguments + @('--log-file', $log)
    if (Server-Has '--log-colors') { $all += '--log-colors', 'off' }
    # Tanpa -Redirect*: proses lepas dari jendela ini, jadi tetap hidup setelah terminal ditutup
    return Start-Process -FilePath $LLAMA_BIN -ArgumentList (($all | ForEach-Object { Quote-Arg $_ }) -join ' ') `
        -WorkingDirectory $LLAMA_BIN_DIR -WindowStyle Hidden -PassThru
}
function Stop-Proc($p) {
    if (-not $p) { return }
    try { if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction Stop; [void]$p.WaitForExit(15000) } }
    catch { if (Get-Process -Id $p.Id -ErrorAction SilentlyContinue) { throw } }
}
function Stop-Server {
    $p = Get-ServerProc
    if (Test-Path -LiteralPath $PID_FILE) { Remove-Item -LiteralPath $PID_FILE -Force }   # dihapus dulu: berhenti yang disengaja
    Stop-Proc $p
    return [bool]$p
}
function Test-Health { (Invoke-Http -url "http://127.0.0.1:$PORT/health" -timeoutSec 2 -Local).Status }
function Wait-Health($p, [int]$limitSec) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $limitSec) {
        if ($p.HasExited) { Write-Host ''; return $false }
        if ((Test-Health) -eq 200) { Write-Host ''; return -not $p.HasExited }
        Write-Host '.' -NoNewline
        Start-Sleep -Milliseconds 1500
    }
    Write-Host ''
    return $false
}

function Show-Diagnosis([string[]]$arguments, [string]$log) {
    $lines = @(Read-Lines $log | Where-Object { $_.Trim() })
    if (-not $lines.Count) {
        # Berhenti sebelum sempat menulis log (mis. argumen ditolak): ambil pesannya langsung dari program
        $lines = @((Invoke-Native $LLAMA_BIN ($arguments + '--version')).Out)
    }
    Write-Host ''
    Write-Host '--- 15 baris log terakhir ---' -ForegroundColor Yellow
    $lines | Select-Object -Last 15 | ForEach-Object { Write-Host "  $_" }
    Write-Host '-----------------------------' -ForegroundColor Yellow
    $t = $lines -join "`n"
    if ($t -match 'address already in use|couldn.t bind|failed to bind') {
        Warn "Port $PORT sudah dipakai aplikasi lain. Cek: Get-NetTCPConnection -LocalPort $PORT -State Listen"
        Info "Ganti port: ubah PORT= di $ENV_FILE, lalu: $CLI restart"
    }
    elseif ($t -match 'OutOfDeviceMemory|failed to allocate|out of memory|vk::|ErrorDeviceLost') {
        Warn "Memori GPU tidak cukup. Coba: $CLI tune, atau jalankan di CPU dengan NGL=0 di $(Join-Path $MODEL_CONF_DIR "$ACTIVE_ID.env")"
    }
    elseif ($t -match 'unknown model architecture|unknown architecture|failed to load model') {
        Warn "llama.cpp belum mengenali model ini atau filenya rusak. Coba: $CLI update"
    }
    elseif ($t -match 'invalid argument|unknown argument|unrecognized') {
        Warn "Ada parameter yang tidak dikenal llama.cpp versi ini. Coba: $CLI update"
    }
    Info "Log lengkap: $log | melihat error langsung: $CLI serve"
}

# Nyalakan ulang server dan tunggu sampai siap. Butuh Load-Env + Load-ModelEnv.
function Restart-Server {
    if (-not (Test-Path -LiteralPath $LLAMA_BIN)) { Err "llama.cpp belum terpasang. Jalankan: $CLI run-steps build"; return $false }
    if (-not (Test-Path -LiteralPath $MENV.MODEL_PATH)) { Err "File model tidak ada: $($MENV.MODEL_PATH)"; return $false }
    [void](Stop-Server)
    if ((Test-Health) -ne 0) {
        Err "Port $PORT sudah dipakai program lain. Ubah PORT= di $ENV_FILE atau tutup program itu."
        return $false
    }
    $a = Server-Args
    $p = Start-Hidden $a $LOG_FILE
    Write-Text $PID_FILE "$($p.Id)`n"
    Info 'Memuat model (bisa 1-3 menit untuk model besar)'
    if (Wait-Health $p 600) { Ok 'Server siap'; return $true }
    if (-not $p.HasExited) { Err 'Server tidak siap dalam 10 menit.' } else { Err 'Server berhenti saat memuat model.' }
    Show-Diagnosis $a $LOG_FILE
    return $false
}

# ------------------------------- UJI KECEPATAN -------------------------------
function New-Prompt([int]$tokens) {
    $sb = New-Object Text.StringBuilder
    for ($i = 0; $sb.Length -lt $tokens * 4; $i++) {
        [void]$sb.Append(@"
def proses_data_$i(items, ambang=$i):
    """Memfilter item di atas ambang $i lalu menjumlahkan hasil kalinya."""
    hasil = []
    for idx, nilai in enumerate(items):
        if nilai > ambang and idx % $($i % 7 + 2) == 0:
            hasil.append(nilai * $($i % 5 + 1))
    if not hasil:
        raise ValueError("tidak ada data di atas ambang $i")
    return sum(hasil), len(hasil)


"@)
    }
    return $sb.ToString()
}
function Request-Timings([int]$promptTokens, [int]$maxTokens) {
    $body = @{
        model = $MENV.MODEL_ALIAS; max_tokens = $maxTokens; temperature = 0.6
        cache_prompt = $false   # ukur ulang harus membaca seluruh prompt lagi
        chat_template_kwargs = @{ enable_thinking = $false }
        messages = @(@{ role = 'user'; content = "Ringkas apa yang dilakukan kode berikut dalam 5 poin singkat.`n`n" + (New-Prompt $promptTokens) })
    } | ConvertTo-Json -Depth 6 -Compress
    $r = Invoke-Http -url "http://127.0.0.1:$PORT/v1/chat/completions" -body $body -bearer (Admin-Key) -timeoutSec 1800 -Local
    if ($r.Status -ne 200) { return $null }
    $t = (ConvertFrom-Json $r.Body).timings
    if ($null -eq $t) { return $null }
    return [pscustomobject]@{
        Pn = [int]$t.prompt_n; Pps = [double]$t.prompt_per_second; Gn = [int]$t.predicted_n; Gps = [double]$t.predicted_per_second
    }
}
function Bench-One([int]$tokens, [int]$max) {
    $t = Request-Timings $tokens $max
    if ($t) { Ok "Baca $($t.Pn) token @ $(F1 $t.Pps) tok/s | tulis $($t.Gn) token @ $(F1 $t.Gps) tok/s" }
    else { Warn "Request gagal. Cek: $CLI status" }
}

# --------------------------- MANAJEMEN MODEL ---------------------------------
function Model-Downloaded($id) { Test-Path -LiteralPath (Join-Path $MODEL_CONF_DIR "$id.env") }
function Assert-Id($id) { if ($id -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$' -or $id -match '\.\.') { Die "ID model tidak valid: '$id'" } }

function Install-Model($id, $repo, $quant, [double]$total, [double]$active, [int]$ctx, $samp) {
    Assert-Id $id; Assert-Repo $repo
    if (-not (Test-Path -LiteralPath $LLAMA_BIN)) { Die "llama.cpp belum terpasang. Jalankan: $CLI run-steps build" }
    Detect-Hw
    Step "Cek model $id ($repo, $quant)"
    $files = @(Hf-QuantFiles $repo $quant)
    if (-not $files.Count) {
        $list = @(Hf-QuantList $repo)
        if (-not $list.Count) { Die "Tidak bisa membaca daftar file di $repo. Periksa nama repo dan koneksi internet." }
        Err "Kuantisasi '$quant' tidak ditemukan di $repo."
        Info 'Kuantisasi yang tersedia:'
        foreach ($q in $list) { Write-Host "   $($q.Quant.PadRight(16)) $((F1 ($q.Bytes / 1GB)).PadLeft(6)) GiB" }
        exit 1
    }
    foreach ($f in $files) { if ($f.Path -match '(^|/)\.\.(/|$)|^[/\\]|[\\:]') { Die "Nama file mencurigakan di repo: $($f.Path)" } }
    $size = [Math]::Round(($files | Measure-Object Size -Sum).Sum / 1GB, 1)
    $dir = Join-Path $MODELS_ROOT $id
    $local = @($files | ForEach-Object { Join-Path $dir ($_.Path -replace '/', '\') })
    $have = $true
    for ($i = 0; $i -lt $files.Count; $i++) {
        if (-not (Test-Path -LiteralPath $local[$i]) -or (Get-Item -LiteralPath $local[$i]).Length -ne $files[$i].Size) { $have = $false }
    }
    $rate = Rate-Model ([Math]::Max($size, 0.1)) $total $active $have
    Print-Hw
    $kindTxt = if ($active -gt 0) { "MoE $($total)B, aktif $($active)B" } else { "dense $($total)B" }
    Write-Host "  Model   : $id ($(F1 $size) GiB, $kindTxt)"
    Write-Host '  Rating  : ' -NoNewline; Write-Level $rate.Level; Write-Host " perkiraan ~$($rate.Tps) tok/s | $($rate.Why)"
    if ($rate.Level -eq 'BAHAYA') {
        if ($OPT.FORCE -ne '1') { Die "Model ini berisiko untuk PC ini (sangat lambat atau crash). Kalau tetap mau: $CLI FORCE=1 model use $id" }
        Warn 'FORCE=1: tetap dilanjutkan atas risiko sendiri'
    }
    elseif ($rate.Level -eq 'SEDANG') {
        if (-not (Confirm-Yes "Model ini bisa jalan tapi ada keterbatasan ($($rate.Why)). Lanjut?")) { Die 'Dibatalkan.' }
    }

    if ($have) { Ok 'File model sudah ada, unduhan dilewati' }
    else {
        Step "Unduh $(F1 $size) GiB ke $dir"
        if (-not (Is-Trusted $repo)) { Warn "Uploader '$(($repo -split '/')[0])' tidak ada di daftar terpercaya. Pastikan Anda yakin dengan sumbernya." }
        for ($i = 0; $i -lt $files.Count; $i++) {
            if ((Test-Path -LiteralPath $local[$i]) -and (Get-Item -LiteralPath $local[$i]).Length -eq $files[$i].Size) { continue }
            Info "File $($i + 1) dari $($files.Count): $($files[$i].Path)"
            $enc = (($files[$i].Path -split '/') | ForEach-Object { [Uri]::EscapeDataString($_) }) -join '/'
            if (-not (Save-Url "https://huggingface.co/$repo/resolve/main/$enc" $local[$i] $files[$i].Size)) {
                Die 'Unduhan gagal. Jalankan perintah yang sama lagi untuk melanjutkan dari posisi terakhir.'
            }
        }
        Ok 'Unduhan selesai'
    }

    Step 'Baca metadata model'
    $first = $local[0]
    try { $g = Read-Gguf $first } catch { Die "Gagal membaca metadata GGUF: $($_.Exception.Message)" }
    $blocks = if ($g.Blocks -gt 0) { $g.Blocks } else { 48 }
    $kind = if ($g.Experts -gt 0) { 'moe' } else { 'dense' }
    Ok "Arsitektur: $($g.Arch) | layer: $blocks | expert: $($g.Experts) | tipe: $kind"

    # Perkiraan awal pembagian GPU/CPU; dirapikan oleh 'tune'
    $gpuAvail = [Math]::Max($HW.Vram * 0.9 - 1.5, 0)
    $fits = $gpuAvail -gt 0 -and $size -le $gpuAvail
    $ngl = 99; $ncpu = 0
    if ($kind -eq 'moe') {
        if (-not $fits) { $ncpu = [Math]::Min($blocks, [int][Math]::Ceiling($blocks * (1 - [Math]::Max(($gpuAvail - 1) / $size, 0)))) }
    }
    elseif (-not $fits) { $ngl = [int][Math]::Floor($blocks * $gpuAvail / $size) }
    if ($HW.Vram -lt 2 -and $HW.Gpu.Name) {
        Info "VRAM khusus hanya $(F1 $HW.Vram) GiB (iGPU). Model dijalankan di CPU dulu; jalankan tuning untuk mencoba iGPU."
    }

    $mf = Join-Path $MODEL_CONF_DIR "$id.env"
    if ([string](Read-Env $mf)['MODEL_PATH'] -eq $first) { Ok "Konfigurasi & hasil tuning lama untuk $id dipertahankan" }
    else {
        Write-Text $mf @"
# Konfigurasi model $id. Setelah mengedit: $CLI restart
MODEL_ID="$id"
MODEL_REPO="$repo"
MODEL_QUANT="$quant"
MODEL_PATH="$first"
MODEL_ALIAS="$id"
MODEL_KIND=$kind
BLOCK_COUNT=$blocks
SIZE_GIB=$(F1 $size)
TOTAL_B=$total
ACTIVE_B=$active
# MoE: expert dari N layer pertama di RAM (makin kecil = makin cepat, sampai VRAM habis)
N_CPU_MOE=$ncpu
# Dense: jumlah layer di GPU (makin besar = makin cepat, sampai VRAM habis)
NGL=$ngl
CTX_SIZE=$ctx
SAMPLING="$(Sampling-Args $samp)"

"@.Replace("`r`n", "`n")
        Ok "Konfigurasi model: $mf"
    }
    Set-Kv $ENV_FILE 'ACTIVE_MODEL' $id
    Ok "Model aktif: $id"
    Load-Env; Load-ModelEnv
    if (-not (Restart-Server)) { exit 1 }
    Info 'Tes cepat...'
    Bench-One 1500 200
    if (Needs-Tune) { Info "Disarankan: $CLI tune   (cari pengaturan GPU tercepat untuk model ini)" }
}
function Needs-Tune {
    if ((Val (Read-Env $LLAMA_MARK) 'BACKEND' 'cpu') -like 'cpu*') { return $false }
    if ($MENV.MODEL_KIND -eq 'moe') { return [int]$MENV.N_CPU_MOE -gt 0 }
    return [int]$MENV.NGL -ne 99
}

function Model-List {
    $script:ACTIVE_ID = [string](Read-Env $ENV_FILE)['ACTIVE_MODEL']
    Detect-Hw
    Step 'Katalog model untuk PC ini'
    Print-Hw
    Write-Host ''
    Write-Host ('   NO   ' + 'ID'.PadRight(19) + 'RATING     GiB   ~tok/s  KETERANGAN')
    $n = 0
    foreach ($c in $CATALOG) {
        $n++
        $have = Model-Downloaded $c.Id
        $r = Rate-Model $c.Size $c.Total $c.Active $have
        $mark = if ($ACTIVE_ID -eq $c.Id) { '*' } elseif ($have) { '+' } else { ' ' }
        Write-Host "$mark $("$n".PadLeft(3)))  $($c.Id.PadRight(19))" -NoNewline
        Write-Level $r.Level
        Write-Host "$((F1 $c.Size).PadLeft(7)) $($r.Tps.PadLeft(8))  $($c.Desc)"
        Write-Host "$(' ' * 26)$($r.Why)" -ForegroundColor DarkGray
    }
    Write-Host @"

  * aktif   + sudah diunduh   (ukuran dan kecepatan adalah perkiraan)
  AMAN   = muat lega & cukup cepat (>= 10 tok/s)
  SEDANG = jalan, tapi RAM mepet atau lambat (perlu konfirmasi)
  BAHAYA = tidak muat / disk kurang / terlalu lambat (ditolak kecuali FORCE=1)

  Pasang: $CLI model use <nomor|id>   atau cukup: $CLI model use   (pilih interaktif)
"@
}

function Model-Use([string]$sel) {
    Load-Env
    if (-not $sel) {
        Model-List
        Write-Host ''
        $sel = Read-Host 'Ketik NOMOR atau ID model yang dipilih (kosong = batal)'
        if (-not $sel) { Die 'Dibatalkan.' }
    }
    $c = if ($sel -match '^\d+$') { @($CATALOG)[[int]$sel - 1] } else { $CATALOG | Where-Object { $_.Id -eq $sel } }
    if ($sel -eq '0') { $c = $null }
    if (-not $c -and $sel -match '^[A-Za-z0-9._-]+$' -and (Model-Downloaded $sel)) {
        # Model custom (dipasang lewat use-hf): ambil data dari konfigurasinya
        $e = Read-Env (Join-Path $MODEL_CONF_DIR "$sel.env")
        $c = [pscustomobject]@{
            Id = $e.MODEL_ID; Repo = $e.MODEL_REPO; Quant = $e.MODEL_QUANT; Total = [double]$e.TOTAL_B; Active = [double]$e.ACTIVE_B
            Ctx = [int]$e.CTX_SIZE; Samp = (Samp-Of $e.MODEL_REPO)
        }
    }
    if (-not $c) { Die "Pilihan '$sel' tidak ada di katalog. Lihat: $CLI model list" }
    Write-Host "`n  [✔] Dipilih: $($c.Id)" -ForegroundColor Green
    Install-Model $c.Id $c.Repo $c.Quant $c.Total $c.Active $c.Ctx $c.Samp
}

function Search-Hf([string]$text, [int]$limit) {
    $q = [Uri]::EscapeDataString((Hf-RepoId $text))
    $r = Hf-Json "models?search=$q&filter=gguf&sort=downloads&direction=-1&limit=$limit" 30
    if ($null -eq $r) { Die 'Gagal menghubungi Hugging Face. Periksa koneksi internet.' }
    foreach ($x in @($r)) {
        if ($null -eq $x -or -not $x.PSObject.Properties['id']) { continue }
        $dl = if ($x.PSObject.Properties['downloads']) { [long]$x.downloads } else { 0 }
        [pscustomobject]@{ Id = [string]$x.id; Downloads = $dl; Trusted = (Is-Trusted $x.id) }
    }
}
function Model-Search([string]$text) {
    if (-not $text) { Die "Pakai: $CLI model search <kata kunci>" }
    Step "Hasil pencarian GGUF: $text"
    Write-Host "`n      $('REPO'.PadRight(62))     DOWNLOAD"
    foreach ($x in @(Search-Hf $text 20)) {
        Write-Host $(if ($x.Trusted) { '  [v] ' } else { '      ' }) -ForegroundColor Green -NoNewline
        Write-Host "$($x.Id.PadRight(62)) $("$($x.Downloads)".PadLeft(12))"
    }
    Write-Host "`n  [v] = uploader terpercaya. Berhati-hatilah dengan uploader yang tidak dikenal."
    Write-Host "  Lihat kuantisasi + rating: $CLI model check <repo>"
}

function Model-Check([string]$repo) {
    if (-not $repo) { Die "Pakai: $CLI model check <repo>" }
    $repo = Hf-RepoId $repo
    Assert-Repo $repo
    Detect-Hw
    Step "Cek $repo"
    if (-not (Is-Trusted $repo)) { Warn "Uploader '$(($repo -split '/')[0])' tidak ada di daftar terpercaya." }
    $i = Hf-Info $repo
    if (-not $i) { Die 'Repo tidak ditemukan atau Hugging Face tidak bisa dihubungi.' }
    Print-Hw
    Info "Arsitektur: $(if ($i.Arch) { $i.Arch } else { '?' }) | $(if ($i.Active -gt 0) { "MoE $($i.Total)B, aktif ~$($i.Active)B" } else { "dense $($i.Total)B" })"
    Write-Host "`n   NO   $('KUANTISASI'.PadRight(19))    GiB  RATING    ~tok/s  CATATAN"
    $n = 0
    foreach ($q in @(Hf-QuantList $repo)) {
        $n++
        $s = [Math]::Max([Math]::Round($q.Bytes / 1GB, 1), 0.1)
        $r = Rate-Model $s $i.Total $i.Active $false
        $rec = if ($q.Quant -match '^(UD-)?Q4_K_M$') { ' ★ disarankan' } else { '' }
        Write-Host "  $("$n".PadLeft(3)))  $($q.Quant.PadRight(19)) $((F1 $s).PadLeft(6))  " -NoNewline
        Write-Level $r.Level
        Write-Host " $($r.Tps.PadLeft(8))  $($r.Why)$rec"
    }
    Write-Host "`n  Pasang: $CLI model use-hf $repo <NOMOR|KUANTISASI> [id]"
    Write-Host '  Saran: Q4_K_M / UD-Q4_K_M adalah titik seimbang kualitas vs ukuran.'
}

function Model-UseHf([string]$repo, [string]$quant, [string]$id) {
    if (-not $repo) { Die "Pakai: $CLI model use-hf <repo> [nomor|kuantisasi] [id]" }
    Load-Env
    $repo = Hf-RepoId $repo
    Assert-Repo $repo
    if (-not $quant) {
        Model-Check $repo
        Write-Host ''
        $quant = Read-Host 'Ketik NOMOR kuantisasi yang dipilih (kosong = batal)'
        if (-not $quant) { Die 'Dibatalkan.' }
    }
    if ($quant -match '^\d+$') {
        $list = @(Hf-QuantList $repo)
        if ([int]$quant -lt 1 -or [int]$quant -gt $list.Count) { Die 'Nomor kuantisasi tidak valid.' }
        $quant = $list[[int]$quant - 1].Quant
    }
    Write-Host "`n  [✔] Dipilih: $repo · $quant" -ForegroundColor Green
    if (-not $id) { $id = ("$(($repo -split '/')[-1])-$quant".ToLowerInvariant() -replace '-gguf', '' -replace '[^a-z0-9.]+', '-').Trim('-', '.') }
    $i = Hf-Info $repo
    if (-not $i) { Die 'Repo tidak ditemukan atau Hugging Face tidak bisa dihubungi.' }
    Install-Model $id $repo $quant $i.Total $i.Active 32768 (Samp-Of $repo)
}

function Installed-Models { @(Get-ChildItem -LiteralPath $MODEL_CONF_DIR -Filter '*.env' -File -ErrorAction SilentlyContinue | ForEach-Object { Read-Env $_.FullName }) }
function Model-Installed {
    Load-Env
    Step 'Model terpasang'
    foreach ($e in (Installed-Models)) {
        $mark = if ($ACTIVE_ID -eq $e.MODEL_ID) { '*' } else { ' ' }
        $t = if ($e.MODEL_KIND -eq 'moe') { "n-cpu-moe=$($e.N_CPU_MOE)" } else { "ngl=$($e.NGL)" }
        Write-Host "$mark $(([string]$e.MODEL_ID).PadRight(32)) $(([string]$e.SIZE_GIB).PadLeft(6)) GiB  $(([string]$e.MODEL_KIND).PadRight(6)) $($t.PadRight(14)) ctx=$($e.CTX_SIZE)"
    }
    Write-Host "`n  * aktif. Ganti model: $CLI model use <id>"
}
function Model-Remove([string]$id) {
    if (-not $id) { Die "Pakai: $CLI model remove <id>" }
    Assert-Id $id
    Load-Env
    if ($id -eq $ACTIVE_ID) { Die "Model '$id' sedang aktif. Aktifkan model lain dulu." }
    $dir = Join-Path $MODELS_ROOT $id
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { Die "Folder $dir tidak ada." }
    $sz = (Get-ChildItem -LiteralPath $dir -Recurse -File -Force | Measure-Object Length -Sum).Sum / 1GB
    if (-not (Confirm-Yes "Hapus $dir ($(F1 $sz) GiB)?")) { Die 'Dibatalkan.' }
    Remove-Item -LiteralPath $dir -Recurse -Force
    foreach ($x in 'env', 'tune.tsv') {
        $f = Join-Path $MODEL_CONF_DIR "$id.$x"
        if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force }
    }
    Ok "Model $id dihapus"
}

# --------------------------- MANAJEMEN TOKEN ---------------------------------
function Get-Tokens {
    foreach ($l in (Read-Lines $TOKENS_FILE)) {
        $f = $l -split "`t"
        if ($f.Count -ge 2 -and $f[0]) { [pscustomobject]@{ Name = $f[0]; Key = $f[1]; Date = $(if ($f.Count -gt 2) { $f[2] } else { '' }) } }
    }
}
function Save-Tokens($list) {
    Write-Text $TOKENS_FILE ((@($list | ForEach-Object { "$($_.Name)`t$($_.Key)`t$($_.Date)" }) -join "`n") + "`n")
    Write-Text $KEY_FILE ((@($list | ForEach-Object { $_.Key }) -join "`n") + "`n")
}
function New-Token($name, $key) {
    if (-not $key) {
        $b = New-Object byte[] 24
        $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
        $rng.GetBytes($b)
        $rng.Dispose()
        $key = 'sk-local-' + (($b | ForEach-Object { $_.ToString('x2') }) -join '')
    }
    return [pscustomobject]@{ Name = $name; Key = $key; Date = (Get-Date).ToString('yyyy-MM-dd', $INV) }
}
function Token-Table {
    Write-Host "   NO   $('NAMA'.PadRight(20)) $('KUNCI'.PadRight(22)) DIBUAT"
    $n = 0
    foreach ($t in @(Get-Tokens)) {
        $n++
        $mask = if ($t.Key.Length -gt 18) { $t.Key.Substring(0, 12) + '...' + $t.Key.Substring($t.Key.Length - 4) } else { '****' }
        Write-Host "  $("$n".PadLeft(3)))  $($t.Name.PadRight(20)) $($mask.PadRight(22)) $($t.Date)"
    }
}
function Pick-Token($verb) {
    Token-Table
    $sel = Read-Host "Ketik NOMOR atau NAMA token yang akan $verb (kosong = batal)"
    if (-not $sel) { Die 'Dibatalkan.' }
    if ($sel -match '^\d+$') {
        $all = @(Get-Tokens)
        if ([int]$sel -lt 1 -or [int]$sel -gt $all.Count) { Die 'Pilihan tidak valid.' }
        return $all[[int]$sel - 1].Name
    }
    return $sel
}
# Token baru baru berlaku setelah server dinyalakan ulang
function Apply-Tokens {
    if (Get-ServerProc) { Load-ModelEnv; if (-not (Restart-Server)) { exit 1 } } else { Info 'Server sedang mati; token berlaku saat server dinyalakan.' }
}
function Cmd-Token([string]$sub, [string]$name) {
    Load-Env
    $all = @(Get-Tokens)
    switch ($sub) {
        { $_ -in '', 'list' } { Step 'Daftar token (API key)'; Token-Table }
        'add' {
            if ($name -notmatch '^[A-Za-z0-9._-]+$') { Die "Pakai: $CLI token add <nama>  (huruf, angka, . _ -)" }
            if ($all | Where-Object { $_.Name -eq $name }) { Die "Token '$name' sudah ada." }
            $t = New-Token $name
            Save-Tokens ($all + $t)
            Ok "Token untuk '$($name)':"
            Write-Host "`n  $($t.Key)`n"
            Info 'Berikan ke pengguna lewat jalur aman.'
            Apply-Tokens
        }
        'revoke' {
            if (-not $name) { $name = Pick-Token 'dicabut' }
            if (-not ($all | Where-Object { $_.Name -eq $name })) { Die "Token '$name' tidak ada." }
            if ($all.Count -le 1) { Die 'Tidak bisa mencabut token terakhir.' }
            Save-Tokens @($all | Where-Object { $_.Name -ne $name })
            Ok "Token '$name' dicabut"
            Apply-Tokens
        }
        'show' {
            if (-not $name) { $name = Pick-Token 'ditampilkan' }
            $t = $all | Where-Object { $_.Name -eq $name } | Select-Object -First 1
            if (-not $t) { Die "Token '$name' tidak ada." }
            [Console]::Out.WriteLine($t.Key)
        }
        default { Die 'Subperintah token: list | add <nama> | revoke <nama> | show <nama>' }
    }
}

# ------------------------------ TAHAP INSTAL ---------------------------------
function Is-Arm64 { "$env:PROCESSOR_ARCHITECTURE $env:PROCESSOR_ARCHITEW6432" -match 'ARM64' }

function Step-Preflight {
    Step 'Cek sistem'
    if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
        Die 'PowerShell di PC ini dibatasi oleh kebijakan (AppLocker/WDAC). llmctl tidak bisa jalan; hubungi admin PC.'
    }
    if (-not [Environment]::Is64BitOperatingSystem) { Die 'Butuh Windows 64-bit.' }
    $v = [Environment]::OSVersion.Version
    $name = Cim 'Win32_OperatingSystem' | ForEach-Object { $_.Caption } | Select-Object -First 1
    if ($v.Build -lt $MIN_BUILD) { Die "Windows build $($v.Build) terlalu lama. Butuh Windows 10 versi 1809 (build $MIN_BUILD) atau lebih baru." }
    Ok "OS: $name (build $($v.Build))"
    if (-not (Test-Path -LiteralPath $CURL)) { Die "curl.exe bawaan Windows tidak ada di $CURL. Perbarui Windows dulu." }
    Detect-Hw
    if ($HW.Ram -lt 7) { Warn "RAM $(F1 $HW.Ram) GiB: hanya cukup untuk model terkecil." }
    Ok "RAM: $(F1 $HW.Ram) GiB | thread CPU: $([Environment]::ProcessorCount)"
    if ($HW.Disk -lt 5) { Die "Ruang disk kosong $(F0 $HW.Disk) GiB, butuh minimal 5 GiB." }
    if ($HW.Disk -lt 30) { Warn "Disk kosong $(F0 $HW.Disk) GiB. Model besar butuh 20 GiB atau lebih." }
    Ok "Disk kosong: $(F0 $HW.Disk) GiB"
}

function Missing-Vc { @('vcruntime140.dll', 'vcruntime140_1.dll', 'msvcp140.dll' | Where-Object { -not (Test-Path -LiteralPath (Join-Path $SYS32 $_)) }) }
function Step-Packages {
    Step 'Visual C++ Runtime'
    $miss = @(Missing-Vc)
    if (-not $miss.Count) { Ok 'Sudah terpasang'; return }
    Info "Belum ada: $($miss -join ', '). Mengunduh pemasang resmi dari Microsoft..."
    $arch = if (Is-Arm64) { 'arm64' } else { 'x64' }
    $exe = Join-Path $env:TEMP "llmctl-vc_redist-$PID.exe"
    try {
        if (-not (Save-Url "https://aka.ms/vs/17/release/vc_redist.$arch.exe" $exe 0)) { Die 'Gagal mengunduh VC++ Runtime. Periksa koneksi internet.' }
        $sig = Get-AuthenticodeSignature -LiteralPath $exe
        if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
            Die 'Tanda tangan digital pemasang VC++ tidak valid, pemasangan dibatalkan.'
        }
        Info 'Windows akan meminta izin (UAC). Pilih Yes.'
        try { $p = Start-Process -FilePath $exe -ArgumentList '/install /passive /norestart' -Verb RunAs -Wait -PassThru }
        catch { Die 'Izin admin ditolak. VC++ Runtime dibutuhkan llama.cpp; ulangi langkah ini dan pilih Yes.' }
        if ($p.ExitCode -eq 3010) { Warn 'Windows perlu di-restart untuk menyelesaikan pemasangan VC++ Runtime.' }
    }
    finally { Remove-Item -LiteralPath $exe, "$exe.part" -Force -ErrorAction SilentlyContinue }
    $miss = @(Missing-Vc)
    if ($miss.Count) { Die "VC++ Runtime belum lengkap ($($miss -join ', ')), kode pemasang $($p.ExitCode)." }
    Ok 'VC++ Runtime terpasang'
}

function Step-Ram {
    Step 'Cek RAM (XMP)'
    Detect-Hw
    if (-not $HW.MtsKnown) { Warn 'Kecepatan RAM tidak terbaca. Pastikan XMP/EXPO aktif di BIOS.' }
    elseif ($HW.Mts -lt 3000) { Warn "RAM berjalan di $($HW.Mts) MT/s. Kalau di bawah rating RAM Anda, aktifkan XMP/EXPO di BIOS (model bisa jauh lebih cepat)." }
    else { Ok "Kecepatan RAM: $($HW.Mts) MT/s" }
    if ($HW.Channels -eq 1) { Warn 'Hanya 1 keping RAM (single channel). Dua keping membuat model di CPU sekitar 2x lebih cepat.' }
    elseif ($HW.Modules -gt 0) { Ok "Jumlah keping RAM: $($HW.Modules)" }
}

# Jenis paket llama.cpp yang dicoba, dari yang paling cepat
function Backend-Order {
    $want = $OPT.LLAMA_BACKEND.ToLowerInvariant()
    if ($want) {
        if ('cuda', 'vulkan', 'cpu' -notcontains $want) { Die 'LLAMA_BACKEND harus cuda, vulkan, atau cpu.' }
        return @($want)
    }
    if (Is-Arm64) { return @('cpu') }
    Detect-Hw
    $o = @()
    if ($HW.Gpu.Vendor -eq 'nvidia' -and $HW.Gpu.Cuda -gt 0) { $o += 'cuda' }
    if ($HW.Gpu.Name -and (Test-Path -LiteralPath (Join-Path $SYS32 'vulkan-1.dll'))) { $o += 'vulkan' }
    return $o + 'cpu'
}
function Step-Gpu {
    Step 'Cek GPU'
    Detect-Hw
    $g = $HW.Gpu
    if (-not $g.Name) { Warn 'GPU tidak terdeteksi. Model akan berjalan di CPU.' }
    else {
        Ok "GPU: $($g.Name) | VRAM khusus $(F1 $g.VramGib) GiB | driver $($g.Driver)"
        if ($g.Vendor -eq 'nvidia' -and $g.Cuda -le 0) { Warn 'Driver NVIDIA belum lengkap (nvidia-smi tidak ada). Pasang driver terbaru dari nvidia.com supaya CUDA bisa dipakai.' }
        elseif ($g.Cuda -gt 0) { Ok "CUDA didukung driver: $(F1 $g.Cuda)" }
    }
    $names = @{ cuda = 'CUDA (NVIDIA)'; vulkan = 'Vulkan'; cpu = 'CPU' }
    Ok "Versi llama.cpp yang akan dipakai: $($names[@(Backend-Order)[0]])"
}

# File rilis untuk satu jenis paket. $rel = satu rilis dari API GitHub.
function Pick-Assets($rel, $backend) {
    $arch = if (Is-Arm64) { 'arm64' } else { 'x64' }
    if ($backend -ne 'cuda') { return @($rel.assets | Where-Object { $_.name -match "^llama-b\d+-bin-win-$backend-$arch\.zip$" } | Select-Object -First 1) }
    $best = $null; $bestV = $null
    foreach ($a in $rel.assets) {
        if ($a.name -notmatch '^llama-b\d+-bin-win-cuda-(\d+\.\d+)-x64\.zip$') { continue }
        $v = [version]$Matches[1]
        if ($HW.Gpu.Cuda -gt 0 -and $v.Major -gt [Math]::Floor($HW.Gpu.Cuda)) { continue }          # driver terlalu lama
        if ($v.Major -ge 13 -and $HW.Gpu.ComputeCap -gt 0 -and $HW.Gpu.ComputeCap -lt 7.5) { continue }   # CUDA 13 butuh RTX 20 / GTX 16 ke atas
        if ($null -eq $bestV -or $v -gt $bestV) { $best = $a; $bestV = $v }
    }
    if (-not $best) { return @() }
    $rt = $rel.assets | Where-Object { $_.name -eq "cudart-llama-bin-win-cuda-$bestV-x64.zip" } | Select-Object -First 1
    if (-not $rt) { return @() }
    return @($best, $rt)
}

function Install-Llama {
    Step 'Pasang llama.cpp (rilis resmi ggml-org/llama.cpp)'
    Detect-Hw
    $r = Invoke-Http -url $LLAMA_REPO_API -timeoutSec 30
    if ($r.Status -ne 200) { Die "Gagal membaca daftar rilis llama.cpp dari GitHub (HTTP $($r.Status)). Coba lagi beberapa menit lagi." }
    $rels = ConvertFrom-Json $r.Body
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $tmp = Join-Path $LLAMA_DIR 'unduhan'
    foreach ($backend in @(Backend-Order)) {
        # Rilis terbaru kadang belum punya paket lengkap: cari di beberapa rilis terakhir
        $rel = $null; $assets = @()
        foreach ($x in @($rels)) {
            $assets = @(Pick-Assets $x $backend | Where-Object { $_ })
            if ($assets.Count) { $rel = $x; break }
        }
        if (-not $rel) { Warn "Paket $backend untuk PC ini tidak ada di rilis terakhir."; continue }
        $old = Read-Env $LLAMA_MARK
        if ((Val $old 'TAG' '') -eq $rel.tag_name -and (Val $old 'ASSET' '') -eq $assets[0].name -and (Test-Path -LiteralPath $LLAMA_BIN)) {
            Ok "llama.cpp sudah versi terbaru: $($rel.tag_name) ($backend)"
            return
        }
        Info "Versi $($rel.tag_name), paket $backend ($(F0 (($assets | Measure-Object size -Sum).Sum / 1MB)) MB)"
        $new = Join-Path $LLAMA_DIR 'bin.new'
        if (Test-Path -LiteralPath $new) { Remove-Item -LiteralPath $new -Recurse -Force }
        foreach ($a in $assets) {
            $zip = Join-Path $tmp $a.name
            if (-not (Test-Path -LiteralPath $zip) -or (Get-Item -LiteralPath $zip).Length -ne [long]$a.size) {
                if (-not (Save-Url $a.browser_download_url $zip ([long]$a.size))) { Die 'Unduhan llama.cpp gagal. Jalankan lagi untuk melanjutkan.' }
            }
            $dg = if ($a.PSObject.Properties['digest']) { [string]$a.digest } else { '' }
            if ($dg -match '^sha256:([0-9a-f]{64})$') {
                $want = $Matches[1]
                if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $want) {
                    Remove-Item -LiteralPath $zip -Force
                    Die "Checksum $($a.name) tidak cocok, file dihapus. Jalankan lagi."
                }
                Ok "Checksum cocok: $($a.name)"
            }
            [IO.Compression.ZipFile]::ExtractToDirectory($zip, $new)
        }
        $exe = Join-Path $new 'llama-server.exe'
        if (-not (Test-Path -LiteralPath $exe)) {   # kalau paket memakai subfolder
            $f = Get-ChildItem -LiteralPath $new -Recurse -Filter 'llama-server.exe' | Select-Object -First 1
            if (-not $f) { Warn "Paket $backend tidak berisi llama-server.exe"; continue }
            $exe = $f.FullName
        }
        $ver = Invoke-Native $exe @('--version')
        if ($ver.Code -ne 0) { Warn "Paket $backend tidak bisa dijalankan di PC ini (kode $($ver.Code)): $($ver.Out | Select-Object -Last 1)"; continue }
        if ($backend -ne 'cpu') {
            $dev = @((Invoke-Native $exe @('--list-devices')).Out | Where-Object { $_ -match "^\s*$backend\d*:" })
            if (-not $dev.Count) { Warn "llama.cpp $backend tidak melihat GPU. Mencoba versi lain..."; continue }
            Ok "GPU terbaca: $($dev[0].Trim())"
        }
        Write-Text (Join-Path (Split-Path $exe -Parent) 'llmctl-build.env') "TAG=$($rel.tag_name)`nBACKEND=$backend`nASSET=$($assets[0].name)`n"
        [void](Swap-Llama (Split-Path $exe -Parent))
        if (Test-Path -LiteralPath $new) { Remove-Item -LiteralPath $new -Recurse -Force }
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        Ok "llama.cpp $($rel.tag_name) ($backend) terpasang di $LLAMA_BIN_DIR"
        return
    }
    Die 'Tidak ada paket llama.cpp yang bisa dijalankan di PC ini.'
}
# Ganti folder bin dengan versi baru. Folder bin yang bukan buatan llmctl dicadangkan, tidak dihapus.
function Swap-Llama($from) {
    [void](Stop-Server)
    $other = @(Get-Process -Name 'llama-server' -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $LLAMA_BIN })
    if ($other.Count) { Die "llama-server lain masih memakai $LLAMA_BIN_DIR (PID $(($other | ForEach-Object { $_.Id }) -join ', ')). Tutup dulu, lalu ulangi." }
    $bak = $null
    if (Test-Path -LiteralPath $LLAMA_BIN_DIR) {
        $own = Test-Path -LiteralPath $LLAMA_MARK
        $bak = Join-Path $LLAMA_DIR ($(if ($own) { 'bin.lama' } else { 'bin.cadangan-' + (Get-Date).ToString('yyyyMMdd-HHmmss', $INV) }))
        if ($own -and (Test-Path -LiteralPath $bak)) { Remove-Item -LiteralPath $bak -Recurse -Force }
        Move-Item -LiteralPath $LLAMA_BIN_DIR -Destination $bak
        if (-not $own) { Info "Folder lama yang bukan dari llmctl dicadangkan ke $bak"; $bak = $null }
    }
    Move-Item -LiteralPath $from -Destination $LLAMA_BIN_DIR
    if ($bak) { Remove-Item -LiteralPath $bak -Recurse -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $HELP_FILE) { Remove-Item -LiteralPath $HELP_FILE -Force }
}

function Step-Config {
    Step 'Tulis konfigurasi dasar'
    foreach ($d in $CONF_DIR, $MODEL_CONF_DIR, $MODELS_ROOT, $STATE_DIR) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
    if (-not (Test-Path -LiteralPath $ENV_FILE)) {
        $cores = (Cim 'Win32_Processor' | Measure-Object NumberOfCores -Sum).Sum
        if (-not $cores) { $cores = [Math]::Max([int][Math]::Floor([Environment]::ProcessorCount / 2), 1) }
        Write-Text $ENV_FILE @"
# Konfigurasi global llmctl. Setelah mengedit: $CLI restart
# Pengaturan per model ada di $MODEL_CONF_DIR\<id>.env
ACTIVE_MODEL=
THREADS=$cores
PORT=$DEFAULT_PORT
BATCH=$DEFAULT_BATCH
UBATCH=$DEFAULT_UBATCH
# 1 = mode thinking menyala (analisis/review), 0 = mati (generate lebih cepat)
THINKING=1
# Batas token berpikir saat THINKING=1: -1 = tanpa batas, mis. 512 = berpikir maks 512 token
THINKING_BUDGET=-1
# 1 = tanpa API key, server hanya bisa diakses dari komputer ini
# 0 = wajib API key (token), server bisa diakses dari jaringan
NO_API_KEY=0

"@.Replace("`r`n", "`n")
        Ok "Dibuat: $ENV_FILE"
    }
    else { Ok "Sudah ada, dipertahankan: $ENV_FILE" }
    $t = @(Get-Tokens)
    if (-not $t.Count) { $t = @(New-Token 'admin' (Admin-Key)); Ok "Token 'admin' dibuat (lihat: $CLI token show admin)" }
    Save-Tokens $t
}

# --- Menyala otomatis: shortcut di folder Startup pengguna (terlihat di Task Manager > Startup apps)
function Startup-Link { Join-Path ([Environment]::GetFolderPath('Startup')) 'llmctl server.lnk' }
function Cmd-Autostart([string]$sub) {
    $lnk = Startup-Link
    switch ($sub) {
        'on' {
            $exe = Join-Path $PSScriptRoot 'llmctl.exe'
            $sc = (New-Object -ComObject WScript.Shell).CreateShortcut($lnk)
            if (Test-Path -LiteralPath $exe) { $sc.TargetPath = $exe; $sc.Arguments = 'start' }
            else {
                $sc.TargetPath = Join-Path $SYS32 'WindowsPowerShell\v1.0\powershell.exe'
                $sc.Arguments = "-NoLogo -NoProfile -ExecutionPolicy Bypass -File $(Quote-Arg $PSCommandPath) start"
            }
            $sc.WorkingDirectory = $PSScriptRoot
            $sc.WindowStyle = 7   # diperkecil di taskbar, tertutup sendiri setelah server siap
            $sc.Description = 'Menyalakan server LLM lokal (llmctl)'
            $sc.Save()
            Ok "Server akan menyala otomatis setiap kali Anda login ($lnk)"
        }
        'off' {
            if (Test-Path -LiteralPath $lnk) { Remove-Item -LiteralPath $lnk -Force }
            Ok 'Server tidak lagi menyala otomatis saat login'
        }
        { $_ -in '', 'status' } { Info "Menyala otomatis saat login: $(if (Test-Path -LiteralPath $lnk) { 'ya' } else { 'tidak' })" }
        default { Die "Pakai: $CLI autostart on|off|status" }
    }
}

function Step-Firewall {
    if ($OPT.SKIP_FIREWALL -eq '1') { Warn 'SKIP_FIREWALL=1, firewall tidak diubah'; return }
    Step 'Windows Firewall'
    if (No-Key) { Info 'Mode tanpa API key: server hanya melayani komputer ini, aturan firewall tidak dibutuhkan.'; return }
    # Hanya port server, hanya dari subnet lokal, hanya di jaringan Private/Domain
    $cmd = "netsh advfirewall firewall delete rule name=`"$FW_RULE`" >nul & netsh advfirewall firewall add rule name=`"$FW_RULE`" " +
        "dir=in action=allow protocol=TCP localport=$PORT remoteip=localsubnet profile=private,domain"
    Info 'Windows akan meminta izin (UAC). Pilih Yes.'
    try { $p = Start-Process -FilePath (Join-Path $SYS32 'cmd.exe') -ArgumentList "/d /s /c `"$cmd`"" -Verb RunAs -WindowStyle Hidden -Wait -PassThru }
    catch { Die 'Izin admin ditolak, firewall tidak diubah. Langkah ini opsional dan boleh dilewati.' }
    if ($p.ExitCode -ne 0) { Die "Aturan firewall gagal dibuat (kode $($p.ExitCode))." }
    Ok "Port $PORT diizinkan dari jaringan lokal (aturan: $FW_RULE)"
    try {
        if (@(Get-NetConnectionProfile -ErrorAction Stop | Where-Object { $_.NetworkCategory -eq 'Public' }).Count) {
            Warn 'Jaringan Anda bertipe Public, jadi perangkat lain belum bisa masuk. Kalau ini jaringan rumah/kantor: Settings > Network > Private.'
        }
    }
    catch { }
}

function Default-Model {
    Detect-Hw
    $rated = @(foreach ($id in $DEFAULT_ORDER) {
            $c = $CATALOG | Where-Object { $_.Id -eq $id }
            [pscustomobject]@{ Id = $id; Level = (Rate-Model $c.Size $c.Total $c.Active (Model-Downloaded $id)).Level }
        })
    foreach ($l in 'AMAN', 'SEDANG') {
        $x = $rated | Where-Object { $_.Level -eq $l } | Select-Object -First 1
        if ($x) { return $x.Id }
    }
    return $DEFAULT_ORDER[-1]
}

$ALL_STEPS = 'preflight', 'packages', 'ram', 'gpu', 'build', 'config', 'service', 'firewall', 'model'
function Run-Step($s) {
    switch ($s) {
        'preflight' { Step-Preflight }
        'packages' { Step-Packages }
        'ram' { Step-Ram }
        'gpu' { Step-Gpu }
        'build' { Install-Llama }
        'config' { Step-Config }
        'service' { Load-Env; Step 'Menyala otomatis saat login'; Cmd-Autostart 'on' }
        'firewall' { Load-Env; Step-Firewall }
        'model' { Load-Env; $m = Default-Model; Info "Model yang cocok untuk PC ini: $m"; Model-Use $m }
        default { Die "Langkah tidak dikenal: $s (pilihan: $($ALL_STEPS -join ' '))" }
    }
    Write-Text (Join-Path $STATE_DIR "$s.done") "$((Get-Date).ToString('yyyy-MM-dd HH:mm', $INV))`n"
    Ok "Langkah '$s' selesai"
}
function Cmd-RunSteps($steps) {
    if (-not $steps.Count) { Die "Pakai: $CLI run-steps <langkah...>  (pilihan: $($ALL_STEPS -join ' '))" }
    foreach ($s in $steps) { Step "LANGKAH: $s"; Run-Step $s }
}
function Cmd-Install {
    Write-Host @"
Instalasi lengkap akan menjalankan langkah berikut secara berurutan:
  preflight  cek Windows, RAM, CPU, disk
  packages   Microsoft Visual C++ Runtime (kalau belum ada)
  ram        cek kecepatan RAM / XMP
  gpu        cek GPU dan driver
  build      unduh llama.cpp siap pakai ke $LLAMA_BIN_DIR
  config     konfigurasi + token API
  service    server menyala otomatis saat login
  firewall   izinkan port $DEFAULT_PORT dari jaringan lokal (butuh izin admin)
  model      unduh & nyalakan model yang cocok untuk PC ini
Perkiraan waktu: 10-60 menit, tergantung kecepatan internet.
"@
    if (-not (Confirm-Yes 'Lanjut?')) { Die 'Dibatalkan.' }
    $steps = @($ALL_STEPS | Where-Object { $_ -ne 'firewall' })
    if ($OPT.SKIP_FIREWALL -ne '1' -and ($OPT.ASSUME_YES -eq '1' -or (Confirm-Yes 'Izinkan perangkat lain di jaringan lokal memakai server ini (aturan firewall)?'))) { $steps = $ALL_STEPS }
    Cmd-RunSteps $steps
    Load-Env
    $ip = Server-Host
    Write-Host "`n================= SERVER SIAP =================" -ForegroundColor Green
    Write-Host "  Web UI   : http://${ip}:$PORT"
    Write-Host "  Base URL : http://${ip}:$PORT/v1"
    Write-Host "  Model    : $ACTIVE_ID"
    Write-Host "  API key  : $(if (No-Key) { 'tidak perlu (hanya dari komputer ini)' } else { "jalankan '$CLI token show admin'" })"
    Write-Host "  Log      : $LOG_FILE"
    Write-Host '===============================================' -ForegroundColor Green
}

# ------------------------------ PERINTAH -------------------------------------
function Cmd-Start {
    Load-Env; Load-ModelEnv
    $p = Get-ServerProc
    if ($p) {
        if ((Test-Health) -eq 200) { Ok "Server sudah jalan (PID $($p.Id))"; return }
        Info 'Server sedang memuat model'
        if (Wait-Health $p 600) { Ok 'Server siap'; return }
    }
    Step "Nyalakan server (model: $ACTIVE_ID)"
    if (-not (Restart-Server)) { exit 1 }
}
function Cmd-Stop {
    if (Stop-Server) { Ok 'Server dimatikan' } else { Info 'Server memang tidak sedang jalan' }
}
function Cmd-Restart {
    Load-Env; Load-ModelEnv
    Step "Nyalakan ulang server (model: $ACTIVE_ID)"
    if (-not (Restart-Server)) { exit 1 }
}
function Cmd-Serve {
    Load-Env; Load-ModelEnv
    if (Get-ServerProc) { Die "Server latar belakang masih jalan. Matikan dulu: $CLI stop" }
    $a = Server-Args
    Info 'Server berjalan di jendela ini. Ctrl+C untuk berhenti.'
    & $LLAMA_BIN @a
    exit $LASTEXITCODE
}

function Cmd-Status {
    Load-Env; Load-ModelEnv
    Step 'Status'
    $p = Get-ServerProc
    if ($p) { Ok "Server jalan (PID $($p.Id), RAM $(F1 ($p.WorkingSet64 / 1GB)) GiB)" }
    elseif (Test-Path -LiteralPath $PID_FILE) { Warn "Server berhenti sendiri. Lihat log: $LOG_FILE" }
    else { Warn "Server mati. Nyalakan: $CLI start" }
    Detect-Hw
    if ($HW.Gpu.Name) { Ok "GPU: $($HW.Gpu.Name) | VRAM terpakai $(Get-VramUsedMb) / $(F0 ($HW.Vram * 1024)) MB" }
    $mk = Read-Env $LLAMA_MARK
    Info "llama.cpp: $(Val $mk 'TAG' 'belum terpasang') ($(Val $mk 'BACKEND' '-'))"
    $r = Invoke-Http -url "http://127.0.0.1:$PORT/v1/models" -bearer (Admin-Key) -timeoutSec 5 -Local
    if ($r.Status -eq 200) { Ok "Model dimuat: $(@((ConvertFrom-Json $r.Body).data | ForEach-Object { $_.id }) -join ', ')" } else { Warn 'API belum merespons' }
    $t = if ($MENV.MODEL_KIND -eq 'moe') { "n-cpu-moe=$($MENV.N_CPU_MOE)" } else { "ngl=$($MENV.NGL)" }
    Info "Base URL: http://$(Server-Host):$PORT/v1 | model: $ACTIVE_ID ($($MENV.MODEL_KIND), $t) | konteks: $($MENV.CTX_SIZE) | thinking: $(Thinking-Desc)"
    if (No-Key) { Info 'Mode tanpa API key: hanya bisa diakses dari komputer ini' } else { Info "Token aktif: $(@(Get-Tokens).Count) (lihat: $CLI token list)" }
    Cmd-Autostart 'status'
}

function Cmd-Usage {
    Load-Env; Load-ModelEnv
    $r = Invoke-Http -url "http://127.0.0.1:$PORT/metrics" -bearer (Admin-Key) -timeoutSec 5 -Local
    if ($r.Status -ne 200) { Die "Metrics tidak bisa dibaca. Pastikan server jalan: $CLI start" }
    $v = @{}
    foreach ($l in ($r.Body -split "`n")) { if ($l -match '^llamacpp:(\w+)\s+([-+.\deE]+)') { $v[$Matches[1]] = [double]$Matches[2] } }
    $g = { param($k) if ($v.ContainsKey($k)) { $v[$k] } else { 0 } }
    $p = & $g 'prompt_tokens_total'; $o = & $g 'tokens_predicted_total'
    $ps = & $g 'prompt_seconds_total'; $os = & $g 'tokens_predicted_seconds_total'
    Step "Pemakaian token sejak server terakhir dinyalakan (model: $($MENV.MODEL_ALIAS))"
    Write-Host "  Token input (dibaca)  : $(F0 $p)"
    Write-Host "  Token output (ditulis): $(F0 $o)"
    Write-Host "  Total token           : $(F0 ($p + $o))"
    if ($ps -gt 0) { Write-Host "  Rata-rata baca        : $(F1 ($p / $ps)) tok/s" }
    if ($os -gt 0) { Write-Host "  Rata-rata tulis       : $(F1 ($o / $os)) tok/s" }
    Write-Host "  Request sedang jalan  : $(F0 (& $g 'requests_processing'))"
}

function Cmd-Bench([switch]$Machine) {
    Load-Env; Load-ModelEnv
    if ((Test-Health) -ne 200) { Die "Server tidak merespons. Nyalakan: $CLI start" }
    if (-not $Machine) { Step "Benchmark $($MENV.MODEL_ALIAS)" }
    foreach ($size in 1500, $LONG_PROMPT_TOKENS) {
        if ($Machine) {
            $t = Request-Timings $size 256
            if ($t) { Tsv $size $t.Pn $t.Pps $t.Gn $t.Gps } else { Tsv $size 'GAGAL' }
        }
        else { Info "Prompt sekitar $size token..."; Bench-One $size 256 }
    }
}

# Nilai yang dicoba saat tuning, dari yang paling aman
function Tune-Values($param) {
    $L = [int]$MENV.BLOCK_COUNT
    if ($HW.Vram -lt 2) {   # iGPU: RAM yang sama, jadi cukup bandingkan ujung-ujungnya
        if ($param -eq 'NGL') { return 0, 99, [int]($L / 2) } else { return $L, 0, [int]($L / 2) }
    }
    if ($param -eq 'N_CPU_MOE') {
        $v = [Math]::Min([int]$MENV.N_CPU_MOE + 6, $L)
        return @(for (; $v -ge 0; $v -= 2) { $v })
    }
    $step = [Math]::Max(2, [int][Math]::Ceiling($L / 10))
    return @(for ($v = [Math]::Max([int]$MENV.NGL - $step, 0); $v -lt $L; $v += $step) { $v }) + 99
}
function Cmd-Tune {
    Load-Env; Load-ModelEnv; Detect-Hw
    if ((Val (Read-Env $LLAMA_MARK) 'BACKEND' 'cpu') -like 'cpu*') { Ok 'llama.cpp versi CPU: tidak ada pembagian GPU yang perlu di-tuning.'; return }
    if (-not (Needs-Tune)) { Ok "Model $ACTIVE_ID sudah memakai GPU penuh, tidak perlu tuning."; return }
    $param = if ($MENV.MODEL_KIND -eq 'moe') { 'N_CPU_MOE' } else { 'NGL' }
    $values = @(Tune-Values $param)
    $igpu = $HW.Vram -lt 2
    $prompt = if ($HW.Vram -ge 6) { $LONG_PROMPT_TOKENS } else { 3000 }
    $total = [int]($HW.Vram * 1024)
    Step "Tuning $param untuk $ACTIVE_ID (10-40 menit, jangan pakai server selama proses)"
    Info "VRAM total: $total MB | nilai yang dicoba: $($values -join ' ')"
    [void](Stop-Server)
    $log = Join-Path $STATE_DIR 'tune.log'
    $rows = @("#$param`t$((Get-Date).ToString('yyyy-MM-dd HH:mm', $INV))`t$total")
    $best = $null; $p = $null
    try {
        foreach ($v in $values) {
            Info "$param=$v"
            $p = Start-Hidden (Server-Args @{ $param = $v }) $log
            if (-not (Wait-Health $p 420)) {
                Stop-Proc $p
                Warn "$param=${v}: gagal dimuat (VRAM tidak cukup atau masalah driver). Detail: $log"
                $rows += "$v`t0`t0`t0`tGAGAL"
                if ($igpu) { continue } else { break }
            }
            $peak = Get-VramUsedMb
            $t = Request-Timings $prompt 128
            $peak = [Math]::Max($peak, (Get-VramUsedMb))
            Stop-Proc $p
            if (-not $t) {
                Warn "$param=${v}: gagal saat request"
                $rows += "$v`t$peak`t0`t0`tGAGAL"
                if ($igpu) { continue } else { break }
            }
            Ok "$param=${v}: VRAM $peak MB | baca $(F1 $t.Pps) tok/s | tulis $(F1 $t.Gps) tok/s"
            $rows += "$v`t$peak`t$($t.Pps)`t$($t.Gps)`tOK"
            if (-not $best -or $t.Gps -gt $best.Gps) { $best = [pscustomobject]@{ V = $v; Pps = $t.Pps; Gps = $t.Gps } }
            elseif (-not $igpu -and $t.Gps -lt $best.Gps * 0.85) {
                Info 'Kecepatan turun jauh (VRAM kemungkinan meluap ke RAM), tuning dihentikan.'
                break
            }
        }
    }
    finally { Stop-Proc $p }   # juga saat dibatalkan dengan Ctrl+C
    if (-not $best) {
        Err "Tidak ada nilai yang berhasil. Log: $log"
        [void](Restart-Server)
        exit 1
    }
    $rows += "BEST`t$($best.V)`t$($best.Pps)`t$($best.Gps)"
    Write-Text (Join-Path $MODEL_CONF_DIR "$ACTIVE_ID.tune.tsv") (($rows -join "`n") + "`n")
    Set-Kv (Join-Path $MODEL_CONF_DIR "$ACTIVE_ID.env") $param $best.V
    Ok "Terbaik untuk ${ACTIVE_ID}: $param=$($best.V) ($(F1 $best.Gps) tok/s tulis, $(F1 $best.Pps) tok/s baca)"
    Load-ModelEnv
    if (-not (Restart-Server)) { exit 1 }
}

function Cmd-Update {
    Load-Env
    $was = [bool](Get-ServerProc)
    Install-Llama
    if ($was -and -not (Get-ServerProc)) { Load-ModelEnv; if (-not (Restart-Server)) { exit 1 } }
}

# ---------------------- OUTPUT MESIN (dipakai TUI llmctl) --------------------
function Cmd-CatalogTsv {
    $act = [string](Read-Env $ENV_FILE)['ACTIVE_MODEL']
    Detect-Hw
    Tsv '#hw' (F1 $HW.Vram) (F1 $HW.Ram) $HW.Mts (F1 $HW.RamBw) (F0 $HW.Disk)
    foreach ($c in $CATALOG) {
        $have = Model-Downloaded $c.Id
        $r = Rate-Model $c.Size $c.Total $c.Active $have
        Tsv $c.Id $c.Repo $c.Quant (F1 $c.Size) $c.Total $c.Active $c.Ctx $c.Desc $r.Level $r.Tps $r.Why ([int]$have) ([int]($act -eq $c.Id))
    }
    $ids = @($CATALOG | ForEach-Object { $_.Id })
    foreach ($e in (Installed-Models)) {   # model custom (use-hf) yang tidak ada di katalog
        if (-not $e.MODEL_ID -or $ids -contains $e.MODEL_ID) { continue }
        $r = Rate-Model ([Math]::Max([double]$e.SIZE_GIB, 0.1)) ([double]$e.TOTAL_B) ([double]$e.ACTIVE_B) $true
        Tsv $e.MODEL_ID $e.MODEL_REPO $e.MODEL_QUANT $e.SIZE_GIB $e.TOTAL_B $e.ACTIVE_B $e.CTX_SIZE `
            'Model custom dari Hugging Face (sudah terpasang)' $r.Level $r.Tps $r.Why 1 ([int]($act -eq $e.MODEL_ID))
    }
}
function Cmd-SearchTsv([string]$text) {
    if (-not $text) { Die 'kata kunci kosong' }
    foreach ($x in @(Search-Hf $text 30)) { Tsv $x.Id $x.Downloads ([int]$x.Trusted) }
}
function Cmd-CheckTsv([string]$repo) {
    $repo = Hf-RepoId $repo
    Assert-Repo $repo
    Detect-Hw
    $i = Hf-Info $repo
    if (-not $i) { Die 'Repo tidak ditemukan atau Hugging Face tidak bisa dihubungi.' }
    Tsv '#info' $(if ($i.Arch) { $i.Arch } else { '?' }) (F1 $i.Total) $i.Active
    foreach ($q in @(Hf-QuantList $repo)) {
        $s = [Math]::Max([Math]::Round($q.Bytes / 1GB, 1), 0.1)
        $r = Rate-Model $s $i.Total $i.Active $false
        Tsv $q.Quant (F1 $s) $r.Level $r.Tps $r.Why
    }
}

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath -Encoding UTF8 -TotalCount 27 | Select-Object -Skip 1 |
        Where-Object { $_ -notmatch '^# =+$' } | ForEach-Object { $_ -replace '^# ?', '' }
}
function Rest([int]$from) { if ($ARGV.Count -gt $from) { , $ARGV.GetRange($from, $ARGV.Count - $from).ToArray() } else { , @() } }
function Arg([int]$i) { if ($ARGV.Count -gt $i) { $ARGV[$i] } else { '' } }

if (-not $HOMEDIR -or [Environment]::OSVersion.Platform -ne 'Win32NT') { Die 'Backend ini untuk Windows. Di Linux pakai backend/llm-backend.sh.' }
try {
    switch (Arg 0) {
        'install' { Cmd-Install }
        'run-steps' { Cmd-RunSteps (Rest 1) }
        'catalog-tsv' { Cmd-CatalogTsv }
        'search-tsv' { Cmd-SearchTsv ((Rest 1) -join ' ') }
        'check-tsv' { Cmd-CheckTsv (Arg 1) }
        'bench-tsv' { Cmd-Bench -Machine }
        'model' {
            switch (Arg 1) {
                { $_ -in '', 'list' } { Model-List }
                'use' { Model-Use (Arg 2) }
                'search' { Model-Search ((Rest 2) -join ' ') }
                'check' { Model-Check (Arg 2) }
                'use-hf' { Model-UseHf (Arg 2) (Arg 3) (Arg 4) }
                'installed' { Model-Installed }
                'remove' { Model-Remove (Arg 2) }
                default { Die 'Subperintah model: list | use [nomor|id] | search <kata> | check <repo> | use-hf <repo> [nomor|kuantisasi] [id] | installed | remove <id>' }
            }
        }
        'start' { Cmd-Start }
        'stop' { Cmd-Stop }
        'restart' { Cmd-Restart }
        'serve' { Cmd-Serve }
        'autostart' { Cmd-Autostart (Arg 1) }
        'status' { Cmd-Status }
        'tune' { Cmd-Tune }
        'token' { Cmd-Token (Arg 1) (Arg 2) }
        'usage' { Cmd-Usage }
        'bench' { Cmd-Bench }
        'update' { Cmd-Update }
        default { Show-Usage }
    }
}
catch {
    Err "$($_.Exception.Message) (baris $($_.InvocationInfo.ScriptLineNumber))"
    exit 1
}

exit 0
