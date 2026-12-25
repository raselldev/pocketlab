# Pocket Server — Rencana Implementasi

**Status:** Draft untuk direview
**Project:** `pocketlab` (Xcode, Swift, SwiftUI)
**Target perangkat:** iPhone X, iOS 16
**Konsep:** Platform deploy ala Vercel di iPhone. Isinya static hosting dan function stateless (JS, lalu WASM), dengan database eksternal (Supabase, Neon, Turso, dll.).

---

## 0. Prinsip

1. **Seperti Vercel, bukan Docker.** Yang dijalankan adalah file statis dan function stateless. Tidak ada container, proses terpisah, atau database lokal.
2. **Deploy tanpa build ulang aplikasi iOS.** Hasil build di-upload lewat jaringan. Yang bisa dijalankan hanya kode yang diinterpretasi (JS, WASM), bukan binary native.
3. **Database selalu eksternal** dan diakses lewat HTTP (`fetch`).
4. **Hanya berjalan di foreground.** Tidak ada trik background dan tidak menjanjikan 24/7.
5. **Hanya memakai API publik iOS:** Network.framework, URLSession, JavaScriptCore, Keychain, OSLog, Compression.
6. **Untuk pemakaian pribadi dulu** (sideload lewat Xcode). App Store dievaluasi belakangan, karena ada risiko Guideline 2.5.2.
7. **Setiap phase menghasilkan sesuatu yang bisa diuji end-to-end** sebelum lanjut ke phase berikutnya.

## 1. Kondisi Project Saat Ini

| Item | Kondisi sekarang | Perubahan |
|---|---|---|
| Deployment target | iOS 27.3 | **iOS 16.0** |
| Supported platforms | iOS, macOS, visionOS | **iOS saja** (iPhone + simulator) |
| `ContentView.swift` | Memakai `import Playgrounds` / `#Playground` (tidak tersedia di iOS 16) | Dihapus |
| Default actor isolation | `MainActor` | Tetap. Kode server dibuat `nonisolated` atau dijalankan di actor/queue sendiri. |
| Observation | — | Memakai `ObservableObject` / `@Published`, karena `@Observable` baru ada di iOS 17 |
| Dependency eksternal | Tidak ada | Tetap nol untuk Phase 0–2 |

## 2. Gambaran Arsitektur Akhir

```text
Laptop / CI                              iPhone X — pocketlab
-----------                              --------------------
pocket CLI  ──(LAN, token)──────────>   Management API  :9000
GitHub Actions ──(artifact, ditarik)─>   Deploy Store (versioned, rollback)
                                              |
Client ──────────────────────────────>   Edge Listener   :8080
                                              |
                                          Router (host + path)
                                           ├── Static Handler
                                           ├── JS Runtime   (JavaScriptCore)
                                           └── WASM Runtime (WAMR, interpreter)
                                                    |
                                                    v  fetch() → URLSession
                                          Supabase / Neon / Turso / API eksternal

Modul pendukung: Config, Secrets (Keychain), Logs, Metrics, Thermal Guard, Lifecycle, Dashboard (SwiftUI)
```

---

## Phase 0 — Fondasi: HTTP Server, Deploy, dan Static Hosting

**Tujuan:** membuktikan alur end-to-end: upload hasil build dari laptop, lalu situs dilayani oleh iPhone.

### 0.1 Persiapan project
- [ ] Ubah deployment target ke iOS 16.0 dan batasi platform ke iOS.
- [ ] Hapus `Playgrounds` dari `ContentView.swift`.
- [ ] Info.plist: tambahkan `NSLocalNetworkUsageDescription` dan `NSBonjourServices` (`_pocket._tcp`, disiapkan untuk Phase 2).
- [ ] Susun struktur folder:

