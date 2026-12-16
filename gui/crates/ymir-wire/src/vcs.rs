//! Git and jj for the Git panel: the commands it runs, the `Runner` that runs them, and pure
//! parsers of their output. The wire has no method for stage, unstage, commit or describe
//! (`gui/docs/reference-map.md`, section 9), so the GUI runs `git` and `jj` as child processes
//! on a worker thread, never in the frame loop.

use std::io::{Read, Write};
use std::path::Path;
use std::process::{Command as Process, Stdio};
use std::sync::Mutex;
use std::thread::JoinHandle;
use std::time::Duration;

/// The version control tool of a folder.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Vcs {
    Git,
    Jj,
}

impl Vcs {
    pub fn program(self) -> &'static str {
        match self {
            Vcs::Git => "git",
            Vcs::Jj => "jj",
        }
    }

    pub fn title(self) -> &'static str {
        match self {
            Vcs::Git => "Git",
            Vcs::Jj => "jj",
        }
    }
}

/// The jj log template: change id, commit id, bookmarks, `@`, `empty`, first line, by tabs.
pub const JJ_LOG_TEMPLATE: &str = r#"change_id.short() ++ "\t" ++ commit_id.short() ++ "\t" ++ bookmarks.map(|b| b.name()).join(",") ++ "\t" ++ if(current_working_copy, "@", "") ++ "\t" ++ if(empty, "empty", "") ++ "\t" ++ description.first_line() ++ "\n""#;

/// The `git log` format: full hash, short hash, author, relative date, subject, by tabs.
pub const GIT_LOG_FORMAT: &str = "--format=%H%x09%h%x09%an%x09%ar%x09%s";

/// The `git branch` format: `*` on the current branch, the name, the upstream, by tabs.
pub const GIT_BRANCH_FORMAT: &str = "--format=%(HEAD)%09%(refname:short)%09%(upstream:short)";

/// The `git stash list` format: the stash name, its commit hash and its message, by NUL bytes
/// (a message can hold a tab).
pub const GIT_STASH_FORMAT: &str = "--format=%gd%x00%H%x00%gs";

/// A remote operation of the toolbar.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Remote {
    Fetch,
    Pull,
    Push,
}

impl Remote {
    pub const ALL: [Remote; 3] = [Remote::Fetch, Remote::Pull, Remote::Push];

    pub fn label(self) -> &'static str {
        match self {
            Remote::Fetch => "Fetch",
            Remote::Pull => "Pull",
            Remote::Push => "Push",
        }
    }

    pub fn key(self) -> &'static str {
        match self {
            Remote::Fetch => "fetch",
            Remote::Pull => "pull",
            Remote::Push => "push",
        }
    }

    /// The status text while it runs.
    pub fn progress(self) -> &'static str {
        match self {
            Remote::Fetch => "Fetching…",
            Remote::Pull => "Pulling…",
            Remote::Push => "Pushing…",
        }
    }
}

/// What a stash action does to a stash.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StashOp {
    Pop,
    Drop,
}

impl StashOp {
    pub fn verb(self) -> &'static str {
        match self {
            StashOp::Pop => "pop",
            StashOp::Drop => "drop",
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            StashOp::Pop => "Pop",
            StashOp::Drop => "Drop",
        }
    }
}

/// Where `git apply` puts a patch.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ApplyTo {
    /// The index (`--cached`): stages or unstages a hunk.
    Index,
    /// The work tree: discards a hunk when reversed.
    WorkTree,
}

/// The reference of stash `index`: `stash@{index}`.
pub fn stash_name(index: usize) -> String {
    format!("stash@{{{index}}}")
}

/// One run of `git` or `jj`, in the root folder.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Command {
    pub vcs: Vcs,
    pub args: Vec<String>,
    /// The text written to the standard input (a patch for `git apply`).
    pub stdin: Option<String>,
}

impl Command {
    fn new(vcs: Vcs, args: &[&str]) -> Command {
        Command {
            vcs,
            args: args.iter().map(|a| (*a).to_owned()).collect(),
            stdin: None,
        }
    }

    /// The command line, for notices and tests.
    pub fn line(&self) -> String {
        let mut line = self.vcs.program().to_owned();
        for arg in &self.args {
            line.push(' ');
            line.push_str(arg);
        }
        line
    }

    pub fn git_status() -> Command {
        Command::new(
            Vcs::Git,
            &[
                "status",
                "--porcelain=v2",
                "--branch",
                "--untracked-files=all",
            ],
        )
    }

    /// The diff of the index (`staged`) or of the work tree, in the form `parse_patch` reads and
    /// `git apply` takes, whatever the user's diff settings (prefixes, textconv, external diff).
    pub fn git_diff(staged: bool) -> Command {
        let mut c = Command::new(
            Vcs::Git,
            &[
                "diff",
                "--no-color",
                "--no-ext-diff",
                "--no-textconv",
                "--src-prefix=a/",
                "--dst-prefix=b/",
            ],
        );
        if staged {
            c.args.push("--cached".into());
        }
        c
    }

    /// `--literal-pathspecs`: a path is a file name, never a glob or a pathspec magic.
    pub fn git_stage(path: &str) -> Command {
        Command::new(Vcs::Git, &["--literal-pathspecs", "add", "--", path])
    }

    /// Takes `paths` out of the index: back to `HEAD` (a rename gives both of its paths, so the
    /// old path comes back), or out of the index when the branch has no commit yet (`unborn`).
    pub fn git_unstage(paths: &[&str], unborn: bool) -> Command {
        let args: &[&str] = if unborn {
            &[
                "--literal-pathspecs",
                "rm",
                "--cached",
                "-f",
                "--quiet",
                "--",
            ]
        } else {
            &["--literal-pathspecs", "restore", "--staged", "--"]
        };
        let mut c = Command::new(Vcs::Git, args);
        c.args.extend(paths.iter().map(|p| (*p).to_owned()));
        c
    }

    /// Applies `patch` to the index or the work tree, or takes it out when `reverse`.
    pub fn git_apply(patch: &str, to: ApplyTo, reverse: bool) -> Command {
        let mut c = Command::new(Vcs::Git, &["apply"]);
        if to == ApplyTo::Index {
            c.args.push("--cached".into());
        }
        if reverse {
            c.args.push("--reverse".into());
        }
        c.args.push("-".into());
        c.stdin = Some(patch.to_owned());
        c
    }

    pub fn git_commit(message: &str) -> Command {
        Command::new(Vcs::Git, &["commit", "-m", message])
    }

    pub fn jj_status() -> Command {
        Command::new(Vcs::Jj, &["status", "--color=never"])
    }

    pub fn jj_log() -> Command {
        Command::new(
            Vcs::Jj,
            &[
                "log",
                "--no-graph",
                "--color=never",
                "-r",
                "ancestors(@, 20)",
                "-T",
                JJ_LOG_TEMPLATE,
            ],
        )
    }

    pub fn jj_diff() -> Command {
        Command::new(Vcs::Jj, &["diff", "--git", "--color=never"])
    }

    /// `--message=` keeps a message that starts with `-` from reading as a flag.
    pub fn jj_describe(message: &str) -> Command {
        Command::new(Vcs::Jj, &["describe", &format!("--message={message}")])
    }

    pub fn jj_new() -> Command {
        Command::new(Vcs::Jj, &["new"])
    }

    /// The last commits of `HEAD`, in the form `parse_git_log` reads.
    pub fn git_log() -> Command {
        Command::new(
            Vcs::Git,
            &["log", "--no-color", "-n", "100", GIT_LOG_FORMAT],
        )
    }

