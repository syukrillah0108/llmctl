llmctl untuk Windows
====================

Menjalankan model AI (LLM) di komputer sendiri memakai llama.cpp, diatur dari
terminal. Butuh Windows 10 (versi 1809 ke atas) atau Windows 11, 64-bit.


PASANG
------
1. Klik kanan llmctl-<versi>-windows-x64.zip > "Extract All...". Jangan
   dijalankan dari dalam ZIP. (Kalau mengambil seluruh proyek dari GitHub, tidak
   perlu mengekstrak ZIP itu: langsung jalankan windows\install.cmd.)
2. Buka folder hasil ekstrak, lalu pilih salah satu:

   - Klik dua kali install.cmd
   - Atau dari PowerShell / cmd di folder itu:

         .\install.cmd

3. Buka terminal BARU (Windows Terminal, PowerShell, atau cmd), lalu ketik:

         llmctl

4. Di menu "Setup awal", pilih tombol "Jalankan semua sisa". Program mengunduh
   llama.cpp dan satu model yang cocok dengan komputer ini, lalu menyalakan
   server.

Ingin semuanya sekaligus tanpa menu?   .\install.cmd -Setup

Pemasangan tidak butuh hak admin. Jendela izin (UAC) hanya muncul untuk dua hal:
memasang Microsoft Visual C++ Runtime kalau belum ada, dan membuka port firewall
(boleh dilewati kalau server hanya dipakai dari komputer ini).

Kalau muncul "Windows protected your PC" (SmartScreen): itu karena llmctl.exe
tidak punya tanda tangan digital. Lanjutkan hanya kalau file ini Anda dapat dari
sumber yang Anda percaya: klik "More info" > "Run anyway".


GPU
---
Versi llama.cpp dipilih otomatis:

   NVIDIA         CUDA (butuh driver yang cukup baru), cadangan Vulkan
   AMD / Intel    Vulkan
   Tanpa GPU      CPU saja

Perbarui driver GPU dulu kalau GPU tidak terdeteksi. Untuk memaksa versi lain:

         llmctl LLAMA_BACKEND=vulkan update        (pilihan: cuda, vulkan, cpu)


PEMAKAIAN SEHARI-HARI
---------------------
   llmctl                          menu interaktif
   llmctl status                   keadaan server
   llmctl start | stop | restart
   llmctl model list               daftar model dan rating untuk komputer ini
   llmctl model use                ganti model
   llmctl model search qwen coder  cari di Hugging Face
   llmctl tune                     cari pengaturan GPU tercepat
   llmctl token add nama           API key baru
   llmctl autostart on | off       nyalakan server otomatis saat login
   llmctl update                   perbarui llama.cpp

Server berjalan di latar belakang tanpa jendela. Menutup terminal tidak
mematikannya; pakai "llmctl stop" atau menu Server. Server juga mati saat
Anda logout dari Windows.

Alamat untuk aplikasi lain (Continue, Cline, dan sejenisnya):

         http://127.0.0.1:8080/v1

API key ada di menu Token. Mode tanpa API key ada di menu Server.

Tempel teks di menu: Ctrl+V atau klik kanan (tergantung terminal). Tautan
huggingface.co yang ditempel langsung dicari.


LOKASI FILE
-----------
   %LOCALAPPDATA%\Programs\llmctl          aplikasi
   %USERPROFILE%\.config\llama             pengaturan dan API key
   %USERPROFILE%\models                    file model
   %USERPROFILE%\llama.cpp                 llama.cpp
   %USERPROFILE%\.local\state\llmctl       log server dan status


KALAU ADA MASALAH
-----------------
- "llmctl" tidak dikenali: tutup terminal, buka yang baru.
- "llmctl.exe tidak ditemukan" saat memasang: ZIP belum diekstrak seluruhnya,
  atau antivirus menghapusnya (Windows Security > Protection history).
- Server gagal menyala: menu Server > "Lihat log". Pesan errornya juga tampil
  saat menjalankan "llmctl start".
- VRAM atau RAM tidak cukup: pilih model lebih kecil, atau kecilkan konteks di
  menu Server.
- GPU bermasalah: llmctl LLAMA_BACKEND=cpu update
- Git Bash: jalankan "winpty llmctl", atau pakai Windows Terminal.


COPOT
-----
         powershell -ExecutionPolicy Bypass -File "%LOCALAPPDATA%\Programs\llmctl\install.ps1" -Uninstall

Itu untuk cmd. Dari folder hasil ekstrak, ".\install.cmd -Uninstall" juga bisa
(cmd maupun PowerShell). Model, llama.cpp, dan pengaturan tidak ikut dihapus.
