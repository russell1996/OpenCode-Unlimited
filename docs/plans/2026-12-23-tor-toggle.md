# Tor On/Off Toggle Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use subagent-driven-development (recommended) or executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `tor on|off|rotate|status` в opencode-unlimited: split-маршрутизация (только `opencode.ai` через тор, hunt за чистым exit до переключения, авто-откат) + VS Code-расширение со status bar.

**Architecture:** Воскресить `lib/tor.js` из коммита `c448fa8` (managed-tor lifecycle + control protocol), расширить `lib/proxy-bridge.js` per-host split routing (`--tor-hosts`), добавить `cmdTor` в CLI (hunt-цикл с NEWNYM, rollback на провале), зеркало в PS1 (`Cmd-Tor`), dependency-free VS Code-расширение, оборачивающее CLI.

**Tech Stack:** Node 22.5+ CommonJS, ноль npm-зависимостей, node:test, curl для egress-пробов, VS Code extension API (CommonJS, без build), PowerShell 7 зеркало.

**Spec:** `docs/specs/2026-12-23-tor-toggle-design.md` (R1–R11). Live-факты 23.12: tor bootstrap ~10s; `GATEWAY` через тор отвечает 429 FreeUsageLimitError на сгоревшем exit (hence hunt).

## File Structure

| Файл | Ответственность | Действие |
|---|---|---|
| `lib/tor.js` | tor lifecycle: find/detect/start/stop, bootstrap, NEWNYM, `planNextStep` | **создать** (из git `c448fa8` + дельты) |
| `lib/proxy-bridge.js` | HTTP-бридж; новое: split-роутинг `shouldUseTor`/`dialDirect`/`--tor-hosts` | изменить |
| `bin/opencode-unlimited` | `cmdTor` (on/off/rotate/status), shim-guard, help, status-строка, unblock-hint, slash entry, `TOOL_VERSION` | изменить |
| `bin/opencode-unlimited.ps1` | зеркало `Cmd-Tor` | изменить |
| `vscode/package.json`, `vscode/extension.js`, `vscode/README.md` | статус-бар + 4 команды → CLI | **создать** |
| `test/suite.test.js` | +8 тестов | изменить |
| `README.md` | таблица команд, «How Tor mode works», troubleshooting, VS Code | изменить |
| `package.json` | версия 1.1.0, `node --check lib/tor.js` в test-скрипте | изменить |
| `.gitignore` | `vscode/*.vsix` | изменить |

Запуск тестов: `npm test` (node --check по bin/lib + `node --test test/suite.test.js`). Suite изолирует HOME/XDG через `makeSandbox()` (см. test/suite.test.js:14-98); CLI запускается `child_process.spawnSync(process.execPath, [CLI, ...], { env: sb.env })`; для фейка opencode-бинаря — `env: { ...sb.env, OPENCODE_BIN: process.execPath }`; для фейка curl — паттерн mockCurl из теста «legacy Tor configuration» (test/suite.test.js:468-479).

---

## Task 1: Split-роутинг в proxy-bridge (R1)

**Files:** Modify: `lib/proxy-bridge.js`, `test/suite.test.js`

- [ ] **Step 1.1: Пишем фейлящие тесты** (добавить в `test/suite.test.js` после теста «proxy-bridge relays half-closed CONNECT tunnels» ~строка 456)

```js
test("proxy-bridge shouldUseTor matches suffix hosts only", () => {
  const { shouldUseTor } = require(path.join(REPO, "lib", "proxy-bridge.js"));
  const hosts = ["opencode.ai"];
  assert.equal(shouldUseTor("opencode.ai", hosts), true);
  assert.equal(shouldUseTor("models.opencode.ai", hosts), true);
  assert.equal(shouldUseTor("llm.alem.ai", hosts), false);
  assert.equal(shouldUseTor("notopencode.ai", hosts), false);
  assert.equal(shouldUseTor("1.2.3.4", hosts), false);
  assert.equal(shouldUseTor("", hosts), false);
  assert.equal(shouldUseTor("opencode.ai", []), false);
});

test("proxy-bridge split mode routes matched hosts via upstream and others direct", async () => {
  const { start } = require(path.join(REPO, "lib", "proxy-bridge.js"));

  const direct = net.createServer({ allowHalfOpen: true }, (sock) => {
    sock.pipe(sock);
    sock.on("error", () => {});
  });
  await new Promise((r) => direct.listen(0, "127.0.0.1", r));
  const directPort = direct.address().port;

  const socksSeen = [];
  const socks = net.createServer({ allowHalfOpen: true }, (client) => {
    let stage = "greeting";
    let buf = Buffer.alloc(0);
    let remote = null;
    client.on("error", () => remote && remote.destroy());
    const onData = (chunk) => {
      buf = Buffer.concat([buf, chunk]);
      if (stage === "greeting" && buf.length >= 3) {
        buf = buf.subarray(3);
        client.write(Buffer.from([0x05, 0x00]));
        stage = "req";
      }
      if (stage === "req" && buf.length >= 7) {
        const len = buf[4];
        if (buf.length < 5 + len + 2) return;
        socksSeen.push(buf.subarray(5, 5 + len).toString("utf8"));
        buf = buf.subarray(7 + len);
        client.removeListener("data", onData);
        remote = net.connect({ host: "127.0.0.1", port: directPort, allowHalfOpen: true }, () => {
          client.write(Buffer.from([0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0, 0]));
          if (buf.length) remote.write(buf);
          client.pipe(remote);
          remote.pipe(client);
        });
        remote.on("error", () => client.destroy());
        client.on("close", () => remote.destroy());
        remote.on("close", () => client.destroy());
      }
    };
    client.on("data", onData);
  });
  await new Promise((r) => socks.listen(0, "127.0.0.1", r));
  const socksPort = socks.address().port;

  const bridgePort = await new Promise((resolve) => {
    const s = net.createServer();
    s.listen(0, "127.0.0.1", () => {
      const p = s.address().port;
      s.close(() => resolve(p));
    });
  });

  const bridge = start({ listen: `127.0.0.1:${bridgePort}`, upstream: `socks5://127.0.0.1:${socksPort}`, logPath: "", torHosts: ["opencode.ai"] });
  await new Promise((r) => setTimeout(r, 50));

  try {
    const torConn = await new Promise((resolve, reject) => {
      const s = net.connect({ host: "127.0.0.1", port: bridgePort }, () => {
        s.write("CONNECT opencode.ai:443 HTTP/1.1\r\nHost: opencode.ai:443\r\n\r\n");
      });
      let d = "";
      s.on("data", (c) => {
        d += c.toString();
        if (d.includes("\r\n\r\n")) { s.destroy(); resolve(d); }
      });
      s.on("error", reject);
    });
    assert.ok(torConn.startsWith("HTTP/1.1 200"), torConn);

    const payload = Buffer.alloc(32 * 1024, 0x42);
    const echoed = await new Promise((resolve, reject) => {
      const s = net.connect({ host: "127.0.0.1", port: bridgePort }, () => {
        s.write(`CONNECT 127.0.0.1:${directPort} HTTP/1.1\r\nHost: 127.0.0.1:${directPort}\r\n\r\n`);
      });
      let established = false;
      let head = Buffer.alloc(0);
      let body = Buffer.alloc(0);
      s.on("data", (c) => {
        if (!established) {
          head = Buffer.concat([head, c]);
          const idx = head.indexOf("\r\n\r\n");
          if (idx < 0) return;
          established = true;
          const rest = head.subarray(idx + 4);
          if (rest.length) body = Buffer.concat([body, rest]);
          s.end(payload);
        } else {
          body = Buffer.concat([body, c]);
        }
        if (established && body.length >= payload.length) { s.destroy(); resolve(body); }
      });
      s.on("error", reject);
    });
    assert.ok(echoed.equals(payload));

    await new Promise((r) => setTimeout(r, 50));
    assert.ok(socksSeen.includes("opencode.ai"), JSON.stringify(socksSeen));
    assert.ok(!socksSeen.includes("127.0.0.1"), JSON.stringify(socksSeen));
  } finally {
    await new Promise((r) => bridge.close(r));
    await new Promise((r) => socks.close(r));
    await new Promise((r) => direct.close(r));
  }
});
```

- [ ] **Step 1.2: Запускаем, видим FAIL**

Run: `node --test test/suite.test.js`
Expected: оба новых теста FAIL («shouldUseTor is not a function» / split-тест: 127.0.0.1 уходит в socks и/или echo не совпадает).

> **Важно (найден live при исполнении):** fake-socks в тесте обязан вести себя как реальный терминатор туннеля: после handshake открыть `remote` на живой echo-сервер и `pipe` в обе стороны, как в существующем тесте (строки 362-393). Упрощённый вариант «ответить success и оставить сокет» вешает `bridge.close()`: EOF-каскад замыкается только когда терминатор (self-pipe) сам закрывается на EOF и возвращает FIN по всей цепи. Реальный tor+opencode.ai — нормальный терминатор, в проде это не воспроизводится.

- [ ] **Step 1.3: Реализуем в `lib/proxy-bridge.js`**

3.1 — `parseArgs`: добавить `torHosts` (заменить функцию целиком):

```js
function parseArgs(argv) {
  const out = { listen: "127.0.0.1:8899", upstream: "", log: "", torHosts: [] }
  for (let i = 2; i < argv.length; i += 1) {
    const arg = argv[i]
    if (arg === "--listen") out.listen = argv[++i] ?? out.listen
    else if (arg === "--upstream") out.upstream = argv[++i] ?? ""
    else if (arg === "--log") out.log = argv[++i] ?? out.log
    else if (arg === "--tor-hosts") out.torHosts = String(argv[++i] ?? "").split(",").map((s) => s.trim()).filter(Boolean)
    else if (arg === "--help" || arg === "-h") out.help = true
  }
  return out
}
```

3.2 — после `dialUpstream` добавить `shouldUseTor` и `dialDirect`:

```js
function shouldUseTor(host, torHosts) {
  const h = String(host ?? "").trim().toLowerCase()
  if (!h) return false
  for (const pattern of torHosts || []) {
    const p = String(pattern ?? "").trim().toLowerCase()
    if (!p) continue
    if (h === p || h.endsWith("." + p)) return true
  }
  return false
}