```text
pocketlab/
├── App/        MyApp.swift, AppState.swift
├── Server/     HTTPServer.swift, HTTPConnection.swift, ServerConfig.swift
├── HTTP/       HTTPRequest.swift, HTTPResponse.swift, HTTPParser.swift, HTTPStatus.swift
├── Routing/    Router.swift
├── Static/     StaticFileHandler.swift, MIMETypes.swift
├── Deploy/     DeployStore.swift, ZipExtractor.swift, Manifest.swift
├── Security/   TokenStore.swift (Keychain)
├── Monitoring/ AccessLog.swift, ThermalMonitor.swift
└── UI/         DashboardView.swift, DeploymentsView.swift, LogsView.swift
```

### 0.2 HTTP server (Network.framework)
- [ ] `NWListener` untuk dua port: **8080** (traffic) dan **9000** (management).
- [ ] `NWConnection` per client, dengan batas koneksi bersamaan (default 32).
- [ ] Timeout: idle 15 detik, membaca header 10 detik.
- [ ] Server berjalan di luar MainActor. UI hanya menerima status dan event.

### 0.3 HTTP/1.1 parser (minimal, ditulis sendiri)
- [ ] Request line, header (case-insensitive), dan body dengan `Content-Length`.
- [ ] Keep-alive dan `Connection: close`.
- [ ] Batas: header maksimal 16 KB, body management maksimal 50 MB, body traffic maksimal 1 MB.
- [ ] Menolak request rusak dengan status `400`, `413`, `431`, atau `505`.
- [ ] `Transfer-Encoding: chunked` untuk request **belum didukung** di phase ini (dibalas `411`/`501`).

### 0.4 Management API (port 9000, wajib `Authorization: Bearer <token>`)

| Method | Path | Fungsi |
|---|---|---|
| `POST` | `/deploy?name=<project>` | Body berupa zip. Isinya di-extract, divalidasi, lalu langsung diaktifkan. Mengembalikan `deployId`. |
| `GET` | `/deployments` | Daftar project dan deployment beserta deployment yang aktif |
| `POST` | `/rollback?name=<project>[&to=<deployId>]` | Mengaktifkan deployment sebelumnya, atau deployment tertentu |
| `DELETE` | `/deployments/<project>/<deployId>` | Menghapus deployment yang tidak aktif |
| `GET` | `/health` | Status server (tanpa auth) |

### 0.5 Deploy store
- [ ] Layout penyimpanan:
  ```text
  Application Support/deployments/<project>/<deployId>/   ← file situs
  Application Support/deployments/<project>/current        ← berisi deployId aktif
  ```
- [ ] Alur: zip disimpan ke `staging/`, di-extract, divalidasi, dipindahkan ke `<deployId>/`, lalu pointer `current` ditulis secara atomic.
- [ ] Simpan 5 deployment terakhir per project, yang lebih lama dihapus otomatis.
- [ ] `manifest.json` opsional untuk Phase 0 (default: `type: "static"`).

### 0.6 Zip extractor (tanpa dependency)
- [ ] Membaca central directory, mendukung metode `stored` dan `deflate` lewat framework `Compression`.
- [ ] **Keamanan:** menolak path absolut dan `..` (zip-slip), menolak symlink, batas total ukuran setelah extract (200 MB), batas jumlah file (5.000), dan perlindungan dari zip bomb (rasio kompresi).

### 0.7 Static hosting (port 8080)
- [ ] Melayani file dari deployment aktif. `/` diarahkan ke `index.html`.
- [ ] MIME type sesuai ekstensi file.
- [ ] Opsi SPA fallback (`index.html` untuk route yang tidak ditemukan) diatur lewat manifest.
- [ ] Perlindungan path traversal dengan normalisasi path.
- [ ] Header `ETag` / `Last-Modified` dan `304 Not Modified`.
- [ ] File besar dikirim bertahap (streaming chunk), tidak dibaca seluruhnya ke memori.

### 0.8 Security
- [ ] Token acak 32 byte dibuat saat aplikasi pertama kali dibuka, disimpan di Keychain.
- [ ] Token ditampilkan di dashboard dengan tombol copy, plus tombol untuk regenerate.
- [ ] Perbandingan token secara constant-time.

