# Security

This page tells how to report a security problem and what ymir protects. The details of the policy and the sandbox
are in [docs/security.md](docs/security.md).

## Supported versions

Only the latest release gets security fixes.

## Report a problem

**TODO (maintainer): put the report channel here (an email address or a form) before the first public release.**

Until the channel is set:

1. When the repository has GitHub private vulnerability reporting on, use it: the Security tab, then Report a
   vulnerability.
2. Else open an issue that says only that a security problem exists. Give no details in it. Wait for contact.

In the report, say:

- the version (`ymir-server --version`) and the system;
- what an attacker can do, and what they need first (a repository the user opens, a model answer, a local account);
- the steps to reproduce it, and the mode, sandbox and provider settings.

Please do not publish the problem before a fix is out.

## What ymir protects

ymir runs a coding agent with your rights on your machine. The code and the OS enforce these protections, not the
prompt:

| Protection | What it does |
|---|---|
| Modes | `read-only`, `ask`, `auto` (default), `full`: the decision when no rule matches |
| Rules and the floor | `allow`, `ask` and `deny` rules per tool, path and command; the floor holds in every mode |
| OS sandbox | on by default: the agent's processes write only to their roots, cannot read hidden paths, and get the network that `sandbox_net` allows |
| Shared project settings | the committed project file can only make security stricter |
| Workspace trust | a working tree's `AGENTS.md`, skills, checks and wider settings load only after you trust it |
| Secret masking | known key shapes in tool results are masked before they reach the provider |
| Audit log | each refusal and each answer to a question is stored in the session |

## What ymir does not protect

- **The OS sandbox differs per system.** On Windows it only limits the process tree. On Linux without bwrap it does
  not confine. Inside another sandbox on macOS, the outer sandbox's rules apply.
- **Pattern checks are best effort.** A program can do what the command text does not show. Only the OS sandbox
  stops that.
- **Native plugin code** runs in the server process and is not confined. Install only plugins you trust.
- **Repository content steers the agent.** A hostile repository can try to make the agent do harm (prompt
  injection). Use `ask` or `read-only` for code you do not trust.
- **Secret masking** knows common key shapes only. A secret in another form reaches the provider.
- **What the provider receives**: see [docs/privacy.md](docs/privacy.md).