function dialDirect(target, log) {
  return new Promise((resolve, reject) => {
    const socket = net.connect({ host: target.host, port: target.port, allowHalfOpen: true })
    let settled = false
    const fail = (error) => {
      if (settled) return
      settled = true
      socket.destroy()
      reject(error)
    }
    socket.setTimeout(CONNECT_TIMEOUT_MS, () => fail(new Error("direct connect timeout")))
    socket.once("error", fail)
    socket.once("connect", () => {
      if (settled) return
      settled = true
      socket.setTimeout(0)
      log(`direct ok -> ${target.host}:${target.port}`)
      resolve({ socket, leftover: null })
    })
  })
}
```

3.3 — `start({ listen, upstream, logPath, torHosts = [] })` (добавить параметр в сигнатуру). Внутри `handle()`: в обоих местах, где вызывается `dialUpstream(upstreamAddr, destination, log)` (CONNECT-ветка и absolute-URI-ветка), заменить на:

```js
        const dial = torHosts.length > 0
          ? (shouldUseTor(destination.host, torHosts)
            ? dialUpstream(upstreamAddr, destination, log)
            : dialDirect(destination, log))
          : dialUpstream(upstreamAddr, destination, log)
        dial
          .then(({ socket, leftover }) => { /* тело .then не меняется */ })
          .catch((error) => { /* тело .catch не меняется */ })
