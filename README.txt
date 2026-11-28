DUAL-PLANE WIRELESS TRIAGE & BACKUP/RECOVERY MONITOR

HOW WE GOT HERE
This project evolved from reversible Linux wireless diagnostics and a multi-NIC
failover monitor into a dual-plane web application paired with a local Docker
and SQLite WAL backend. It supports static hosting on GitHub Pages alongside
an optional local API server for SQLite snapshots, backups, and recovery.

WHERE WE ARE
The repository provides:
- README.txt: Plain-text operational guide and architecture notes.
- requirements.txt: Python packages for the local FastAPI and SQLite service.
- backend/app.py: FastAPI service with SQLite WAL mode, health checks,
  automated backup creation, and point-in-time backup restoration.
- docker-compose.yml: Local container definition with persistent volume,
  healthcheck probe, and loopback port binding.
- frontend/: Vite and React application that works in static mode on GitHub
  Pages and connects to the local Docker API when reachable.
- .github/workflows/pages.yml: GitHub Actions workflow to build and deploy
  the Vite bundle to GitHub Pages.

HOW TO USE
1. Static Frontend and GitHub Pages:
   Build with npm run build inside frontend/ and deploy via GitHub Actions
   using workflow build type (avoiding legacy branch conflicts).
2. Local Docker API and SQLite Backup/Recovery:
   Start with docker compose up -d --build and verify http://127.0.0.1:8088/api/health.
   Create backups via POST /api/backup and restore snapshots via POST /api/restore.
3. Security and Operational Notes:
   - Bind local API services to 127.0.0.1 unless intentionally exposed.
   - Keep backups on a durable volume and verify restore checksums/counts.
   - Hardware RF/USB faults, kernel capability limits (CAP_NET_ADMIN / RTNETLINK),
     and SELinux policy gaps remain outside application code scope.