### 0.9 Lifecycle dan thermal
- [ ] Server berhenti dengan rapi saat aplikasi masuk background, dan jalan lagi saat kembali ke foreground.
- [ ] `isIdleTimerDisabled = true` selama server aktif (bisa dimatikan).
- [ ] `ProcessInfo.thermalState`: tampilkan di dashboard. Saat `serious`, batas koneksi diturunkan. Saat `critical`, koneksi baru ditolak dengan `503`.

### 0.10 Dashboard (SwiftUI)
- [ ] Status server, IP LAN, port, dan tombol Start/Stop.
- [ ] Token (disembunyikan, bisa di-copy) dan contoh perintah `curl` yang siap di-copy.
- [ ] Daftar deployment dengan tombol rollback.
- [ ] Access log (100 baris terakhir di memori): method, path, status, latency, bytes.
- [ ] Indikator thermal.

### 0.11 Testing
- [ ] Test target dengan **Swift Testing**:
  - `HTTPParser`: request valid, header rusak, batas ukuran, keep-alive.
  - `ZipExtractor`: stored dan deflate, zip-slip, symlink, batas ukuran.
  - `StaticFileHandler`: MIME type, index, SPA fallback, path traversal, 304.
  - `DeployStore`: deploy, rollback, pembersihan deployment lama.
- [ ] Uji manual di simulator memakai `curl` dari Mac.

**Acceptance criteria Phase 0:**
```bash
cd my-site && zip -r ../site.zip . && cd ..
curl -H "Authorization: Bearer $TOKEN" --data-binary @site.zip \
     "http://<ip-iphone>:9000/deploy?name=site"
open http://<ip-iphone>:8080     # situs tampil
curl -X POST -H "Authorization: Bearer $TOKEN" \
     "http://<ip-iphone>:9000/rollback?name=site"   # kembali ke versi sebelumnya
```

---

## Phase 1 — JS Functions (JavaScriptCore)

**Tujuan:** menjalankan function JavaScript ala Edge/Workers yang bisa query Supabase.

### 1.1 Model function
```js
// manifest.json: { "type": "function", "runtime": "js", "entry": "index.js" }
export default {
  async fetch(request, env) {
    const res = await fetch(`${env.SUPABASE_URL}/rest/v1/todos`, {
      headers: { apikey: env.SUPABASE_KEY }
    })
    return new Response(await res.text(), {
      headers: { "content-type": "application/json" }
    })
  }
}
```
- Kode harus berupa satu file bundle (ESM) yang di-bundle di laptop, misalnya dengan esbuild.
- Project hybrid: folder `public/` sebagai static, ditambah `api/` sebagai function (routing `/api/*`).

### 1.2 Runtime
- [ ] `JSContext` per project, dibuat sekali lalu dipakai ulang (warm instance) dengan pool kecil.
- [ ] Web API minimum: `Request`, `Response`, `Headers`, `URL`, `URLSearchParams`, `TextEncoder`/`TextDecoder`, `console`, `setTimeout`, `crypto.randomUUID`, `crypto.getRandomValues`, `atob`/`btoa`.
- [ ] `fetch` di-bridge ke `URLSession` lengkap dengan Promise. Redirect dan dekompresi ditangani dengan benar.
- [ ] Mendukung Promise dan `async/await` (antrean microtask JSC).
- [ ] Batas per request: timeout eksekusi 10 detik, response maksimal 5 MB, maksimal 50 subrequest `fetch`.
- [ ] Error di function menghasilkan `500` plus stack trace di log, tanpa membuat aplikasi crash.

### 1.3 Environment dan secrets
- [ ] API management `PUT /projects/<name>/env` untuk mengatur variabel.
- [ ] Nilai secret disimpan di Keychain, sementara non-secret disimpan di JSON config.
- [ ] Diberikan ke function sebagai objek `env`.

### 1.4 Keamanan fetch keluar
- [ ] Hanya `http`/`https`.
- [ ] Opsi blokir alamat privat/LAN (cegah SSRF), default **izinkan**, karena memang dipakai untuk homelab.

