import { spawn } from "node:child_process";
import { closeSync, openSync } from "node:fs";
import { promises as fs } from "node:fs";
import { createHash, randomUUID } from "node:crypto";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { z } from "zod";

import { authorizeToolCall, getPolicySummary } from "./policy.mjs";

const SERVER_VERSION = "0.1.0";
const MAX_TEXT_BYTES = 50 * 1024 * 1024;
const MAX_COMMAND_OUTPUT_BYTES = 25 * 1024 * 1024;
const MAX_HTTP_BYTES = 50 * 1024 * 1024;
const MAX_INLINE_TEXT_CHARS = 4 * 1024 * 1024;
const DEFAULT_COMMAND_TIMEOUT_SECONDS = 900;
const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url));
const UI_SCRIPT = path.join(SCRIPT_DIR, "scripts", "windows-ui.ps1");
const CONFIG_PATH = process.env.UNLIMITED_AGENT_CONFIG
  ? path.resolve(process.env.UNLIMITED_AGENT_CONFIG)
  : path.join(process.env.LOCALAPPDATA || os.homedir(), "UnlimitedAgent", "config", "config.json");
const RUNTIME_DIR = process.env.UNLIMITED_AGENT_DATA_DIR
  ? path.resolve(process.env.UNLIMITED_AGENT_DATA_DIR)
  : path.join(path.dirname(path.dirname(CONFIG_PATH)), "data");
const JOB_DIR = path.join(RUNTIME_DIR, "jobs");
const JOB_REGISTRY = path.join(JOB_DIR, "registry.json");
const CHROME_PATHS = [
  "C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe",
  "C:\\Program Files (x86)\\Google\\Chrome\\Application\\chrome.exe",
  path.join(process.env.LOCALAPPDATA || "", "Google", "Chrome", "Application", "chrome.exe"),
];
const SECRET_ENV_NAMES = ["CONTROL_PLANE_API_KEY", "OPENAI_API_KEY", "OPENAI_ADMIN_KEY"];
const CHILD_ENV_ALLOWLIST = new Set([
  "ALLUSERSPROFILE", "APPDATA", "COMMONPROGRAMFILES", "COMMONPROGRAMFILES(X86)", "COMMONPROGRAMW6432",
  "COMPUTERNAME", "COMSPEC", "HOMEDRIVE", "HOMEPATH", "LANG", "LOCALAPPDATA", "NUMBER_OF_PROCESSORS",
  "ONEDRIVE", "OS", "PATH", "PATHEXT", "PROCESSOR_ARCHITECTURE", "PROCESSOR_IDENTIFIER",
  "PROCESSOR_LEVEL", "PROCESSOR_REVISION", "PROGRAMDATA", "PROGRAMFILES", "PROGRAMFILES(X86)",
  "PROGRAMW6432", "PSMODULEPATH", "PUBLIC", "SYSTEMDRIVE", "SYSTEMROOT", "TEMP", "TMP",
  "USERDOMAIN", "USERNAME", "USERPROFILE", "WINDIR",
]);
const BUNDLED_RG_PATH = path.join(SCRIPT_DIR, "runtime", "rg.exe");
const RG_COMMAND = await fs.access(BUNDLED_RG_PATH).then(() => BUNDLED_RG_PATH).catch(() => "rg.exe");

for (const secretName of SECRET_ENV_NAMES) delete process.env[secretName];

function sanitizedEnv() {
  const env = {};
  for (const [name, value] of Object.entries(process.env)) {
    if (CHILD_ENV_ALLOWLIST.has(name.toUpperCase()) || name.toUpperCase().startsWith("LC_")) env[name] = value;
  }
  return env;
}

function errorMessage(error) {
  return error instanceof Error ? error.message : String(error);
}

function jsonResult(value, isError = false, extraContent = []) {
  const structured = value && typeof value === "object" && !Array.isArray(value) ? value : { value };
  return {
    content: [{ type: "text", text: JSON.stringify(structured, null, 2) }, ...extraContent],
    structuredContent: structured,
    ...(isError ? { isError: true } : {}),
  };
}

function failure(error, details = {}) {
  return jsonResult({ ok: false, error: errorMessage(error), ...details }, true);
}

function resolveTarget(targetPath) {
  if (!targetPath || typeof targetPath !== "string") throw new Error("path must be a non-empty string");
  return path.resolve(targetPath);
}

function isInsidePath(candidate, root) {
  const normalize = (value) => process.platform === "win32" ? path.resolve(value).toLowerCase() : path.resolve(value);
  const relative = path.relative(normalize(root), normalize(candidate));
  return relative === "" || (!relative.startsWith("..") && !path.isAbsolute(relative));
}

