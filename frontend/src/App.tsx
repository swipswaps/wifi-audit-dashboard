import React, { useEffect, useState } from "react";

interface TriageRecord {
  id: number;
  created_at: string;
  title: string;
  category: string;
  details: string;
}

interface BackupAuditItem {
  id: number;
  created_at: string;
  backup_name: string;
  sha256: string;
  record_count: number;
  action_type: string;
}

const DEFAULT_API = (import.meta.env.VITE_API_BASE as string | undefined) || "http://127.0.0.1:8088";
const LOCAL_FALLBACK_KEY = "wifi_triage_static_records_v1";

export default function App() {
  const [apiBase, setApiBase] = useState<string>(DEFAULT_API);
  const [apiOnline, setApiOnline] = useState<boolean>(false);
  const [healthText, setHealthText] = useState<string>("Checking local Docker SQLite API...");
  const [records, setRecords] = useState<TriageRecord[]>([]);
  const [backups, setBackups] = useState<string[]>([]);
  const [audit, setAudit] = useState<BackupAuditItem[]>([]);
  const [title, setTitle] = useState<string>("");
  const [category, setCategory] = useState<string>("failover");
  const [details, setDetails] = useState<string>("");
  const [statusMsg, setStatusMsg] = useState<string>("Ready");

  const loadLocalFallback = (): TriageRecord[] => {
    try {
      const raw = window.localStorage.getItem(LOCAL_FALLBACK_KEY);
      if (raw) {
        const parsed = JSON.parse(raw) as TriageRecord[];
        if (Array.isArray(parsed)) return parsed;
      }
    } catch {
      // Ignore storage errors in restricted contexts.
    }
    return [
      {
        id: 1,
        created_at: new Date().toISOString(),
        title: "Static GitHub Pages Mode",
        category: "pages",
        details: "Running static bundle; start local Docker API on 127.0.0.1:8088 for SQLite WAL backup/restore."
      }
    ];
  };

  const refreshState = async (baseUrl: string = apiBase) => {
    try {
      const hRes = await fetch(baseUrl + "/api/health");
      if (!hRes.ok) throw new Error("HTTP " + hRes.status);
      const hJson = await hRes.json();
      setApiOnline(true);
      setHealthText(
        "SQLite " + hJson.sqlite_journal_mode + " | records=" + hJson.records + " | backups=" + hJson.backups_logged
      );

      const rRes = await fetch(baseUrl + "/api/records");
      if (rRes.ok) {
        const rJson = await rRes.json();
        setRecords(rJson.records || []);
      }

      const bRes = await fetch(baseUrl + "/api/backups");
      if (bRes.ok) {
        const bJson = await bRes.json();
        setBackups(bJson.files || []);
        setAudit(bJson.audit || []);
      }
    } catch {
      setApiOnline(false);
      setHealthText("Static GitHub Pages / Offline Mode (Docker API not reachable)");
      setRecords(loadLocalFallback());
    }
  };

  useEffect(() => {
    refreshState(apiBase);
  }, []);

  const addRecord = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!title.trim() || !details.trim()) return;
    if (apiOnline) {
      const res = await fetch(apiBase + "/api/records", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ title: title.trim(), category, details: details.trim() })
      });
      if (res.ok) {
        setTitle("");
        setDetails("");
        setStatusMsg("Saved record to SQLite WAL");
        await refreshState();
        return;
      }
    }
    const next: TriageRecord[] = [
      {
        id: Date.now(),
        created_at: new Date().toISOString(),
        title: title.trim(),
        category,
        details: details.trim()
      },
      ...records
    ];
    setRecords(next);
    window.localStorage.setItem(LOCAL_FALLBACK_KEY, JSON.stringify(next));
    setTitle("");
    setDetails("");
    setStatusMsg("Saved record in static browser storage");
  };

  const triggerBackup = async () => {
    if (!apiOnline) {
      setStatusMsg("Docker API offline: start backend via docker compose up -d for SQLite snapshot backup");
      return;
    }
    const res = await fetch(apiBase + "/api/backup", { method: "POST" });
    const data = await res.json();
    setStatusMsg(res.ok ? "Backup created: " + data.backup_name : "Backup failed");
    await refreshState();
  };

  const triggerRestore = async (backupName: string) => {
    if (!apiOnline) {
      setStatusMsg("Docker API offline: cannot restore SQLite snapshot");
      return;
    }
    const res = await fetch(apiBase + "/api/restore", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ backup_name: backupName })
    });
    const data = await res.json();
    setStatusMsg(res.ok ? "Restored " + data.backup_name + " (" + data.record_count + " records)" : "Restore failed");
    await refreshState();
  };

  return (
    <main style={{ fontFamily: "system-ui, sans-serif", maxWidth: 920, margin: "2rem auto", padding: "0 1rem" }}>
      <h1>Wireless Triage &amp; SQLite Backup/Recovery</h1>
      <p>
        <strong>Mode:</strong> {apiOnline ? "Dual-Plane (Static UI + Live Docker SQLite API)" : "Static GitHub Pages Mode"} —{" "}
        <span>{healthText}</span>
      </p>
      <p>
        <strong>Status:</strong> {statusMsg}
      </p>

      <div style={{ display: "flex", gap: "0.5rem", flexWrap: "wrap", marginBottom: "1rem" }}>
        <input
          value={apiBase}
          onChange={(e) => setApiBase(e.target.value)}
          placeholder="http://127.0.0.1:8088"
          style={{ padding: "0.4rem", minWidth: 240 }}
        />
        <button type="button" onClick={() => refreshState(apiBase)} style={{ padding: "0.4rem 0.75rem" }}>
          Probe API
        </button>
        <button type="button" onClick={triggerBackup} style={{ padding: "0.4rem 0.75rem" }}>
          Create SQLite Backup
        </button>
      </div>

      <form onSubmit={addRecord} style={{ display: "grid", gap: "0.5rem", marginBottom: "1.5rem" }}>
        <input
          value={title}
          onChange={(e) => setTitle(e.target.value)}
          placeholder="Event / policy title"
          style={{ padding: "0.4rem" }}
        />
        <select value={category} onChange={(e) => setCategory(e.target.value)} style={{ padding: "0.4rem" }}>
          <option value="failover">failover</option>
          <option value="failback">failback</option>
          <option value="policy">policy</option>
          <option value="recovery">recovery</option>
        </select>
        <input
          value={details}
          onChange={(e) => setDetails(e.target.value)}
          placeholder="Diagnostic / recovery details"
          style={{ padding: "0.4rem" }}
        />
        <button type="submit" style={{ padding: "0.5rem 0.75rem", width: "fit-content" }}>
          Add Record
        </button>
      </form>

      <h2>Snapshots &amp; Recovery</h2>
      {backups.length === 0 ? (
        <p>No SQLite backup files listed yet.</p>
      ) : (
        <ul>
          {backups.map((b) => (
            <li key={b} style={{ marginBottom: "0.4rem" }}>
              <span>{b} </span>
              <button type="button" onClick={() => triggerRestore(b)} style={{ padding: "0.2rem 0.5rem" }}>
                Restore Snapshot
              </button>
            </li>
          ))}
        </ul>
      )}

      {audit.length > 0 && (
        <>
          <h3>Backup Audit Log</h3>
          <ul>
            {audit.map((a) => (
              <li key={a.id}>
                [{a.created_at}] {a.action_type}: {a.backup_name} (records={a.record_count}, sha256={a.sha256.slice(0, 12)}...)
              </li>
            ))}
          </ul>
        </>
      )}

      <h2>Triage &amp; Policy Records</h2>
      <ul>
        {records.map((r) => (
          <li key={r.id} style={{ marginBottom: "0.5rem" }}>
            <strong>[{r.category}] {r.title}</strong> ({r.created_at}): {r.details}
          </li>
        ))}
      </ul>
    </main>
  );
}
