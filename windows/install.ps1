# Pemasang llmctl untuk Windows 10/11. Tidak butuh hak admin: dipasang untuk pengguna ini saja.
#   Pasang : .\install.cmd            (dari cmd atau PowerShell, atau klik dua kali)
#   Copot  : .\install.cmd -Uninstall (model dan konfigurasi tidak dihapus)
param(
    [switch]$Uninstall,
    [switch]$Setup      # langsung lanjut ke setup lengkap (llama.cpp + model) setelah memasang
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$UTF8 = New-Object Text.UTF8Encoding $false
try { [Console]::OutputEncoding = $UTF8 } catch { }

$DEST = Join-Path $env:LOCALAPPDATA 'Programs\llmctl'
$FILES = 'llmctl.exe', 'llm-backend.ps1', 'install.ps1', 'BACA-DULU.txt', 'LICENSE-FTXUI.txt'
$MENU = Join-Path ([Environment]::GetFolderPath('Programs')) 'llmctl.lnk'

function Ok($m) { Write-Host '[ OK ] ' -ForegroundColor Green -NoNewline; Write-Host $m }
function Info($m) { Write-Host '[INFO] ' -ForegroundColor Blue -NoNewline; Write-Host $m }
function Die($m) { Write-Host '[FAIL] ' -ForegroundColor Red -NoNewline; Write-Host $m; exit 1 }

# PATH pengguna dibaca mentah supaya %VARIABEL% di dalamnya tidak berubah
function Edit-UserPath([switch]$Remove) {
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
    if (-not $key) { $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Environment') }
    try {
        $old = [string]$key.GetValue('Path', '', 'DoNotExpandEnvironmentNames')
        $parts = @($old -split ';' | Where-Object { $_ -and $_.TrimEnd('\') -ne $DEST })
        if (-not $Remove) { $parts += $DEST }
        $new = $parts -join ';'
        if ($new -ne $old) {
            $key.SetValue('Path', $new, 'ExpandString')
            # Mengubah variabel lewat .NET memberi tahu Windows bahwa PATH berubah (terminal baru langsung memakainya)
            [Environment]::SetEnvironmentVariable('LLMCTL_PATH_REFRESH', '1', 'User')
            [Environment]::SetEnvironmentVariable('LLMCTL_PATH_REFRESH', $null, 'User')
        }
    }
    finally { $key.Close() }
}

if ([Environment]::OSVersion.Platform -ne 'Win32NT') { Die 'Pemasang ini untuk Windows. Di Linux jalankan ./install.sh' }

if ($Uninstall) {
    $be = Join-Path $DEST 'llm-backend.ps1'
    if (Test-Path -LiteralPath $be) {
        $ps = (Get-Process -Id $PID).Path
        & $ps -NoLogo -NoProfile -ExecutionPolicy Bypass -File $be stop
        & $ps -NoLogo -NoProfile -ExecutionPolicy Bypass -File $be autostart off
    }
    foreach ($f in $FILES + 'llmctl.exe.lama') {
        $p = Join-Path $DEST $f
        if (Test-Path -LiteralPath $p) {
            try { Remove-Item -LiteralPath $p -Force } catch { Die "$p sedang dipakai. Tutup llmctl dulu, lalu ulangi." }
        }
    }
    if ((Test-Path -LiteralPath $DEST) -and -not @(Get-ChildItem -LiteralPath $DEST -Force).Count) { Remove-Item -LiteralPath $DEST -Force }
    if (Test-Path -LiteralPath $MENU) { Remove-Item -LiteralPath $MENU -Force }
    Edit-UserPath -Remove
    Ok 'llmctl dicopot'
    Info 'Yang tidak dihapus (hapus sendiri kalau tidak dibutuhkan lagi):'
    foreach ($d in 'models', 'llama.cpp', '.config\llama', '.local\state\llmctl') { Write-Host "         $(Join-Path $env:USERPROFILE $d)" }
    Write-Host '         Aturan firewall "llmctl llama-server" (kalau pernah dibuat): Windows Defender Firewall > Inbound Rules'
    exit 0
}

if (-not [Environment]::Is64BitOperatingSystem) { Die 'Butuh Windows 64-bit.' }
if ([Environment]::OSVersion.Version.Build -lt 17763) { Die 'Butuh Windows 10 versi 1809 atau lebih baru.' }

# Sumber: paket ZIP (semua file di satu folder) atau folder proyek (windows\, backend\, build-win\ atau dist\)
$root = Split-Path $PSScriptRoot -Parent
$src = @{
    'llmctl.exe'        = @("$PSScriptRoot\llmctl.exe", "$root\build-win\llmctl.exe")
    'llm-backend.ps1'   = @("$PSScriptRoot\llm-backend.ps1", "$root\backend\llm-backend.ps1")
    'install.ps1'       = @("$PSScriptRoot\install.ps1")
    'BACA-DULU.txt'     = @("$PSScriptRoot\BACA-DULU.txt", "$PSScriptRoot\README.md")
    'LICENSE-FTXUI.txt' = @("$PSScriptRoot\LICENSE-FTXUI.txt", "$root\third_party\ftxui\LICENSE")
}
# Folder proyek hasil clone / unduhan GitHub: exe hanya ada di dalam ZIP di dist\
$tmp = $null
if (-not @($src['llmctl.exe'] | Where-Object { Test-Path -LiteralPath $_ }).Count) {
    $zip = Get-ChildItem -LiteralPath "$root\dist" -Filter 'llmctl-*-windows-x64.zip' -ErrorAction SilentlyContinue |
        Sort-Object { [version]($_.Name -replace '^llmctl-([0-9.]+)-.*$', '$1') } | Select-Object -Last 1
    if ($zip) {
        Info "Mengekstrak $($zip.FullName)"
        $tmp = Join-Path ([IO.Path]::GetTempPath()) "llmctl-pasang-$PID"
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force }
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::ExtractToDirectory($zip.FullName, $tmp)
        $pkg = Split-Path (Get-ChildItem -LiteralPath $tmp -Recurse -Filter 'llm-backend.ps1' | Select-Object -First 1).FullName -Parent
        foreach ($f in $FILES) { $src[$f] = @("$pkg\$f") }   # semua dari paket yang sama supaya versinya cocok
    }
}
$from = @{}
foreach ($f in $FILES) {
    $from[$f] = $src[$f] | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if (-not $from[$f] -and $f -match '^llm') {
        Info "Dicari di: $($src[$f] -join ' ; ')"
        Info 'Penyebab yang mungkin: ZIP belum diekstrak seluruhnya, atau antivirus menghapus file ini (cek Windows Security > Protection history).'
        Die "$f tidak ditemukan. Ekstrak semua isi llmctl-<versi>-windows-x64.zip, lalu jalankan install.cmd di folder hasilnya."
    }
}

Write-Host "`n==> Memasang llmctl ke $DEST" -ForegroundColor Cyan
New-Item -ItemType Directory -Force -Path $DEST | Out-Null
$exe = Join-Path $DEST 'llmctl.exe'
$bak = "$exe.lama"
if (Test-Path -LiteralPath $bak) { Remove-Item -LiteralPath $bak -Force -ErrorAction SilentlyContinue }
if (Test-Path -LiteralPath $exe) { Move-Item -LiteralPath $exe -Destination $bak -Force }   # bisa walaupun sedang jalan
foreach ($f in $FILES) {
    $to = Join-Path $DEST $f
    if (-not $from[$f] -or $from[$f] -eq $to) { continue }
    Copy-Item -LiteralPath $from[$f] -Destination $to -Force
    # File hasil unduhan browser diberi tanda "dari internet" yang membuat Windows menolak menjalankannya
    Unblock-File -LiteralPath $to -ErrorAction SilentlyContinue
}
Remove-Item -LiteralPath $bak -Force -ErrorAction SilentlyContinue
if ($tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

$ver = ''
try { $ver = @(& $exe --version)[0] } catch { }
if (-not $ver) { Die "llmctl.exe tidak bisa dijalankan. Kalau antivirus memblokirnya, izinkan folder $DEST lalu ulangi." }
Edit-UserPath
if (($env:Path -split ';') -notcontains $DEST) { $env:Path += ";$DEST" }
try {
    $sc = (New-Object -ComObject WScript.Shell).CreateShortcut($MENU)
    $sc.TargetPath = $exe
    $sc.WorkingDirectory = $env:USERPROFILE
    $sc.Description = 'Server LLM lokal'
    $sc.Save()
}
catch { Info "Shortcut Start Menu tidak bisa dibuat: $($_.Exception.Message)" }
Ok "$ver terpasang"

if ($Setup) { & $exe install; exit $LASTEXITCODE }
Write-Host @"

Selanjutnya:
  1. Buka terminal BARU (Windows Terminal, PowerShell, atau cmd).
  2. Ketik:  llmctl
  3. Di menu "Setup awal", pilih tombol "Jalankan semua sisa".

"@
