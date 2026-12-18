# Zig master migration: 2026-12-18

The pin moves from `0.18.0-dev.120+9fe22a29b` to `0.18.0-dev.1708+99ab0934a`.
The old snapshot was no longer installed on the development machine, and the
checkout did not compile on any 0.18 snapshot that was.

Source changes, all mechanical:

- `std.process.Child.Term.success` is now a constant, not a method. Callers
  compare with `term.eql(.success)` (`lib/std/process/Child.zig`).
- `std.ArrayListUnmanaged` is gone; `std.ArrayList` is the same unmanaged list.

`tools/check.sh` now reads the expected compiler from `build.zig.zon` instead
of carrying a second copy of the pin.

Measured on native macOS ARM64 with `LLVM_BIN=/opt/homebrew/opt/llvm/bin`:
`sh tools/check.sh` exited 0 with verdict `clean`. Swift stayed disabled, as
the gate always runs.

Not done: `docs/zig-parity-contracts.json` still describes the old snapshot.
It binds hashes of that compiler's language reference and standard library, so
it must be regenerated and its partitions reviewed, not relabelled.
