import { promises as fs } from "node:fs";
import { spawnSync } from "node:child_process";
import http from "node:http";
import os from "node:os";
import path from "node:path";

import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";

const expectedTools = [
  "browser_control",
  "clipboard",
  "computer_input",
  "edit_file",
  "exec",
  "file_operation",
  "http_request",
  "job_status",
  "launch_program",
  "list_directory",
  "list_windows",
  "open_url",
  "path_info",
  "read_file",
  "screenshot",
  "search_files",
  "start_job",
  "stop_job",
  "system_info",
  "window_control",
  "write_file",
].sort();

function parseToolResult(result, name) {
  const text = result.content?.find((item) => item.type === "text")?.text || "{}";
  const parsed = result.structuredContent || JSON.parse(text);
  if (result.isError || parsed.ok === false) {
    throw new Error(`${name} failed: ${text}`);
  }
  return parsed;
}

async function call(name, args = {}) {
  return parseToolResult(await client.callTool({ name, arguments: args }), name);
}

const tempRoot = await fs.mkdtemp(path.join(os.tmpdir(), "local-mcp-verify-"));
const samplePath = path.join(tempRoot, "sample.txt");
const copyPath = path.join(tempRoot, "copy.txt");
const movedPath = path.join(tempRoot, "moved.txt");
const createdDir = path.join(tempRoot, "created");
const policyPath = path.join(tempRoot, "config.json");
const dataDir = path.join(tempRoot, "data");
const serverPath = path.resolve("server.mjs");
const bundledRg = path.join(path.dirname(serverPath), "runtime", process.platform === "win32" ? "rg.exe" : "rg");
const rgCommand = await fs.access(bundledRg).then(() => bundledRg).catch(() => process.platform === "win32" ? "rg.exe" : "rg");
const rgProbe = spawnSync(rgCommand, ["--version"], { windowsHide: true, stdio: "ignore" });
const searchAvailable = !rgProbe.error && rgProbe.status === 0;
await fs.writeFile(policyPath, JSON.stringify({
  version: 1,
  permissionMode: "full",
  approvalMode: "never",
  allowedRoots: [tempRoot],
  toolOverrides: {},
}, null, 2));
const client = new Client({ name: "unlimited-agent-verifier", version: "0.1.0" });
const transport = new StdioClientTransport({
  command: process.execPath,
  args: [serverPath],
  env: {
    ...process.env,
    UNLIMITED_AGENT_CONFIG: policyPath,
    UNLIMITED_AGENT_DATA_DIR: dataDir,
    UNLIMITED_AGENT_TEST_MODE: "1",
    UNLIMITED_AGENT_TEST_APPROVAL: "allow",
    GITHUB_TOKEN: "synthetic-secret-that-must-not-be-inherited",
  },
});
const localHttp = http.createServer((request, response) => {
  if (request.url === "/oversize") {
    response.setHeader("content-length", String(50 * 1024 * 1024 + 1));
    response.end("x");
    return;
  }
  response.setHeader("content-type", "application/json");
  response.end(JSON.stringify({ ok: true, path: request.url }));
});