### 1.5 Log
- [ ] Output `console.log` dicatat per project dan bisa dilihat di dashboard serta lewat `GET /logs?name=`.

### 1.6 Testing
- [ ] Unit test untuk bridge `Request`/`Response`, `fetch` (dengan mock URLProtocol), timeout, dan error.
- [ ] Contoh project: `examples/supabase-todo`.

**Acceptance criteria:** deploy contoh function, lalu `curl http://<ip>:8080/api/todos` mengembalikan data dari Supabase.

**Risiko:** JSC di dalam aplikasi berjalan tanpa JIT, jadi lebih lambat. Mematikan function yang infinite loop sulit, karena API watchdog JSC bersifat privat. Mitigasinya: setiap context berjalan di thread sendiri, dan context yang macet ditandai lalu dibuang. Ini harus dibuktikan di Phase 1.

---

## Phase 2 — Multi-Project, Routing, dan CLI

**Tujuan:** pengalaman deploy seperti Vercel dengan beberapa project sekaligus.

### 2.1 Routing
- [ ] Routing berdasarkan host: `site.lan` ke project `site`, `api.lan` ke project `api`.
- [ ] Fallback berdasarkan path: `http://<ip>:8080/<project>/...` untuk client tanpa DNS lokal.
- [ ] Domain custom per project disimpan di config.
- [ ] Aturan pencocokan deterministik: host exact, lalu wildcard, lalu prefix path terpanjang.
- [ ] Catatan: **hindari `.local`** (konflik dengan mDNS). Sarankan `.lan` / `.home.arpa` + DNS lokal (Pi-hole, router) atau `/etc/hosts`.

### 2.2 Discovery
- [ ] Bonjour: iPhone mengiklankan `_pocket._tcp` lewat `NWListener.service`.

### 2.3 Pairing
- [ ] Dashboard menampilkan kode 6 digit. CLI menukarnya dengan token, sehingga token tidak perlu di-copy manual.

### 2.4 CLI `pocket` (dijalankan di laptop)
- [ ] Bahasa: **Swift** (Swift Package, macOS/Linux). Alternatifnya Node, supaya mudah dipasang lewat npm. *(keputusan terbuka)*
- [ ] Perintah: `pocket login`, `pocket deploy [dir] --name`, `pocket ls`, `pocket rollback`, `pocket logs -f`, `pocket env set/ls/rm`.
- [ ] `pocket deploy` membaca `pocket.json`, menjalankan build command, membuat zip, upload, lalu menampilkan URL.

### 2.5 Reverse proxy (dari konsep Pocket Nginx)
- [ ] Tipe project `proxy`: meneruskan request ke upstream LAN yang sudah dikonfigurasi.
- [ ] Upstream memakai `NWConnection` mentah, bukan URLSession, supaya header `Host` dipertahankan dan response tidak di-decompress otomatis.
- [ ] Sanitasi header hop-by-hop, plus `X-Forwarded-For` / `X-Forwarded-Proto`.

### 2.6 Protokol
- [ ] Response chunked untuk function dengan streaming body.
- [ ] Request chunked.
- [ ] `Expect: 100-continue` untuk upload besar.

**Acceptance criteria:** dua project (static dan function) aktif bersamaan di host berbeda, dan deploy lewat `pocket deploy` dalam satu perintah.

---

## Phase 3 — WASM Runtime (Rust, Go, .NET, dll.)

**Tujuan:** bahasa di luar JS bisa dijalankan sebagai function.

### 3.1 Runtime
- [ ] Embed **WAMR** (WebAssembly Micro Runtime) dalam mode interpreter. Kode C-nya dikompilasi ke dalam aplikasi.
- [ ] Alternatif yang akan dievaluasi: wasm3. Kriteria: kecepatan, ukuran binary, dukungan WASI, dan maintenance.