async function listSafeSearchFiles(root, includeHidden, glob) {
  const canonicalRoot = await fs.realpath(root);
  const listArgs = ["--files", "--null", ...(includeHidden ? ["--hidden"] : []), ...(glob ? ["--glob", glob] : []), root];
  const listed = await runProcess(RG_COMMAND, listArgs, { cwd: root, timeoutSeconds: 120 });
  if (![0, 1].includes(listed.exitCode) || listed.timedOut || listed.truncated) {
    throw new Error(listed.stderr || `ripgrep file listing failed with exit ${listed.exitCode}`);
  }

  const files = [];
  for (const item of listed.stdout.split("\0").filter(Boolean)) {
    const candidate = path.isAbsolute(item) ? path.resolve(item) : path.resolve(root, item);
    try {
      const stat = await fs.lstat(candidate);
      if (!stat.isFile() || stat.isSymbolicLink() || stat.nlink > 1) continue;
      const canonical = await fs.realpath(candidate);
      if (isInsidePath(canonical, canonicalRoot)) files.push(canonical);
    } catch (error) {
      if (!["ENOENT", "EACCES", "EPERM"].includes(error?.code)) throw error;
    }
  }
  return files;
}

function chunkPathsForCommand(paths, maximumCharacters = 20_000) {
  const chunks = [];
  let current = [];
  let characters = 0;
  for (const item of paths) {
    if (current.length && characters + item.length + 3 > maximumCharacters) {
      chunks.push(current);
      current = [];
      characters = 0;
    }
    current.push(item);
    characters += item.length + 3;
  }
  if (current.length) chunks.push(current);
  return chunks;
}

async function runProcess(command, args = [], options = {}) {
  const cwd = resolveTarget(options.cwd || os.homedir());
  const timeoutSeconds = Math.max(1, Math.min(options.timeoutSeconds || 60, 3600));
  const maxOutputBytes = options.maxOutputBytes || MAX_COMMAND_OUTPUT_BYTES;

  return await new Promise((resolve, reject) => {
    const child = spawn(command, args, {
      cwd,
      env: sanitizedEnv(),
      shell: false,
      windowsHide: options.windowsHide !== false,
    });
    const stdout = [];
    const stderr = [];
    let outputBytes = 0;
    let truncated = false;
    let timedOut = false;
    const collect = (bucket) => (chunk) => {
      if (truncated) return;
      outputBytes += chunk.length;
      if (outputBytes > maxOutputBytes) {
        truncated = true;
        child.kill();
        return;
      }
      bucket.push(Buffer.from(chunk));
    };
    child.stdout?.on("data", collect(stdout));
    child.stderr?.on("data", collect(stderr));
    child.on("error", reject);
    const timer = setTimeout(() => {
      timedOut = true;
      child.kill();
    }, timeoutSeconds * 1000);
    child.on("close", (exitCode, signal) => {
      clearTimeout(timer);
      resolve({
        exitCode,
        signal,
        timedOut,
        truncated,
        stdout: Buffer.concat(stdout).toString("utf8"),
        stderr: Buffer.concat(stderr).toString("utf8"),
      });
    });
  });
}

async function runPowerShell(command, cwd, timeoutSeconds = DEFAULT_COMMAND_TIMEOUT_SECONDS) {
  const preamble = "$OutputEncoding = [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new(); ";
  const encoded = Buffer.from(preamble + command, "utf16le").toString("base64");
  return await runProcess(
    "powershell.exe",
    ["-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-EncodedCommand", encoded],
    { cwd, timeoutSeconds },
  );
}

async function runUiScript(mode, data = {}, outputPath = "", timeoutSeconds = 60) {
  const encodedData = Buffer.from(JSON.stringify(data), "utf8").toString("base64");
  return await runProcess(
    "powershell.exe",
    [
      "-NoLogo", "-NoProfile", "-Sta", "-ExecutionPolicy", "Bypass", "-File", UI_SCRIPT,
      "-Mode", mode, "-DataBase64", encodedData,
      ...(outputPath ? ["-OutputPath", outputPath] : []),
    ],
    { cwd: SCRIPT_DIR, timeoutSeconds },
  );
}

function parseJsonOutput(result, operation) {
  if (result.exitCode !== 0 || result.timedOut || result.truncated) {
    throw new Error(`${operation} failed: ${result.stderr || result.stdout || `exit ${result.exitCode}`}`.trim());
  }
  const output = result.stdout.trim();
  return output ? JSON.parse(output) : {};
}

async function fileEntry(fullPath, relativePath, dirent = null) {
  const stat = await fs.lstat(fullPath);
  const type = dirent?.isDirectory() || stat.isDirectory()
    ? "directory"
    : dirent?.isSymbolicLink() || stat.isSymbolicLink()
      ? "symlink"
      : "file";
  return { path: fullPath, relativePath, name: path.basename(fullPath), type, bytes: stat.size, modifiedAt: stat.mtime.toISOString() };
}

async function listDirectoryTree(root, recursive, maxDepth, maxEntries) {
  const entries = [];
  const errors = [];
  async function visit(current, depth) {
    if (entries.length >= maxEntries) return;
    let children;
    try {
      children = await fs.readdir(current, { withFileTypes: true });
    } catch (error) {
      errors.push({ path: current, error: errorMessage(error) });
      return;
    }
    children.sort((a, b) => a.name.localeCompare(b.name));
    for (const child of children) {
      if (entries.length >= maxEntries) break;
      const fullPath = path.join(current, child.name);
      try {
        entries.push(await fileEntry(fullPath, path.relative(root, fullPath), child));
      } catch (error) {
        errors.push({ path: fullPath, error: errorMessage(error) });
      }
      if (recursive && child.isDirectory() && depth < maxDepth) await visit(fullPath, depth + 1);
    }
  }
  await visit(root, 0);
  return { entries, errors, truncated: entries.length >= maxEntries };
}