    /// The local branches, in the form `parse_branches` reads.
    pub fn git_branches() -> Command {
        Command::new(Vcs::Git, &["branch", "--no-color", GIT_BRANCH_FORMAT])
    }

    /// The stashes, in the form `parse_stash_list` reads.
    pub fn git_stash_list() -> Command {
        Command::new(Vcs::Git, &["stash", "list", GIT_STASH_FORMAT])
    }

    /// The commit hash of stash `index`; fails when there is no such stash.
    pub fn git_stash_hash(index: usize) -> Command {
        Command::new(
            Vcs::Git,
            &["rev-parse", "--verify", "--quiet", &stash_name(index)],
        )
    }

    /// Puts the work tree of `paths` back to the index, or back to `HEAD` (index and work tree)
    /// when `staged`. A staged rename gives both of its paths: the new path goes, the old path
    /// comes back.
    pub fn git_discard(paths: &[&str], staged: bool) -> Command {
        let args: &[&str] = if staged {
            &[
                "--literal-pathspecs",
                "restore",
                "--staged",
                "--worktree",
                "--",
            ]
        } else {
            &["--literal-pathspecs", "restore", "--worktree", "--"]
        };
        let mut c = Command::new(Vcs::Git, args);
        c.args.extend(paths.iter().map(|p| (*p).to_owned()));
        c
    }

    /// Removes the untracked file `path`.
    pub fn git_clean(path: &str) -> Command {
        Command::new(
            Vcs::Git,
            &["--literal-pathspecs", "clean", "-f", "--", path],
        )
    }

    /// Stashes the changes; `--message=` keeps a message that starts with `-` from reading as a
    /// flag.
    pub fn git_stash_push(message: &str) -> Command {
        let mut c = Command::new(Vcs::Git, &["stash", "push"]);
        if !message.is_empty() {
            c.args.push(format!("--message={message}"));
        }
        c
    }

    /// Pops (applies and drops) or drops stash `index`. The name `stash@{N}` comes from a number,
    /// so it never starts with `-`.
    pub fn git_stash(op: StashOp, index: usize) -> Command {
        Command::new(Vcs::Git, &["stash", op.verb(), &stash_name(index)])
    }

    /// Checks out `hash` as a detached `HEAD`. `--end-of-options` (git 2.24) keeps a ref that
    /// starts with `-` from reading as an option, here and in the two commands below.
    pub fn git_checkout(hash: &str) -> Command {
        Command::new(Vcs::Git, &["switch", "--detach", "--end-of-options", hash])
    }

    /// A new commit that undoes `hash`.
    pub fn git_revert(hash: &str) -> Command {
        Command::new(Vcs::Git, &["revert", "--no-edit", "--end-of-options", hash])
    }

    pub fn git_switch(branch: &str) -> Command {
        Command::new(Vcs::Git, &["switch", "--end-of-options", branch])
    }

    /// `--create=` keeps a name that starts with `-` from reading as a flag.
    pub fn git_create_branch(name: &str) -> Command {
        Command::new(Vcs::Git, &["switch", &format!("--create={name}")])
    }

    /// Fetch, pull or push: `git`, or `jj git`. jj has no pull: `None`.
    pub fn remote(vcs: Vcs, remote: Remote) -> Option<Command> {
        let args: &[&str] = match (vcs, remote) {
            (Vcs::Git, Remote::Fetch) => &["fetch", "--prune"],
            (Vcs::Git, Remote::Pull) => &["pull", "--ff-only"],
            (Vcs::Git, Remote::Push) => &["push"],
            (Vcs::Jj, Remote::Fetch) => &["git", "fetch"],
            (Vcs::Jj, Remote::Push) => &["git", "push"],
            (Vcs::Jj, Remote::Pull) => return None,
        };
        Some(Command::new(vcs, args))
    }
}

/// What a command printed, and whether it exited with success.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Output {
    pub success: bool,
    pub stdout: String,
    pub stderr: String,
    /// The standard output was not UTF-8: `stdout` has U+FFFD in place of the bad bytes.
    pub lossy: bool,
}

impl Output {
    pub fn ok(stdout: &str) -> Output {
        Output {
            success: true,
            stdout: stdout.to_owned(),
            ..Output::default()
        }
    }

    pub fn failed(stderr: &str) -> Output {
        Output {
            stderr: stderr.to_owned(),
            ..Output::default()
        }
    }

    /// The output of a success, or the error text of a failure.
    pub fn check(self, command: &Command) -> Result<Output, String> {
        if self.success {
            return Ok(self);
        }
        let error = self.stderr.trim();
        Err(if error.is_empty() {
            format!("{} failed", command.line())
        } else {
            error.to_owned()
        })
    }

    /// The standard output, or the error text of a failure.
    pub fn into_result(self, command: &Command) -> Result<String, String> {
        self.check(command).map(|out| out.stdout)
    }
}

/// Runs the commands of the panel. The app uses `ProcessRunner`; tests and scenes `FakeRunner`.
pub trait Runner: Send + Sync {
    fn run(&self, root: &Path, command: &Command) -> Output;

    /// jj when the root holds a `.jj` folder, else Git.
    fn vcs(&self, root: &Path) -> Vcs {
        if root.join(".jj").is_dir() {
            Vcs::Jj
        } else {
            Vcs::Git
        }
    }
}

/// How long a command may run before the runner stops it (a hook or a signing prompt that
/// waits), in steps of `WAIT_STEP`.
const WAIT_STEPS: u32 = 6000;
const WAIT_STEP: Duration = Duration::from_millis(20);

/// Runs `git` and `jj` as child processes. Call it on a worker thread: it blocks, for at most
/// two minutes.
pub struct ProcessRunner;

/// Reads all of `from` on its own thread, so a full pipe never stops the child.
fn drain(from: Option<impl Read + Send + 'static>) -> JoinHandle<Vec<u8>> {
    std::thread::spawn(move || {
        let mut bytes = Vec::new();
        if let Some(mut from) = from {
            // A read error keeps what was read.
            let _read = from.read_to_end(&mut bytes);
        }
        bytes
    })
}

impl Runner for ProcessRunner {
    fn run(&self, root: &Path, command: &Command) -> Output {
        run_process(root, command, WAIT_STEPS)
    }
}

/// The ssh settings of a child: ssh asks a passphrase or a host-key question through
/// `SSH_ASKPASS` (OpenSSH 8.4), never on the terminal, so the question fails at once and does not
/// wait for the timeout. A user's own `SSH_ASKPASS` (a GUI prompt) and `SSH_ASKPASS_REQUIRE` stay.
fn ssh_prompt_env(is_set: impl Fn(&str) -> bool) -> Vec<(&'static str, &'static str)> {
    if is_set("SSH_ASKPASS_REQUIRE") {
        return Vec::new();
    }
    let mut env = vec![("SSH_ASKPASS_REQUIRE", "force")];
    if !is_set("SSH_ASKPASS") {
        env.push(("SSH_ASKPASS", "false"));
    }
    env
}

