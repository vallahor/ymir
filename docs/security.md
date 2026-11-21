# Security

## OS sandbox

Every agent process starts through one API: `server/src/sandbox/guard.zig:spawn` (on the caller's loop) or
`server/src/sandbox/guard.zig:run` (to its end on a private loop). This covers the warm shells, the cold bash,
check commands, plugin processes and the provider CLI child. The policy check runs before the start and is the
same on every system. The OS sandbox is a second boundary below it.

The sandbox is on by default in every mode. The `sandbox` setting turns it off for a session; the shared
project file may only turn it on. A profile (`server/src/sandbox/profile.zig:Profile`) holds:

- The write roots: the workspace, the session's temp folder, `/tmp`, the system temp folder and the tool
  caches below the home folder (`.cache`, `Library/Caches`, `.npm`, `.cargo`, `go/pkg`).
- Read-only trees inside the roots: in the git folder, the hooks folder, the files `config` and
  `config.worktree`, and the `config.worktree` of each linked worktree. Git runs these later, outside the sandbox, and a diff does not
  show them.
- The deny rules of the policy that name a tree (`deny file.write <tree>/**`, or one file). A glob that is
  wider (`**/.env`) stays with the policy check: a tree rule would deny more than the rule says.
- The hidden paths: the floor sets `@ymir_state` and `@secrets`. A process can neither read nor write them.
- The guarded folders: each folder and link on the way to a hidden, denied or read-only path. A process
  cannot rename or remove them, so a path cannot move away from its rule.
- The network mode (`sandbox_net`), the process limits and the environment keys.

Every path in a profile is a real path, because the kernel matches real paths. On macOS, `/var/folders/...`
is `/private/var/folders/...`.

The backends (`server/src/sandbox/guard.zig:Kind`):

| System | Backend | Confines |
|---|---|---|
| macOS | Seatbelt (`/usr/bin/sandbox-exec -p <profile>`) | writes, reads of hidden paths, the network, limits |
| Linux | bwrap (`/usr/bin/bwrap`) | writes, reads of hidden paths, a closed network, limits |
| Windows | pass-through: the command runs as it is, in a job object | limits and the process tree only |

A backend that lacks a capability says so: `server/src/sandbox/guard.zig:Guard` gives a `Status` with the
backend, its capabilities, the missing ones and the reason. The session header shows `sandbox`,
`sandbox (writes only)` or `no sandbox`. A start whose profile needs a missing capability fails with
`CapabilityMissing`, unless the caller passes that the user accepted it. On Windows this is the safe
default: an `exec` card asks first (`sandbox_windows_exec_ask`). A card that the sandbox would make
unnecessary is skipped only when the backend confines writes, so a missing boundary never skips a card.

Two cases do not confine:

- macOS inside a sandbox: Seatbelt refuses a second profile. The outer sandbox holds, and the status says
  `already inside a sandbox (its rules apply)`.
- Linux without bwrap: the status names the missing program.

bwrap has no route from the network namespace to the proxy yet. With `sandbox_net` set to `allowlist`, a
Linux process gets a closed network. This is stricter than the allowlist, so it needs no card.

The process limits come from the process layer (`server/src/process/child.zig:Limits`): `setrlimit` on POSIX
(file size, CPU seconds, processes, address space) and the job object on Windows (CPU time, active
processes, job memory).

When the sandbox refuses an operation, the command's result gets one line
(`server/src/sandbox/guard.zig:explain`). The line names the path and what refused it: the deny rule and its
layer, a read-only tree, or the writable trees. A hidden path gets no line, so its name stays private.

The tests are in `server/src/sandbox/guard.zig` and `server/src/sandbox/macos_test.zig`. The macOS tests run
the real `sandbox-exec` in a private temp folder with a private HOME, for example
"sandbox macos: python, nested bash and a link do not leave the root". Seatbelt adds about 5.5 ms to a
process start in a Debug build (7.5 ms against 2 ms).

## Network allowlist and proxy

`sandbox_net` sets the network of a sandboxed process:

| Value | Network |
|---|---|
| `off` | none |
| `localhost` | local addresses only |
| `allowlist` (default) | only the proxy, which allows the listed hosts |
| `on` | open |

The OS sandbox filters addresses and ports; it cannot filter host names. So with `allowlist`, the profile
allows only the two ports of the proxy on 127.0.0.1, and the proxy decides the host name
(`server/src/sandbox/proxy.zig:Proxy`). The proxy has an HTTP port (CONNECT, and plain `http://` requests)
and a SOCKS5 port. The sandbox layer sets `HTTP_PROXY`, `HTTPS_PROXY` and `ALL_PROXY` (and their lower-case
forms) in the process environment. `NO_PROXY` keeps local addresses off the proxy. A tool that ignores these
keys gets no network: the allowlist fails closed.

Each shell has its own token. The shell sends it as the proxy password (`ymir:<token>`). The token names the
shell for the decision and its audit row, and a process without a token cannot use the proxy.

The proxy decides each connection in this order (`server/src/sandbox/net.zig:decide`):

1. A `net` policy rule (`allow net host:port`, `deny net host:port`).
2. The allowlist.
3. The mode: in `ask` mode a host off the list gets a card; in the other modes it is refused.

A refused connection gets HTTP 403 (SOCKS5: reply 2), and the body names the host and the way to add it to
`net_allow`. A name that resolves to an internal address (loopback, private, link-local, unique local,
carrier-grade NAT, multicast) is refused, so DNS rebinding cannot reach a local service. An entry that
names an address itself reaches it.

The allowlist is the default list (`server/src/sandbox/net.zig:DEFAULT_HOSTS`) plus the `net_allow` of each
layer; the list only grows. The default list has the git hosts and the package registries of the common
languages. An entry is `host`, `host:port`, `*.host` (subdomains only, not `host` itself) or `host:*`
(every port). An entry with no port number allows ports 80 and 443.