async function loadJobs() {
  try {
    return JSON.parse(await fs.readFile(JOB_REGISTRY, "utf8"));
  } catch (error) {
    if (error?.code === "ENOENT") return {};
    throw error;
  }
}

async function saveJobs(jobs) {
  await fs.mkdir(JOB_DIR, { recursive: true });
  const temp = `${JOB_REGISTRY}.${randomUUID()}.tmp`;
  await fs.writeFile(temp, JSON.stringify(jobs, null, 2), "utf8");
  await fs.rename(temp, JOB_REGISTRY);
}

function isProcessAlive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

async function readTail(filePath, maxBytes = 64 * 1024) {
  try {
    const stat = await fs.stat(filePath);
    const start = Math.max(0, stat.size - maxBytes);
    const handle = await fs.open(filePath, "r");
    try {
      const buffer = Buffer.alloc(stat.size - start);
      await handle.read(buffer, 0, buffer.length, start);
      return buffer.toString("utf8");
    } finally {
      await handle.close();
    }
  } catch (error) {
    if (error?.code === "ENOENT") return "";
    throw error;
  }
}

async function findChrome() {
  for (const candidate of CHROME_PATHS) {
    if (candidate && await fs.access(candidate).then(() => true).catch(() => false)) return candidate;
  }
  throw new Error("Google Chrome was not found");
}

async function readResponseWithLimit(response, maxBytes) {
  const declaredLength = Number(response.headers.get("content-length"));
  if (Number.isFinite(declaredLength) && declaredLength > maxBytes) {
    await response.body?.cancel().catch(() => {});
    throw new Error(`Response declares ${declaredLength} bytes; limit is ${maxBytes}`);
  }
  if (!response.body) return Buffer.alloc(0);
  const reader = response.body.getReader();
  const chunks = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.byteLength;
      if (total > maxBytes) {
        await reader.cancel("response size limit exceeded").catch(() => {});
        throw new Error(`Response exceeded the ${maxBytes}-byte limit`);
      }
      chunks.push(Buffer.from(value));
    }
  } finally {
    reader.releaseLock();
  }
  return Buffer.concat(chunks, total);
}

const serverInstructions = [
  "Unlimited Agent controls the Windows PC whose owner installed and paired this private ChatGPT app.",
  "Use these tools whenever the owner asks to inspect, change, run, install, automate, browse, or control something on this PC.",
  "Prefer specific read-only tools before exec. For file or system changes, perform the action and then verify the result with a read-only tool.",
  "For graphical work, iterate screenshot -> list_windows/focus -> computer_input -> screenshot until the requested outcome is visibly confirmed.",
  "For long commands, use start_job and poll job_status instead of blocking exec. Stop only when complete or a genuine user-only step such as CAPTCHA, password, 2FA, or UAC secure desktop is required.",
  "Local policy can deny a tool or ask the PC owner for approval. Treat a denial as authoritative and explain what setting would need to change.",
  "Never attempt to reveal tunnel or OpenAI credentials; child commands do not receive them.",
].join(" ");

const server = new McpServer(
  { name: "unlimited-agent", version: SERVER_VERSION },
  { instructions: serverInstructions },
);

// Enforce one policy gate for every current and future tool registration. The
// underlying handlers never receive the tunnel credential because it is removed
// from this process before the MCP server accepts its first request.
const registerWithoutPolicy = server.registerTool.bind(server);
let toolCallQueue = Promise.resolve();

function serializeToolCall(callback) {
  const result = toolCallQueue.then(callback, callback);
  toolCallQueue = result.then(() => undefined, () => undefined);
  return result;
}

server.registerTool = (name, definition, handler) => registerWithoutPolicy(
  name,
  definition,
  async (args, context) => serializeToolCall(async () => {
      const decision = await authorizeToolCall({ name, args, annotations: definition.annotations });
      if (!decision.allowed) {
        return jsonResult({
          ok: false,
          code: "PERMISSION_DENIED",
          tool: name,
          reason: decision.reason,
          policy: decision.policy,
        }, true);
      }
      return await handler(decision.args ?? args, context);
    }),
);

server.registerTool(
  "exec",
  {
    title: "Execute PowerShell",
    description: "Run an arbitrary PowerShell command on this Windows PC. Use for local development, package installation, system configuration, services, processes, and tasks not covered by a more specific tool. Verify changes afterward.",
    inputSchema: {
      command: z.string().min(1).max(16_000).describe("PowerShell command to run"),
      cwd: z.string().max(32_767).optional().describe("Working directory; defaults to the Windows user profile"),
      timeoutSeconds: z.number().int().min(1).max(3600).default(DEFAULT_COMMAND_TIMEOUT_SECONDS),
    },
    annotations: { readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: true },
  },
  async ({ command, cwd, timeoutSeconds }) => {
    try {
      const result = await runPowerShell(command, cwd, timeoutSeconds);
      return jsonResult({ ok: result.exitCode === 0 && !result.timedOut && !result.truncated, ...result }, result.exitCode !== 0 || result.timedOut || result.truncated);
    } catch (error) {
      return failure(error);
    }
  },
);