/// Runs `command` for at most `steps` of `WAIT_STEP`.
fn run_process(root: &Path, command: &Command, steps: u32) -> Output {
    let mut process = Process::new(command.vcs.program());
    process
        .args(&command.args)
        .current_dir(root)
        .env("GIT_TERMINAL_PROMPT", "0")
        .envs(ssh_prompt_env(|name| std::env::var_os(name).is_some()))
        .stdin(if command.stdin.is_some() {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = match process.spawn() {
        Ok(child) => child,
        Err(error) => {
            return Output::failed(&format!("cannot run {}: {error}", command.line()));
        }
    };
    let stdin = child.stdin.take();
    let text = command.stdin.clone();
    let writer = std::thread::spawn(move || {
        if let (Some(text), Some(mut stdin)) = (text, stdin) {
            // A child that exits early closes the pipe; its status tells the error.
            let _written = stdin.write_all(text.as_bytes());
        }
    });
    let (stdout, stderr) = (drain(child.stdout.take()), drain(child.stderr.take()));
    let mut failure = None;
    for _ in 0..steps {
        match child.try_wait() {
            Ok(Some(done)) => {
                let _wrote = writer.join();
                let (stdout, stderr) = (
                    stdout.join().unwrap_or_default(),
                    stderr.join().unwrap_or_default(),
                );
                let (stdout, lossy) = match String::from_utf8(stdout) {
                    Ok(text) => (text, false),
                    Err(error) => (String::from_utf8_lossy(error.as_bytes()).into_owned(), true),
                };
                return Output {
                    success: done.success(),
                    stdout,
                    stderr: String::from_utf8_lossy(&stderr).into_owned(),
                    lossy,
                };
            }
            Ok(None) => std::thread::sleep(WAIT_STEP),
            Err(error) => {
                failure = Some(format!("cannot run {}: {error}", command.line()));
                break;
            }
        }
    }
    // Kill and reap the child. A hook or a gpg it started can keep the pipes open, so the
    // reader and writer threads are not joined: they end when the last holder closes the pipes.
    let _killed = child.kill();
    let _reaped = child.wait();
    Output::failed(&failure.unwrap_or_else(|| {
        format!(
            "{} took longer than {} s and was stopped",
            command.line(),
            (WAIT_STEP * steps).as_secs_f32()
        )
    }))
}

/// A runner with fixed answers that keeps each command it gets.
pub struct FakeRunner {
    vcs: Vcs,
    /// A command whose tool and first arguments match takes the answer.
    answers: Vec<(Vcs, Vec<String>, Output)>,
    commands: Mutex<Vec<Command>>,
}

impl FakeRunner {
    pub fn new(vcs: Vcs) -> FakeRunner {
        FakeRunner {
            vcs,
            answers: Vec::new(),
            commands: Mutex::new(Vec::new()),
        }
    }

    /// Answers the commands of `vcs` that start with `prefix`; the first match wins. Other
    /// commands succeed with no output.
    pub fn answer(mut self, vcs: Vcs, prefix: &[impl AsRef<str>], output: Output) -> FakeRunner {
        let prefix = prefix.iter().map(|a| a.as_ref().to_owned()).collect();
        self.answers.push((vcs, prefix, output));
        self
    }

    /// The commands it ran, in order.
    pub fn commands(&self) -> Vec<Command> {
        self.commands.lock().map(|c| c.clone()).unwrap_or_default()
    }
}

impl Runner for FakeRunner {
    fn run(&self, _: &Path, command: &Command) -> Output {
        if let Ok(mut commands) = self.commands.lock() {
            commands.push(command.clone());
        }
        self.answers
            .iter()
            .find(|(vcs, prefix, _)| *vcs == command.vcs && command.args.starts_with(prefix))
            .map_or_else(|| Output::ok(""), |(_, _, output)| output.clone())
    }

    fn vcs(&self, _: &Path) -> Vcs {
        self.vcs
    }
}

/// How a file changed, from a status letter.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Change {
    Modified,
    TypeChanged,
    Added,
    Deleted,
    Renamed,
    Copied,
    Unmerged,
}

impl Change {
    /// The change of a status letter; `None` for `.` (no change) and unknown letters.
    pub fn from_letter(letter: char) -> Option<Change> {
        Some(match letter {
            'M' => Change::Modified,
            'T' => Change::TypeChanged,
            'A' => Change::Added,
            'D' => Change::Deleted,
            'R' => Change::Renamed,
            'C' => Change::Copied,
            'U' => Change::Unmerged,
            _ => return None,
        })
    }

    pub fn letter(self) -> char {
        match self {
            Change::Modified => 'M',
            Change::TypeChanged => 'T',
            Change::Added => 'A',
            Change::Deleted => 'D',
            Change::Renamed => 'R',
            Change::Copied => 'C',
            Change::Unmerged => 'U',
        }
    }
}

/// A tracked file with changes: in the index (`staged`), in the work tree (`unstaged`), or both.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StatusEntry {
    pub path: String,
    /// The path before a rename or copy.
    pub orig_path: Option<String>,
    pub staged: Option<Change>,
    pub unstaged: Option<Change>,
}

/// `git status --porcelain=v2 --branch`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GitStatus {
    /// `None` when the head is detached.
    pub branch: Option<String>,
    pub oid: Option<String>,
    pub upstream: Option<String>,
    pub ahead: u32,
    pub behind: u32,
    pub entries: Vec<StatusEntry>,
    pub untracked: Vec<String>,
}

impl GitStatus {
    pub fn staged(&self) -> impl Iterator<Item = (&StatusEntry, Change)> {
        self.entries.iter().filter_map(|e| e.staged.map(|c| (e, c)))
    }

    pub fn unstaged(&self) -> impl Iterator<Item = (&StatusEntry, Change)> {
        self.entries
            .iter()
            .filter_map(|e| e.unstaged.map(|c| (e, c)))
    }
}

/// Reads `git status --porcelain=v2 --branch`; skips lines it does not know.
pub fn parse_git_status(text: &str) -> GitStatus {
    let mut status = GitStatus::default();
    for line in text.lines() {
        if let Some(header) = line.strip_prefix("# ") {
            let (name, value) = header.split_once(' ').unwrap_or((header, ""));
            match name {
                "branch.oid" if value != "(initial)" => status.oid = Some(value.to_owned()),
                "branch.head" if value != "(detached)" => status.branch = Some(value.to_owned()),
                "branch.upstream" => status.upstream = Some(value.to_owned()),
                "branch.ab" => {
                    for part in value.split_whitespace() {
                        if let Some(n) = part.strip_prefix('+') {
                            status.ahead = n.parse().unwrap_or(0);
                        } else if let Some(n) = part.strip_prefix('-') {
                            status.behind = n.parse().unwrap_or(0);
                        }
                    }
                }
                _ => {}
            }
            continue;
        }
        let Some((kind, rest)) = line.split_once(' ') else {
            continue;
        };
        match kind {
            "?" => status.untracked.push(unquote(rest)),
            "1" | "2" | "u" => {
                let fields = match kind {
                    "1" => 8,
                    "2" => 9,
                    _ => 10,
                };
                let parts: Vec<&str> = rest.splitn(fields, ' ').collect();
                let (Some(xy), Some(paths)) = (parts.first(), parts.get(fields - 1)) else {
                    continue;
                };
                let mut letters = xy.chars();
                let (x, y) = (letters.next().unwrap_or('.'), letters.next().unwrap_or('.'));
                let (path, orig_path) = match paths.split_once('\t') {
                    Some((path, orig)) if kind == "2" => (unquote(path), Some(unquote(orig))),
                    _ => (unquote(paths), None),
                };
                let (staged, unstaged) = if kind == "u" {
                    (None, Some(Change::Unmerged))
                } else {
                    (Change::from_letter(x), Change::from_letter(y))
                };
                status.entries.push(StatusEntry {
                    path,
                    orig_path,
                    staged,
                    unstaged,
                });
            }
            _ => {}
        }
    }
    status
}