### 3.2 ABI function
- [ ] Opsi A: **WASI preview 1 + model CGI/WAGI**. Request masuk lewat stdin dan env, response keluar lewat stdout. Paling sederhana dan didukung hampir semua bahasa.
- [ ] Opsi B: host function custom untuk `fetch` keluar (`pocket_fetch`) beserta SDK kecil per bahasa.
- [ ] Mulai dari Opsi A. Opsi B ditambahkan supaya WASM bisa memanggil Supabase.

### 3.3 Toolchain yang akan diuji
| Bahasa | Target build |
|---|---|
| Rust | `wasm32-wasip1` |
| Go | TinyGo `-target=wasi` atau Go `GOOS=wasip1` |
| C/C++/Zig | `wasm32-wasi` |
| .NET | `wasi-experimental` workload — **eksperimental, mungkin gagal** |
| Python | CPython WASI build — berat, prioritas rendah |

### 3.4 Batasan
- [ ] Batas memori per instance WASM (linear memory), timeout eksekusi, dan fuel/instruction limit kalau runtime mendukungnya.

**Acceptance criteria:** function Rust dan Go hello world plus satu yang memanggil API eksternal berjalan lewat `pocket deploy`. Hasil uji .NET didokumentasikan, baik berhasil maupun gagal.

**Risiko:** performa interpreter dan ukuran modul (.NET/Python bisa puluhan MB).

---

## Phase 4 — Integrasi CI dan Akses Publik

### 4.1 Deploy dari GitHub
- [ ] Template GitHub Action: build, lalu upload artifact atau release.
- [ ] iPhone menarik artifact secara berkala (polling) atau saat tombol "Sync" ditekan. Koneksinya keluar, jadi tetap jalan di belakang NAT.
- [ ] Token GitHub (fine-grained, read-only) disimpan di Keychain.
- [ ] Preview deployment per branch, misalnya `feature-x.site.lan`.

### 4.2 Tunnel untuk akses publik (opsional)
- [ ] iPhone membuka koneksi WebSocket keluar ke relay (server kecil milikmu, misalnya di VPS atau Cloudflare Worker).
- [ ] Relay meneruskan request publik ke iPhone lewat koneksi itu.
- [ ] Relay perlu dibuat terpisah, jadi ini sub-project sendiri.

### 4.3 TLS lokal (opsional)
- [ ] TLS termination di port 8443 dengan sertifikat yang diimpor (.p12) ke Keychain, lewat `sec_protocol_options_set_local_identity`.

---

## Phase 5 — Observability dan Hardening

- [ ] Metrik: request/detik, latency rata-rata dan P95, distribusi status code, bytes, koneksi aktif, memory footprint.
- [ ] Log persisten di SQLite (rotasi berdasarkan ukuran) dan ekspor log.
- [ ] Health check untuk upstream proxy.
- [ ] Penanganan memory warning: kosongkan pool JSContext/WASM dan cache.
- [ ] Export/import seluruh konfigurasi (tanpa secret).
- [ ] Autentikasi tambahan untuk dashboard (Face ID untuk melihat token).

## Phase 6 — Benchmark dan Endurance (di iPhone X asli)

- [ ] Tool load test (`wrk` / `hey` / `k6`) dengan skenario: static kecil, file besar, function JS, function WASM, keep-alive, koneksi putus, upstream lambat, dan request rusak.
- [ ] Yang diukur: RPS, P95, memori puncak, CPU, thermal state dari waktu ke waktu, dan konsumsi baterai.
- [ ] Endurance test di foreground selama 8 jam, dengan dan tanpa cooler.
- [ ] Hasil uji dipakai untuk menetapkan batas default (koneksi, instance, ukuran).

---

## Ringkasan Urutan

| Phase | Hasil | Bergantung pada |
|---|---|---|
| 0 | Upload zip lewat `curl`, situs statis dilayani, rollback | — |
| 1 | Function JS yang bisa query Supabase | 0 |
| 2 | Multi-project, routing host, CLI `pocket`, reverse proxy | 0, 1 |
| 3 | Function WASM (Rust/Go, .NET eksperimental) | 1, 2 |
| 4 | Deploy dari GitHub, tunnel publik, TLS | 2 |
| 5 | Metrik, log persisten, hardening | 0–2 |
| 6 | Benchmark dan endurance di iPhone X | semua |