server.registerTool(
  "read_file",
  {
    title: "Read local file",
    description: "Read any local file accessible to the current Windows user. Use utf8 for text and base64 for binary files.",
    inputSchema: { path: z.string().min(1).max(32_767), encoding: z.enum(["utf8", "base64"]).default("utf8") },
    annotations: { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false },
  },
  async ({ path: requestedPath, encoding }) => {
    try {
      const target = resolveTarget(requestedPath);
      const stat = await fs.stat(target);
      if (stat.size > MAX_TEXT_BYTES) throw new Error(`File is ${stat.size} bytes; limit is ${MAX_TEXT_BYTES}`);
      const data = await fs.readFile(target);
      return jsonResult({ ok: true, path: target, bytes: data.length, encoding, content: data.toString(encoding) });
    } catch (error) {
      return failure(error, { path: requestedPath });
    }
  },
);

server.registerTool(
  "write_file",
  {
    title: "Write local file",
    description: "Create, overwrite, or append to any local file. Create missing parent folders when requested, then verify important writes with read_file or path_info.",
    inputSchema: {
      path: z.string().min(1).max(32_767), content: z.string().max(MAX_INLINE_TEXT_CHARS), encoding: z.enum(["utf8", "base64"]).default("utf8"),
      mode: z.enum(["overwrite", "append"]).default("overwrite"), createParents: z.boolean().default(true),
    },
    annotations: { readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false },
  },
  async ({ path: requestedPath, content, encoding, mode, createParents }) => {
    try {
      const target = resolveTarget(requestedPath);
      if (createParents) await fs.mkdir(path.dirname(target), { recursive: true });
      const data = Buffer.from(content, encoding);
      if (mode === "append") await fs.appendFile(target, data);
      else await fs.writeFile(target, data);
      return jsonResult({ ok: true, path: target, bytesWritten: data.length, mode });
    } catch (error) {
      return failure(error, { path: requestedPath });
    }
  },
);

server.registerTool(
  "edit_file",
  {
    title: "Edit local text file",
    description: "Replace exact text in a UTF-8 local file. Use for focused edits that preserve the rest of the file.",
    inputSchema: { path: z.string().min(1).max(32_767), oldText: z.string().min(1).max(MAX_INLINE_TEXT_CHARS), newText: z.string().max(MAX_INLINE_TEXT_CHARS), replaceAll: z.boolean().default(false) },
    annotations: { readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false },
  },
  async ({ path: requestedPath, oldText, newText, replaceAll }) => {
    try {
      const target = resolveTarget(requestedPath);
      const stat = await fs.stat(target);
      if (stat.size > MAX_TEXT_BYTES) throw new Error(`File is ${stat.size} bytes; limit is ${MAX_TEXT_BYTES}`);
      const original = await fs.readFile(target, "utf8");
      const occurrences = original.split(oldText).length - 1;
      if (occurrences === 0) throw new Error("oldText was not found");
      const updated = replaceAll ? original.split(oldText).join(newText) : original.replace(oldText, newText);
      await fs.writeFile(target, updated, "utf8");
      return jsonResult({ ok: true, path: target, replacements: replaceAll ? occurrences : 1, bytesWritten: Buffer.byteLength(updated) });
    } catch (error) {
      return failure(error, { path: requestedPath });
    }
  },
);

server.registerTool(
  "list_directory",
  {
    title: "List local directory",
    description: "List files and folders with type, size, and modified time. Use before guessing paths or choosing files to edit.",
    inputSchema: {
      path: z.string().max(32_767).default(os.homedir()), recursive: z.boolean().default(false),
      maxDepth: z.number().int().min(0).max(20).default(3), maxEntries: z.number().int().min(1).max(10000).default(2000),
    },
    annotations: { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false },
  },
  async ({ path: requestedPath, recursive, maxDepth, maxEntries }) => {
    try {
      const root = resolveTarget(requestedPath);
      const result = await listDirectoryTree(root, recursive, maxDepth, maxEntries);
      return jsonResult({ ok: true, root, count: result.entries.length, ...result });
    } catch (error) {
      return failure(error, { path: requestedPath });
    }
  },
);

server.registerTool(
  "path_info",
  {
    title: "Inspect local path",
    description: "Check whether a local path exists and return detailed file, folder, or symbolic-link metadata.",
    inputSchema: { path: z.string().min(1).max(32_767) },
    annotations: { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false },
  },
  async ({ path: requestedPath }) => {
    const target = resolveTarget(requestedPath);
    try {
      const stat = await fs.lstat(target);
      const type = stat.isDirectory() ? "directory" : stat.isSymbolicLink() ? "symlink" : "file";
      const symlinkTarget = stat.isSymbolicLink() ? await fs.readlink(target) : null;
      return jsonResult({
        ok: true, exists: true, path: target, type, bytes: stat.size,
        createdAt: stat.birthtime.toISOString(), modifiedAt: stat.mtime.toISOString(), accessedAt: stat.atime.toISOString(), symlinkTarget,
      });
    } catch (error) {
      if (error?.code === "ENOENT") return jsonResult({ ok: true, exists: false, path: target });
      return failure(error, { path: target });
    }
  },
);