/// A path as Git prints it: in C-style quotes when it holds special bytes.
pub fn unquote(text: &str) -> String {
    let Some(inner) = text.strip_prefix('"').and_then(|t| t.strip_suffix('"')) else {
        return text.to_owned();
    };
    let mut bytes = Vec::with_capacity(inner.len());
    let mut it = inner.bytes().peekable();
    while let Some(b) = it.next() {
        if b != b'\\' {
            bytes.push(b);
            continue;
        }
        match it.next() {
            Some(b'n') => bytes.push(b'\n'),
            Some(b't') => bytes.push(b'\t'),
            Some(b'r') => bytes.push(b'\r'),
            Some(b'a') => bytes.push(0x07),
            Some(b'b') => bytes.push(0x08),
            Some(b'f') => bytes.push(0x0C),
            Some(b'v') => bytes.push(0x0B),
            Some(d @ b'0'..=b'7') => {
                let mut value = u32::from(d - b'0');
                for _ in 0..2 {
                    match it.peek() {
                        Some(&o @ b'0'..=b'7') => {
                            value = value * 8 + u32::from(o - b'0');
                            it.next();
                        }
                        _ => break,
                    }
                }
                bytes.push(u8::try_from(value).unwrap_or(b'?'));
            }
            Some(other) => bytes.push(other),
            None => {}
        }
    }
    String::from_utf8_lossy(&bytes).into_owned()
}

/// The patch of one file of a `git diff`: its header lines and its hunks, each with its `@@` line.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FilePatch {
    pub path: String,
    pub header: String,
    pub hunks: Vec<String>,
    /// The `--- ` and `+++ ` names as printed (`a/x`, `"b/x y"`, `/dev/null`).
    pub old_name: Option<String>,
    pub new_name: Option<String>,
    /// The `new file mode` or `deleted file mode` line.
    pub create_line: Option<String>,
    /// False when the output was not UTF-8 and this file's text lost bytes: its hunks cannot be
    /// applied.
    pub exact: bool,
}

const DEV_NULL: &str = "/dev/null";

/// A `--- `/`+++ ` name without its `a/` or `b/` prefix; a quoted name keeps its quote.
fn strip_side(name: &str) -> Option<String> {
    if let Some(rest) = name.strip_prefix('"') {
        let rest = rest
            .strip_prefix("a/")
            .or_else(|| rest.strip_prefix("b/"))?;
        return Some(format!("\"{rest}"));
    }
    name.strip_prefix("a/")
        .or_else(|| name.strip_prefix("b/"))
        .map(str::to_owned)
}

/// `path` (from `strip_side`) with the side prefix `side`.
fn with_side(side: &str, path: &str) -> String {
    match path.strip_prefix('"') {
        Some(rest) => format!("\"{side}{rest}"),
        None => format!("{side}{path}"),
    }
}

impl FilePatch {
    /// The whole patch of the file.
    pub fn text(&self) -> String {
        let mut text = self.header.clone();
        for hunk in &self.hunks {
            text.push_str(hunk);
        }
        text
    }

    /// A patch of hunk `index` alone, for `git apply --cached`. The header is a plain change of
    /// the new path: no rename, copy or mode lines go with a hunk, so applying it (or its reverse)
    /// changes only the lines of the hunk. A new or deleted file keeps its create line. `None`
    /// for a file whose text lost bytes.
    pub fn hunk_patch(&self, index: usize) -> Option<String> {
        if !self.exact {
            return None;
        }
        let hunk = self.hunks.get(index)?;
        let (old, new) = (self.old_name.as_deref()?, self.new_name.as_deref()?);
        let target = if new == DEV_NULL { old } else { new };
        let path = strip_side(target)?;
        let (a, b) = (with_side("a/", &path), with_side("b/", &path));
        let old_out = if old == DEV_NULL {
            DEV_NULL
        } else {
            a.as_str()
        };
        let new_out = if new == DEV_NULL {
            DEV_NULL
        } else {
            b.as_str()
        };
        let create = self.create_line.as_deref().unwrap_or("");
        Some(format!(
            "diff --git {a} {b}\n{create}--- {old_out}\n+++ {new_out}\n{hunk}"
        ))
    }

    /// The `@@` line of hunk `index`.
    pub fn hunk_title(&self, index: usize) -> Option<&str> {
        self.hunks.get(index).and_then(|h| h.lines().next())
    }
}

/// Splits a `git diff` (or `jj diff --git`) into files and hunks; the text stays byte for byte.
/// A combined diff (`diff --cc`, an unmerged file) is skipped up to the next `diff --git`.
pub fn parse_patch(text: &str) -> Vec<FilePatch> {
    let mut files: Vec<FilePatch> = Vec::new();
    let mut skip = false;
    for line in text.split_inclusive('\n') {
        if let Some(rest) = line.strip_prefix("diff --git ") {
            skip = false;
            files.push(FilePatch {
                path: git_header_path(rest.trim_end_matches(['\n', '\r'])),
                header: line.to_owned(),
                hunks: Vec::new(),
                old_name: None,
                new_name: None,
                create_line: None,
                exact: true,
            });
            continue;
        }
        if line.starts_with("diff ") {
            skip = true;
        }
        if skip {
            continue;
        }
        // `git diff --cached` prints this line for an unmerged file, outside any patch.
        if line.starts_with("* Unmerged path ") {
            continue;
        }
        let Some(file) = files.last_mut() else {
            continue;
        };
        if line.starts_with("@@ ") {
            file.hunks.push(line.to_owned());
        } else if let Some(hunk) = file.hunks.last_mut() {
            hunk.push_str(line);
        } else {
            file.header.push_str(line);
            let name = line.trim_end_matches(['\n', '\r']);
            // Git ends a `---`/`+++` name that holds a space with one TAB (for GNU patch).
            let side = |n: &str| n.strip_suffix('\t').unwrap_or(n).to_owned();
            if let Some(old) = name.strip_prefix("--- ") {
                file.old_name = Some(side(old));
            } else if let Some(new) = name.strip_prefix("+++ ") {
                let new = side(new);
                if let Some(path) = strip_side(&new) {
                    file.path = unquote(&path);
                }
                file.new_name = Some(new);
            } else if name.starts_with("new file mode ") || name.starts_with("deleted file mode ") {
                file.create_line = Some(format!("{name}\n"));
            }
        }
    }
    files
}

/// `parse_patch` of a command's output; when the output was not UTF-8, the files whose text lost
/// bytes are not `exact`.
pub fn parse_patch_output(output: &Output) -> Vec<FilePatch> {
    let mut files = parse_patch(&output.stdout);
    if output.lossy {
        for file in &mut files {
            file.exact = !file.text().contains(char::REPLACEMENT_CHARACTER);
        }
    }
    files
}

/// The new path of a `diff --git a/X b/Y` line (its part after `diff --git `).
fn git_header_path(rest: &str) -> String {
    if rest.starts_with('"') {
        if let Some(at) = rest.rfind(" \"b/") {
            return unquote(&format!("\"{}", &rest[at + 4..]));
        }
        if let Some(at) = rest.rfind(" b/") {
            return rest[at + 3..].to_owned();
        }
    }
    // The same path on both sides: each side takes half of the text around the middle space.
    let half = rest.len().saturating_sub(1) / 2;
    if let (Some(a), Some(b)) = (rest.get(..half), rest.get(half + 1..))
        && let (Some(a), Some(b)) = (a.strip_prefix("a/"), b.strip_prefix("b/"))
        && a == b
    {
        return b.to_owned();
    }
    rest.rfind(" b/")
        .map_or_else(|| rest.to_owned(), |at| rest[at + 3..].to_owned())
}

