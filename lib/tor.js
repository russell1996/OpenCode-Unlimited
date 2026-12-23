const net = require("node:net");
const fs = require("node:fs");
const path = require("node:path");
const os = require("node:os");
const crypto = require("node:crypto");
const child_process = require("node:child_process");

function configDir() {
  const explicit = process.env.OPENCODE_CONFIG_HOME || process.env.OPENCODE_CONFIG_DIR;
  if (explicit) return explicit;
  const xdg = process.env.XDG_CONFIG_HOME;
  if (xdg) return path.join(xdg, "opencode");
  return path.join(os.homedir(), ".config", "opencode");
}

function paths() {
  const dir = configDir();
  return {
    configDir: dir,
    dataDir: path.join(dir, "tor-data"),
    torrc: path.join(dir, "unlimited-torrc"),
    defaults: path.join(dir, "unlimited-torrc.defaults"),
    pidFile: path.join(dir, "unlimited-tor.pid"),
    logFile: path.join(dir, "unlimited-tor.log"),
    metaFile: path.join(dir, "unlimited-tor.json"),
    cookieFile: path.join(dir, "tor-data", "control_auth_cookie"),
  };
}

function findTorBinary() {
  const candidates = [];
  for (const envName of ["TOR_BIN", "TOR_PATH"]) {
    if (process.env[envName]) candidates.push(process.env[envName]);
  }
  const pathEnv = process.env.PATH || "";
  const sep = process.platform === "win32" ? ";" : ":";
  const names = process.platform === "win32" ? ["tor.exe", "tor"] : ["tor"];
  for (const dir of pathEnv.split(sep)) {
    if (!dir) continue;
    for (const name of names) candidates.push(path.join(dir, name));
  }
  if (process.platform === "win32") {
    const local = process.env.LOCALAPPDATA || "";
    const prog = process.env.ProgramFiles || "C:\\Program Files";
    const prog86 = process.env["ProgramFiles(x86)"] || "C:\\Program Files (x86)";
    const home = process.env.USERPROFILE || os.homedir();
    if (local) {
      candidates.push(
        path.join(local, "Tor", "tor.exe"),
        path.join(local, "Tor Browser", "Browser", "TorBrowser", "Tor", "tor.exe"),
      );
    }
    candidates.push(
      path.join(prog, "Tor", "tor.exe"),
      path.join(prog86, "Tor", "tor.exe"),
      path.join(home, "Desktop", "Tor Browser", "Browser", "TorBrowser", "Tor", "tor.exe"),
      path.join(home, "scoop", "shims", "tor.exe"),
      "C:\\ProgramData\\chocolatey\\bin\\tor.exe",
    );
  } else {
    candidates.push(
      "/opt/homebrew/bin/tor",
      "/usr/local/bin/tor",
      "/usr/bin/tor",
      "/usr/sbin/tor",
      "/Applications/Tor Browser.app/Contents/MacOS/Tor/tor.real",
    );
  }
  for (const candidate of candidates) {
    try {
      if (candidate && fs.existsSync(candidate) && fs.statSync(candidate).isFile()) {
        return candidate;
      }
    } catch {}
  }
  return "";
}

function installHint() {
  if (process.platform === "darwin") return "brew install tor";
  if (process.platform === "win32") return "scoop install tor  (or install Tor Browser / Tor Expert Bundle)";
  return "install tor via your package manager (e.g. sudo pacman -S tor  or  sudo apt install tor)";
}

function probePort(host, port, timeoutMs = 600) {
  return new Promise((resolve) => {
    const sock = net.connect({ host, port });
    let done = false;
    const finish = (ok) => {
      if (done) return;
      done = true;
      sock.destroy();
      resolve(ok);
    };
    sock.setTimeout(timeoutMs, () => finish(false));
    sock.once("connect", () => finish(true));
    sock.once("error", () => finish(false));
  });
}

function readManagedMeta() {
  const p = paths();
  try {
    if (!fs.existsSync(p.metaFile)) return null;
    return JSON.parse(fs.readFileSync(p.metaFile, "utf8"));
  } catch {
    return null;
  }
}

function getManagedPid() {
  const p = paths();
  try {
    if (!fs.existsSync(p.pidFile)) return 0;
    const pid = Number(fs.readFileSync(p.pidFile, "utf8").trim());
    if (!Number.isInteger(pid) || pid <= 0) return 0;
    process.kill(pid, 0);
    return pid;
  } catch {
    return 0;
  }
}