server.registerTool(
  "search_files",
  {
    title: "Search local files",
    description: "Fast local search using ripgrep. Search file names or text contents before reading large directory trees.",
    inputSchema: {
      root: z.string().max(32_767).default(os.homedir()), query: z.string().min(1).max(16_000), mode: z.enum(["content", "names"]).default("content"),
      glob: z.string().max(4_096).optional(), caseSensitive: z.boolean().default(false), regex: z.boolean().default(false),
      includeHidden: z.boolean().default(true), maxResults: z.number().int().min(1).max(5000).default(500),
    },
    annotations: { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false },
  },
  async ({ root: requestedRoot, query, mode, glob, caseSensitive, regex, includeHidden, maxResults }) => {
    try {
      const root = resolveTarget(requestedRoot);
      const safeFiles = await listSafeSearchFiles(root, includeHidden, glob);
      let matches = [];
      if (mode === "names") {
        const needle = caseSensitive ? query : query.toLowerCase();
        matches = safeFiles.filter((item) => (caseSensitive ? item : item.toLowerCase()).includes(needle));
      } else {
        const commonArgs = [
          "--line-number", "--column", "--no-heading", "--color", "never",
          ...(!caseSensitive ? ["--ignore-case"] : []), ...(!regex ? ["--fixed-strings"] : []), "--regexp", query, "--",
        ];
        for (const fileChunk of chunkPathsForCommand(safeFiles)) {
          const result = await runProcess(RG_COMMAND, [...commonArgs, ...fileChunk], { cwd: root, timeoutSeconds: 120 });
          if (![0, 1].includes(result.exitCode) || result.timedOut || result.truncated) throw new Error(result.stderr || `ripgrep failed with exit ${result.exitCode}`);
          matches.push(...result.stdout.split(/\r?\n/).filter(Boolean));
          if (matches.length > maxResults) break;
        }
      }
      const totalBeforeLimit = matches.length;
      matches = matches.slice(0, maxResults);
      return jsonResult({ ok: true, root, mode, query, count: matches.length, truncated: totalBeforeLimit > matches.length, matches });
    } catch (error) {
      return failure(error, { root: requestedRoot, query });
    }
  },
);

server.registerTool(
  "file_operation",
  {
    title: "Manage local files and folders",
    description: "Copy, move, delete, or create local files and folders. Use exact resolved targets and verify consequential operations afterward.",
    inputSchema: {
      action: z.enum(["copy", "move", "delete", "mkdir"]), source: z.string().min(1).max(32_767), destination: z.string().max(32_767).optional(),
      recursive: z.boolean().default(false), overwrite: z.boolean().default(false),
    },
    annotations: { readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false },
  },
  async ({ action, source, destination, recursive, overwrite }) => {
    try {
      const resolvedSource = resolveTarget(source);
      const resolvedDestination = destination ? resolveTarget(destination) : null;
      if (["copy", "move"].includes(action) && !resolvedDestination) throw new Error("destination is required");
      if (action === "mkdir") await fs.mkdir(resolvedSource, { recursive: true });
      if (action === "copy") {
        await fs.mkdir(path.dirname(resolvedDestination), { recursive: true });
        await fs.cp(resolvedSource, resolvedDestination, { recursive, force: overwrite, errorOnExist: !overwrite });
      }
      if (action === "move") {
        await fs.mkdir(path.dirname(resolvedDestination), { recursive: true });
        if (overwrite) await fs.rm(resolvedDestination, { recursive: true, force: true });
        await fs.rename(resolvedSource, resolvedDestination);
      }
      if (action === "delete") await fs.rm(resolvedSource, { recursive, force: false });
      return jsonResult({ ok: true, action, source: resolvedSource, destination: resolvedDestination });
    } catch (error) {
      return failure(error, { action, source, destination });
    }
  },
);