```

(Порядок веток: `torHosts` пуст → legacy-поведение байт-в-байт; иначе matched→upstream, остальные→direct.)

3.4 — main(): передать `torHosts: args.torHosts` в `start({ listen: args.listen, upstream: args.upstream, logPath: args.log, torHosts: args.torHosts })`.

3.5 — exports: `module.exports = { start, socks5Connect, splitHostPort, shouldUseTor, dialDirect }`.

- [ ] **Step 1.4: Запускаем, видим PASS + весь suite зелёный**

Run: `npm test`
Expected: все тесты PASS (24 старых + 2 новых = 26).

- [ ] **Step 1.5: Commit**

```bash
git add lib/proxy-bridge.js test/suite.test.js
git commit -m "feat: proxy-bridge split routing (--tor-hosts: matched hosts via upstream, rest direct)"
```

---

## Task 2: `lib/tor.js` — lifecycle + `planNextStep` (R3.1-3.3, R4)

**Files:** Create: `lib/tor.js`; Test: `test/suite.test.js`

Исходник — наш же код из удалённого режима: `git show c448fa8:lib/tor.js` (409 строк: `paths`, `findTorBinary`, `installHint`, `probePort`, `readManagedMeta`, `getManagedPid`, `detectRunning`, `controlCommand`, `sendNewnym`, `getBootstrapProgress`, `torUrl`, `findFreePort`, `startManaged` [встроенный bootstrap-wait c `onProgress`], `stopManaged`, `cleanup`, `status`, `main`).

- [ ] **Step 2.1: Пишем фейлящий тест** (добавить в suite)

```js
test("tor lib: planNextStep, binary detection, free port, newnym via fake control port", async () => {
  const sb = makeSandbox();
  try {
    const torLib = require(path.join(REPO, "lib", "tor.js"));

    assert.equal(torLib.planNextStep({ status: 200, attempt: 1, maxTries: 10 }), "ok");
    assert.equal(torLib.planNextStep({ status: 429, attempt: 1, maxTries: 10 }), "newnym");
    assert.equal(torLib.planNextStep({ status: 0, attempt: 10, maxTries: 10 }), "rollback");

    const fakeBin = path.join(sb.root, "fake-tor");
    fs.writeFileSync(fakeBin, "#!/bin/sh\nexit 0\n");
    fs.chmodSync(fakeBin, 0o755);
    const prevTorBin = process.env.TOR_BIN;
    process.env.TOR_BIN = fakeBin;
    try {
      assert.equal(torLib.findTorBinary(), fakeBin);
    } finally {
      if (prevTorBin === undefined) delete process.env.TOR_BIN;
      else process.env.TOR_BIN = prevTorBin;
    }

    const busy = net.createServer();
    await new Promise((r) => busy.listen(0, "127.0.0.1", r));
    const busyPort = busy.address().port;
    const freePort = await torLib.findFreePort(busyPort);
    assert.notEqual(freePort, busyPort);
    await new Promise((r) => busy.close(r));

    const ctrl = net.createServer((s) => {
      s.on("data", () => { s.write("250 OK\r\n250 OK\r\n"); s.end(); });
    });
    await new Promise((r) => ctrl.listen(0, "127.0.0.1", r));
    assert.equal(await torLib.sendNewnym(ctrl.address().port, ""), true);

    const ctrlBad = net.createServer((s) => {
      s.on("data", () => { s.write("551 unknown command\r\n551 unknown command\r\n"); s.end(); });
    });
    await new Promise((r) => ctrlBad.listen(0, "127.0.0.1", r));
    assert.equal(await torLib.sendNewnym(ctrlBad.address().port, ""), false);
    await new Promise((r) => ctrl.close(r));
    await new Promise((r) => ctrlBad.close(r));
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});
```

- [ ] **Step 2.2: Запускаем, видим FAIL**

Run: `node --test test/suite.test.js`
Expected: FAIL «Cannot find module '.../lib/tor.js'».

- [ ] **Step 2.3: Восстанавливаем файл из гита**

```bash
git show c448fa8:lib/tor.js > lib/tor.js
```

- [ ] **Step 2.4: Добавляем `planNextStep`** (после `sendNewnym`)

```js
function planNextStep({ status, attempt, maxTries }) {
  if (Number(status) === 200) return "ok";
  if (Number(attempt) >= Number(maxTries)) return "rollback";
  return "newnym";
}
```

- [ ] **Step 2.5: Добавляем `waitBootstrapped`** (для adopted system/browser тора; managed-тор ждёт bootstrap сам внутри `startManaged`)

```js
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
```

- [ ] **Step 2.6: Расширяем exports** (последние строки файла)

```js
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
```

- [ ] **Step 2.7: Запускаем, видим PASS + suite зелёный**

Run: `npm test`
Expected: все PASS (27 тестов).

- [ ] **Step 2.8: Commit**

```bash
git add lib/tor.js test/suite.test.js
git commit -m "feat: resurrect lib/tor.js (lifecycle, control protocol) with planNextStep and waitBootstrapped"
```

---

## Task 3: CLI `tor off` + `tor status [--json]` + shim-guard (R2, R5, R6)

**Files:** Modify: `bin/opencode-unlimited`, `test/suite.test.js`

Точки вставки (по состоянию на head): require-блок lib ~строка 18 (`const modelSwitch = require("../lib/model-switch.js");`), shim ~строка 145, slash-мапа ~строка 489 (после `"opencode-unlimited:block"`), help ~строка 751 (после строки `warp`), конец `cmdWarp` ~строка 1680 (перед `async function cmdStatus()` 1682), dispatch ~строка 1841 (`case "warp":`).

- [ ] **Step 3.1: Пишем фейлящие тесты** (в suite; mockCurl-паттерн копируется из теста «legacy Tor configuration» строки 468-479)

```js
test("tor off restores direct egress and clears tor state from any condition", () => {
  const sb = makeSandbox();
  try {
    const stateFile = path.join(sb.xdgCfg, "opencode", "unlimited.json");
    fs.writeFileSync(stateFile, JSON.stringify({
      ipMode: "tor",
      proxy: "socks5h://127.0.0.1:19050",
      torSocksPort: 19050,
      torControlPort: 19051,
      torMode: "managed",
      torHosts: ["opencode.ai"],
      torExit: "203.0.113.77",
      model: "example-free",
    }));
    const mockCurl = path.join(sb.root, "mock-curl.cjs");
    fs.writeFileSync(mockCurl, `
      const child = require("node:child_process");
      const exec = child.execFileSync;
      child.execFileSync = (command, args, options) => {
        if (command === "curl" || command === "curl.exe") {
          if (args.includes("--proxy")) process.exit(42);
          return "ip=203.0.113.2\\n";
        }
        return exec(command, args, options);
      };
    `);
    const res = child_process.spawnSync(process.execPath, ["--require", mockCurl, CLI, "tor", "off"], {
      env: { ...sb.env, OPENCODE_BIN: process.execPath }, encoding: "utf8",
    });
    assert.equal(res.status, 0, res.stderr || res.stdout);
    assert.ok(res.stdout.includes("tor off, direct egress (203.0.113.2)"), res.stdout);
    const cfg = JSON.parse(fs.readFileSync(stateFile, "utf8"));
    assert.equal(cfg.ipMode, "manual");
    assert.equal(cfg.proxy, "");
    assert.equal(cfg.torExit, "");
    assert.equal(cfg.model, "example-free");
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});

test("tor status --json reports machine-readable shape", () => {
  const sb = makeSandbox();
  try {
    const mockCurl = path.join(sb.root, "mock-curl.cjs");
    fs.writeFileSync(mockCurl, `
      const child = require("node:child_process");
      const exec = child.execFileSync;
      child.execFileSync = (command, args, options) => {
        if (command === "curl" || command === "curl.exe") return "ip=203.0.113.2\\n";
        return exec(command, args, options);
      };
    `);
    const res = child_process.spawnSync(process.execPath, ["--require", mockCurl, CLI, "tor", "status", "--json"], {
      env: { ...sb.env, OPENCODE_BIN: process.execPath }, encoding: "utf8",
    });
    assert.equal(res.status, 0, res.stderr || res.stdout);
    const out = JSON.parse(res.stdout.trim().split("\n").pop());
    assert.equal(out.mode, "manual");
    assert.equal(out.torRunning, false);
    assert.equal(out.bridgeUp, false);
    assert.equal(out.direct, "203.0.113.2");
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});

test("new-format tor config survives the legacy migration shim", () => {
  const sb = makeSandbox();
  try {
    const stateFile = path.join(sb.xdgCfg, "opencode", "unlimited.json");
    fs.writeFileSync(stateFile, JSON.stringify({
      ipMode: "tor",
      proxy: "socks5h://127.0.0.1:19050",
      torSocksPort: 19050,
      torControlPort: 19051,
      torMode: "system",
      model: "example-free",
    }));
    const res = child_process.spawnSync(process.execPath, [CLI, "proxy", "pool", "show"], {
      env: { ...sb.env, OPENCODE_BIN: process.execPath }, encoding: "utf8",
    });
    assert.equal(res.status, 0, res.stderr || res.stdout);
    const cfg = JSON.parse(fs.readFileSync(stateFile, "utf8"));
    assert.equal(cfg.ipMode, "tor");
    assert.equal(cfg.proxy, "socks5h://127.0.0.1:19050");
    assert.equal(cfg.model, "example-free");
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});
```

- [ ] **Step 3.2: Запускаем, видим FAIL**

Run: `node --test test/suite.test.js`
Expected: 3 новых FAIL (unknown command «tor», shim мигрирует новый конфиг).

- [ ] **Step 3.3: Реализуем в `bin/opencode-unlimited`**

3.3.1 — require (после строки 18): `const torLib = require("../lib/tor.js");`

3.3.2 — shim-guard (строка 145, условие):
```js
  if (cfg.ipMode === "tor" && !cfg.torSocksPort) {
```

3.3.3 — slash-мапа (после entries `opencode-unlimited:block` ~строка 489):
```js
    "opencode-unlimited:tor": { args: "tor", desc: "opencode.ai via tor: on|off|rotate|status" },
```

3.3.4 — help (после строки `warp` ~строка 751):
```js
  info("tor on|off|rotate|status  opencode.ai free models via tor (hunt for an open exit)");
```

3.3.5 — функции перед `async function cmdStatus()` (~строка 1682):

```js
function parseTorArgs(args = []) {
  const out = { tries: 10, model: "" };
  for (let i = 0; i < args.length; i += 1) {
    const a = args[i];
    if (a === "--tries" || a === "-t") out.tries = Number(args[++i] || 10);
    else if (a === "--model" || a === "-m") out.model = String(args[++i] || "");
  }
  if (!Number.isInteger(out.tries) || out.tries < 1) out.tries = 10;
  return out;
}

function defaultProbeModel(cfg) {
  const bare = String(cfg.model || "").split("/").pop();
  return bare && bare.endsWith("-free") ? bare : DEFAULT_MODEL;
}

async function torOff() {
  const cfg = getConfig();
  let torState;
  try {
    torState = await torLib.detectRunning();
  } catch {
    torState = { running: false, mode: "stopped" };
  }
  stopBridge();
  if (torState.running && torState.mode === "managed") {
    torLib.stopManaged();
    ok("managed tor stopped");
  } else if (torState.running) {
    info(`leaving ${torState.mode} tor running (not started by this tool)`);
  }
  cfg.proxy = "";
  cfg.ipMode = "manual";
  cfg.torExit = "";
  cfg.torExitAt = "";
  saveConfig(cfg);
  applyProxy(cfg);
  restartService();
  const ip = await getEgressIp("", true);
  ok(`tor off, direct egress${ip && ip !== "unavailable" ? " (" + ip + ")" : ""}`);
}

async function torStatus(args = []) {
  const wantJson = args.includes("--json");
  const cfg = getConfig();
  let torState;
  try {
    torState = await torLib.detectRunning();
  } catch {
    torState = { running: false, mode: "stopped" };
  }
  let bootstrap = null;
  if (torState.running && torState.controlPort) {
    bootstrap = await torLib.getBootstrapProgress(torState.controlPort, torState.cookieFile);
  }
  const bridgeUp = getBridgePid() > 0;
  let exit = "";
  if (torState.running && torState.socksPort) {
    exit = await getEgressIp(`socks5h://${torState.host}:${torState.socksPort}`, true);
  }
  const direct = await getEgressIp("", true);
  if (wantJson) {
    console.log(JSON.stringify({
      mode: cfg.ipMode,
      torRunning: torState.running,
      torMode: torState.mode,
      bootstrap: bootstrap ? bootstrap.progress : null,
      exit: exit && exit !== "unavailable" ? exit : cfg.torExit || "",
      direct: direct && direct !== "unavailable" ? direct : "",
      bridgeUp,
    }));
    return;
  }
  info(`ipMode    : ${cfg.ipMode}`);
  info(`tor       : ${torState.running ? torState.mode + (torState.pid ? ` (pid ${torState.pid})` : "") : "stopped"}`);
  if (bootstrap) info(`bootstrap : ${bootstrap.progress}% ${bootstrap.summary || ""}`);
  info(`bridge    : ${bridgeUp ? `up (split: ${(cfg.torHosts || ["opencode.ai"]).join(",")})` : "down"}`);
  info(`tor exit  : ${exit && exit !== "unavailable" ? exit : cfg.torExit || "unknown"}`);
  info(`direct ip : ${direct && direct !== "unavailable" ? direct : "unknown"}`);
}

async function cmdTor(args = []) {
  const sub = String(args[0] || "status").toLowerCase();
  if (sub === "off") return torOff();
  if (sub === "status") return torStatus(args.slice(1));
  if (sub === "on") {
    bad("tor on is being implemented, use: opencode-unlimited tor status");
    process.exitCode = 2;
    return;
  }
  if (sub === "rotate") {
    bad("tor rotate is being implemented, use: opencode-unlimited tor status");
    process.exitCode = 2;
    return;
  }
  bad(`unknown tor subcommand: ${sub} (use on|off|rotate|status)`);
  process.exitCode = 2;
}
```

3.3.6 — dispatch (в switch, перед `case "run":` ~строка 1844, точный формат соседних case'ов):
```js
    case "tor":
      await cmdTor(rest);
      break;
```

- [ ] **Step 3.4: Запускаем, видим PASS + suite зелёный**

Run: `npm test`
Expected: все PASS (30 тестов).

- [ ] **Step 3.5: Commit**

```bash
git add bin/opencode-unlimited test/suite.test.js
git commit -m "feat: tor off/status [--json], legacy shim guarded by torSocksPort"
```

---

## Task 4: CLI `tor on` + `tor rotate` — hunt-цикл (R3, R4, R7)

**Files:** Modify: `bin/opencode-unlimited`

Живые end-to-end тесты `on`/`rotate` в suite невозможны (нужны реальный tor + реальный opencode.ai) — покрываются чистыми частями (Task 2, 3) и live-верификацией (Task 9). `node --check` обязателен.

- [ ] **Step 4.1: `startBridge` — split-флаг** (функция ~строка 315)

В `startBridge(cfg)`, где строится `args` (строка ~334):
```js
  const args = [bridgeJs, "--listen", `127.0.0.1:${cfg.bridgePort}`, "--upstream", cfg.proxy, "--log", logFile];
  if (cfg.ipMode === "tor") args.push("--tor-hosts", (cfg.torHosts || ["opencode.ai"]).join(","));
```
(Проверка «bridge already running with same upstream» уже покрывает перезапуск при смене режима: upstream-файл меняется вместе с cfg.proxy.)

- [ ] **Step 4.2: Probe и ожидание смены exit** (вставить перед `torOff`)

```js
async function probeFreeModel(socksHost, socksPort, model) {
  const curl = getCurl();
  if (!curl) {
    bad("curl not found, tor probing requires curl");
    return -1;
  }
  const body = JSON.stringify({ model, messages: [{ role: "user", content: "ping" }], max_tokens: 1 });
  try {
    const code = child_process.execFileSync(
      curl,
      [
        "-s", "-o", "/dev/null", "-w", "%{http_code}", "--max-time", "60",
        "--socks5-hostname", `${socksHost}:${socksPort}`,
        GATEWAY,
        "-H", "Content-Type: application/json",
        "-d", body,
      ],
      { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] },
    ).trim();
    return Number(code) || 0;
  } catch {
    return 0;
  }
}

async function waitExitChange(socksHost, socksPort, oldIp, timeoutMs = 30000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    await new Promise((r) => setTimeout(r, 2000));
    const ip = await getEgressIp(`socks5h://${socksHost}:${socksPort}`, true);
    if (ip && ip !== "unavailable" && ip !== oldIp) return ip;
  }
  return "";
}
```

- [ ] **Step 4.3: `torOn`** (вставить после `torStatus`)

```js
async function torOn(args) {
  const { tries, model } = parseTorArgs(args);
  const cfg = getConfig();
  if (cfg.ipMode === "tor" && getBridgePid() > 0) {
    info(`tor already on, exit ${cfg.torExit || "unknown"}`);
    info("if free models refuse, run: opencode-unlimited tor rotate");
    return;
  }
  if (cfg.ipMode === "proxy" || cfg.ipMode === "warp") {
    bad(`another route is active (${cfg.ipMode}), run 'proxy off' or 'warp off' first`);
    return;
  }

  let torState;
  try {
    torState = await torLib.detectRunning();
    if (!torState.running) {
      const bin = torLib.findTorBinary();
      if (!bin) {
        bad(`tor binary not found (${torLib.installHint()})`);
        return;
      }
      step("starting managed tor");
      torState = await torLib.startManaged({ onProgress: (b) => info(`tor bootstrap ${b.progress}%`) });
      cfg.torMode = "managed";
    } else {
      cfg.torMode = torState.mode;
      info(`using ${torState.mode} tor (socks 127.0.0.1:${torState.socksPort})`);
      if (torState.mode !== "managed") {
        await torLib.waitBootstrapped(torState, { timeoutMs: 60000 });
      }
    }
  } catch (err) {
    bad(`tor failed to start: ${err.message}`);
    if (cfg.torMode === "managed") torLib.stopManaged();
    return;
  }

  const socksHost = torState.host || "127.0.0.1";
  const socksPort = Number(torState.socksPort);
  const probeModel = model || defaultProbeModel(cfg);
  step(`hunting for an open free-model exit (max ${tries})`);
  const directBefore = await getEgressIp("", true);

  let found = null;
  for (let attempt = 1; attempt <= tries && !found; attempt += 1) {
    const exitIp = await getEgressIp(`socks5h://${socksHost}:${socksPort}`, true);
    const status = await probeFreeModel(socksHost, socksPort, probeModel);
    info(`attempt ${attempt}/${tries}: exit ${exitIp || "unknown"} -> ${status}`);
    const plan = torLib.planNextStep({ status, attempt, maxTries: tries });
    if (plan === "ok") {
      found = { exitIp: exitIp && exitIp !== "unavailable" ? exitIp : "", attempt };
      break;
    }
    if (plan === "rollback") break;
    if (exitIp && exitIp !== "unavailable") egress.record({ ip: exitIp, status: 429, retryAfter: 0 });
    const signaled = await torLib.sendNewnym(torState.controlPort, torState.cookieFile);
    info(signaled ? "NEWNYM sent, waiting for a new exit" : "NEWNYM unavailable (no control port), waiting for a new exit");
    await waitExitChange(socksHost, socksPort, exitIp || "", 30000);
  }

  if (!found) {
    if (cfg.torMode === "managed") torLib.stopManaged();
    bad(`no open tor exit after ${tries} attempts (shared exits' free pools are spent)`);
    info("options: wait for pools to reset, restart your router (opencode-unlimited unblock), or add your own proxy (opencode-unlimited proxy pool add socks5://...)");
    return;
  }

  egress.record({ ip: found.exitIp, status: 200, retryAfter: 0 });
  cfg.proxy = `socks5h://${socksHost}:${socksPort}`;
  cfg.ipMode = "tor";
  cfg.torSocksPort = socksPort;
  cfg.torControlPort = Number(torState.controlPort || 0);
  if (!Array.isArray(cfg.torHosts) || !cfg.torHosts.length) cfg.torHosts = ["opencode.ai"];
  cfg.torExit = found.exitIp;
  cfg.torExitAt = new Date().toISOString();
  cfg.lastIp = found.exitIp;
  saveConfig(cfg);

  if (!applyProxy(cfg)) {
    stopBridge();
    if (cfg.torMode === "managed") torLib.stopManaged();
    cfg.proxy = "";
    cfg.ipMode = "manual";
    cfg.torExit = "";
    saveConfig(cfg);
    bad("bridge upstream not answering after switch, rolled back to direct egress");
    return;
  }
  restartService();

  const directAfter = await getEgressIp("", true);
  if (directBefore && directAfter && directBefore !== "unavailable" && directAfter !== "unavailable" && directBefore !== directAfter) {
    warn(`direct egress changed unexpectedly: ${directBefore} -> ${directAfter}`);
  }
  ok(`tor exit open: ${found.exitIp} (attempt ${found.attempt}/${tries})`);
  ok("opencode.ai routed through tor, everything else direct");
  info("new exit without router restart: opencode-unlimited tor rotate");
}
```
Примечание: `applyProxy` для socks делает `startBridge` (теперь с `--tor-hosts`) + `testUpstream` (curl через бридж к `TRACE_URL`, max-time 15s — первая цепь через тор может быть медленной; если не уложится — откат выше, exit в ledger уже отмечен, повторный `tor on` подхватит его мгновенно) + setServiceEnv×4.

- [ ] **Step 4.4: `torRotate`** (вставить после `torOn`)

```js
async function torRotate(args) {
  const { tries, model } = parseTorArgs(args);
  const cfg = getConfig();
  if (cfg.ipMode !== "tor") {
    bad("tor is not on, run: opencode-unlimited tor on");
    return;
  }
  let torState;
  try {
    torState = await torLib.detectRunning();
  } catch {
    torState = { running: false, mode: "stopped" };
  }
  if (!torState.running) {
    bad("tor not running, run 'tor on' to recover");
    return;
  }
  const socksHost = torState.host || "127.0.0.1";
  const socksPort = Number(torState.socksPort);
  const probeModel = model || defaultProbeModel(cfg);
  let current = cfg.torExit || "";

  for (let attempt = 1; attempt <= tries; attempt += 1) {
    const signaled = await torLib.sendNewnym(torState.controlPort, torState.cookieFile);
    if (!signaled) {
      bad("NEWNYM unavailable (no control port on this tor), cannot rotate");
      return;
    }
    const exitIp = (await waitExitChange(socksHost, socksPort, current, 30000)) ||
      (await getEgressIp(`socks5h://${socksHost}:${socksPort}`, true));
    const status = exitIp && exitIp !== "unavailable"
      ? await probeFreeModel(socksHost, socksPort, probeModel)
      : 0;
    info(`rotate ${attempt}/${tries}: exit ${exitIp || "unknown"} -> ${status}`);
    if (status === 200 && exitIp && exitIp !== "unavailable") {
      egress.record({ ip: exitIp, status: 200, retryAfter: 0 });
      cfg.torExit = exitIp;
      cfg.torExitAt = new Date().toISOString();
      saveConfig(cfg);
      ok(`new tor exit: ${exitIp}`);
      return;
    }
    if (exitIp && exitIp !== "unavailable") egress.record({ ip: exitIp, status: 429, retryAfter: 0 });
    if (exitIp && exitIp !== "unavailable") current = exitIp;
  }
  bad("all new exits spent, rolling back to direct egress");
  await torOff();
}
```

- [ ] **Step 4.5: Подключаем `on`/`rotate` в `cmdTor`**

Заменить временные заглушки (Step 3.3.5) на:
```js
  if (sub === "on") return torOn(args.slice(1));
  if (sub === "rotate") return torRotate(args.slice(1));
```

- [ ] **Step 4.6: Запускаем**

Run: `npm test`
Expected: `node --check bin/opencode-unlimited` OK, весь suite зелёный (30 тестов).

- [ ] **Step 4.7: Commit**

```bash
git add bin/opencode-unlimited
git commit -m "feat: tor on/rotate with exit hunt (NEWNYM), split bridge, rollback on failure"
```

---

## Task 5: Интеграционные строки (status, unblock-hint) (R7)

**Files:** Modify: `bin/opencode-unlimited`, `test/suite.test.js`

- [ ] **Step 5.1: Тест строки в `status`** (в suite; `status` в песочнице деградирует корректно: `getOpenCodeInfo` читает service.json/выполняет `node --version`, сеть только через curl → mockCurl)

```js
test("status prints the tor exit line when tor mode is active", () => {
  const sb = makeSandbox();
  try {
    const stateFile = path.join(sb.xdgCfg, "opencode", "unlimited.json");
    fs.writeFileSync(stateFile, JSON.stringify({
      ipMode: "tor",
      proxy: "socks5h://127.0.0.1:19050",
      torSocksPort: 19050,
      torControlPort: 19051,
      torMode: "system",
      torExit: "203.0.113.77",
      model: "example-free",
    }));
    const mockCurl = path.join(sb.root, "mock-curl.cjs");
    fs.writeFileSync(mockCurl, `
      const child = require("node:child_process");
      const exec = child.execFileSync;
      child.execFileSync = (command, args, options) => {
        if (command === "curl" || command === "curl.exe") {
          if (args.includes("--proxy")) process.exit(42);
          return "ip=203.0.113.2\\n";
        }
        return exec(command, args, options);
      };
    `);
    const res = child_process.spawnSync(process.execPath, ["--require", mockCurl, CLI, "status"], {
      env: { ...sb.env, OPENCODE_BIN: process.execPath }, encoding: "utf8", timeout: 15000,
    });
    assert.equal(res.status, 0, res.stderr || res.stdout);
    assert.ok(res.stdout.includes("tor exit   : 203.0.113.77"), res.stdout);
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});
```

- [ ] **Step 5.2: Запускаем, видим FAIL** (строки нет)

Run: `node --test test/suite.test.js`
Expected: новый тест FAIL.

- [ ] **Step 5.3: Реализуем**

5.3.1 — `cmdStatus`, после строки `info(`upstream   : ${cfg.proxy || "none (manual)"}`);` (~строка 1719):
```js
  if (cfg.ipMode === "tor" && cfg.torExit) info(`tor exit   : ${cfg.torExit}`);
```

5.3.2 — `cmdUnblock` (строка 1059), в самом начале тела, сразу после получения `cfg` (до `syncSeqCounters`):
```js
  if (cfg.ipMode === "tor") info("tor is on: try 'opencode-unlimited tor rotate' first (new exit, no router restart)");
```
(Точная позиция — подсмотреть начало тела `cmdUnblock`; `cfg` там получается через `getConfig()` в первой строке.)
Hint покрывается live-верификацией (Task 9), отдельного suite-теста нет (unblock — интерактивный флоу с ожиданием подтверждения).

- [ ] **Step 5.4: Запускаем, видим PASS + suite зелёный**

Run: `npm test`
Expected: 31 тест, все PASS.

- [ ] **Step 5.5: Commit**

```bash
git add bin/opencode-unlimited test/suite.test.js
git commit -m "feat: status shows tor exit, unblock hints tor rotate first"
```

---

## Task 6: PS1-зеркало `Cmd-Tor` (R9)

**Files:** Modify: `bin/opencode-unlimited.ps1`

pwsh на машине нет — проверка: точное зеркало JS-семантики + внимательный синтаксис-ревью. Хелперы, которые уже есть в PS1 (используются `Cmd-Warp`): `Get-Config`, `Save-Config`, `Apply-Proxy`, `Stop-Bridge`, `Restart-Service`, `Get-EgressIp`, `Write-Ok/Info/Bad/Warn2`, `Get-BridgePid` (аналог).

- [ ] **Step 6.1: Тор-хелперы** (вставить перед `function Cmd-Warp {`, ~строка 1628)

```powershell
function Get-TorRcPath { Join-Path (Get-OpenCodeConfigDir) "unlimited-torrc" }
function Get-TorMetaPath { Join-Path (Get-OpenCodeConfigDir) "unlimited-tor.json" }
function Get-TorPidPath { Join-Path (Get-OpenCodeConfigDir) "unlimited-tor.pid" }
function Get-TorLogPath { Join-Path (Get-OpenCodeConfigDir) "unlimited-tor.log" }

function Find-TorBinary {
    $candidates = @()
    if ($env.TOR_BIN) { $candidates += $env.TOR_BIN }
    if ($env.TOR_PATH) { $candidates += $env.TOR_PATH }
    $candidates += (Get-Command tor.exe -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source)
    $candidates += @((Join-Path $env:LOCALAPPDATA "Tor\tor.exe"), (Join-Path $env:ProgramFiles "Tor\tor.exe"), "$env:USERPROFILE\scoop\shims\tor.exe")
    foreach ($c in $candidates) {
        if ($c -and (Test-Path $c)) { return $c }
    }
    return $null
}

function Get-TorState {
    # managed (pidfile+meta) -> system (9050) -> browser (9150) -> stopped
    $pidPath = Get-TorPidPath
    if (Test-Path $pidPath) {
        $pid = 0; try { $pid = [int](Get-Content $pidPath -Raw).Trim() } catch {}
        if ($pid -gt 0) {
            $alive = $false
            try { $alive = [bool]([System.Diagnostics.Process]::GetProcessById($pid)) } catch {}
            if ($alive -and (Test-Path (Get-TorMetaPath))) {
                $meta = Get-Content (Get-TorMetaPath) -Raw | ConvertFrom-Json
                return @{ running = $true; mode = "managed"; pid = $pid; host = "127.0.0.1"; socksPort = [int]$meta.socksPort; controlPort = [int]$meta.controlPort }
            }
        }
    }
    foreach ($pair in @(@{ socks = 9050; ctrl = 9051; mode = "system" }, @{ socks = 9150; ctrl = 9151; mode = "browser" })) {
        $listener = netstat -ano 2>$null | Select-String ("LISTING.*127\.0\.0\.1:" + $pair.socks + " ")
        if ($listener) {
            return @{ running = $true; mode = $pair.mode; pid = 0; host = "127.0.0.1"; socksPort = $pair.socks; controlPort = $pair.ctrl }
        }
    }
    return @{ running = $false; mode = "stopped"; pid = 0; host = "127.0.0.1"; socksPort = 0; controlPort = 0 }
}
```
(Если `Get-OpenCodeConfigDir` в PS1 называется иначе — взять реальное имя из существующего кода конфига; `netstat`-проверка порта — единственный надёжный способ без .NET TcpClient-цикла, допустимо.)

- [ ] **Step 6.2: Control-порт и NEWNYM** (после Step 6.1)

```powershell
function Invoke-TorControl {
    param([int]$Port, [string[]]$Commands)
    if ($Port -le 0) { return @{ ok = $false } }
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $client.Connect("127.0.0.1", $Port)
        $stream = $client.GetStream()
        $writer = New-Object System.IO.StreamWriter($stream)
        $auth = 'AUTHENTICATE ""'
        $cookie = Join-Path (Get-OpenCodeConfigDir) "tor-data\control_auth_cookie"
        if (Test-Path $cookie) {
            $hex = [BitConverter]::ToString([System.IO.File]::ReadAllBytes($cookie)).Replace("-", "")
            $auth = "AUTHENTICATE $hex"
        }
        foreach ($line in @($auth) + $Commands + @("QUIT")) { $writer.WriteLine($line) }
        $writer.Flush()
        $reader = New-Object System.IO.StreamReader($stream)
        $raw = ""
        $deadline = (Get-Date).AddSeconds(3)
        while ((Get-Date) -lt $deadline -and $stream.DataAvailable) { $raw += $reader.ReadLine() }
        $client.Close()
        return @{ ok = ($raw -match "250 ") -and ($raw -notmatch "55[15] ") }
    } catch {
        return @{ ok = $false }
    }
}

function Invoke-TorNewnym { param($State) return (Invoke-TorControl -Port $State.controlPort -Commands @("SIGNAL NEWNYM")).ok }

function Start-TorManaged {
    $bin = Find-TorBinary
    if (-not $bin) { Write-Bad ("tor binary not found (scoop install tor)"); return $null }
    $cfgDir = Get-OpenCodeConfigDir
    $dataDir = Join-Path $cfgDir "tor-data"
    if (-not (Test-Path $dataDir)) { New-Item -ItemType Directory -Path $dataDir -Force | Out-Null }
    # free ports with preferred 19050/19051
    $socksPort = 19050; $controlPort = 19051
    $l1 = netstat -ano 2>$null | Select-String "LISTENING.*127\.0\.0\.1:$socksPort "; if ($l1) { $socksPort = 19150 }
    $l2 = netstat -ano 2>$null | Select-String "LISTENING.*127\.0\.0\.1:$controlPort "; if ($l2) { $controlPort = 19151 }
    $rc = Get-TorRcPath
    Set-Content -Path $rc -Value @(
        "SocksPort 127.0.0.1:$socksPort IsolateSOCKSAuth",
        "ControlPort 127.0.0.1:$controlPort",
        "CookieAuthentication 1",
        "DataDirectory $dataDir",
        "Log notice file $(Get-TorLogPath)"
    )
    $proc = Start-Process -FilePath $bin -ArgumentList @("-f", $rc) -PassThru -WindowStyle Hidden
    Set-Content -Path (Get-TorPidPath) -Value $proc.Id
    Set-Content -Path (Get-TorMetaPath) -Value ( @{ socksPort = $socksPort; controlPort = $controlPort; startedAt = (Get-Date).ToUniversalTime().ToString("o") } | ConvertTo-Json )
    # wait bootstrap up to 60s via log line
    $deadline = (Get-Date).AddSeconds(60)
    while ((Get-Date) -lt $deadline) {
        if ($proc.HasExited) { Write-Bad ("tor exited during startup, see $(Get-TorLogPath)"); return $null }
        if ((Test-Path (Get-TorLogPath)) -and (Select-String -Path (Get-TorLogPath) -Pattern "Bootstrapped 100%" -Quiet)) {
            return @{ running = $true; mode = "managed"; pid = $proc.Id; host = "127.0.0.1"; socksPort = $socksPort; controlPort = $controlPort }
        }
        Start-Sleep -Seconds 1
    }
    Write-Bad "tor bootstrap timed out after 60s"
    return $null
}

function Stop-TorManaged {
    $pidPath = Get-TorPidPath
    if (Test-Path $pidPath) {
        $pid = 0; try { $pid = [int](Get-Content $pidPath -Raw).Trim() } catch {}
        if ($pid -gt 0) {
            try { Stop-Process -Id $pid -Force -ErrorAction SilentlyContinue; Write-Ok "managed tor stopped" } catch {}
        }
        Remove-Item $pidPath -Force -ErrorAction SilentlyContinue
    }
}
```

- [ ] **Step 6.3: `Cmd-Tor`** (после хелперов, перед `Cmd-Warp`)

```powershell
function Cmd-Tor {
    $cfg = Get-Config
    $sub = if ($Rest.Count -ge 1) { $Rest[0].ToLower() } else { "status" }
    $tries = 10
    $probeModel = ""
    $i = 1
    while ($i -lt $Rest.Count) {
        if ($Rest[$i] -eq "--tries" -or $Rest[$i] -eq "-t") { $tries = [int]($Rest[$i + 1]); $i += 2 }
        elseif ($Rest[$i] -eq "--model" -or $Rest[$i] -eq "-m") { $probeModel = $Rest[$i + 1]; $i += 2 }
        else { $i += 1 }
    }
    if (-not $probeModel) {
        $m = ($cfg.model -split "/")[-1]
        if ($m -like "*-free") { $probeModel = $m } else { $probeModel = "deepseek-v4.1-flash-free" }
    }
    switch ($sub) {
        "status" {
            $state = Get-TorState
            # (в PS1 нет --json: расширение использует unix-CLI)
            Write-Info ("ipMode    : " + $cfg.ipMode)
            Write-Info ("tor       : " + $(if ($state.running) { $state.mode + " (socks 127.0.0.1:" + $state.socksPort + ")" } else { "stopped" }))
            Write-Info ("bridge    : " + $(if (Get-BridgePid) { "up (split)" } else { "down" }))
            if ($state.running) {
                $exitIp = Get-EgressIp ("socks5h://127.0.0.1:" + $state.socksPort)
                Write-Info ("tor exit  : " + $(if ($exitIp) { $exitIp } else { $cfg.torExit }))
            }
            Write-Info ("direct ip : " + (Get-EgressIp ""))
        }
        "off" {
            $state = Get-TorState
            Stop-Bridge
            if ($state.running -and $state.mode -eq "managed") { Stop-TorManaged }
            elseif ($state.running) { Write-Info ("leaving " + $state.mode + " tor running (not started by this tool)") }
            $cfg.proxy = ""; $cfg.ipMode = "manual"; $cfg.torExit = ""; $cfg.torExitAt = ""
            Save-Config $cfg
            Apply-Proxy $cfg
            Restart-Service
            Write-Ok ("tor off, direct egress (" + (Get-EgressIp "") + ")")
        }
        "on" {
            if ($cfg.ipMode -eq "tor" -and (Get-BridgePid)) {
                Write-Info ("tor already on, exit " + $cfg.torExit)
                Write-Info "if free models refuse, run: opencode-unlimited tor rotate"
                return
            }
            if ($cfg.ipMode -eq "proxy" -or $cfg.ipMode -eq "warp") {
                Write-Bad ("another route is active (" + $cfg.ipMode + "), run 'proxy off' or 'warp off' first")
                return
            }
            $state = Get-TorState
            if (-not $state.running) { $state = Start-TorManaged; if (-not $state) { return } }
            else { Write-Info ("using " + $state.mode + " tor (socks 127.0.0.1:" + $state.socksPort + ")") }
            $socks = "127.0.0.1:" + $state.socksPort
            Write-Info ("hunting for an open free-model exit (max " + $tries + ")")
            $curl = "curl.exe"
            $found = $null
            for ($attempt = 1; $attempt -le $tries -and -not $found; $attempt++) {
                $exitIp = Get-EgressIp ("socks5h://" + $socks)
                $body = '{"model":"' + $probeModel + '","messages":[{"role":"user","content":"ping"}],"max_tokens":1}'
                $code = 0
                try {
                    $code = [int](& $curl -s -o NUL -w "%{http_code}" --max-time 60 --socks5-hostname $socks "https://opencode.ai/inference/openai/v1/chat/completions" -H "Content-Type: application/json" -d $body 2>$null)
                } catch { $code = 0 }
                Write-Info ("attempt " + $attempt + "/" + $tries + ": exit " + $(if ($exitIp) { $exitIp } else { "unknown" }) + " -> " + $code)
                if ($code -eq 200) { $found = @{ exitIp = $exitIp; attempt = $attempt }; break }
                if ($attempt -ge $tries) { break }
                if ($exitIp) { Record-Egress $exitIp 429 2>$null }
                $ok = Invoke-TorNewnym $state
                Write-Info $(if ($ok) { "NEWNYM sent, waiting for a new exit" } else { "NEWNYM unavailable, waiting for a new exit" })
                Start-Sleep -Seconds 10
            }
            if (-not $found) {
                if ($state.mode -eq "managed") { Stop-TorManaged }
                Write-Bad ("no open tor exit after " + $tries + " attempts (shared exits' free pools are spent)")
                Write-Info "options: wait, restart your router (opencode-unlimited unblock), or add your own proxy (proxy pool add socks5://...)"
                return
            }
            if ($found.exitIp) { Record-Egress $found.exitIp 200 2>$null }
            $cfg.proxy = "socks5h://" + $socks
            $cfg.ipMode = "tor"
            $cfg.torSocksPort = $state.socksPort
            $cfg.torControlPort = $state.controlPort
            if (-not $cfg.torHosts) { $cfg.torHosts = @("opencode.ai") }
            $cfg.torExit = $found.exitIp
            $cfg.torExitAt = (Get-Date).ToUniversalTime().ToString("o")
            $cfg.lastIp = $found.exitIp
            Save-Config $cfg
            if (-not (Apply-Proxy $cfg)) {
                Stop-Bridge
                if ($state.mode -eq "managed") { Stop-TorManaged }
                $cfg.proxy = ""; $cfg.ipMode = "manual"; $cfg.torExit = ""
                Save-Config $cfg
                Write-Bad "bridge upstream not answering after switch, rolled back to direct egress"
                return
            }
            Restart-Service
            Write-Ok ("tor exit open: " + $found.exitIp + " (attempt " + $found.attempt + "/" + $tries + ")")
            Write-Ok "opencode.ai routed through tor, everything else direct"
            Write-Info "new exit without router restart: opencode-unlimited tor rotate"
        }
        "rotate" {
            if ($cfg.ipMode -ne "tor") { Write-Bad "tor is not on, run: opencode-unlimited tor on"; return }
            $state = Get-TorState
            if (-not $state.running) { Write-Bad "tor not running, run 'tor on' to recover"; return }
            $socks = "127.0.0.1:" + $state.socksPort
            $current = $cfg.torExit
            $curl = "curl.exe"
            for ($attempt = 1; $attempt -le $tries; $attempt++) {
                if (-not (Invoke-TorNewnym $state)) { Write-Bad "NEWNYM unavailable (no control port), cannot rotate"; return }
                Start-Sleep -Seconds 10
                $exitIp = Get-EgressIp ("socks5h://" + $socks)
                $body = '{"model":"' + $probeModel + '","messages":[{"role":"user","content":"ping"}],"max_tokens":1}'
                $code = 0
                try {
                    $code = [int](& $curl -s -o NUL -w "%{http_code}" --max-time 60 --socks5-hostname $socks "https://opencode.ai/inference/openai/v1/chat/completions" -H "Content-Type: application/json" -d $body 2>$null)
                } catch { $code = 0 }
                Write-Info ("rotate " + $attempt + "/" + $tries + ": exit " + $(if ($exitIp) { $exitIp } else { "unknown" }) + " -> " + $code)
                if ($code -eq 200 -and $exitIp) {
                    Record-Egress $exitIp 200 2>$null
                    $cfg.torExit = $exitIp
                    $cfg.torExitAt = (Get-Date).ToUniversalTime().ToString("o")
                    Save-Config $cfg
                    Write-Ok ("new tor exit: " + $exitIp)
                    return
                }
                if ($exitIp) { Record-Egress $exitIp 429 2>$null; $current = $exitIp }
            }
            Write-Bad "all new exits spent, rolling back to direct egress"
            Cmd-TorOff  # см. ниже
            return
        }
        default {
            Write-Bad ("unknown tor subcommand: " + $sub + " (use on|off|rotate|status)")
        }
    }
}
```
Примечания к PS1-ревью (проверить при вставке):
- `$args_Json` — вырезать (в PS1 --json не нужен);
- `Record-Egress` — заменить на реально существующий хелпер записи ledger в PS1 (подсмотреть, как пишет `Cmd-Reset`; если хелпера нет — вызвать node `lib/egress.js record` с `UNLIMITED_EGRESS_IP`);
- `Cmd-TorOff` в rotate — вынести тело ветки `"off"` в отдельную `function Cmd-TorOff` и звать её из обеих веток (DRY);
- `Get-OpenCodeConfigDir` / `Get-BridgePid` / `Record-Egress` — имена сверить с реальными в файле (в PS1 свои имена);
- dispatch: добавить `elseif ($Cmd -eq "tor") { Cmd-Tor }` в главный switch/разбор (зеркально `warp`); help-строка рядом с warp: `Write-Info ("tor on|off|rotate|status  opencode.ai free models via tor (hunt for an open exit)")`.

- [ ] **Step 6.4: Ревью и коммит**

Проход по чек-листу: подкоманды 1:1 с JS; поля cfg идентичны (`torSocksPort`, `torControlPort`, `torMode`, `torHosts`, `torExit`, `torExitAt`); инвариант off (Stop-Bridge → managed-stop → env-clear → restart → verify); managed-тор останавливается, system/browser — нет.
`pwsh` на машине нет: проверка = внимательное чтение + `git diff` против JS-семантики.

```bash
git add bin/opencode-unlimited.ps1
git commit -m "feat(ps1): Cmd-Tor mirror (on/off/rotate/status, managed tor, NEWNYM hunt)"
```

---

## Task 7: Версия + test-скрипт + README (R10)

**Files:** Modify: `package.json`, `bin/opencode-unlimited`, `README.md`

- [ ] **Step 7.1: Версии**

`package.json`: `"version": "1.0.2"` → `"version": "1.1.0"`; в test-скрипт добавить `node --check lib/tor.js && ` (перед `node --test`).
`bin/opencode-unlimited` строка 16: `const TOOL_VERSION = "1.0.2";` → `"1.1.0"`.

- [ ] **Step 7.2: README**

7.2.1 — таблица команд (рядом со строкой `warp`):
```markdown
| `opencode-unlimited tor on\|off\|rotate\|status` | Route opencode.ai free models through Tor with an automatic hunt for an open exit; off restores direct egress exactly |
```
7.2.2 — новая секция после раздела про proxy/warp:
```markdown
## How Tor mode works

`tor on` routes **only `opencode.ai`** (and `models.opencode.ai`) through Tor; every other request
(your own providers, e.g. `alem`) keeps going direct — the bridge splits by host.

Public Tor exits are shared by the whole network, so their free-quota pools are usually spent.
That is why `tor on` does not switch you over blindly: it probes a real free-model request through
the current exit and rotates (NEWNYM) until it finds one that answers 200 (up to `--tries`,
default 10). Only after that it starts the bridge, points the service at it, and restarts it.
If all exits are spent, it rolls back and tells you — nothing is left half-configured.

- `tor on [--tries N] [--model M]` — start/adopt Tor, hunt for an open exit, switch over.
- `tor rotate` — NEWNYM + hunt again, **no service restart**, no router restart.
- `tor off` — always works: stops the bridge and the managed Tor, clears the service proxy env,
  verifies direct egress. Your own Tor (system/browser) is never touched.
- `tor status [--json]` — Tor/bridge state, current exit vs direct IP, ledger.

The exit found by the hunt is recorded in the egress ledger like any other block.
VS Code: the bundled extension (`vscode/`) adds a status-bar control and
`OpenCode Unlimited: Tor ...` palette commands that wrap the same CLI.
```
7.2.3 — troubleshooting (в конец списка):
```markdown
**Free models 429 through Tor (or Tor was on before and everything broke).**
Old Tor exits are shared and their free pools are spent. Run `tor rotate`; if all new exits are
spent too, `tor off` restores direct egress, then use `unblock` (router) or your own proxy
(`proxy pool add socks5://...`) — private exits are not shared, so they stay open longer.
```

- [ ] **Step 7.3: Проверка**

Run: `npm test`
Expected: зелёный (31 тест).

- [ ] **Step 7.4: Commit**

```bash
git add package.json bin/opencode-unlimited README.md
git commit -m "docs: tor mode README, v1.1.0, node --check lib/tor.js in test script"
```

---

## Task 8: VS Code-расширение (R11)

**Files:** Create: `vscode/package.json`, `vscode/extension.js`, `vscode/README.md`; Modify: `.gitignore`, `test/suite.test.js`

- [ ] **Step 8.1: Тест (фейлящий)** (в suite)

```js
test("vscode extension: manifest commands match extension.js wiring", () => {
  const manifest = JSON.parse(fs.readFileSync(path.join(REPO, "vscode", "package.json"), "utf8"));
  const ids = manifest.contributes.commands.map((c) => c.command);
  assert.deepEqual(ids.sort(), [
    "opencodeUnlimited.torOff",
    "opencodeUnlimited.torOn",
    "opencodeUnlimited.torRotate",
    "opencodeUnlimited.torStatus",
  ]);
  const ext = fs.readFileSync(path.join(REPO, "vscode", "extension.js"), "utf8");
  for (const id of ids) assert.ok(ext.includes(id), `extension.js missing ${id}`);
  const check = child_process.spawnSync(process.execPath, ["--check", path.join(REPO, "vscode", "extension.js")], { encoding: "utf8" });
  assert.equal(check.status, 0, check.stderr);
});
```

- [ ] **Step 8.2: `vscode/package.json`**

```json
{
  "name": "opencode-unlimited-vscode",
  "displayName": "OpenCode Unlimited",
  "description": "Tor on/off control for opencode-unlimited: status bar + palette commands (opencode.ai free models via tor).",
  "version": "1.1.0",
  "publisher": "russell1996",
  "engines": { "vscode": "^1.75.0" },
  "categories": ["Other"],
  "activationEvents": ["onStartupFinished"],
  "main": "./extension.js",
  "contributes": {
    "commands": [
      { "command": "opencodeUnlimited.torOn", "title": "OpenCode Unlimited: Tor On" },
      { "command": "opencodeUnlimited.torOff", "title": "OpenCode Unlimited: Tor Off" },
      { "command": "opencodeUnlimited.torRotate", "title": "OpenCode Unlimited: Tor Rotate" },
      { "command": "opencodeUnlimited.torStatus", "title": "OpenCode Unlimited: Tor Status" }
    ],
    "configuration": {
      "title": "OpenCode Unlimited",
      "properties": {
        "opencodeUnlimited.cliPath": {
          "type": "string",
          "default": "opencode-unlimited",
          "description": "Path to the opencode-unlimited CLI (or 'opencode-unlimited' to use PATH)."
        }
      }
    }
  }
}
```

- [ ] **Step 8.3: `vscode/extension.js` — часть 1** (скелет: activate, output channel, запуск CLI, busy-guard)

```js
const vscode = require("vscode");
const { spawn } = require("child_process");

let output = null;
let statusItem = null;
let busy = false;
let refreshTimer = null;

function cli() {
  return vscode.workspace.getConfiguration("opencodeUnlimited").get("cliPath") || "opencode-unlimited";
}

function logLine(line) {
  if (output) output.appendLine(line);
}

function runTor(args, { open = false } = {}) {
  return new Promise((resolve) => {
    if (busy) {
      logLine(`[tor] already running, skipped: ${args.join(" ")}`);
      resolve(false);
      return;
    }
    busy = true;
    if (open && output) output.show(true);
    logLine(`[tor] $ opencode-unlimited tor ${args.join(" ")}`);
    const child = spawn(cli(), ["tor", ...args], { env: process.env });
    child.stdout.on("data", (d) => d.toString().split("\n").filter(Boolean).forEach(logLine));
    child.stderr.on("data", (d) => d.toString().split("\n").filter(Boolean).forEach((l) => logLine("[err] " + l)));
    child.on("error", (err) => {
      logLine(`[tor] failed to start CLI: ${err.message}`);
      busy = false;
      refreshStatus();
      resolve(false);
    });
    child.on("close", (code) => {
      logLine(`[tor] exit ${code}`);
      busy = false;
      refreshStatus();
      resolve(code === 0);
    });
  });
}
```

- [ ] **Step 8.4: `vscode/extension.js` — часть 2** (статус + команды + activate)

```js
function statusText(state) {
  if (state.mode === "tor" && state.torRunning && state.exit) {
    return `$(lock) TOR: on  ${state.exit}`;
  }
  if (state.mode === "tor") {
    return "$(warning) tor: broken — click to recover";
  }
  return "$(circle-large-outline) tor: off";
}

async function refreshStatus() {
  if (!statusItem) return;
  try {
    const { execFile } = require("child_process");
    const out = await new Promise((resolve) => {
      execFile(cli(), ["tor", "status", "--json"], { env: process.env, timeout: 30000 }, (err, stdout) => {
        if (err) return resolve(null);
        try {
          resolve(JSON.parse(String(stdout).trim().split("\n").pop()));
        } catch {
          resolve(null);
        }
      });
    });
    if (!out) {
      statusItem.text = "$(circle-large-outline) tor: unknown";
      statusItem.tooltip = "opencode-unlimited tor status --json failed";
      return;
    }
    statusItem.text = statusText(out);
    statusItem.tooltip = [
      "OpenCode Unlimited — tor control",
      `mode: ${out.mode}`,
      out.exit ? `tor exit: ${out.exit}` : "",
      out.direct ? `direct ip: ${out.direct}` : "",
      "",
      "Click for Tor On / Off / Rotate / Status",
    ].filter(Boolean).join("\n");
    statusItem.backgroundColor = out.mode === "tor" && out.torRunning
      ? new vscode.ThemeColor("statusBarItem.remoteBackground")
      : undefined;
  } catch {
    statusItem.text = "$(circle-large-outline) tor: unknown";
  }
}

function pickAction() {
  return vscode.window.showQuickPick(
    [
      { label: "$(lock) Tor On", id: "opencodeUnlimited.torOn" },
      { label: "$(circle-large-outline) Tor Off", id: "opencodeUnlimited.torOff" },
      { label: "$(refresh) Tor Rotate", id: "opencodeUnlimited.torRotate" },
      { label: "$(info) Tor Status", id: "opencodeUnlimited.torStatus" },
    ],
    { placeHolder: "OpenCode Unlimited: tor" },
  ).then((item) => item && vscode.commands.executeCommand(item.id));
}

function activate(context) {
  output = vscode.window.createOutputChannel("OpenCode Unlimited");
  context.subscriptions.push(output);

  statusItem = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 100);
  statusItem.command = "opencodeUnlimited.pick";
  context.subscriptions.push(statusItem);
  statusItem.show();

  const reg = (id, args, open) =>
    context.subscriptions.push(
      vscode.commands.registerCommand(id, () => runTor(args, { open })),
    );
  reg("opencodeUnlimited.torOn", ["on"], true);
  reg("opencodeUnlimited.torOff", ["off"], true);
  reg("opencodeUnlimited.torRotate", ["rotate"], true);
  reg("opencodeUnlimited.torStatus", ["status"], true);
  context.subscriptions.push(vscode.commands.registerCommand("opencodeUnlimited.pick", pickAction));

  refreshStatus();
  refreshTimer = setInterval(refreshStatus, 30000);
  context.subscriptions.push({ dispose: () => clearInterval(refreshTimer) });
}

function deactivate() {}

module.exports = { activate, deactivate };
```
Примечание к тесту Step 8.1: id `opencodeUnlimited.pick` присутствует в extension.js, но не в манифесте — это допустимо (внутренняя команда, не contributed); тест проверяет только 4 contributed id.

- [ ] **Step 8.5: `vscode/README.md`**

```markdown
# OpenCode Unlimited — VS Code

Статус-бар + палитра для tor-режима opencode-unlimited (только opencode.ai через тор).

## Сборка и установка

```bash
cd vscode
npx --yes @vscode/vsce package --allow-missing-repository
code --install-extension opencode-unlimited-vscode-1.1.0.vsix
```

Или в VS Code: Developer: Install from VSIX…

## Использование

- Иконка слева внизу: `tor: off` / `TOR: on <exit IP>` / `tor: broken` — клик → меню.
- Ctrl+Shift+P → `OpenCode Unlimited: Tor On|Off|Rotate|Status`.
- Вывод команд: View → Output → «OpenCode Unlimited».
- Путь к CLI настраивается: `opencodeUnlimited.cliPath` (по умолчанию из PATH).

Требуется установленный `opencode-unlimited` (см. README корня репо).
```

- [ ] **Step 8.6: `.gitignore`**

Добавить строку: `vscode/*.vsix`

- [ ] **Step 8.7: Запускаем, видим PASS + suite зелёный; собираем vsix**

Run: `npm test` → все PASS (32 теста).
```bash
cd vscode && npx --yes @vscode/vsce package --allow-missing-repository
```
Expected: `DONE vscode/opencode-unlimited-vscode-1.1.0.vsix` (gitignored).

- [ ] **Step 8.8: Commit**

```bash
git add vscode/ .gitignore test/suite.test.js
git commit -m "feat: vscode extension (status bar tor control + palette commands)"
```

---

## Task 9: Live-верификация на этой машине + push

**Files:** — (команды)

- [ ] **Step 9.1: Очистка после brainstorming-теста**

Убить тестовый тор из `/tmp/opencode/tor-test` (запущен в начале сессии):
```bash
pkill -f "tor-test/torrc" || true
```

- [ ] **Step 9.2: Suite**

Run: `npm test`
Expected: 32 теста, все PASS.

- [ ] **Step 9.3: `tor on` (живьём; рестартится opencode-сервис — предупредить пользователя)**

```bash
opencode-unlimited tor on
```
Expected: bootstrap → попытка/попытки (exit'ы через 429 → NEWNYM) → либо `tor exit open: <ip>` (успех), либо честный `no open tor exit after 10 attempts` (тоже корректный исход — пулы публичных exit'ов сгорели; в этом случае проверить, что сервис остался на direct: `opencode-unlimited block check`, `opencode-unlimited tor status`).

- [ ] **Step 9.4: При успехе — проверка ног**

- `opencode-unlimited tor status` → тор managed, бридж up, exit = IP из `on`, direct = прежний IP.
- Твой провайдер жив: в чате opencode одна короткая фраза на qwen3/alem (не должна идти через тор).
- Free-модель отвечает через тор (короткая сессия на free-модели) — по желанию пользователя.

- [ ] **Step 9.5: `tor rotate`**

```bash
opencode-unlimited tor rotate
```
Expected: `new tor exit: <другой ip>` без рестарта сервиса.

- [ ] **Step 9.6: `tor off` — инвариант «как сейчас»**

```bash
opencode-unlimited tor off
```
Expected: `tor off, direct egress (<ip>)`, где ip = прежний direct IP; `ss -ltn | grep -E '8899|19050'` пусто; managed-тора нет; сессии работают.

- [ ] **Step 9.7: VS Code**

Установить vsix (Step 8.7): `code --install-extension vscode/opencode-unlimited-vscode-1.1.0.vsix` (если `code` в PATH; иначе дать пользователю путь к файлу). Проверить: иконка `tor: off` в статус-баре → клик → Tor On → иконка `TOR: on <exit>` → Tor Off → `tor: off`.

- [ ] **Step 9.8: Push**

```bash
git push origin main
```
(практика пользователя: изменения заливать в GitHub; коммиты spec + фича уйдут вместе).