/// A file of the jj working copy change.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct JjFile {
    pub change: Change,
    pub path: String,
}

/// A revision line of `jj status`: `kxqyzpwn 3f1c2a7b main | Add the parser`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct JjRevision {
    pub change_id: String,
    pub commit_id: String,
    /// The bookmarks and the description, as jj prints them.
    pub summary: String,
}

/// `jj status`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct JjStatus {
    pub files: Vec<JjFile>,
    pub working_copy: Option<JjRevision>,
    pub parents: Vec<JjRevision>,
    pub conflicts: bool,
}

/// Reads `jj status`; skips lines it does not know.
pub fn parse_jj_status(text: &str) -> JjStatus {
    let mut status = JjStatus::default();
    let mut in_changes = false;
    for line in text.lines() {
        if line.starts_with("Working copy changes:") {
            in_changes = true;
            continue;
        }
        if line.contains("unresolved conflicts") {
            status.conflicts = true;
        }
        let revision = |line: &str| {
            let (_, rest) = line.split_once(": ")?;
            let mut words = rest.trim().splitn(3, ' ');
            Some(JjRevision {
                change_id: words.next()?.to_owned(),
                commit_id: words.next().unwrap_or("").to_owned(),
                summary: words.next().unwrap_or("").to_owned(),
            })
        };
        if line.starts_with("Working copy") {
            in_changes = false;
            status.working_copy = revision(line);
            continue;
        }
        if line.starts_with("Parent commit") {
            in_changes = false;
            status.parents.extend(revision(line));
            continue;
        }
        if in_changes {
            let mut chars = line.chars();
            match (chars.next().and_then(Change::from_letter), chars.next()) {
                (Some(change), Some(' ')) => status.files.push(JjFile {
                    change,
                    path: line[2..].to_owned(),
                }),
                _ => in_changes = false,
            }
        }
    }
    status
}

/// A change of `jj log` with `JJ_LOG_TEMPLATE`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct JjLogEntry {
    pub change_id: String,
    pub commit_id: String,
    pub bookmarks: Vec<String>,
    pub working_copy: bool,
    pub empty: bool,
    pub description: String,
}

/// Reads `jj log -T JJ_LOG_TEMPLATE`; skips lines without the six fields.
pub fn parse_jj_log(text: &str) -> Vec<JjLogEntry> {
    text.lines()
        .filter_map(|line| {
            let f: Vec<&str> = line.splitn(6, '\t').collect();
            let [change_id, commit_id, bookmarks, at, empty, description] = f.as_slice() else {
                return None;
            };
            Some(JjLogEntry {
                change_id: (*change_id).to_owned(),
                commit_id: (*commit_id).to_owned(),
                bookmarks: bookmarks
                    .split(',')
                    .filter(|b| !b.is_empty())
                    .map(str::to_owned)
                    .collect(),
                working_copy: *at == "@",
                empty: *empty == "empty",
                description: (*description).to_owned(),
            })
        })
        .collect()
}
/// A commit of `git log` with `GIT_LOG_FORMAT`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GitCommit {
    pub hash: String,
    pub short: String,
    pub author: String,
    /// The relative date (`2 hours ago`).
    pub date: String,
    pub subject: String,
}

/// Reads `git log` with `GIT_LOG_FORMAT`; skips lines without the five fields.
pub fn parse_git_log(text: &str) -> Vec<GitCommit> {
    text.lines()
        .filter_map(|line| {
            let f: Vec<&str> = line.splitn(5, '\t').collect();
            let [hash, short, author, date, subject] = f.as_slice() else {
                return None;
            };
            Some(GitCommit {
                hash: (*hash).to_owned(),
                short: (*short).to_owned(),
                author: (*author).to_owned(),
                date: (*date).to_owned(),
                subject: (*subject).to_owned(),
            })
        })
        .collect()
}

/// A local branch of `git branch` with `GIT_BRANCH_FORMAT`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Branch {
    pub name: String,
    /// The branch of `HEAD`.
    pub current: bool,
    pub upstream: Option<String>,
}

/// Reads `git branch` with `GIT_BRANCH_FORMAT`; skips a detached `HEAD` line (`(HEAD detached
/// at …)`) and lines without the three fields.
pub fn parse_branches(text: &str) -> Vec<Branch> {
    text.lines()
        .filter_map(|line| {
            let f: Vec<&str> = line.splitn(3, '\t').collect();
            let [head, name, upstream] = f.as_slice() else {
                return None;
            };
            if name.is_empty() || name.starts_with('(') {
                return None;
            }
            Some(Branch {
                name: (*name).to_owned(),
                current: *head == "*",
                upstream: (!upstream.is_empty()).then(|| (*upstream).to_owned()),
            })
        })
        .collect()
}

/// A stash of `git stash list` with `GIT_STASH_FORMAT`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct StashEntry {
    /// `N` of `stash@{N}`.
    pub index: usize,
    /// The stash commit: a pop or drop checks that `stash@{N}` still names it.
    pub hash: String,
    pub message: String,
}

/// Reads `git stash list` with `GIT_STASH_FORMAT`; skips lines without a `stash@{N}` name and a
/// hash.
pub fn parse_stash_list(text: &str) -> Vec<StashEntry> {
    text.lines()
        .filter_map(|line| {
            let mut fields = line.splitn(3, '\0');
            let (name, hash, message) = (fields.next()?, fields.next()?, fields.next()?);
            let index = name
                .strip_prefix("stash@{")?
                .strip_suffix('}')?
                .parse()
                .ok()?;
            (!hash.is_empty()).then(|| StashEntry {
                index,
                hash: hash.to_owned(),
                message: message.to_owned(),
            })
        })
        .collect()
}

/// The outputs of the scenes and tests: a Git repo with staged, unstaged and untracked files, and
/// a jj repo with a working copy change.
pub mod fixtures {
    use super::{Command, FakeRunner, Output, Vcs};

    pub const GIT_STATUS: &str = "# branch.oid 1a2b3c4d5e6f\n\
# branch.head main\n\
# branch.upstream origin/main\n\
# branch.ab +2 -1\n\
1 M. N... 100644 100644 100644 aaaa bbbb README.md\n\
1 .M N... 100644 100644 100644 cccc cccc src/lib.rs\n\
2 R. N... 100644 100644 100644 dddd dddd R100 src/new name.rs\tsrc/old.rs\n\
? notes.txt\n";

    pub const GIT_UNSTAGED: &str = r#"diff --git a/src/lib.rs b/src/lib.rs
index 1111111..2222222 100644
--- a/src/lib.rs
+++ b/src/lib.rs
@@ -1,4 +1,4 @@
 //! The parser.
-pub fn parse() {}
+pub fn parse() -> bool { true }
 