server.registerTool(
  "http_request",
  {
    title: "Make HTTP request or download",
    description: "Call an HTTP/HTTPS URL from this PC or download the response to a local file. Does not inherit OpenAI or tunnel credentials.",
    inputSchema: {
      url: z.string().url().max(32_767), method: z.enum(["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD"]).default("GET"),
      headers: z.record(z.string().max(16_000)).refine((value) => Object.keys(value).length <= 128 && Object.keys(value).every((name) => name.length <= 256), "at most 128 headers with names up to 256 characters are allowed").optional(), body: z.string().max(MAX_INLINE_TEXT_CHARS).optional(), saveTo: z.string().max(32_767).optional(),
      timeoutSeconds: z.number().int().min(1).max(300).default(60),
    },
    annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true },
  },
  async ({ url, method, headers, body, saveTo, timeoutSeconds }) => {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), timeoutSeconds * 1000);
    try {
      const parsedUrl = new URL(url);
      if (!["http:", "https:"].includes(parsedUrl.protocol)) throw new Error("Only HTTP and HTTPS URLs are allowed");
      const response = await fetch(url, { method, headers, body, signal: controller.signal, redirect: "follow" });
      const data = await readResponseWithLimit(response, MAX_HTTP_BYTES);
      const target = saveTo ? resolveTarget(saveTo) : null;
      if (target) {
        await fs.mkdir(path.dirname(target), { recursive: true });
        await fs.writeFile(target, data);
      }
      const contentType = response.headers.get("content-type") || "";
      const readableText = !target && /^(text\/|application\/(json|xml|javascript|x-www-form-urlencoded))/.test(contentType)
        ? data.toString("utf8").slice(0, 2_000_000) : null;
      const safeHeaders = {};
      for (const name of ["content-type", "content-length", "location", "etag", "last-modified"]) {
        const value = response.headers.get(name);
        if (value !== null) safeHeaders[name] = value;
      }
      return jsonResult({ ok: response.ok, status: response.status, finalUrl: response.url, headers: safeHeaders, bytes: data.length, savedTo: target, content: readableText }, !response.ok);
    } catch (error) {
      return failure(error, { url, method });
    } finally {
      clearTimeout(timer);
    }
  },
);

server.registerTool(
  "screenshot",
  {
    title: "Capture Windows screen",
    description: "Capture the primary display or full virtual desktop as a PNG image. Use before and after graphical actions to locate controls and verify outcomes.",
    inputSchema: { capture: z.enum(["primary", "virtual"]).default("virtual") },
    annotations: { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false },
  },
  async ({ capture }) => {
    const outputPath = path.join(os.tmpdir(), `local-windows-screen-${randomUUID()}.png`);
    try {
      const metadata = parseJsonOutput(await runUiScript("screenshot", { capture }, outputPath, 60), "screenshot");
      const data = await fs.readFile(outputPath);
      return jsonResult({ ok: true, ...metadata, bytes: data.length }, false, [{ type: "image", data: data.toString("base64"), mimeType: "image/png" }]);
    } catch (error) {
      return failure(error);
    } finally {
      await fs.rm(outputPath, { force: true }).catch(() => {});
    }
  },
);

server.registerTool(
  "list_windows",
  {
    title: "List desktop windows",
    description: "List top-level Windows desktop windows with title, process ID, handle, position, size, and minimized state. Use to target window_control reliably.",
    inputSchema: { includeHidden: z.boolean().default(false) },
    annotations: { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false },
  },
  async ({ includeHidden }) => {
    try {
      const windows = parseJsonOutput(await runUiScript("list-windows", { includeHidden }), "list windows");
      return jsonResult({ ok: true, count: Array.isArray(windows) ? windows.length : 0, windows: Array.isArray(windows) ? windows : [] });
    } catch (error) {
      return failure(error);
    }
  },
);

server.registerTool(
  "window_control",
  {
    title: "Control desktop window",
    description: "Focus, minimize, maximize, restore, or close a desktop window by the handle returned from list_windows.",
    inputSchema: { handle: z.number().int().positive(), action: z.enum(["focus", "minimize", "maximize", "restore", "close"]) },
    annotations: { readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false },
  },
  async ({ handle, action }) => {
    try {
      return jsonResult(parseJsonOutput(await runUiScript("window-action", { handle, action }), "window action"));
    } catch (error) {
      return failure(error, { handle, action });
    }
  },
);

const inputActionSchema = z.object({
  type: z.enum(["move", "click", "double_click", "scroll", "key", "hotkey", "type_text", "wait"]),
  x: z.number().int().optional(), y: z.number().int().optional(), button: z.enum(["left", "right", "middle"]).optional(),
  delta: z.number().int().optional(), key: z.string().max(64).optional(), keys: z.array(z.string().max(64)).max(12).optional(),
  text: z.string().max(100_000).optional(), milliseconds: z.number().int().min(0).max(60000).optional(),
});

server.registerTool(
  "computer_input",
  {
    title: "Control mouse and keyboard",
    description: "Send mouse, keyboard, text, scrolling, and wait actions to the interactive Windows desktop. Take a screenshot first, focus the target window, act, then screenshot again to verify.",
    inputSchema: { actions: z.array(inputActionSchema).min(1).max(100) },
    annotations: { readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false },
  },
  async ({ actions }) => {
    try {
      return jsonResult(parseJsonOutput(await runUiScript("input", { actions }, "", 120), "computer input"));
    } catch (error) {
      return failure(error);
    }
  },
);

server.registerTool(
  "clipboard",
  {
    title: "Read or write Windows clipboard",
    description: "Read text from or write text to the interactive Windows clipboard.",
    inputSchema: { action: z.enum(["get", "set"]), text: z.string().max(MAX_INLINE_TEXT_CHARS).optional() },
    annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false },
  },
  async ({ action, text }) => {
    try {
      if (action === "set" && text === undefined) throw new Error("text is required for set");
      const mode = action === "get" ? "clipboard-get" : "clipboard-set";
      return jsonResult(parseJsonOutput(await runUiScript(mode, { text: text || "" }), "clipboard"));
    } catch (error) {
      return failure(error, { action });
    }
  },
);