try {
  await new Promise((resolve, reject) => {
    localHttp.once("error", reject);
    localHttp.listen(0, "127.0.0.1", resolve);
  });
  const address = localHttp.address();
  if (!address || typeof address === "string") throw new Error("Local HTTP test server did not start");

  await client.connect(transport);
  const listed = await client.listTools();
  const names = listed.tools.map((tool) => tool.name).sort();
  if (JSON.stringify(names) !== JSON.stringify(expectedTools)) {
    throw new Error(`Unexpected tools: ${names.join(", ")}`);
  }
  for (const tool of listed.tools) {
    if (!tool.description || !tool.inputSchema || !tool.annotations) {
      throw new Error(`Incomplete metadata for ${tool.name}`);
    }
  }

  await call("write_file", { path: samplePath, content: "alpha", mode: "overwrite" });
  await call("edit_file", { path: samplePath, oldText: "alpha", newText: "beta" });
  const read = await call("read_file", { path: samplePath });
  if (!read.content.includes("beta")) throw new Error("read_file did not return edited content");

  const info = await call("path_info", { path: samplePath });
  if (!info.exists || info.type !== "file") throw new Error("path_info did not identify the sample file");

  const directory = await call("list_directory", { path: tempRoot });
  if (!directory.entries.some((entry) => entry.name === "sample.txt")) throw new Error("list_directory missed sample.txt");

  if (searchAvailable) {
    const search = await call("search_files", { root: tempRoot, query: "beta", mode: "content" });
    if (!search.matches.some((match) => match.includes("sample.txt"))) throw new Error("search_files missed beta");

    const outsideSearchRoot = await fs.mkdtemp(path.join(os.tmpdir(), "local-mcp-search-outside-"));
    const outsideSearchFile = path.join(outsideSearchRoot, "hardlink-source.txt");
    const insideSearchAlias = path.join(tempRoot, "hardlink-alias.txt");
    await fs.writeFile(outsideSearchFile, "must-not-leak-through-search", "utf8");
    await fs.link(outsideSearchFile, insideSearchAlias);
    const hardlinkSearch = await call("search_files", { root: tempRoot, query: "must-not-leak-through-search", mode: "content" });
    if (hardlinkSearch.matches.length !== 0) throw new Error("search_files read a hard-linked descendant");
    await fs.rm(outsideSearchRoot, { recursive: true, force: true });
  }

  await call("file_operation", { action: "copy", source: samplePath, destination: copyPath });
  await call("file_operation", { action: "move", source: copyPath, destination: movedPath });
  await call("file_operation", { action: "mkdir", source: createdDir });
  await call("file_operation", { action: "delete", source: movedPath });

  const exec = await call("exec", {
    command: "$present = [bool]$env:CONTROL_PLANE_API_KEY -or [bool]$env:OPENAI_API_KEY -or [bool]$env:OPENAI_ADMIN_KEY -or [bool]$env:GITHUB_TOKEN; Write-Output \"powershell-ok secret-present=$present\"",
    cwd: tempRoot,
    timeoutSeconds: 120,
  });
  if (!exec.stdout.includes("powershell-ok secret-present=False")) throw new Error("exec failed or inherited a protected credential");

  const httpResult = await call("http_request", { url: `http://127.0.0.1:${address.port}/health` });
  if (httpResult.status !== 200 || !httpResult.content.includes('"ok":true')) throw new Error("http_request local test failed");
  const oversizeResult = await client.callTool({ name: "http_request", arguments: { url: `http://127.0.0.1:${address.port}/oversize` } });
  if (!oversizeResult.isError) throw new Error("http_request did not reject an oversized declared response");

  const windows = await call("list_windows", { includeHidden: false });
  if (!Array.isArray(windows.windows)) throw new Error("list_windows did not return an array");

  const screenshotResult = await client.callTool({ name: "screenshot", arguments: { capture: "primary" } });
  const screenshotMeta = parseToolResult(screenshotResult, "screenshot");
  if (!screenshotResult.content?.some((item) => item.type === "image") || screenshotMeta.bytes <= 0) {
    throw new Error("screenshot did not return an image");
  }

  const input = await call("computer_input", { actions: [{ type: "wait", milliseconds: 1 }] });
  if (input.actionsCompleted !== 1) throw new Error("computer_input wait action failed");
  const serializedStart = Date.now();
  await Promise.all([
    call("computer_input", { actions: [{ type: "wait", milliseconds: 300 }] }),
    call("computer_input", { actions: [{ type: "wait", milliseconds: 300 }] }),
  ]);
  if (Date.now() - serializedStart < 500) throw new Error("tool calls were not serialized");

  const system = await call("system_info");
  if (system.serverVersion !== "0.1.0" || system.credentialEnvironmentRemoved !== true) {
    throw new Error("system_info security or version check failed");
  }

  const job = await call("start_job", {
    command: "Start-Sleep -Milliseconds 300; Write-Output 'background-ok'",
    cwd: tempRoot,
    label: "verification",
  });
  let jobState = null;
  const jobDeadline = Date.now() + 120_000;
  while (Date.now() < jobDeadline) {
    await new Promise((resolve) => setTimeout(resolve, 250));
    jobState = await call("job_status", { jobId: job.jobId });
    if (!jobState.running && jobState.stdoutTail.includes("background-ok")) break;
  }
  if (!jobState || !jobState.stdoutTail.includes("background-ok")) {
    throw new Error(`background job did not complete correctly: ${JSON.stringify(jobState)}`);
  }

  process.stdout.write(JSON.stringify({ ok: true, toolCount: names.length, tools: names, windowsDetected: windows.count, searchVerified: searchAvailable }));
} finally {
  await client.close().catch(() => {});
  await new Promise((resolve) => localHttp.close(resolve));
  const resolvedTemp = path.resolve(tempRoot);
  const resolvedOsTemp = path.resolve(os.tmpdir()) + path.sep;
  if (resolvedTemp.startsWith(resolvedOsTemp)) await fs.rm(resolvedTemp, { recursive: true, force: true });
}