 pub fn lex() {}
@@ -20,3 +20,4 @@ fn helpers() {
 fn a() {}
 fn b() {}
+fn c() {}
 fn d() {}
"#;

    pub const GIT_STAGED: &str = r#"diff --git a/README.md b/README.md
index 3333333..4444444 100644
--- a/README.md
+++ b/README.md
@@ -1,2 +1,3 @@
 # Demo
+
 A demo.
"#;

    pub const JJ_STATUS: &str = "Working copy changes:\n\
M src/lib.rs\n\
A src/new.rs\n\
Working copy  (@) : kxqyzpwn 3f1c2a7b (no description set)\n\
Parent commit (@-): qpvuntsm 9b8e1d2c main | Add the parser\n";

    pub const JJ_LOG: &str = "kxqyzpwn\t3f1c2a7b\t\t@\t\t\n\
qpvuntsm\t9b8e1d2c\tmain\t\t\tAdd the parser\n\
zzzzzzzz\t00000000\t\t\tempty\t\n";

    pub const JJ_DIFF: &str = r#"diff --git a/src/lib.rs b/src/lib.rs
index 1111111..2222222 100644
--- a/src/lib.rs
+++ b/src/lib.rs
@@ -1,2 +1,2 @@
 //! The parser.
-pub fn parse() {}
+pub fn parse() -> bool { true }
diff --git a/src/new.rs b/src/new.rs
new file mode 100644
index 0000000..5555555
--- /dev/null
+++ b/src/new.rs
@@ -0,0 +1 @@
+pub fn new() {}
"#;

    pub const GIT_LOG: &str = "1a2b3c4d5e6f708192a3b4c5d6e7f8091a2b3c4d\t1a2b3c4\tAda\t2 hours ago\tFix the parser\tand the lexer\n\
9f8e7d6c5b4a39281706f5e4d3c2b1a098765432\t9f8e7d6\tGrace\t3 days ago\tAdd the parser\n";

    pub const GIT_BRANCHES: &str = "*\tmain\torigin/main\n \tfeature/lexer\t\n";

    pub const GIT_STASHES: &str = "stash@{0}\x005a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a\x00WIP on main: 1a2b3c4 Fix the parser\n\
stash@{1}\x006b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b\x00On main: try a fix\n";

    /// A Git repo with the outputs above.
    pub fn git_runner() -> FakeRunner {
        FakeRunner::new(Vcs::Git)
            .answer(Vcs::Git, &["status"], Output::ok(GIT_STATUS))
            .answer(
                Vcs::Git,
                &Command::git_diff(true).args,
                Output::ok(GIT_STAGED),
            )
            .answer(Vcs::Git, &["diff"], Output::ok(GIT_UNSTAGED))
            .answer(Vcs::Git, &["log"], Output::ok(GIT_LOG))
            .answer(Vcs::Git, &["branch"], Output::ok(GIT_BRANCHES))
            .answer(Vcs::Git, &["stash", "list"], Output::ok(GIT_STASHES))
    }

    /// A jj repo with the outputs above.
    pub fn jj_runner() -> FakeRunner {
        FakeRunner::new(Vcs::Jj)
            .answer(Vcs::Jj, &["status"], Output::ok(JJ_STATUS))
            .answer(Vcs::Jj, &["log"], Output::ok(JJ_LOG))
            .answer(Vcs::Jj, &["diff"], Output::ok(JJ_DIFF))
    }
}

#[cfg(test)]
mod tests {
    use super::fixtures::*;
    use super::*;

    #[test]
    fn git_status_reads_the_branch_and_the_three_lists() {
        let s = parse_git_status(GIT_STATUS);
        assert_eq!(s.branch.as_deref(), Some("main"));
        assert_eq!(s.upstream.as_deref(), Some("origin/main"));
        assert_eq!((s.ahead, s.behind), (2, 1));
        let staged: Vec<_> = s.staged().map(|(e, c)| (e.path.as_str(), c)).collect();
        assert_eq!(
            staged,
            vec![
                ("README.md", Change::Modified),
                ("src/new name.rs", Change::Renamed)
            ]
        );
        assert_eq!(s.entries[2].orig_path.as_deref(), Some("src/old.rs"));
        let unstaged: Vec<_> = s.unstaged().map(|(e, _)| e.path.as_str()).collect();
        assert_eq!(unstaged, vec!["src/lib.rs"]);
        assert_eq!(s.untracked, vec!["notes.txt"]);
    }

    #[test]
    fn a_detached_head_and_a_conflict_read() {
        let s = parse_git_status(
            "# branch.oid abc\n# branch.head (detached)\nu UU N... 1 1 1 1 h1 h2 h3 a b.txt\n",
        );
        assert_eq!(s.branch, None);
        assert_eq!(s.oid.as_deref(), Some("abc"));
        assert_eq!(s.entries[0].path, "a b.txt");
        assert_eq!(s.entries[0].unstaged, Some(Change::Unmerged));
    }