## Keputusan yang Perlu Dikonfirmasi

1. Batasi platform ke **iOS saja** dan turunkan target ke **iOS 16**?
2. Port **8080** (traffic) dan **9000** (management)?
3. Nama produk: **Pocket Server**? (Nama project Xcode tetap `pocketlab`.)
4. Bahasa CLI: **Swift** atau **Node/TypeScript**?
5. Runtime WASM: mulai dari **WAMR**?
6. Fokus pemakaian pribadi (sideload) dulu, App Store dipikirkan belakangan?

## Di Luar Scope

- Docker/container, binary native arbitrer, database lokal (Postgres/MySQL/Redis).
- Operasi background atau 24/7.
- Driver database lewat TCP mentah (`pg`, Npgsql) dari dalam function. Pakai HTTP API.
- Router/NAT/DHCP/VPN.

---

## Status Implementasi (2026-12-24)

Semua phase 0–5 sudah diimplementasikan. Ada 59 unit test dan E2E test (Swift Testing), semuanya lulus. App sudah dijalankan di simulator dan dicek manual: `GET :8080/` menampilkan halaman welcome, `GET :9000/health` mengembalikan `ok`, `/deploy` tanpa token mengembalikan 401, dan pairing dengan kode salah ditolak.

### Keputusan yang diambil (default, karena belum dijawab)

1. Hanya iOS, dengan deployment target iOS 16.0.
2. Port 8080 untuk traffic dan 9000 untuk management (8443 untuk HTTPS kalau `.p12` diimpor).
3. Nama produk "Pocket Server".
4. CLI ditulis dalam Swift (`cli/`, `swift build`).
5. Runtime WASM memakai **wasm3**, bukan WAMR. wasm3 bisa di-build langsung oleh Xcode tanpa CMake, sudah punya gas metering (dipakai untuk menghentikan infinite loop) dan batas memori, dan lisensinya MIT. Sudah diuji menjalankan modul Go `wasip1` asli (sekitar 4.4MB, sekitar 0.5 detik per cold request di simulator).
6. Fokus pemakaian pribadi dan sideload.

### Lokasi kode

| Bagian | Lokasi |
|---|---|
| HTTP server + parser | `pocketlab/Server`, `pocketlab/HTTP` |
| Deploy, zip, manifest | `pocketlab/Deploy` |
| Static, routing, proxy | `pocketlab/Static`, `pocketlab/Routing`, `pocketlab/Proxy` |
| Function JS dan WASM | `pocketlab/Functions`, `pocketlab/ThirdParty/wasm3` |
| GitHub sync, tunnel | `pocketlab/Integrations`, `relay/` (Node) |
| Metrik dan log SQLite | `pocketlab/Monitoring` |
| CLI | `cli/` |
| Contoh project | `examples/` (static, Supabase JS, Go WASM, Rust WASM, proxy) |
| Workflow GitHub | `templates/github/pocket-release.yml` |
| Benchmark | `bench/` |

### Belum selesai / batasan yang diketahui

- [ ] Phase 6: benchmark dan endurance 8 jam harus dijalankan sendiri di iPhone X asli (`bench/run.sh`).
- [ ] Health check aktif untuk upstream proxy belum ada. Kalau upstream mati, request langsung dibalas 502.
- [ ] Function JS yang terjebak infinite loop tidak bisa di-kill. Request dibalas timeout, worker ditandai rusak lalu diganti, tapi thread-nya tetap jalan. WASM aman karena ada gas limit.
- [ ] WebSocket/Upgrade belum didukung (dibalas 501).
- [ ] Preview deployment per branch belum ada.
- [ ] Tunnel publik butuh menjalankan `relay/relay.mjs` di VPS sendiri.
- [ ] Server berhenti saat app masuk background (keterbatasan iOS).
