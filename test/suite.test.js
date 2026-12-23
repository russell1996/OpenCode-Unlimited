const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const net = require("node:net");
const os = require("node:os");
const path = require("node:path");
const child_process = require("node:child_process");
const { pathToFileURL } = require("node:url");
const { DatabaseSync } = require("node:sqlite");

const REPO = path.resolve(__dirname, "..");
const CLI = path.join(REPO, "bin", "opencode-unlimited");

function makeSandbox() {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "ocu-test-"));
  const home = path.join(root, "home");
  const xdgCfg = path.join(root, "xdg_cfg");
  const xdgData = path.join(root, "xdg_data");
  const xdgCache = path.join(root, "xdg_cache");
  fs.mkdirSync(path.join(xdgCfg, "opencode"), { recursive: true });
  fs.mkdirSync(path.join(xdgData, "opencode"), { recursive: true });
  fs.mkdirSync(path.join(xdgCache, "opencode"), { recursive: true });
  fs.mkdirSync(home, { recursive: true });

  const dbPath = path.join(xdgData, "opencode", "opencode.db");
  const db = new DatabaseSync(dbPath);
  db.exec(`
    PRAGMA foreign_keys = ON;
    CREATE TABLE project (id TEXT PRIMARY KEY, worktree TEXT, time_created INTEGER);
    CREATE TABLE project_directory (
      project_id TEXT NOT NULL, directory TEXT NOT NULL, type TEXT, strategy TEXT, time_created INTEGER NOT NULL,
      PRIMARY KEY (project_id, directory),
      FOREIGN KEY (project_id) REFERENCES project(id) ON DELETE CASCADE
    );
    CREATE TABLE worktree (
      project_id TEXT NOT NULL, directory TEXT NOT NULL, strategy TEXT, time_created INTEGER NOT NULL,
      PRIMARY KEY (project_id, directory),
      FOREIGN KEY (project_id) REFERENCES project(id) ON DELETE CASCADE
    );
    CREATE TABLE session_v2 (
      id TEXT PRIMARY KEY, project_id TEXT NOT NULL, parent_id TEXT, fork_session_id TEXT, fork_boundary TEXT,
      directory TEXT NOT NULL, title TEXT, model TEXT, revert TEXT, idle_outcome TEXT,
      time_created INTEGER, time_updated INTEGER,
      FOREIGN KEY (project_id) REFERENCES project(id) ON DELETE CASCADE
    );
    CREATE TABLE session_message (
      id TEXT PRIMARY KEY, session_id TEXT NOT NULL, type TEXT NOT NULL, seq INTEGER NOT NULL,
      time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, data TEXT NOT NULL,
      FOREIGN KEY (session_id) REFERENCES session_v2(id) ON DELETE CASCADE
    );
    CREATE TABLE session_inbox (
      id TEXT PRIMARY KEY, session_id TEXT NOT NULL, type TEXT NOT NULL, payload TEXT NOT NULL,
      FOREIGN KEY (session_id) REFERENCES session_v2(id) ON DELETE CASCADE
    );
    CREATE TABLE job (
      id TEXT PRIMARY KEY, session_id TEXT NOT NULL, child_session_id TEXT, title TEXT
    );
  `);

  const projA = path.join(root, "proj-a");
  const projB = path.join(root, "proj-b");
  fs.mkdirSync(projA, { recursive: true });
  fs.mkdirSync(projB, { recursive: true });

  db.prepare("INSERT INTO project VALUES (?, ?, ?)").run("p_a", projA, 100);
  db.prepare("INSERT INTO project VALUES (?, ?, ?)").run("p_b", projB, 200);
  db.prepare("INSERT INTO project_directory VALUES (?, ?, NULL, NULL, ?)").run("p_a", projA, 100);
  db.prepare("INSERT INTO project_directory VALUES (?, ?, NULL, NULL, ?)").run("p_b", projB, 200);

  db.prepare("INSERT INTO session_v2 VALUES (?, ?, NULL, NULL, NULL, ?, ?, ?, NULL, 'failed', 100, 100)").run(
    "ses_a1", "p_a", projA, "Session A", JSON.stringify({ providerID: "opencode", id: "deepseek-v4.1-flash-free" })
  );
  db.prepare("INSERT INTO session_v2 VALUES (?, ?, NULL, NULL, NULL, ?, ?, ?, NULL, 'failed', 200, 200)").run(
    "ses_b1", "p_b", projB, "Session B", JSON.stringify({ providerID: "opencode", id: "deepseek-v4.1-flash-free" })
  );
  db.prepare("INSERT INTO session_message VALUES (?, ?, 'assistant', 1, 100, 100, ?)").run(
    "msg_a1", "ses_a1", JSON.stringify({ error: { type: "provider.free-limit" }, outcome: "failed", finish: "error" })
  );
  db.prepare("INSERT INTO session_message VALUES (?, ?, 'assistant', 1, 200, 200, ?)").run(
    "msg_b1", "ses_b1", JSON.stringify({ error: { type: "provider.free-limit" }, outcome: "failed", finish: "error" })
  );
  db.prepare("INSERT INTO session_inbox VALUES (?, ?, 'err', ?)").run(
    "inb_a1", "ses_a1", JSON.stringify({ sessionId: "ses_a1", error: { type: "provider.free-limit" } })
  );
  db.prepare("INSERT INTO session_inbox VALUES (?, ?, 'err', ?)").run(
    "inb_b1", "ses_b1", JSON.stringify({ sessionId: "ses_b1", error: { type: "provider.free-limit" } })
  );
  db.prepare("INSERT INTO job VALUES (?, ?, ?, ?)").run("job_1", "ses_a1", "ses_b1", "child job");
  db.close();

  const env = {
    ...process.env,
    HOME: home,
    XDG_CONFIG_HOME: xdgCfg,
    XDG_DATA_HOME: xdgData,
    XDG_CACHE_HOME: xdgCache,
  };
  return { root, home, xdgCfg, xdgData, xdgCache, dbPath, projA, projB, env };
}