async function detectRunning() {
  const p = paths();
  const pid = getManagedPid();
  const meta = readManagedMeta();
  if (pid > 0 && meta && meta.socksPort) {
    const up = await probePort("127.0.0.1", Number(meta.socksPort));
    if (up) {
      return {
        running: true,
        mode: "managed",
        pid,
        host: "127.0.0.1",
        socksPort: Number(meta.socksPort),
        controlPort: Number(meta.controlPort || 0),
        cookieFile: p.cookieFile,
      };
    }
  }
  if (await probePort("127.0.0.1", 9050)) {
    const hasCtrl = await probePort("127.0.0.1", 9051);
    const sysCookie = ["/run/tor/control.authcookie", "/var/lib/tor/control_auth_cookie"].find((f) => {
      try {
        fs.accessSync(f, fs.constants.R_OK);
        return true;
      } catch {
        return false;
      }
    }) || "";
    return {
      running: true,
      mode: "system",
      pid: 0,
      host: "127.0.0.1",
      socksPort: 9050,
      controlPort: hasCtrl ? 9051 : 0,
      cookieFile: sysCookie,
    };
  }
  if (await probePort("127.0.0.1", 9150)) {
    const hasCtrl = await probePort("127.0.0.1", 9151);
    return {
      running: true,
      mode: "browser",
      pid: 0,
      host: "127.0.0.1",
      socksPort: 9150,
      controlPort: hasCtrl ? 9151 : 0,
      cookieFile: "",
    };
  }
  return { running: false, mode: "stopped", pid: 0, host: "127.0.0.1", socksPort: 0, controlPort: 0, cookieFile: "" };
}

function controlCommand(controlPort, cookieFile, commands) {
  return new Promise((resolve) => {
    if (!controlPort) return resolve({ ok: false, lines: [] });
    let authLine = 'AUTHENTICATE ""';
    if (cookieFile && fs.existsSync(cookieFile)) {
      try {
        const hex = fs.readFileSync(cookieFile).toString("hex");
        authLine = `AUTHENTICATE ${hex}`;
      } catch {}
    }
    const sock = net.connect({ host: "127.0.0.1", port: Number(controlPort) });
    let raw = "";
    let settled = false;
    const done = (ok) => {
      if (settled) return;
      settled = true;
      sock.destroy();
      resolve({ ok, lines: raw.split(/\r?\n/).filter(Boolean) });
    };
    sock.setTimeout(3000, () => done(false));
    sock.once("error", () => done(false));
    sock.once("connect", () => {
      sock.write([authLine, ...commands, "QUIT"].join("\r\n") + "\r\n");
    });
    sock.on("data", (chunk) => {
      raw += chunk.toString("utf8");
    });
    sock.once("end", () => {
      const ok = raw.includes("250 OK") || raw.includes("250-");
      done(ok);
    });
  });
}

async function sendNewnym(controlPort, cookieFile) {
  if (!controlPort) return false;
  const res = await controlCommand(controlPort, cookieFile, ["SIGNAL NEWNYM"]);
  if (!res.ok) return false;
  const authOk = res.lines.some((l) => l.startsWith("250 "));
  return authOk && !res.lines.some((l) => l.startsWith("515 ") || l.startsWith("514 "));
}

function planNextStep({ status, attempt, maxTries }) {
  if (Number(status) === 200) return "ok";
  if (Number(attempt) >= Number(maxTries)) return "rollback";
  return "newnym";
}

async function waitBootstrapped(state, options = {}) {
  if (!state || !state.running) throw new Error("tor is not running");
  if (!state.controlPort) return { progress: 100, summary: "no control port, assumed ready" };
  const timeoutMs = Number(options.timeoutMs || 60000);
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const boot = await getBootstrapProgress(state.controlPort, state.cookieFile);
    if (boot.progress >= 100) return boot;
    await new Promise((r) => setTimeout(r, 1000));
  }
  throw new Error("tor bootstrap timed out");
}

async function getBootstrapProgress(controlPort, cookieFile) {
  if (!controlPort) return { progress: 0, summary: "" };
  const res = await controlCommand(controlPort, cookieFile, ["GETINFO status/bootstrap-phase"]);
  for (const line of res.lines) {
    const m = line.match(/PROGRESS=(\d+)/);
    if (m) {
      const sum = line.match(/SUMMARY="([^"]*)"/);
      return { progress: Number(m[1]), summary: sum ? sum[1] : "" };
    }
  }
  return { progress: 0, summary: "" };
}

function torUrl(host, port, tag = "") {
  const nonce = crypto.randomBytes(6).toString("hex");
  const user = tag ? `ocu_${tag}_${nonce}` : `ocu_${nonce}`;
  const pass = crypto.randomBytes(6).toString("hex");
  return `socks5h://${user}:${pass}@${host}:${port}`;
}

async function findFreePort(preferred) {
  const busy = await probePort("127.0.0.1", preferred, 250);
  if (!busy) return preferred;
  return new Promise((resolve) => {
    const srv = net.createServer();
    srv.listen(0, "127.0.0.1", () => {
      const p = srv.address().port;
      srv.close(() => resolve(p));
    });
  });
}

