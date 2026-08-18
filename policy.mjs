import { spawn } from "node:child_process";
import { createHash } from "node:crypto";
import { promises as fs } from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const MODULE_DIR = path.dirname(fileURLToPath(import.meta.url));
const CONFIG_PATH = process.env.UNLIMITED_AGENT_CONFIG
  ? path.resolve(process.env.UNLIMITED_AGENT_CONFIG)
  : path.join(process.env.LOCALAPPDATA || os.homedir(), "UnlimitedAgent", "config", "config.json");
const DATA_DIR = process.env.UNLIMITED_AGENT_DATA_DIR
  ? path.resolve(process.env.UNLIMITED_AGENT_DATA_DIR)
  : path.join(path.dirname(path.dirname(CONFIG_PATH)), "data");
const APPROVAL_SCRIPT = path.join(MODULE_DIR, "scripts", "approve.ps1");
const AUDIT_PATH = path.join(DATA_DIR, "audit.jsonl");
const MAX_APPROVAL_PAYLOAD_BYTES = 8 * 1024 * 1024;
const APPROVAL_ENV_ALLOWLIST = new Set([
  "APPDATA", "COMPUTERNAME", "COMSPEC", "HOMEDRIVE", "HOMEPATH", "LANG", "LOCALAPPDATA",
  "PATH", "PATHEXT", "PROGRAMDATA", "PROGRAMFILES", "PROGRAMFILES(X86)", "PSMODULEPATH", "PUBLIC",
  "SYSTEMDRIVE", "SYSTEMROOT", "TEMP", "TMP", "USERNAME", "USERPROFILE", "WINDIR",
]);

const PERMISSION_MODES = new Set(["read_only", "balanced", "full"]);
const APPROVAL_MODES = new Set(["never", "dangerous", "always"]);

const READ_ONLY_TOOLS = new Set([
  "read_file",
  "list_directory",
  "path_info",
  "search_files",
  "screenshot",
  "list_windows",
  "job_status",
  "system_info",
]);

const DANGEROUS_TOOLS = new Set([
  "exec",
  "write_file",
  "edit_file",
  "file_operation",
  "http_request",
  "window_control",
  "computer_input",
  "open_url",
  "browser_control",
  "launch_program",
  "start_job",
  "stop_job",
]);

const SENSITIVE_READ_TOOLS = new Set(["screenshot", "list_windows"]);

const TOOL_PATH_FIELDS = {
  exec: ["cwd"],
  read_file: ["path"],
  write_file: ["path"],
  edit_file: ["path"],
  list_directory: ["path"],
  path_info: ["path"],
  search_files: ["root"],
  file_operation: ["source", "destination"],
  http_request: ["saveTo"],
  launch_program: ["executable", "cwd"],
  start_job: ["cwd"],
};

const DEFAULT_POLICY = Object.freeze({
  version: 1,
  permissionMode: "balanced",
  approvalMode: "dangerous",
  approveSensitiveReads: true,
  allowedRoots: [os.homedir()],
  toolOverrides: {},
});

function errorMessage(error) {
  return error instanceof Error ? error.message : String(error);
}

function approvalEnvironment() {
  const env = {};
  for (const [name, value] of Object.entries(process.env)) {
    if (APPROVAL_ENV_ALLOWLIST.has(name.toUpperCase()) || name.toUpperCase().startsWith("LC_")) env[name] = value;
  }
  return env;
}

function normalizePolicy(candidate = {}) {
  const permissionMode = PERMISSION_MODES.has(candidate.permissionMode)
    ? candidate.permissionMode
    : DEFAULT_POLICY.permissionMode;
  const approvalMode = APPROVAL_MODES.has(candidate.approvalMode)
    ? candidate.approvalMode
    : DEFAULT_POLICY.approvalMode;
  const approveSensitiveReads = candidate.approveSensitiveReads !== false;
  const allowedRoots = Array.isArray(candidate.allowedRoots) && candidate.allowedRoots.length
    ? candidate.allowedRoots.filter((item) => typeof item === "string" && item.trim()).map((item) => path.resolve(item))
    : [...DEFAULT_POLICY.allowedRoots];
  const toolOverrides = candidate.toolOverrides && typeof candidate.toolOverrides === "object"
    ? Object.fromEntries(Object.entries(candidate.toolOverrides).filter(([, value]) => ["allow", "deny", "approve"].includes(value)))
    : {};
  return { version: 1, permissionMode, approvalMode, approveSensitiveReads, allowedRoots, toolOverrides };
}

export async function loadPolicy() {
  try {
    const raw = JSON.parse(await fs.readFile(CONFIG_PATH, "utf8"));
    return normalizePolicy(raw);
  } catch (error) {
    if (error?.code === "ENOENT") return normalizePolicy();
    throw new Error(`Invalid Unlimited Agent policy: ${errorMessage(error)}`);
  }
}

function isReadOnlyCall(name, args) {
  if (READ_ONLY_TOOLS.has(name)) return true;
  if (name === "clipboard" && args.action === "get") return true;
  return false;
}