test("install.sh registers PATH for fish, zsh, bash, and ~/.local/bin symlink (Issue #1)", { skip: process.platform === "win32" }, () => {
  const sb = makeSandbox();
  try {
    const fakeBin = path.join(sb.root, "fakebin");
    fs.mkdirSync(fakeBin, { recursive: true });
    fs.writeFileSync(path.join(fakeBin, "zsh"), "#!/bin/sh\nexit 0\n");
    fs.chmodSync(path.join(fakeBin, "zsh"), 0o755);
    fs.mkdirSync(path.join(sb.xdgCfg, "fish"), { recursive: true });
    const res = child_process.spawnSync("bash", [path.join(REPO, "install.sh")], {
      env: { ...sb.env, SHELL: "/opt/homebrew/bin/fish", PATH: `${path.dirname(process.execPath)}:${fakeBin}:/usr/bin:/bin` },
      encoding: "utf8",
    });
    assert.equal(res.status, 0, res.stderr || res.stdout);

    const zshrc = fs.readFileSync(path.join(sb.home, ".zshrc"), "utf8");
    assert.ok(zshrc.includes(path.join(REPO, "bin")));

    const fishConf = path.join(sb.xdgCfg, "fish", "conf.d", "opencode-unlimited.fish");
    assert.ok(fs.existsSync(fishConf));
    assert.ok(fs.readFileSync(fishConf, "utf8").includes("fish_add_path"));

    const link = path.join(sb.home, ".local", "bin", "opencode-unlimited");
    assert.equal(fs.readlinkSync(link), CLI);

    // Uninstall cleans up the fish conf and symlink
    const unRes = child_process.spawnSync(process.execPath, [CLI, "uninstall"], {
      env: sb.env,
      encoding: "utf8",
    });
    assert.equal(unRes.status, 0);
    assert.equal(fs.existsSync(fishConf), false);
    assert.equal(fs.existsSync(link), false);
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});

test("relative paths and scoped clear do not leak across projects", () => {
  const sb = makeSandbox();
  try {
    const sessOut = child_process.spawnSync(process.execPath, [CLI, "sessions", "."], {
      cwd: sb.projA, env: sb.env, encoding: "utf8",
    });
    assert.equal(sessOut.status, 0);
    assert.ok(sessOut.stdout.includes("ses_a1"));
    assert.ok(!sessOut.stdout.includes("ses_b1"));

    // Clear with non-matching folder must clear 0 sessions, not all sessions
    const missingDir = path.join(sb.root, "does-not-exist");
    child_process.spawnSync(process.execPath, [CLI, "clear", missingDir], {
      cwd: sb.projA, env: sb.env, encoding: "utf8",
    });
    let db = new DatabaseSync(sb.dbPath, { readOnly: true });
    let msgB = JSON.parse(db.prepare("SELECT data FROM session_message WHERE id = 'msg_b1'").get().data);
    assert.equal(msgB.error.type, "provider.free-limit");
    db.close();

    // Scoped clear "." inside projA clears only projA (messages + inbox), leaving projB untouched
    child_process.spawnSync(process.execPath, [CLI, "clear", "."], {
      cwd: sb.projA, env: sb.env, encoding: "utf8",
    });
    db = new DatabaseSync(sb.dbPath, { readOnly: true });
    const msgA = JSON.parse(db.prepare("SELECT data FROM session_message WHERE id = 'msg_a1'").get().data);
    msgB = JSON.parse(db.prepare("SELECT data FROM session_message WHERE id = 'msg_b1'").get().data);
    const inbA = db.prepare("SELECT count(*) c FROM session_inbox WHERE id = 'inb_a1'").get().c;
    const inbB = db.prepare("SELECT count(*) c FROM session_inbox WHERE id = 'inb_b1'").get().c;
    db.close();

    assert.equal(msgA.error, undefined);
    assert.equal(msgB.error.type, "provider.free-limit");
    assert.equal(inbA, 0);
    assert.equal(inbB, 1);
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});

test("model-switch supports opencode/* without models.json and 1-arg model inspect", () => {
  const sb = makeSandbox();
  try {
    const resSet = child_process.spawnSync(process.execPath, [CLI, "model", ".", "opencode/qwen-3.6-plus-free"], {
      cwd: sb.projA, env: sb.env, encoding: "utf8",
    });
    assert.equal(resSet.status, 0);
    assert.ok(resSet.stdout.includes("opencode/qwen-3.6-plus-free"), resSet.stdout);

    const resGet = child_process.spawnSync(process.execPath, [CLI, "model", "."], {
      cwd: sb.projA, env: sb.env, encoding: "utf8",
    });
    assert.equal(resGet.status, 0);
    assert.ok(resGet.stdout.includes("ses_a1  opencode/qwen-3.6-plus-free"), resGet.stdout);

    // Non-existent relative path should not be parsed as provider/model
    const resMissing = child_process.spawnSync(process.execPath, [CLI, "model", "./no-such-dir"], {
      cwd: sb.projA, env: sb.env, encoding: "utf8",
    });
    assert.ok(resMissing.stdout.includes("no sessions for folder"), resMissing.stdout);

    // Symlinked folder alias matches stored directory
    if (process.platform !== "win32") {
      const linkDir = path.join(sb.root, "proj-a-link");
      fs.symlinkSync(sb.projA, linkDir);
      const resSym = child_process.spawnSync(process.execPath, [CLI, "sessions", "."], {
        cwd: linkDir, env: sb.env, encoding: "utf8",
      });
      assert.equal(resSym.status, 0);
      assert.ok(resSym.stdout.includes("ses_a1"), resSym.stdout);
    }
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});

test("reset --dry uses pool.length instead of pool.Count", () => {
  const sb = makeSandbox();
  try {
    fs.writeFileSync(path.join(sb.xdgCfg, "opencode", "unlimited.json"), JSON.stringify({
      proxyPool: ["socks5://127.0.0.1:1080", "socks5://127.0.0.1:1081"],
      proxyIndex: 0,
    }));
    const res = child_process.spawnSync(process.execPath, [CLI, "reset", "--dry"], {
      env: sb.env, encoding: "utf8",
    });
    assert.equal(res.status, 0);
    assert.ok(res.stdout.includes("would rotate to: socks5://127.0.0.1:1081 (2 in the pool)"), res.stdout);
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});

test("egress.blockKey properly expands compressed IPv6 and rejects unavailable", () => {
  const egress = require(path.join(REPO, "lib", "egress.js"));
  assert.equal(egress.blockKey("2001:db8::1"), "2001:db8:0:0::/64");
  assert.equal(egress.blockKey("2001:0db8:0001::abcd%eth0"), "2001:db8:1:0::/64");
  assert.equal(egress.blockKey("::1"), "0:0:0:0::/64");
  assert.equal(egress.blockKey("203.0.113.5"), "203.0.113.5/32");
  assert.equal(egress.blockKey("unavailable"), "");
});

test("unlimited-shield plugin reads unlimited-identity.json and injects headers", async () => {
  const sb = makeSandbox();
  const origXdg = process.env.XDG_CONFIG_HOME;
  try {
    process.env.XDG_CONFIG_HOME = sb.xdgCfg;
    delete require.cache[require.resolve(path.join(REPO, "lib", "identity.js"))];
    const idMod = require(path.join(REPO, "lib", "identity.js"));
    const rot = idMod.rotate();

    const pluginUrl = pathToFileURL(path.join(REPO, "plugins", "unlimited-shield.js")).href + `?t=${Date.now()}`;
    const plugin = (await import(pluginUrl)).default;
    const hooks = {};
    await plugin.setup({
      session: { hook: async (name, fn) => { hooks[name] = fn; } },
      app: { log: () => {} },
    });
    const headers = {};
    hooks["model.request"]({ headers, sessionID: "ses_123" });
    assert.match(headers["x-opencode-project"], /^[0-9a-f]{40}$/);
    assert.equal(headers["x-opencode-device-id"], rot.deviceId);
    assert.match(headers["x-opencode-session-id"], /^ses_[0-9a-f]{64}$/);
  } finally {
    if (origXdg === undefined) delete process.env.XDG_CONFIG_HOME;
    else process.env.XDG_CONFIG_HOME = origXdg;
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});

test("session-reid updates job.child_session_id and detectSchema handles empty DB", () => {
  const sb = makeSandbox();
  try {
    const res = child_process.spawnSync(process.execPath, [CLI, "reid", "ses_b1", "--db", sb.dbPath], {
      env: sb.env, encoding: "utf8",
    });
    assert.equal(res.status, 0);
    const db = new DatabaseSync(sb.dbPath, { readOnly: true });
    const jobRow = db.prepare("SELECT * FROM job WHERE id = 'job_1'").get();
    db.close();
    assert.notEqual(jobRow.child_session_id, "ses_b1");
    assert.ok(jobRow.child_session_id.startsWith("ses_"));

    const empty = new DatabaseSync(":memory:");
    empty.exec("CREATE TABLE session_v2 (id TEXT PRIMARY KEY, project_id TEXT, directory TEXT)");
    const ocInfo = require(path.join(REPO, "lib", "oc-info.js"));
    const schema = ocInfo.detectSchema(empty, { deep: false });
    empty.close();
    assert.equal(schema.sessionTable, "session_v2");
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});

test("install handles JSONC comments and trailing commas in opencode.jsonc", () => {
  const sb = makeSandbox();
  try {
    const jsoncPath = path.join(sb.xdgCfg, "opencode", "opencode.jsonc");
    fs.writeFileSync(jsoncPath, `{
  // comment line
  "theme": "dark", /* block comment */
  "commands": {
    "existing": { "template": "hi", },
  },
}\n`);
    const res = child_process.spawnSync(process.execPath, [CLI, "install"], {
      env: sb.env, encoding: "utf8",
    });
    assert.equal(res.status, 0);
    const parsed = JSON.parse(fs.readFileSync(jsoncPath, "utf8"));
    assert.equal(parsed.theme, "dark");
    assert.ok(parsed.commands["opencode-unlimited:reset"]);
    const main = parsed.commands["opencode-unlimited"];
    assert.ok(main, "main command must exist");
    assert.ok(main.template.includes("unblock"), "main command must run the recovery flow");
    assert.ok(main.template.includes("ACTION: RESTART_ROUTER"), "main command must explain the router-restart step");
    assert.ok(parsed.commands["opencode-unlimited:status"], "status must stay available");
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});

test("proxy-bridge splitHostPort and socks5Connect preserve coalesced leftover bytes", async () => {
  const { splitHostPort, socks5Connect } = require(path.join(REPO, "lib", "proxy-bridge.js"));
  assert.deepEqual(splitHostPort("[::1]:8080"), { host: "::1", port: 8080 });
  assert.deepEqual(splitHostPort("::1"), { host: "::1", port: 80 });
  assert.deepEqual(splitHostPort("example.com:443"), { host: "example.com", port: 443 });

  const server = net.createServer((sock) => {
    sock.once("data", () => {
      sock.write(Buffer.from([0x05, 0x00]));
      sock.once("data", () => {
        // Coalesce SOCKS5 reply + initial payload "HELLO"
        const reply = Buffer.from([0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0x00, 0x50]);
        sock.write(Buffer.concat([reply, Buffer.from("HELLO")]));
      });
    });
  });

  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  try {
    const port = server.address().port;
    const { socket, leftover } = await socks5Connect(
      { host: "127.0.0.1", port, username: "", password: "" },
      { host: "example.com", port: 80 },
      () => {},
    );
    assert.equal(leftover.toString("utf8"), "HELLO");
    socket.destroy();
  } finally {
    await new Promise((resolve) => server.close(resolve));
  }
});

test("proxy-bridge relays half-closed CONNECT tunnels and closes sockets on 400/431", async () => {
  const { start } = require(path.join(REPO, "lib", "proxy-bridge.js"));

  const tcpOrigin = net.createServer({ allowHalfOpen: true }, (sock) => {
    sock.pipe(sock);
    sock.on("error", () => {});
  });
  await new Promise((r) => tcpOrigin.listen(0, "127.0.0.1", r));
  const tcpPort = tcpOrigin.address().port;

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
        const host = buf.subarray(5, 5 + len).toString("utf8");
        const port = (buf[5 + len] << 8) | buf[6 + len];
        buf = buf.subarray(7 + len);
        client.removeListener("data", onData);
        remote = net.connect({ host, port, allowHalfOpen: true }, () => {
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

  const bridge = start({
    listen: `127.0.0.1:${bridgePort}`,
    upstream: `socks5://127.0.0.1:${socksPort}`,
    logPath: "",
  });
  await new Promise((r) => setTimeout(r, 50));

  try {
    const payload = Buffer.alloc(32 * 1024, 0x41);
    const echoed = await new Promise((resolve, reject) => {
      const sock = net.connect({ host: "127.0.0.1", port: bridgePort }, () => {
        sock.write(`CONNECT 127.0.0.1:${tcpPort} HTTP/1.1\r\nHost: 127.0.0.1:${tcpPort}\r\n\r\n`);
      });
      let established = false;
      let head = Buffer.alloc(0);
      let body = Buffer.alloc(0);
      sock.on("data", (c) => {
        if (!established) {
          head = Buffer.concat([head, c]);
          const idx = head.indexOf("\r\n\r\n");
          if (idx < 0) return;
          established = true;
          const rest = head.subarray(idx + 4);
          if (rest.length) body = Buffer.concat([body, rest]);
          sock.end(payload);
        } else {
          body = Buffer.concat([body, c]);
        }
        if (established && body.length >= payload.length) {
          sock.destroy();
          resolve(body);
        }
      });
      sock.on("error", reject);
    });
    assert.ok(echoed.equals(payload));

    const err400 = await new Promise((resolve) => {
      const s = net.connect({ host: "127.0.0.1", port: bridgePort }, () => {
        s.write("GET /relative HTTP/1.1\r\nHost: x\r\n\r\n");
      });
      let d = "";
      s.on("data", (c) => (d += c.toString()));
      s.on("end", () => resolve(d));
    });
    assert.ok(err400.startsWith("HTTP/1.1 400"));
  } finally {
    await new Promise((r) => bridge.close(r));
    await new Promise((r) => socks.close(r));
    await new Promise((r) => tcpOrigin.close(r));
  }
});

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

    const ctrlBoot = net.createServer((s) => {
      s.on("data", () => {
        s.write('250-status/bootstrap-phase=PROGRESS=100 TAG="done" SUMMARY="Done"\r\n250 OK\r\n');
        s.end();
      });
    });
    await new Promise((r) => ctrlBoot.listen(0, "127.0.0.1", r));
    const boot = await torLib.waitBootstrapped({ running: true, controlPort: ctrlBoot.address().port, cookieFile: "" });
    assert.equal(boot.progress, 100);
    await new Promise((r) => ctrlBoot.close(r));
    await assert.rejects(torLib.waitBootstrapped({ running: false }), /not running/);
    const assumedReady = await torLib.waitBootstrapped({ running: true, controlPort: 0 });
    assert.equal(assumedReady.progress, 100);
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});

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
          if (args.includes("--proxy")) { const e = new Error("mock curl: proxy refused"); e.code = 42; throw e; }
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
          if (args.includes("--proxy")) { const e = new Error("mock curl: proxy refused"); e.code = 42; throw e; }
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

test("legacy Tor configuration migrates to direct manual mode", () => {
  const sb = makeSandbox();
  try {
    const stateFile = path.join(sb.xdgCfg, "opencode", "unlimited.json");
    fs.writeFileSync(stateFile, JSON.stringify({
      ipMode: "tor",
      proxy: "socks5h://ocu_test:pass@127.0.0.1:19050",
      lastIp: "203.0.113.1",
      model: "example-model",
    }));
    const mockCurl = path.join(sb.root, "mock-curl.cjs");
    fs.writeFileSync(mockCurl, `
      const child = require("node:child_process");
      const exec = child.execFileSync;
      child.execFileSync = (command, args, options) => {
        if (command === "curl" || command === "curl.exe") {
          if (args.includes("--proxy")) { const e = new Error("mock curl: proxy refused"); e.code = 42; throw e; }
          return "ip=203.0.113.2\\n";
        }
        return exec(command, args, options);
      };
    `);
    const dry = child_process.spawnSync(process.execPath, ["--require", mockCurl, CLI, "reset", "--dry"], {
      env: sb.env, encoding: "utf8",
    });
    assert.equal(dry.status, 0, dry.stderr || dry.stdout);
    assert.ok(dry.stdout.includes("manual mode, no proxy configured"), dry.stdout);
    assert.equal(JSON.parse(fs.readFileSync(stateFile, "utf8")).ipMode, "tor");

    const res = child_process.spawnSync(process.execPath, [CLI, "proxy", "pool", "show"], {
      env: { ...sb.env, OPENCODE_BIN: process.execPath }, encoding: "utf8",
    });
    assert.equal(res.status, 0, res.stderr || res.stdout);
    assert.ok(res.stdout.includes("direct egress"), res.stdout);
    const cfg = JSON.parse(fs.readFileSync(stateFile, "utf8"));
    assert.equal(cfg.ipMode, "manual");
    assert.equal(cfg.proxy, "");
    assert.equal(cfg.lastIp, "");
    assert.equal(cfg.model, "example-model");

    // An IP changed before reset must be compared to the last recorded IP.
    cfg.lastIp = "203.0.113.1";
    fs.writeFileSync(stateFile, JSON.stringify(cfg));
    const reset = child_process.spawnSync(process.execPath, ["--require", mockCurl, CLI, "reset", "--keep-ids"], {
      env: sb.env, encoding: "utf8",
    });
    assert.equal(reset.status, 0, reset.stderr || reset.stdout);
    assert.ok(reset.stdout.includes("new egress ip: 203.0.113.2"), reset.stdout);
    assert.equal(JSON.parse(fs.readFileSync(stateFile, "utf8")).lastIp, "203.0.113.2");
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});

test("server refusal report uses real stored retry time and preserves unrelated failures", () => {
  const sb = makeSandbox();
  const dbTools = require(path.join(REPO, "lib", "db-tools.js"));
  const db = new DatabaseSync(sb.dbPath);
  try {
    const now = Date.now();
    db.prepare("UPDATE session_message SET time_updated = ?, data = ? WHERE id = 'msg_a1'").run(now, JSON.stringify({
      error: { type: "provider.free-limit", status: 429, retryAfterMs: 3600000 },
      model: { providerID: "opencode", id: "subq-savant-1.4-free" }, finish: "error",
    }));
    const report = dbTools.freeLimitReport(db);
    assert.equal(report.count, 2);
    assert.equal(report.latest.status, 429);
    assert.equal(report.latest.model, "opencode/subq-savant-1.4-free");
    assert.equal(report.latest.retryAt, now + 3600000);
    db.prepare("INSERT INTO session_message VALUES (?, ?, 'assistant', 2, ?, ?, ?)").run(
      "later_failure", "ses_a1", now + 1, now + 1, JSON.stringify({ error: { type: "provider.auth" }, finish: "error" })
    );
    dbTools.clear(db, sb.projA);
    assert.equal(db.prepare("SELECT idle_outcome FROM session_v2 WHERE id = 'ses_a1'").get().idle_outcome, "failed");
    assert.equal(dbTools.freeLimitReport(db).count, 1);
  } finally {
    db.close();
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});

test("address observations preserve the last response and its actual retry time", () => {
  const sb = makeSandbox();
  try {
    const helper = path.join(REPO, "lib", "egress.js");
    const ip = "203.0.113.2";
    const record = (status, seconds) => {
      const result = child_process.spawnSync(process.execPath, [helper, "record", String(status), String(seconds)], {
        env: { ...sb.env, UNLIMITED_EGRESS_IP: ip }, encoding: "utf8",
      });
      assert.equal(result.status, 0, result.stderr || result.stdout);
      return JSON.parse(result.stdout).entry;
    };
    const refusal = record(429, 3600);
    const observation = record(0, 0);
    assert.equal(observation.lastStatus, 429);
    assert.equal(observation.resetAt, refusal.resetAt);
    assert.ok(Date.parse(refusal.resetAt) > Date.now() + 3500000);
    const answered = record(200, 0);
    assert.equal(answered.lastStatus, 200);
    assert.equal(answered.spent, false);
    assert.equal(answered.resetAt, null);
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});

function writeMockCurl(sb, ip) {
  const mockCurl = path.join(sb.root, "mock-curl.cjs");
  fs.writeFileSync(mockCurl, `
    const child = require("node:child_process");
    const exec = child.execFileSync;
    child.execFileSync = (command, args, options) => {
      if (command === "curl" || command === "curl.exe") {
        if (args.includes("--proxy")) { const e = new Error("mock curl: proxy refused"); e.code = 42; throw e; }
        return "ip=${ip}\\n";
      }
      return exec(command, args, options);
    };
  `);
  return mockCurl;
}

test("reset reports the post-clear refusal history, not a stale pre-clear snapshot", () => {
  const sb = makeSandbox();
  try {
    const mockCurl = writeMockCurl(sb, "203.0.113.2");
    const reset = child_process.spawnSync(process.execPath, ["--require", mockCurl, CLI, "reset", "--keep-ids"], {
      env: sb.env, encoding: "utf8",
    });
    assert.equal(reset.status, 0, reset.stderr || reset.stdout);
    const db = new DatabaseSync(sb.dbPath);
    const report = require(path.join(REPO, "lib", "db-tools.js")).freeLimitReport(db);
    db.close();
    assert.equal(report.count, 0);
    const tail = reset.stdout.slice(reset.stdout.lastIndexOf("server refusal history"));
    assert.ok(!/stored free-limit error rows: 2/.test(reset.stdout), reset.stdout);
    assert.ok(tail.includes("no stored free-limit responses found"), tail);
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});

test("reset clears the egress ledger so only the post-reset address remains", () => {
  const sb = makeSandbox();
  try {
    const helper = path.join(REPO, "lib", "egress.js");
    const seed = child_process.spawnSync(process.execPath, [helper, "record", "429", "3600"], {
      env: { ...sb.env, UNLIMITED_EGRESS_IP: "198.51.100.7" }, encoding: "utf8",
    });
    assert.equal(seed.status, 0, seed.stderr || seed.stdout);

    const mockCurl = writeMockCurl(sb, "203.0.113.2");
    const reset = child_process.spawnSync(process.execPath, ["--require", mockCurl, CLI, "reset", "--keep-ids"], {
      env: sb.env, encoding: "utf8",
    });
    assert.equal(reset.status, 0, reset.stderr || reset.stdout);

    const show = child_process.spawnSync(process.execPath, [helper, "show"], { env: sb.env, encoding: "utf8" });
    assert.equal(show.status, 0, show.stderr || show.stdout);
    const ledger = JSON.parse(show.stdout);
    assert.equal(ledger.total, 1, show.stdout);
    assert.equal(ledger.spent, 0, show.stdout);
    assert.equal(ledger.blocks[0].ip, "203.0.113.2");
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});

test("scoped reset reports stored responses left outside the scope", () => {
  const sb = makeSandbox();
  try {
    const mockCurl = writeMockCurl(sb, "203.0.113.2");
    const reset = child_process.spawnSync(process.execPath, ["--require", mockCurl, CLI, "reset", sb.projA, "--keep-ids"], {
      env: sb.env, encoding: "utf8",
    });
    assert.equal(reset.status, 0, reset.stderr || reset.stdout);
    const db = new DatabaseSync(sb.dbPath);
    const report = require(path.join(REPO, "lib", "db-tools.js")).freeLimitReport(db);
    db.close();
    assert.equal(report.count, 1);
    const tail = reset.stdout.slice(reset.stdout.lastIndexOf("server refusal history"));
    assert.ok(tail.includes("stored free-limit error rows: 1"), tail);
    assert.ok(/opencode-unlimited clear/.test(reset.stdout), reset.stdout);
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});

function writeFakeOpencode(sb, marker) {
  const exe = path.join(sb.root, "fake-opencode.sh");
  fs.writeFileSync(exe, `#!/bin/sh\ntouch "${marker}"\necho "{\\"type\\":\\"text\\",\\"part\\":{\\"text\\":\\"ok\\"}}"\nexit 0\n`);
  fs.chmodSync(exe, 0o755);
  return exe;
}

test("unblock asks for a router restart while still on the spent address", () => {
  const sb = makeSandbox();
  const marker = path.join(sb.root, "probe-ran");
  try {
    const stateFile = path.join(sb.xdgCfg, "opencode", "unlimited.json");
    fs.writeFileSync(stateFile, JSON.stringify({ lastIp: "203.0.113.2", proxy: "", proxyPool: [] }));
    const mockCurl = writeMockCurl(sb, "203.0.113.2");
    const fake = writeFakeOpencode(sb, marker);
    const res = child_process.spawnSync(process.execPath, ["--require", mockCurl, CLI, "unblock"], {
      env: { ...sb.env, OPENCODE_BIN: fake }, encoding: "utf8",
    });
    assert.equal(res.status, 2, res.stderr || res.stdout);
    assert.ok(res.stdout.includes("still on the last recorded address"), res.stdout);
    assert.ok(res.stdout.includes("ACTION: RESTART_ROUTER"), res.stdout);
    assert.ok(res.stdout.includes("restart your router"), res.stdout);
    assert.ok(!fs.existsSync(marker), "the probe must not run without a new address");
    const db = new DatabaseSync(sb.dbPath);
    const report = require(path.join(REPO, "lib", "db-tools.js")).freeLimitReport(db);
    db.close();
    assert.equal(report.count, 2, "stored limit errors must stay until the address changes");
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});

test("unblock runs the recovery reset and a live probe on a new address", () => {
  const sb = makeSandbox();
  const marker = path.join(sb.root, "probe-ran");
  try {
    const stateFile = path.join(sb.xdgCfg, "opencode", "unlimited.json");
    fs.writeFileSync(stateFile, JSON.stringify({ lastIp: "203.0.113.1", proxy: "", proxyPool: [] }));
    const mockCurl = writeMockCurl(sb, "203.0.113.2");
    const fake = writeFakeOpencode(sb, marker);
    const res = child_process.spawnSync(process.execPath, ["--require", mockCurl, CLI, "unblock"], {
      env: { ...sb.env, OPENCODE_BIN: fake }, encoding: "utf8",
    });
    assert.equal(res.status, 0, res.stderr || res.stdout);
    assert.ok(res.stdout.includes("RESULT: OPEN"), res.stdout);
    assert.ok(fs.existsSync(marker), "the probe must run on a new address");
    const db = new DatabaseSync(sb.dbPath);
    const report = require(path.join(REPO, "lib", "db-tools.js")).freeLimitReport(db);
    db.close();
    assert.equal(report.count, 0, "the recovery reset must clear stored limit errors");
    const helper = path.join(REPO, "lib", "egress.js");
    const show = child_process.spawnSync(process.execPath, [helper, "show"], { env: sb.env, encoding: "utf8" });
    const ledger = JSON.parse(show.stdout);
    assert.equal(ledger.total, 1, show.stdout);
    assert.equal(ledger.blocks[0].ip, "203.0.113.2");
    assert.equal(ledger.blocks[0].lastStatus, 200);
    assert.equal(JSON.parse(fs.readFileSync(stateFile, "utf8")).lastIp, "203.0.113.2");
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});

// ses_a1/ses_b1 each hold one message at seq 1 in the sandbox fixture.
function seedStaleSeqCounters(sb) {
  const db = new DatabaseSync(sb.dbPath);
  db.exec(`
    CREATE TABLE event_sequence (aggregate_id TEXT PRIMARY KEY, seq INTEGER NOT NULL, owner_id TEXT);
    INSERT INTO event_sequence VALUES ('ses_a1', 0, NULL);
    INSERT INTO event_sequence VALUES ('ses_b1', 1, NULL);
  `);
  db.close();
}

test("verify reports stale message sequence counters", () => {
  const sb = makeSandbox();
  try {
    seedStaleSeqCounters(sb);
    const res = child_process.spawnSync(process.execPath, [CLI, "verify"], { env: sb.env, encoding: "utf8" });
    assert.equal(res.status, 0, res.stderr || res.stdout);
    assert.ok(res.stdout.includes("stale message sequence counters: 2"), res.stdout);
    assert.ok(res.stdout.includes("run with --fix"), res.stdout);
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});

test("verify --fix heals stale counters above the occupied range", () => {
  const sb = makeSandbox();
  try {
    seedStaleSeqCounters(sb);
    const fix = child_process.spawnSync(process.execPath, [CLI, "verify", "--fix"], { env: sb.env, encoding: "utf8" });
    assert.equal(fix.status, 0, fix.stderr || fix.stdout);
    assert.ok(fix.stdout.includes("stale message sequence counters: 2 (fixed 2)"), fix.stdout);
    const db = new DatabaseSync(sb.dbPath);
    const counters = JSON.parse(JSON.stringify(db.prepare("select aggregate_id, seq from event_sequence order by aggregate_id").all()));
    db.close();
    assert.deepEqual(counters, [
      { aggregate_id: "ses_a1", seq: 2 },
      { aggregate_id: "ses_b1", seq: 2 },
    ]);
    const again = child_process.spawnSync(process.execPath, [CLI, "verify"], { env: sb.env, encoding: "utf8" });
    assert.equal(again.status, 0, again.stderr || again.stdout);
    assert.ok(!again.stdout.includes("stale message sequence counters"), again.stdout);
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});

test("verify ignores databases without an event_sequence table", () => {
  const sb = makeSandbox();
  try {
    const res = child_process.spawnSync(process.execPath, [CLI, "verify"], { env: sb.env, encoding: "utf8" });
    assert.equal(res.status, 0, res.stderr || res.stdout);
    assert.ok(!res.stdout.includes("stale message sequence counters"), res.stdout);
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});

test("seqSync heals behind counters and is idempotent", () => {
  const sb = makeSandbox();
  try {
    const dbTools = require(path.join(REPO, "lib", "db-tools.js"));
    const db = new DatabaseSync(sb.dbPath);
    db.exec(`
      CREATE TABLE event_sequence (aggregate_id TEXT PRIMARY KEY, seq INTEGER NOT NULL, owner_id TEXT);
      INSERT INTO session_message VALUES ('msg_a2', 'ses_a1', 'assistant', 50, 300, 300, '{}');
      INSERT INTO event_sequence VALUES ('ses_a1', 5, NULL);
      INSERT INTO event_sequence VALUES ('ses_b1', 1, NULL);
    `);
    const first = dbTools.seqSync(db);
    assert.equal(first.fixed, 2, JSON.stringify(first));
    const counters = JSON.parse(JSON.stringify(db.prepare("select aggregate_id, seq from event_sequence order by aggregate_id").all()));
    assert.deepEqual(counters, [
      { aggregate_id: "ses_a1", seq: 51 },
      { aggregate_id: "ses_b1", seq: 2 },
    ]);
    const second = dbTools.seqSync(db);
    assert.equal(second.fixed, 0, JSON.stringify(second));
    db.close();
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});

test("seqSync is a no-op without an event_sequence table", () => {
  const sb = makeSandbox();
  try {
    const dbTools = require(path.join(REPO, "lib", "db-tools.js"));
    const db = new DatabaseSync(sb.dbPath);
    const res = dbTools.seqSync(db);
    assert.deepEqual(res, { fixed: 0, skipped: true }, JSON.stringify(res));
    db.close();
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});

test("opencode-unlimited seq-sync repairs the db and stays quiet when clean", () => {
  const sb = makeSandbox();
  try {
    seedStaleSeqCounters(sb);
    const helper = path.join(REPO, "lib", "db-tools.js");
    const run = () => child_process.spawnSync(process.execPath, [helper, "seq-sync", sb.dbPath], { env: sb.env, encoding: "utf8" });
    const first = run();
    assert.equal(first.status, 0, first.stderr || first.stdout);
    assert.ok(first.stdout.includes("seq-sync: 2"), first.stdout);
    const second = run();
    assert.equal(second.status, 0, second.stderr || second.stdout);
    assert.equal(second.stdout, "", "clean run must be silent");
    const verify = child_process.spawnSync(process.execPath, [CLI, "verify"], { env: sb.env, encoding: "utf8" });
    assert.ok(!verify.stdout.includes("stale message sequence counters"), verify.stdout);
  } finally {
    fs.rmSync(sb.root, { recursive: true, force: true });
  }
});
