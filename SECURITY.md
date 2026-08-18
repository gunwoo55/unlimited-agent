# Security policy

## Supported versions

Security fixes are made on the latest published release.

## Reporting a vulnerability

Do not open a public issue for credentials exposure, command-injection, authorization bypass, or remote-control vulnerabilities. Use GitHub's **Report a vulnerability** flow in the repository Security tab. Include the affected version, reproduction steps, impact, and a minimal proof of concept. Please do not access anyone else's computer or data while testing.

## Security model

- Each installation uses the owner's own private OpenAI Secure MCP Tunnel and restricted **Tunnels Read + Use** runtime credential.
- The runtime credential is encrypted with Windows DPAPI for the current user. It is never committed, embedded in the installer, or passed to tool-launched child processes.
- The bridge opens outbound HTTPS connections. It does not open an inbound listening port or firewall rule.
- Read-only, balanced, and full permission modes are available. Per-tool overrides and local approval prompts can further restrict actions.
- The default is balanced access, the Windows user profile as the only allowed root, and local approval for dangerous actions.
- The default also requires approval for screenshots, window-title enumeration, and clipboard reads.
- Tool calls are serialized while local approval is pending, preventing the agent's own synthetic input from approving another action.
- Approval dialogs show complete security-relevant arguments (with credential fields redacted) and reject oversized inline payloads.
- Balanced-mode folder checks reject reparse points and hard-linked files, pass canonical paths to handlers, and fail closed on resolution errors.
- Audit logs record tool name and decision. Approved argument values are represented by a hash rather than raw content.
- Unlimited Agent runs with the privileges of the signed-in Windows user. It cannot approve UAC secure-desktop prompts, passwords, CAPTCHAs, or MFA challenges.
- The signed-in Windows user account and other processes already running as that same user are trusted. Allowed folders constrain remote tool calls; they are not a sandbox against a separate malicious local process racing filesystem operations.

## User responsibilities

Only install Unlimited Agent on a PC whose owner has knowingly consented. A full-access configuration can read or delete files, run arbitrary commands, control the desktop, and send data over the network. Use a dedicated private tunnel, keep the runtime credential restricted, and revoke it if the device is lost or compromised.