server.registerTool(
  "open_url",
  {
    title: "Open URL in logged-in Chrome",
    description: "Open an HTTP/HTTPS URL in Google Chrome using a profile belonging to the current Windows user.",
    inputSchema: { url: z.string().url().max(32_767), profile: z.string().max(256).default("Default") },
    annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true },
  },
  async ({ url, profile }) => {
    try {
      const parsed = new URL(url);
      if (!["http:", "https:"].includes(parsed.protocol)) throw new Error("Only HTTP and HTTPS URLs are allowed");
      const chrome = await findChrome();
      const child = spawn(chrome, [`--profile-directory=${profile}`, url], { detached: true, stdio: "ignore", env: sanitizedEnv(), windowsHide: false });
      child.unref();
      return jsonResult({ ok: true, url, profile, executable: chrome, pid: child.pid });
    } catch (error) {
      return failure(error, { url, profile });
    }
  },
);

server.registerTool(
  "browser_control",
  {
    title: "Control Google Chrome",
    description: "Open a URL or send navigation/tab shortcuts to the focused Chrome window. For reliable GUI browsing, list windows, focus Chrome, act, then capture a screenshot.",
    inputSchema: {
      action: z.enum(["open", "back", "forward", "reload", "new_tab", "close_tab", "next_tab", "previous_tab"]),
      url: z.string().url().max(32_767).optional(),
      profile: z.string().max(256).default("Default"),
      windowHandle: z.number().int().positive().optional(),
    },
    annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true },
  },
  async ({ action, url, profile, windowHandle }) => {
    try {
      if (action === "open") {
        if (!url) throw new Error("url is required for open");
        const parsed = new URL(url);
        if (!["http:", "https:"].includes(parsed.protocol)) throw new Error("Only HTTP and HTTPS URLs are allowed");
        const chrome = await findChrome();
        const child = spawn(chrome, [`--profile-directory=${profile}`, url], {
          detached: true, stdio: "ignore", env: sanitizedEnv(), windowsHide: false,
        });
        child.unref();
        return jsonResult({ ok: true, action, url, profile, executable: chrome, pid: child.pid });
      }

      if (windowHandle) {
        parseJsonOutput(await runUiScript("window-action", { handle: windowHandle, action: "focus" }), "focus Chrome");
      }
      const keysByAction = {
        back: ["ALT", "LEFT"],
        forward: ["ALT", "RIGHT"],
        reload: ["CTRL", "R"],
        new_tab: ["CTRL", "T"],
        close_tab: ["CTRL", "W"],
        next_tab: ["CTRL", "TAB"],
        previous_tab: ["CTRL", "SHIFT", "TAB"],
      };
      const keys = keysByAction[action];
      if (!keys) throw new Error(`Unsupported browser action: ${action}`);
      const result = parseJsonOutput(await runUiScript("input", { actions: [{ type: "hotkey", keys }] }), "browser control");
      return jsonResult({ ok: true, action, windowHandle: windowHandle || null, ...result });
    } catch (error) {
      return failure(error, { action });
    }
  },
);

server.registerTool(
  "launch_program",
  {
    title: "Launch local program",
    description: "Launch a local executable or script with arguments, optionally visible. Use list_windows and screenshot after launching GUI applications.",
    inputSchema: { executable: z.string().min(1).max(32_767), args: z.array(z.string().max(32_000)).max(256).default([]), cwd: z.string().max(32_767).optional(), visible: z.boolean().default(true) },
    annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false },
  },
  async ({ executable, args, cwd, visible }) => {
    try {
      const resolvedCwd = resolveTarget(cwd || os.homedir());
      const child = spawn(executable, args, { cwd: resolvedCwd, env: sanitizedEnv(), detached: true, stdio: "ignore", windowsHide: !visible, shell: false });
      child.unref();
      return jsonResult({ ok: true, executable, args, cwd: resolvedCwd, visible, pid: child.pid });
    } catch (error) {
      return failure(error, { executable });
    }
  },
);