    #[test]
    fn quoted_paths_unquote() {
        assert_eq!(unquote(r#""caf\303\251 \"x\".txt""#), "café \"x\".txt");
        assert_eq!(unquote("plain.txt"), "plain.txt");
    }

    #[test]
    fn a_diff_splits_into_files_and_hunks_byte_for_byte() {
        let files = parse_patch(GIT_UNSTAGED);
        assert_eq!(files.len(), 1);
        assert_eq!(files[0].path, "src/lib.rs");
        assert_eq!(files[0].hunks.len(), 2);
        assert_eq!(files[0].text(), GIT_UNSTAGED);
        assert_eq!(
            files[0].hunk_title(1),
            Some("@@ -20,3 +20,4 @@ fn helpers() {")
        );
        let patch = files[0].hunk_patch(1).unwrap();
        assert!(patch.starts_with("diff --git a/src/lib.rs b/src/lib.rs\n"));
        assert!(patch.ends_with("+fn c() {}\n fn d() {}\n"));
        assert!(!patch.contains("-pub fn parse"));
        let jj = parse_patch(JJ_DIFF);
        let paths: Vec<_> = jj.iter().map(|f| f.path.as_str()).collect();
        assert_eq!(paths, vec!["src/lib.rs", "src/new.rs"]);
    }

    #[test]
    fn a_file_with_spaces_takes_its_path_from_the_header() {
        let files =
            parse_patch("diff --git a/a b.txt b/a b.txt\nold mode 100644\nnew mode 100755\n");
        assert_eq!(files[0].path, "a b.txt");
    }

    #[test]
    fn jj_status_reads_the_files_and_the_revisions() {
        let s = parse_jj_status(JJ_STATUS);
        assert_eq!(
            s.files,
            vec![
                JjFile {
                    change: Change::Modified,
                    path: "src/lib.rs".into()
                },
                JjFile {
                    change: Change::Added,
                    path: "src/new.rs".into()
                },
            ]
        );
        let wc = s.working_copy.unwrap();
        assert_eq!(wc.change_id, "kxqyzpwn");
        assert_eq!(wc.summary, "(no description set)");
        assert_eq!(s.parents[0].summary, "main | Add the parser");
        assert!(!s.conflicts);
    }

    #[test]
    fn jj_log_reads_the_template_fields() {
        let log = parse_jj_log(JJ_LOG);
        assert_eq!(log.len(), 3);
        assert!(log[0].working_copy);
        assert_eq!(log[1].bookmarks, vec!["main"]);
        assert_eq!(log[1].description, "Add the parser");
        assert!(log[2].empty);
    }

    #[test]
    fn the_fake_runner_answers_by_prefix_and_keeps_the_commands() {
        let runner = git_runner();
        let root = Path::new("/project");
        assert_eq!(
            runner.run(root, &Command::git_diff(true)).stdout,
            GIT_STAGED
        );
        assert_eq!(
            runner.run(root, &Command::git_diff(false)).stdout,
            GIT_UNSTAGED
        );
        assert!(runner.run(root, &Command::git_commit("m")).success);
        assert_eq!(runner.commands()[2], Command::git_commit("m"));
        assert_eq!(runner.commands()[2].line(), "git commit -m m");
    }

    #[test]
    fn the_process_runner_reads_the_output_and_feeds_stdin() {
        let command = Command {
            vcs: Vcs::Git,
            args: vec!["hash-object".into(), "--stdin".into()],
            stdin: Some("hello\n".into()),
        };
        let out = ProcessRunner.run(&std::env::temp_dir(), &command);
        if out.stderr.starts_with("cannot run") {
            return; // No git on this machine.
        }
        assert!(out.success, "{}", out.stderr);
        assert_eq!(
            out.stdout.trim(),
            "ce013625030ba8dba906f756967f9e9ca394464a"
        );
        assert!(!out.lossy);
    }
    #[test]
    fn a_failure_gives_the_error_text() {
        let c = Command::jj_new();
        assert_eq!(
            Output::failed(" no repo \n").into_result(&c),
            Err("no repo".into())
        );
        assert_eq!(
            Output::failed("").into_result(&c),
            Err("jj new failed".into())
        );
    }

    #[test]
    fn a_path_is_never_read_as_a_pathspec() {
        let stage = Command::git_stage("*.log");
        assert_eq!(stage.args, ["--literal-pathspecs", "add", "--", "*.log"]);
        let unstage = Command::git_unstage(&[":(glob)**"], false);
        assert_eq!(unstage.args[0], "--literal-pathspecs");
        assert_eq!(unstage.args.last().map(String::as_str), Some(":(glob)**"));
    }

    #[test]
    fn a_diff_that_lost_bytes_gives_no_hunk_to_apply() {
        let bad = GIT_UNSTAGED.replace("fn c()", "fn c\u{FFFD}()");
        let lossy = Output {
            lossy: true,
            ..Output::ok(&format!("{bad}{GIT_STAGED}"))
        };
        let files = parse_patch_output(&lossy);
        assert!(!files[0].exact);
        assert_eq!(files[0].hunk_patch(0), None);
        // The other file of the same output kept its bytes.
        assert!(files[1].hunk_patch(0).is_some());
        // A real U+FFFD in UTF-8 output is text like any other.
        let exact = parse_patch_output(&Output::ok(&bad));
        assert!(exact[0].hunk_patch(1).is_some());
    }

    #[test]
    fn a_hunk_patch_of_a_renamed_file_has_no_rename_or_mode_lines() {
        let patch = r#"diff --git a/old.rs b/new.rs
old mode 100644
new mode 100755
similarity index 90%
rename from old.rs
rename to new.rs
index 1111111..2222222
--- a/old.rs
+++ b/new.rs
@@ -1,2 +1,2 @@
 a
-b
+c
"#;
        let files = parse_patch(patch);
        assert_eq!(files[0].path, "new.rs");
        assert_eq!(
            files[0].hunk_patch(0).unwrap(),
            "diff --git a/new.rs b/new.rs\n--- a/new.rs\n+++ b/new.rs\n@@ -1,2 +1,2 @@\n a\n-b\n+c\n"
        );
        let added = parse_patch(JJ_DIFF);
        assert_eq!(
            added[1].hunk_patch(0).unwrap(),
            "diff --git a/src/new.rs b/src/new.rs\nnew file mode 100644\n--- /dev/null\n+++ b/src/new.rs\n@@ -0,0 +1 @@\n+pub fn new() {}\n"
        );
        let quoted = parse_patch(
            "diff --git \"a/caf\\303\\251\" \"b/caf\\303\\251\"\n--- \"a/caf\\303\\251\"\n+++ \"b/caf\\303\\251\"\n@@ -1 +1 @@\n-a\n+b\n",
        );
        assert_eq!(quoted[0].path, "café");
        assert!(
            quoted[0]
                .hunk_patch(0)
                .unwrap()
                .starts_with("diff --git \"a/caf\\303\\251\" \"b/caf\\303\\251\"\n--- \"a/caf")
        );
    }

    #[test]
    fn a_name_with_a_space_loses_the_tab_git_adds() {
        let text = "diff --git a/x y.rs b/x y.rs\nindex 1111111..2222222 100644\n--- a/x y.rs\t\n+++ b/x y.rs\t\n@@ -1 +1 @@\n-a\n+b\n";
        let files = parse_patch(text);
        assert_eq!(files[0].path, "x y.rs");
        assert_eq!(files[0].text(), text);
        assert_eq!(
            files[0].hunk_patch(0).unwrap(),
            "diff --git a/x y.rs b/x y.rs\n--- a/x y.rs\n+++ b/x y.rs\n@@ -1 +1 @@\n-a\n+b\n"
        );
    }

    #[test]
    fn an_unmerged_path_line_does_not_join_a_hunk() {
        let text = format!("{GIT_STAGED}* Unmerged path both.txt\n");
        let files = parse_patch(&text);
        assert_eq!(files.len(), 1);
        assert_eq!(files[0].text(), GIT_STAGED);
    }

    #[test]
    fn a_timeout_returns_while_a_child_of_git_holds_the_pipes() {
        let command = Command::new(Vcs::Git, &["-c", "alias.hold=!sleep 5; :", "hold"]);
        let (send, receive) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let _sent = send.send(super::run_process(&std::env::temp_dir(), &command, 10));
        });
        // `sleep 5` holds the pipes: a runner that joins the readers takes 5 s.
        let out = receive
            .recv_timeout(Duration::from_secs(4))
            .expect("the runner returns after the timeout");
        if out.stderr.starts_with("cannot run") {
            return; // No git on this machine.
        }
        assert!(!out.success);
        assert!(out.stderr.contains("was stopped"), "{}", out.stderr);
    }
    #[test]
    fn a_combined_diff_does_not_join_the_file_before_it() {
        let text = format!(
            "{GIT_STAGED}diff --cc both.txt\nindex 1,2..3\n--- a/both.txt\n+++ b/both.txt\n@@@ -1,1 -1,1 +1,5 @@@\n++<<<<<<< ours\n{GIT_UNSTAGED}"
        );
        let files = parse_patch(&text);
        let paths: Vec<_> = files.iter().map(|f| f.path.as_str()).collect();
        assert_eq!(paths, ["README.md", "src/lib.rs"]);
        assert_eq!(files[0].text(), GIT_STAGED);
        assert_eq!(files[1].text(), GIT_UNSTAGED);
    }

    #[test]
    fn the_diff_command_does_not_follow_the_user_diff_settings() {
        for staged in [false, true] {
            let args = Command::git_diff(staged).args;
            for flag in [
                "--no-ext-diff",
                "--no-textconv",
                "--src-prefix=a/",
                "--dst-prefix=b/",
            ] {
                assert!(args.iter().any(|a| a == flag), "{flag} in {args:?}");
            }
        }
    }