function isDangerousCall(name, args, policy) {
  if (policy.approveSensitiveReads && (SENSITIVE_READ_TOOLS.has(name) || (name === "clipboard" && args.action === "get"))) return true;
  if (name === "clipboard") return args.action === "set";
  if (name === "window_control") return true;
  if (name === "http_request") return true;
  return DANGEROUS_TOOLS.has(name);
}

function normalizeForComparison(value) {
  const resolved = path.resolve(value);
  return process.platform === "win32" ? resolved.toLowerCase() : resolved;
}

function isInsideRoot(candidate, root) {
  const relative = path.relative(normalizeForComparison(root), normalizeForComparison(candidate));
  return relative === "" || (!relative.startsWith("..") && !path.isAbsolute(relative));
}

async function canonicalizeForPolicy(candidate) {
  let current = path.resolve(candidate);
  const missingSegments = [];

  // Allowed-folder policy treats reparse points as an explicit boundary, not
  // as ordinary path components. This also prevents a configured root from
  // silently changing identity when it is replaced by a junction.
  const parsed = path.parse(current);
  let inspected = parsed.root;
  for (const segment of current.slice(parsed.root.length).split(/[\\/]+/).filter(Boolean)) {
    inspected = path.join(inspected, segment);
    try {
      const stat = await fs.lstat(inspected);
      if (stat.isSymbolicLink()) throw new Error(`reparse points are not allowed by folder policy: ${inspected}`);
    } catch (error) {
      if (error?.code === "ENOENT") break;
      throw error;
    }
  }

  while (true) {
    try {
      const canonicalParent = await fs.realpath(current);
      return path.join(canonicalParent, ...missingSegments.reverse());
    } catch (error) {
      if (error?.code !== "ENOENT") throw error;
      const parent = path.dirname(current);
      if (parent === current) throw error;
      missingSegments.push(path.basename(current));
      current = parent;
    }
  }
}

async function validateRecursiveTree(root, maximumEntries = 100_000) {
  const pending = [root];
  let inspected = 0;
  while (pending.length) {
    const directory = pending.pop();
    const handle = await fs.opendir(directory);
    for await (const entry of handle) {
      inspected += 1;
      if (inspected > maximumEntries) throw new Error(`recursive policy inspection exceeded ${maximumEntries} entries`);
      const candidate = path.join(directory, entry.name);
      const stat = await fs.lstat(candidate);
      if (stat.isSymbolicLink()) throw new Error(`recursive operations cannot traverse reparse points: ${candidate}`);
      if (stat.isFile() && stat.nlink > 1) throw new Error(`recursive operations cannot copy hard-linked files: ${candidate}`);
      if (stat.isDirectory()) pending.push(candidate);
    }
  }
}

async function validatePaths(name, args, allowedRoots) {
  const fields = TOOL_PATH_FIELDS[name] || [];
  const canonicalRoots = await Promise.all(allowedRoots.map((root) => canonicalizeForPolicy(root)));
  const canonicalArgs = { ...args };
  for (const field of fields) {
    const value = args[field];
    if (!value || typeof value !== "string") continue;
    const canonicalValue = await canonicalizeForPolicy(value);
    if (!canonicalRoots.some((root) => isInsideRoot(canonicalValue, root))) {
      return { allowed: false, reason: `${field} is outside the configured allowed folders` };
    }

    try {
      const stat = await fs.lstat(canonicalValue);
      if (stat.isFile() && stat.nlink > 1) {
        return { allowed: false, reason: `${field} is a hard-linked file and cannot be safely confined to one allowed folder` };
      }
      if (name === "file_operation" && field === "source" && args.action === "copy" && args.recursive && stat.isDirectory()) {
        await validateRecursiveTree(canonicalValue);
      }
    } catch (error) {
      if (error?.code !== "ENOENT") throw error;
    }
    canonicalArgs[field] = canonicalValue;
  }
  return { allowed: true, args: canonicalArgs };
}

function summarizeValue(key, value, depth = 0) {
  const secretField = /token|secret|password|credential|authorization|cookie|session|(?:api|runtime|private|access)[_-]?key/i.test(key);
  if (secretField) return "[REDACTED]";
  if (typeof value === "string") {
    return value.replace(/[\u202A-\u202E\u2066-\u2069]/g, (character) => `\\u${character.codePointAt(0).toString(16).padStart(4, "0")}`);
  }
  if (Array.isArray(value)) return value.map((item, index) => summarizeValue(String(index), item, depth + 1));
  if (value && typeof value === "object" && depth < 20) {
    return Object.fromEntries(Object.entries(value).map(([childKey, childValue]) => [childKey, summarizeValue(childKey, childValue, depth + 1)]));
  }
  if (value && typeof value === "object") return "[DEPTH LIMIT]";
  return value;
}

export function summarizeArgs(args) {
  return JSON.stringify(summarizeValue("arguments", args || {}), null, 2);
}

