# ecomm-app — Micro-service e-commerce di k3s

## Deskripsi
Aplikasi mikro-service e-commerce berjalan di k3s (VM App). Mengimplementasikan DCSM (Data/Service Control Security Measures) K05-K17 untuk keamanan data, jaringan, dan operasi.

## Folder Struktur

| Folder | Kegunaan |
|--------|----------|
| `k3s/` | Konfigurasi k3s: deployment, service, secret template, network policy, storage |
| `scripts/` | Skrip otomasi backup, restore, dan manage secret |
| `user-serv/`, `product-serv/`, `order-serv/`, `cart-serv/` | Kode aplikasi mikro-service |
| `frontend/` | Antrian klien halaman statis |

## Cara Menjalankan di Komputer Lain

1. **Persiapan VM:**
   - Instal k3s sebagai master + worker (VM App)
   - Pastikan remote megan terjangkau (ssh megan@$BKIP)

2. **Clone repo:**
   ```bash
   git clone <repo-url>
   cd ecomm-app
   ```

3. **Setup environment:**
   ```bash
   # Copy env template (jangan commit .env.local!)
   cp .env.example .env.local  # buat isi manual
   chmod 600 .env.local
   ```

4. **Apply k3s config:**
   ```bash
   kubectl apply -f k3s/
   ```

5. **Setup secret (K17):**
   ```bash
   bash scripts/generate-secret.sh
   ```

6. **Verify:**
   ```bash
   kubectl get pods -n ecomm
   curl -s http://<app-url>/health
   ```

---