    #[test]
    fn a_message_never_reads_as_a_flag_and_escapes_unquote() {
        assert_eq!(
            Command::jj_describe("-x fix").args,
            ["describe", "--message=-x fix"]
        );
        assert_eq!(unquote(r#""a\rb\ac\bd\fe\vf""#), "a\rb\x07c\x08d\x0Ce\x0Bf");
    }

    #[test]
    fn unstage_restores_both_paths_or_removes_on_an_unborn_branch() {
        assert_eq!(
            Command::git_unstage(&["new.rs", "old.rs"], false).args,
            [
                "--literal-pathspecs",
                "restore",
                "--staged",
                "--",
                "new.rs",
                "old.rs"
            ]
        );
        assert_eq!(
            Command::git_unstage(&["a.rs"], true).args,
            [
                "--literal-pathspecs",
                "rm",
                "--cached",
                "-f",
                "--quiet",
                "--",
                "a.rs"
            ]
        );
    }

    #[test]
    fn git_log_reads_the_format_fields() {
        let log = parse_git_log(GIT_LOG);
        assert_eq!(log.len(), 2);
        assert_eq!(log[0].short, "1a2b3c4");
        assert_eq!(log[0].author, "Ada");
        assert_eq!(log[0].date, "2 hours ago");
        assert_eq!(log[0].subject, "Fix the parser\tand the lexer");
        assert_eq!(log[1].hash, "9f8e7d6c5b4a39281706f5e4d3c2b1a098765432");
        assert!(parse_git_log("bad line\n").is_empty());
    }

    #[test]
    fn branches_read_the_current_branch_and_the_upstream() {
        let branches = parse_branches(GIT_BRANCHES);
        assert_eq!(branches.len(), 2);
        assert!(branches[0].current);
        assert_eq!(branches[0].name, "main");
        assert_eq!(branches[0].upstream.as_deref(), Some("origin/main"));
        assert!(!branches[1].current);
        assert_eq!(branches[1].upstream, None);
    }

    #[test]
    fn stash_list_reads_the_index_and_the_message() {
        let stashes = parse_stash_list(GIT_STASHES);
        assert_eq!(stashes.len(), 2);
        assert_eq!(stashes[1].index, 1);
        assert_eq!(stashes[1].message, "On main: try a fix");
        assert_eq!(stash_name(stashes[1].index), "stash@{1}");
        assert!(parse_stash_list("stash@{x}\tbad\n").is_empty());
    }

    #[test]
    fn the_extra_commands_keep_paths_and_names_out_of_the_flags() {
        assert_eq!(
            Command::git_discard(&["-a.rs"], false).args,
            [
                "--literal-pathspecs",
                "restore",
                "--worktree",
                "--",
                "-a.rs"
            ]
        );
        assert_eq!(
            Command::git_discard(&["new.rs", "old.rs"], true).args,
            [
                "--literal-pathspecs",
                "restore",
                "--staged",
                "--worktree",
                "--",
                "new.rs",
                "old.rs"
            ]
        );
        assert_eq!(
            Command::git_clean("n.txt").args,
            ["--literal-pathspecs", "clean", "-f", "--", "n.txt"]
        );
        assert_eq!(
            Command::git_create_branch("-x").args,
            ["switch", "--create=-x"]
        );
        assert_eq!(
            Command::git_stash(StashOp::Pop, 2).args,
            ["stash", "pop", "stash@{2}"]
        );
        assert_eq!(
            Command::git_stash_hash(2).args,
            ["rev-parse", "--verify", "--quiet", "stash@{2}"]
        );
        assert_eq!(
            Command::git_apply("p", ApplyTo::WorkTree, true).args,
            ["apply", "--reverse", "-"]
        );
        assert_eq!(
            Command::git_apply("p", ApplyTo::Index, false).args,
            ["apply", "--cached", "-"]
        );
        assert_eq!(
            Command::remote(Vcs::Jj, Remote::Push).map(|c| c.line()),
            Some("jj git push".into())
        );
        assert_eq!(Command::remote(Vcs::Jj, Remote::Pull), None);
    }

    #[test]
    fn a_ref_never_reads_as_an_option() {
        assert_eq!(
            Command::git_switch("--orphan=x").args,
            ["switch", "--end-of-options", "--orphan=x"]
        );
        assert_eq!(
            Command::git_checkout("-h").args,
            ["switch", "--detach", "--end-of-options", "-h"]
        );
        assert_eq!(
            Command::git_revert("-n").args,
            ["revert", "--no-edit", "--end-of-options", "-n"]
        );
    }

    #[test]
    fn stash_list_reads_the_hash_and_keeps_a_tab_of_the_message() {
        let stashes = parse_stash_list("stash@{3}\0abc\0On main: a\tb\n");
        assert_eq!(stashes[0].index, 3);
        assert_eq!(stashes[0].hash, "abc");
        assert_eq!(stashes[0].message, "On main: a\tb");
        assert!(parse_stash_list("stash@{0}\0\0no hash\n").is_empty());
        assert!(parse_stash_list("stash@{0}\tWIP\n").is_empty());
    }

    #[test]
    fn ssh_asks_through_askpass_and_keeps_the_user_settings() {
        assert_eq!(
            ssh_prompt_env(|_| false),
            [("SSH_ASKPASS_REQUIRE", "force"), ("SSH_ASKPASS", "false")]
        );
        assert_eq!(
            ssh_prompt_env(|name| name == "SSH_ASKPASS"),
            [("SSH_ASKPASS_REQUIRE", "force")]
        );
        assert!(ssh_prompt_env(|name| name == "SSH_ASKPASS_REQUIRE").is_empty());
    }

    /// Runs `args` with git in `root`, cut off from the user's and the system's git config (no
    /// hooks, signing or templates of this machine); `None` when this machine has no git.
    fn real_git(root: &Path, args: &[&str]) -> Option<Output> {
        let out = Process::new("git")
            .args(args)
            .current_dir(root)
            .env("HOME", root)
            .env("XDG_CONFIG_HOME", root)
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_TERMINAL_PROMPT", "0")
            .stdin(Stdio::null())
            .output()
            .ok()?;
        Some(Output {
            success: out.status.success(),
            stdout: String::from_utf8_lossy(&out.stdout).into_owned(),
            stderr: String::from_utf8_lossy(&out.stderr).into_owned(),
            lossy: false,
        })
    }

    #[test]
    fn real_git_takes_end_of_options_and_a_branch_named_like_an_option() {
        let root = std::env::temp_dir().join(format!("ymir-vcs-ref-{}", std::process::id()));
        let _old = std::fs::remove_dir_all(&root);
        if std::fs::create_dir_all(&root).is_err() {
            return;
        }
        let id = ["-c", "user.name=t", "-c", "user.email=t@t"];
        let setup: [&[&str]; 3] = [
            &["init", "-q", "-b", "main"],
            &[
                id[0],
                id[1],
                id[2],
                id[3],
                "commit",
                "-q",
                "--allow-empty",
                "-m",
                "a",
            ],
            &["update-ref", "refs/heads/--orphan=x", "HEAD"],
        ];
        for args in setup {
            match real_git(&root, args) {
                Some(out) => assert!(out.success, "{args:?}: {}", out.stderr),
                None => return, // No git on this machine.
            }
        }
        let run = |c: &Command| {
            let args: Vec<&str> = c.args.iter().map(String::as_str).collect();
            real_git(&root, &args).unwrap_or_default()
        };
        let switched = run(&Command::git_switch("--orphan=x"));
        // Read as a name, `--orphan=x` is a branch with the commit: HEAD keeps it.
        let head = run(&Command::new(Vcs::Git, &["rev-parse", "--verify", "HEAD"]));
        assert!(head.success, "HEAD is not an orphan: {}", switched.stderr);
        let hash = head.stdout.trim().to_owned();
        assert!(run(&Command::git_checkout(&hash)).success);
        assert!(run(&Command::git_switch("main")).success);
        let _removed = std::fs::remove_dir_all(&root);
    }
}