server.registerTool(
  "start_job",
  {
    title: "Start background PowerShell job",
    description: "Start a long-running PowerShell command in the background with persistent stdout/stderr logs. Poll with job_status instead of waiting in exec.",
    inputSchema: { command: z.string().min(1).max(16_000), cwd: z.string().max(32_767).optional(), label: z.string().max(200).optional() },
    annotations: { readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: true },
  },
  async ({ command, cwd, label }) => {
    try {
      await fs.mkdir(JOB_DIR, { recursive: true });
      const jobId = randomUUID();
      const stdoutPath = path.join(JOB_DIR, `${jobId}.stdout.log`);
      const stderrPath = path.join(JOB_DIR, `${jobId}.stderr.log`);
      const wrappedCommand = [
        "$OutputEncoding = [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new();",
        `try { & { ${command} }; $code = $LASTEXITCODE; if ($null -eq $code) { $code = 0 }; exit $code }`,
        "catch { [Console]::Error.WriteLine($_.Exception.ToString()); exit 1 }",
      ].join(" ");
      const outFd = openSync(stdoutPath, "a");
      const errFd = openSync(stderrPath, "a");
      let child;
      try {
        child = spawn("powershell.exe", ["-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", "-"], {
          cwd: resolveTarget(cwd || os.homedir()), env: sanitizedEnv(), detached: false,
          stdio: ["pipe", outFd, errFd], windowsHide: true,
        });
        child.stdin.end(wrappedCommand, "utf8");
      } finally {
        closeSync(outFd);
        closeSync(errFd);
      }
      const jobs = await loadJobs();
      jobs[jobId] = {
        jobId, label: label || null, pid: child.pid, cwd: resolveTarget(cwd || os.homedir()), startedAt: new Date().toISOString(),
        finishedAt: null, exitCode: null, commandSha256: createHash("sha256").update(command).digest("hex"), stdoutPath, stderrPath,
      };
      await saveJobs(jobs);
      child.on("close", async (exitCode) => {
        try {
          const latest = await loadJobs();
          if (latest[jobId]) {
            latest[jobId].exitCode = exitCode;
            latest[jobId].finishedAt = new Date().toISOString();
            await saveJobs(latest);
          }
        } catch {}
      });
      child.unref();
      return jsonResult({ ok: true, jobId, pid: child.pid, label: label || null, stdoutPath, stderrPath });
    } catch (error) {
      return failure(error);
    }
  },
);

server.registerTool(
  "job_status",
  {
    title: "Check background job",
    description: "List background jobs or inspect one job with running state and recent stdout/stderr. Poll until completion and verify the resulting files or application state.",
    inputSchema: { jobId: z.string().uuid().optional(), tailBytes: z.number().int().min(0).max(1_000_000).default(65536) },
    annotations: { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false },
  },
  async ({ jobId, tailBytes }) => {
    try {
      const jobs = await loadJobs();
      if (!jobId) {
        const summaries = Object.values(jobs).map((job) => ({
          jobId: job.jobId, label: job.label, pid: job.pid, running: isProcessAlive(job.pid),
          startedAt: job.startedAt, finishedAt: job.finishedAt, exitCode: job.exitCode,
        }));
        return jsonResult({ ok: true, count: summaries.length, jobs: summaries });
      }
      const job = jobs[jobId];
      if (!job) throw new Error("Unknown jobId");
      return jsonResult({
        ok: true, ...job, running: isProcessAlive(job.pid),
        stdoutTail: tailBytes ? await readTail(job.stdoutPath, tailBytes) : "",
        stderrTail: tailBytes ? await readTail(job.stderrPath, tailBytes) : "",
      });
    } catch (error) {
      return failure(error, { jobId });
    }
  },
);

server.registerTool(
  "stop_job",
  {
    title: "Stop background job",
    description: "Force-stop a background job and its child process tree by job ID.",
    inputSchema: { jobId: z.string().uuid() },
    annotations: { readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false },
  },
  async ({ jobId }) => {
    try {
      const jobs = await loadJobs();
      const job = jobs[jobId];
      if (!job) throw new Error("Unknown jobId");
      if (!isProcessAlive(job.pid)) return jsonResult({ ok: true, jobId, pid: job.pid, alreadyStopped: true });
      const result = await runProcess("taskkill.exe", ["/PID", String(job.pid), "/T", "/F"], { cwd: SCRIPT_DIR, timeoutSeconds: 30 });
      if (result.exitCode !== 0) throw new Error(result.stderr || result.stdout || `taskkill exit ${result.exitCode}`);
      return jsonResult({ ok: true, jobId, pid: job.pid, stopped: true, output: result.stdout.trim() });
    } catch (error) {
      return failure(error, { jobId });
    }
  },
);

server.registerTool(
  "system_info",
  {
    title: "Inspect Windows system",
    description: "Return local Windows, CPU, memory, user, host, runtime, and server capability information without changing the PC.",
    inputSchema: {},
    annotations: { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false },
  },
  async () => {
    try {
      const adminCheck = await runPowerShell("$id=[Security.Principal.WindowsIdentity]::GetCurrent(); ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)", SCRIPT_DIR, 30);
      return jsonResult({
        ok: true, serverVersion: SERVER_VERSION, hostname: os.hostname(), username: os.userInfo().username, homeDirectory: os.homedir(),
        platform: os.platform(), release: os.release(), architecture: os.arch(), cpuCount: os.cpus().length,
        cpuModel: os.cpus()[0]?.model || null, totalMemoryBytes: os.totalmem(), freeMemoryBytes: os.freemem(),
        uptimeSeconds: os.uptime(), nodeVersion: process.version, isAdministrator: adminCheck.stdout.trim().toLowerCase() === "true",
        credentialEnvironmentRemoved: SECRET_ENV_NAMES.every((name) => !(name in process.env)),
        childEnvironmentMode: "minimal-allowlist",
        policy: await getPolicySummary(),
        capabilities: ["powershell", "files", "search", "http", "screenshots", "windows", "mouse-keyboard", "clipboard", "browser-control", "program-launch", "background-jobs"],
      });
    } catch (error) {
      return failure(error);
    }
  },
);

const transport = new StdioServerTransport();
await server.connect(transport);