async function appendAudit(entry) {
  try {
    await fs.mkdir(DATA_DIR, { recursive: true });
    await fs.appendFile(AUDIT_PATH, `${JSON.stringify({ time: new Date().toISOString(), ...entry })}\n`, "utf8");
    return true;
  } catch {
    return false;
  }
}

function testApprovalEnabled() {
  if (process.env.UNLIMITED_AGENT_TEST_MODE !== "1") return false;
  const relative = path.relative(path.resolve(os.tmpdir()), CONFIG_PATH);
  return relative !== "" && !relative.startsWith("..") && !path.isAbsolute(relative);
}

async function promptForApproval(name, args) {
  if (testApprovalEnabled()) {
    return process.env.UNLIMITED_AGENT_TEST_APPROVAL === "allow";
  }

  const serializedArgs = JSON.stringify(args);
  if (Buffer.byteLength(serializedArgs, "utf8") > MAX_APPROVAL_PAYLOAD_BYTES) return false;
  const summary = summarizeArgs(args);
  const fingerprint = createHash("sha256").update(serializedArgs).digest("hex");
  const payload = JSON.stringify({
    tool: name,
    summary,
    fingerprint,
  });

  return await new Promise((resolve) => {
    const child = spawn("powershell.exe", [
      "-NoLogo", "-NoProfile", "-Sta", "-ExecutionPolicy", "Bypass",
      "-File", APPROVAL_SCRIPT,
    ], {
      cwd: MODULE_DIR,
      env: approvalEnvironment(),
      windowsHide: false,
      stdio: ["pipe", "pipe", "ignore"],
    });
    let output = "";
    child.stdin.end(payload, "utf8");
    const timer = setTimeout(() => {
      child.kill();
      resolve(false);
    }, 120_000);
    child.stdout.on("data", (chunk) => { output += chunk.toString("utf8"); });
    child.on("error", () => {
      clearTimeout(timer);
      resolve(false);
    });
    child.on("close", (code) => {
      clearTimeout(timer);
      resolve(code === 0 && output.trim() === "APPROVED");
    });
  });
}

export async function getPolicySummary() {
  const policy = await loadPolicy();
  return {
    permissionMode: policy.permissionMode,
    approvalMode: policy.approvalMode,
    approveSensitiveReads: policy.approveSensitiveReads,
    allowedRoots: policy.allowedRoots,
    configPath: CONFIG_PATH,
  };
}

export async function authorizeToolCall({ name, args = {}, annotations = {} }) {
  const policy = await loadPolicy();
  const policySummary = {
    permissionMode: policy.permissionMode,
    approvalMode: policy.approvalMode,
    approveSensitiveReads: policy.approveSensitiveReads,
  };
  const override = policy.toolOverrides[name];
  const readOnly = isReadOnlyCall(name, args);
  let authorizedArgs = args;

  if (override === "deny") {
    await appendAudit({ tool: name, decision: "denied", reason: "tool override" });
    return { allowed: false, reason: "This tool is disabled in Unlimited Agent settings.", policy: policySummary };
  }

  if (policy.permissionMode === "read_only" && !readOnly) {
    await appendAudit({ tool: name, decision: "denied", reason: "read-only mode" });
    return { allowed: false, reason: "Unlimited Agent is currently in read-only mode.", policy: policySummary };
  }

  if (policy.permissionMode !== "full") {
    let pathDecision;
    try {
      pathDecision = await validatePaths(name, args, policy.allowedRoots);
    } catch (error) {
      pathDecision = { allowed: false, reason: `path could not be safely resolved: ${errorMessage(error)}` };
    }
    if (!pathDecision.allowed) {
      await appendAudit({ tool: name, decision: "denied", reason: "folder policy" });
      return { allowed: false, reason: `${pathDecision.reason}. Change Allowed folders in Unlimited Agent Settings.`, policy: policySummary };
    }
    authorizedArgs = pathDecision.args;
  }

  const mustApprove = override === "approve"
    || policy.approvalMode === "always"
    || (policy.approvalMode === "dangerous" && isDangerousCall(name, args, policy));

  if (mustApprove && override !== "allow") {
    const approved = await promptForApproval(name, authorizedArgs);
    const argumentHash = createHash("sha256").update(JSON.stringify(authorizedArgs)).digest("hex");
    const auditWritten = await appendAudit({ tool: name, decision: approved ? "approved" : "denied", argumentHash });
    if (!approved) {
      return { allowed: false, reason: "The PC owner did not approve this action locally.", policy: policySummary };
    }
    if (!auditWritten) {
      return { allowed: false, reason: "The action was blocked because the local security audit log is unavailable.", policy: policySummary };
    }
  } else {
    const auditWritten = await appendAudit({ tool: name, decision: "allowed" });
    if (!auditWritten && !readOnly) {
      return { allowed: false, reason: "The action was blocked because the local security audit log is unavailable.", policy: policySummary };
    }
  }

  return { allowed: true, reason: "allowed", policy: policySummary, args: authorizedArgs };
}
