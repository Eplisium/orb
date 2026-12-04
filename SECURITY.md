# Security policy

## Supported versions

Security fixes go into the latest release and `main`. Older versions don't receive patches.

## Reporting a vulnerability

**Don't open a public issue.** Report privately through GitHub's **[Report a vulnerability](https://github.com/Eplisium/orb/security/advisories/new)** form (Security → Advisories).

Please include:

- The ORB version (About ORB, or `VERSION` and the commit hash) and your macOS version.
- What an attacker could do, and what they need first (for example a malicious model response, a malicious MCP server, or local access).
- Steps to reproduce or a proof of concept. **Remove any API keys** from logs and screenshots.

Expect an acknowledgement within a week. Please give us a reasonable amount of time to release a fix before you disclose publicly.

## Scope

ORB is a local desktop app that holds OpenRouter credentials and can run tools with the user's permissions. These are especially in scope:

- Credential exposure: keys leaking into logs, preferences, errors, or requests to non-OpenRouter origins, or one key role being used for the other.
- Tool policy bypass: a model getting a tool to run when the session doesn't grant it, or when a required approval wasn't given. Report workspace-path check failures in constrained native file-tool policies, while recognizing that the checks are best-effort rather than an adversarial filesystem boundary.
- MCP: launching unapproved servers or tools, or unresolved secret references being passed to a subprocess.
- Credential-bearing requests sent to URLs that aren't `https://openrouter.ai/api/…`.
- PKCE sign-in flaws (state/origin/replay validation).

These are **by design** and not vulnerabilities by themselves:

- Full Computer Access requires confirmation and is host-wide: native file tools can access paths outside the workspace under the applicable approval rules, and shell commands aren't confined to the workspace. Access is subject to macOS permissions and privacy controls; the workspace isn't a sandbox.
- When the user enables **OP Mode**, interactive Agent runs bypass approval prompts and gain ORB self-control only in Full Computer Access. OP Mode does neither in Web Only or Workspace Files. This is an explicit caller policy, not the default for a missing approval coordinator. Test Suite project commands still prompt and are denied when its approval UI is unavailable.
- Explicitly selected Agent attachments can be read and shared as prompt text separately from tool permissions, including in Web Only and Workspace Files.
- Local MCP servers you add run as processes with your permissions; remote servers have their own trust boundaries.
- App lock is a UI privacy gate, not encryption of local data.
- Ad-hoc signed builds aren't notarized.

The interactive Agent offers Web Only, Workspace Files, and Full Computer Access. Web Only grants web, memory, and planning; Workspace Files adds native file tools for an explicitly selected existing folder, with best-effort path checks, but no terminal, MCP, computer control, media-generation path tools, or ORB self-control. Checks are not a race-resistant filesystem boundary. Full Computer Access is host-wide and requires explicit confirmation. The legacy Computer Access toggle is not migrated into the new mode: absent or invalid new settings default to Web Only, so Full Computer Access must be enabled again. Neither workspace checks nor approvals provide a shell sandbox.

See the *Security model* section of the [README](README.md#security-model) for details.
