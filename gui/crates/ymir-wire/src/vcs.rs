//! Git and jj for the Git panel: the commands it runs, the `Runner` that runs them, and pure
//! parsers of their output. The wire has no method for stage, unstage, commit or describe
//! (`gui/docs/reference-map.md`, section 9), so the GUI runs `git` and `jj` as child processes
//! on a worker thread, never in the frame loop.

use std::io::Write;
use std::path::Path;
use std::process::{Command as Process, Stdio};
use std::sync::Mutex;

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

    /// The diff of the index (`staged`) or of the work tree.
    pub fn git_diff(staged: bool) -> Command {
        let mut c = Command::new(Vcs::Git, &["diff", "--no-color", "--no-ext-diff"]);
        if staged {
            c.args.push("--cached".into());
        }
        c
    }

    pub fn git_stage(path: &str) -> Command {
        Command::new(Vcs::Git, &["add", "--", path])
    }

    pub fn git_unstage(path: &str) -> Command {
        Command::new(Vcs::Git, &["restore", "--staged", "--", path])
    }

    /// Applies `patch` to the index: stages a hunk, or unstages it when `reverse`.
    pub fn git_apply(patch: &str, reverse: bool) -> Command {
        let mut c = Command::new(Vcs::Git, &["apply", "--cached"]);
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

    pub fn jj_describe(message: &str) -> Command {
        Command::new(Vcs::Jj, &["describe", "-m", message])
    }

    pub fn jj_new() -> Command {
        Command::new(Vcs::Jj, &["new"])
    }
}

/// What a command printed, and whether it exited with success.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Output {
    pub success: bool,
    pub stdout: String,
    pub stderr: String,
}

impl Output {
    pub fn ok(stdout: &str) -> Output {
        Output {
            success: true,
            stdout: stdout.to_owned(),
            stderr: String::new(),
        }
    }

    pub fn failed(stderr: &str) -> Output {
        Output {
            success: false,
            stdout: String::new(),
            stderr: stderr.to_owned(),
        }
    }

    /// The standard output, or the error text of a failure.
    pub fn into_result(self, command: &Command) -> Result<String, String> {
        if self.success {
            return Ok(self.stdout);
        }
        let error = self.stderr.trim();
        Err(if error.is_empty() {
            format!("{} failed", command.line())
        } else {
            error.to_owned()
        })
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

/// Runs `git` and `jj` as child processes. Call it on a worker thread: it blocks.
pub struct ProcessRunner;

impl Runner for ProcessRunner {
    fn run(&self, root: &Path, command: &Command) -> Output {
        let mut process = Process::new(command.vcs.program());
        process
            .args(&command.args)
            .current_dir(root)
            .env("GIT_TERMINAL_PROMPT", "0")
            .stdin(if command.stdin.is_some() {
                Stdio::piped()
            } else {
                Stdio::null()
            })
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        let run = process.spawn().and_then(|mut child| {
            if let (Some(text), Some(mut stdin)) = (&command.stdin, child.stdin.take()) {
                stdin.write_all(text.as_bytes())?;
            }
            child.wait_with_output()
        });
        match run {
            Ok(out) => Output {
                success: out.status.success(),
                stdout: String::from_utf8_lossy(&out.stdout).into_owned(),
                stderr: String::from_utf8_lossy(&out.stderr).into_owned(),
            },
            Err(error) => Output::failed(&format!("cannot run {}: {error}", command.line())),
        }
    }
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
    pub fn answer(mut self, vcs: Vcs, prefix: &[&str], output: Output) -> FakeRunner {
        let prefix = prefix.iter().map(|a| (*a).to_owned()).collect();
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
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct FilePatch {
    pub path: String,
    pub header: String,
    pub hunks: Vec<String>,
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

    /// A patch of the header and hunk `index` alone, for `git apply --cached`.
    pub fn hunk_patch(&self, index: usize) -> Option<String> {
        let hunk = self.hunks.get(index)?;
        Some(format!("{}{hunk}", self.header))
    }

    /// The `@@` line of hunk `index`.
    pub fn hunk_title(&self, index: usize) -> Option<&str> {
        self.hunks.get(index).and_then(|h| h.lines().next())
    }
}

/// Splits a `git diff` (or `jj diff --git`) into files and hunks; the text stays byte for byte.
pub fn parse_patch(text: &str) -> Vec<FilePatch> {
    let mut files: Vec<FilePatch> = Vec::new();
    for line in text.split_inclusive('\n') {
        if let Some(rest) = line.strip_prefix("diff --git ") {
            files.push(FilePatch {
                path: git_header_path(rest.trim_end_matches(['\n', '\r'])),
                header: line.to_owned(),
                hunks: Vec::new(),
            });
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
            if let Some(path) = name.strip_prefix("+++ b/") {
                file.path = unquote(path);
            } else if let Some(path) = name.strip_prefix("+++ \"b/") {
                file.path = unquote(&format!("\"{path}"));
            }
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

/// The outputs of the scenes and tests: a Git repo with staged, unstaged and untracked files, and
/// a jj repo with a working copy change.
pub mod fixtures {
    use super::{FakeRunner, Output, Vcs};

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

    /// A Git repo with the outputs above.
    pub fn git_runner() -> FakeRunner {
        FakeRunner::new(Vcs::Git)
            .answer(Vcs::Git, &["status"], Output::ok(GIT_STATUS))
            .answer(
                Vcs::Git,
                &["diff", "--no-color", "--no-ext-diff", "--cached"],
                Output::ok(GIT_STAGED),
            )
            .answer(Vcs::Git, &["diff"], Output::ok(GIT_UNSTAGED))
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
}
