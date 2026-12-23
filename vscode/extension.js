const vscode = require("vscode");
const { spawn, execFile } = require("child_process");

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
