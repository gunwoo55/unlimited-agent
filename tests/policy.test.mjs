import assert from "node:assert/strict";
import { promises as fs } from "node:fs";
import os from "node:os";
import path from "node:path";

const tempRoot = await fs.mkdtemp(path.join(os.tmpdir(), "unlimited-agent-policy-"));
const outsideRoot = await fs.mkdtemp(path.join(os.tmpdir(), "unlimited-agent-outside-"));
const configPath = path.join(tempRoot, "config.json");
process.env.UNLIMITED_AGENT_CONFIG = configPath;
process.env.UNLIMITED_AGENT_DATA_DIR = path.join(tempRoot, "data");
process.env.UNLIMITED_AGENT_TEST_MODE = "1";

const { authorizeToolCall, summarizeArgs } = await import("../policy.mjs");

async function writePolicy(policy) {
  await fs.writeFile(configPath, JSON.stringify(policy), "utf8");
}

try {
  await writePolicy({ permissionMode: "read_only", approvalMode: "never", allowedRoots: [tempRoot] });
  assert.equal((await authorizeToolCall({ name: "read_file", args: { path: path.join(tempRoot, "a.txt") }, annotations: { readOnlyHint: true } })).allowed, true);
  assert.equal((await authorizeToolCall({ name: "write_file", args: { path: path.join(tempRoot, "a.txt") }, annotations: { readOnlyHint: false } })).allowed, false);

  await writePolicy({ permissionMode: "balanced", approvalMode: "never", allowedRoots: [tempRoot] });
  assert.equal((await authorizeToolCall({ name: "read_file", args: { path: path.join(tempRoot, "a.txt") }, annotations: { readOnlyHint: true } })).allowed, true);
  assert.equal((await authorizeToolCall({ name: "read_file", args: { path: path.join(os.homedir(), "outside.txt") }, annotations: { readOnlyHint: true } })).allowed, false);

  const junctionPath = path.join(tempRoot, "outside-junction");
  await fs.symlink(outsideRoot, junctionPath, "junction");
  assert.equal((await authorizeToolCall({ name: "read_file", args: { path: path.join(junctionPath, "secret.txt") }, annotations: { readOnlyHint: true } })).allowed, false);

  const outsideFile = path.join(outsideRoot, "hardlink-source.txt");
  const insideHardlink = path.join(tempRoot, "hardlink-alias.txt");
  await fs.writeFile(outsideFile, "outside", "utf8");
  await fs.link(outsideFile, insideHardlink);
  assert.equal((await authorizeToolCall({ name: "read_file", args: { path: insideHardlink }, annotations: { readOnlyHint: true } })).allowed, false);

  const recursiveSource = path.join(tempRoot, "recursive-source");
  const recursiveDestination = path.join(tempRoot, "recursive-destination");
  await fs.mkdir(recursiveSource);
  await fs.link(outsideFile, path.join(recursiveSource, "hardlink-child.txt"));
  assert.equal((await authorizeToolCall({ name: "file_operation", args: { action: "copy", source: recursiveSource, destination: recursiveDestination, recursive: true }, annotations: { readOnlyHint: false } })).allowed, false);

  const longText = `start-${"x".repeat(3000)}-hidden-middle-${"y".repeat(3000)}-end`;
  const summary = summarizeArgs({ actions: [{ type: "key", key: "ENTER", keys: ["ALT", "F4"] }], content: longText, runtimeKey: "secret" });
  assert.match(summary, /hidden-middle/);
  assert.match(summary, /ENTER/);
  assert.match(summary, /ALT/);
  assert.match(summary, /F4/);
  assert.doesNotMatch(summary, /"runtimeKey": "secret"/);

  process.env.UNLIMITED_AGENT_TEST_APPROVAL = "deny";
  await writePolicy({ permissionMode: "full", approvalMode: "dangerous", approveSensitiveReads: true, allowedRoots: [tempRoot] });
  assert.equal((await authorizeToolCall({ name: "exec", args: { command: "Get-Date" }, annotations: { readOnlyHint: false } })).allowed, false);
  assert.equal((await authorizeToolCall({ name: "screenshot", args: { capture: "primary" }, annotations: { readOnlyHint: true } })).allowed, false);
  assert.equal((await authorizeToolCall({ name: "clipboard", args: { action: "get" }, annotations: { readOnlyHint: false } })).allowed, false);

  process.env.UNLIMITED_AGENT_TEST_APPROVAL = "allow";
  assert.equal((await authorizeToolCall({ name: "exec", args: { command: "Get-Date" }, annotations: { readOnlyHint: false } })).allowed, true);

  await writePolicy({ permissionMode: "full", approvalMode: "never", allowedRoots: [tempRoot], toolOverrides: { exec: "deny" } });
  assert.equal((await authorizeToolCall({ name: "exec", args: { command: "Get-Date" }, annotations: { readOnlyHint: false } })).allowed, false);

  process.stdout.write(JSON.stringify({ ok: true, cases: 19 }));
} finally {
  await fs.rm(tempRoot, { recursive: true, force: true });
  await fs.rm(outsideRoot, { recursive: true, force: true });
}