async function startManaged(options = {}) {
  const existing = await detectRunning();
  if (existing.running) return existing;

  const bin = findTorBinary();
  if (!bin) {
    throw new Error(`tor binary not found (${installHint()})`);
  }

  const p = paths();
  fs.mkdirSync(p.configDir, { recursive: true });
  fs.mkdirSync(p.dataDir, { recursive: true, mode: 0o700 });
  try { fs.chmodSync(p.dataDir, 0o700); } catch {}

  const socksPort = await findFreePort(Number(options.socksPort || 19050));
  const controlPort = await findFreePort(Number(options.controlPort || 19051));

  fs.writeFileSync(p.defaults, "", "utf8");
  const torrcLines = [
    `SocksPort 127.0.0.1:${socksPort} IsolateSOCKSAuth`,
    `ControlPort 127.0.0.1:${controlPort}`,
    "CookieAuthentication 1",
    `DataDirectory ${p.dataDir}`,
    `Log notice file ${p.logFile}`,
  ];
  fs.writeFileSync(p.torrc, torrcLines.join("\n") + "\n", "utf8");
  fs.writeFileSync(p.metaFile, JSON.stringify({ socksPort, controlPort, startedAt: new Date().toISOString() }, null, 2) + "\n", "utf8");

  const child = child_process.spawn(bin, ["-f", p.torrc, "--defaults-torrc", p.defaults], {
    detached: true,
    stdio: "ignore",
    windowsHide: true,
  });
  fs.writeFileSync(p.pidFile, String(child.pid), "utf8");
  child.unref();

  const timeoutMs = Number(options.timeoutMs || 60000);
  const deadline = Date.now() + timeoutMs;
  let lastProgress = 0;

  while (Date.now() < deadline) {
    if (getManagedPid() <= 0) {
      throw new Error(`tor exited during startup, see ${p.logFile}`);
    }
    const ctrlUp = await probePort("127.0.0.1", controlPort, 300);
    if (ctrlUp) {
      const boot = await getBootstrapProgress(controlPort, p.cookieFile);
      if (boot.progress > lastProgress && typeof options.onProgress === "function") {
        options.onProgress(boot);
      }
      lastProgress = boot.progress;
      if (boot.progress >= 100) {
        return {
          running: true,
          mode: "managed",
          pid: child.pid,
          host: "127.0.0.1",
          socksPort,
          controlPort,
          cookieFile: p.cookieFile,
        };
      }
    }
    await new Promise((r) => setTimeout(r, 500));
  }

  stopManaged();
  throw new Error(`tor bootstrap timed out after ${Math.round(timeoutMs / 1000)}s, see ${p.logFile}`);
}

function stopManaged() {
  const p = paths();
  const pid = getManagedPid();
  let stopped = false;
  if (pid > 0) {
    try {
      process.kill(pid, "SIGTERM");
      stopped = true;
    } catch {}
  }
  try { if (fs.existsSync(p.pidFile)) fs.unlinkSync(p.pidFile); } catch {}
  return stopped;
}

function cleanup() {
  const p = paths();
  stopManaged();
  for (const f of [p.torrc, p.defaults, p.logFile, p.metaFile, p.pidFile]) {
    try { if (fs.existsSync(f)) fs.unlinkSync(f); } catch {}
  }
  try { if (fs.existsSync(p.dataDir)) fs.rmSync(p.dataDir, { recursive: true, force: true }); } catch {}
}

async function status() {
  const bin = findTorBinary();
  const state = await detectRunning();
  let bootstrap = null;
  if (state.running && state.controlPort) {
    bootstrap = await getBootstrapProgress(state.controlPort, state.cookieFile);
  }
  return {
    binary: bin,
    installed: Boolean(bin),
    installHint: installHint(),
    ...state,
    bootstrap,
  };
}

async function main() {
  const [action] = process.argv.slice(2);
  try {
    if (!action || action === "status") {
      console.log(JSON.stringify(await status(), null, 2));
      return;
    }
    if (action === "ensure") {
      const state = await startManaged();
      console.log(JSON.stringify({ ...state, url: torUrl(state.host, state.socksPort) }, null, 2));
      return;
    }
    if (action === "newnym") {
      const state = await detectRunning();
      const signaled = state.running ? await sendNewnym(state.controlPort, state.cookieFile) : false;
      console.log(JSON.stringify({ ...state, signaled, url: state.running ? torUrl(state.host, state.socksPort) : "" }, null, 2));
      return;
    }
    if (action === "stop") {
      console.log(JSON.stringify({ stopped: stopManaged() }, null, 2));
      return;
    }
    if (action === "cleanup") {
      cleanup();
      console.log(JSON.stringify({ cleaned: true }, null, 2));
      return;
    }
    console.log(JSON.stringify({ error: "unknown action: " + action }));
    process.exitCode = 2;
  } catch (err) {
    console.log(JSON.stringify({ error: String(err && err.message ? err.message : err) }));
    process.exitCode = 1;
  }
}

if (require.main === module) main();

module.exports = {
  findTorBinary,
  installHint,
  detectRunning,
  startManaged,
  stopManaged,
  cleanup,
  sendNewnym,
  getBootstrapProgress,
  waitBootstrapped,
  planNextStep,
  findFreePort,
  probePort,
  torUrl,
  status,
  paths,
};
