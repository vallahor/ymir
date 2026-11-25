# dockerfile grammar

Repository: `camdencheek/tree-sitter-dockerfile` (MIT).
Revision: `868e44ce378deb68aac902a9db68ff82d2299dd0`, the release tag `v0.2.0`.

The reference grammar list names Dockerfile files but pins no grammar source for them. This
repository is the Dockerfile grammar that most editors use. `v0.2.0` is its newest release tag,
and that tag commits `src/parser.c`. build.zig.zon pins the archive of the revision
(`grammar_dockerfile`).

The build uses these files from the pinned source. `LICENSE` applies to all of them.

SHA-256 is listed before each path.

- `5ed4ed9ede55fbf4c3764419fdad6cbe6422547f398c1a01377dfbfacd3fadd2`
  `src/parser.c`
- `1080c2eb2ac41f102974e009cb62f644d9d638dd2468d0a700674d07d346fde7`
  `src/scanner.c`
- `a3eb18ef034b3f4255b965a26caa276f9cfe13a79573b402f1a12dc5018052aa`
  `src/tree_sitter/parser.h`
- `253b44a7b4313a7afd0c505c2fc6e7ce4b8e78955ebf4be3ea000532ec060673`
  `src/tree_sitter/alloc.h`
- `4ff743903dc46f5db6aa54f31c6b4d160a8a9779e5b2ab1ee59ae7ebcd850ea1`
  `src/tree_sitter/array.h`
- `665444fb7c8099602c78f9563525dedc23bb227fb0a6323820eb10be2592b318`
  `queries/highlights.scm`
- `806b8fcd19c1cdf23e178eb25942acc844a38669e36b2c896c7baf5f8bcecbb4`
  `LICENSE`
