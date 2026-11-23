# Shared bench verification on macOS

Both arms use the same reference grader. The real launchers start `tools/bench/run.sh` under
`private-state.sb`. The runner calls `YMIR_TEST_JOBS=1 bench_verify "$T" "$V"`. For `bbed27b8`,
`bench_verify` puts the grader tests in `$V` and runs `./test.sh --no-cache runner agent` there.

The test launcher resolves `ps` to `/bin/ps`. macOS does not let the sandbox start that setuid
binary. The launcher cannot confirm that the child PID is its process group ID. It stops before
it releases the child. The watchdog also needs `ps` to check the owner's start time.

## Prepare the verifier

Coordinate changes to the shared launchers with their owner. Do not change the sandbox profiles,
task checks, or arm binaries.

1. Use a private, owner-only directory outside the task and verify copies. In the clean launcher
   environment, use the absolute path of the installed Zig 0.17.1 binary as `ZIG`. Set both Zig
   cache directories to private paths. Set `VERIFY_BIN` to the absolute path of a private `bin`
   directory and create it before the build.
2. Build the process query before the first cell. Stop if the build fails.

   ```sh
   "$ZIG" build-exe -lc -fllvm -OReleaseSafe -femit-bin="$VERIFY_BIN/ps" \
     "$YMIR_TREE/tools/bench_verify_process.zig"
   ```

3. Apply `runner-isolation.patch` to the pinned reference clone as before. Then apply the patch
   below. `RUNNER_TREE` is the private reference clone and `YMIR_TREE` is this worktree.

   ```sh
   git -C "$RUNNER_TREE" apply "$YMIR_TREE/tools/bench_verify_runner.patch"
   ```

4. Set `BENCH_VERIFY_BIN="$VERIFY_BIN"` and set `BENCH_VERIFY_PATCH` to the absolute path
   of `tools/bench_verify_runner.patch` for the launcher. The bin directory must be under the
   run-owned `YMIR_SCRATCH`. The runner removes `BENCH_VERIFY_BIN` from the model environment
   and adds the directory to `PATH` only during verification. Keep the outer `sandbox-exec`
   call. Remove the binary and private caches with the launcher scratch directory.

The runner adds the query directory to `PATH` only for `bench_verify`. The query accepts only
`ps -o pgid= -p PID` and `ps -o lstart= -p PID`. The latter returns a stable start-time token,
not a date. A failed lookup returns no token and a nonzero status. The existing PID, process
group and start-time comparisons, gate, and signal checks stay in place.
