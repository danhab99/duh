# Contributing to DUH

Thank you for wanting to help. DUH is small, and every kind of
contribution matters: trying it on your own projects and reporting what
breaks, fixing docs, packaging it for macOS, or working on the engine.

## Reporting a problem

Open an issue with:

- what you ran (or clicked), and what you expected;
- what happened, with the exact error;
- your system, and how you installed DUH;
- for wrong results, `duh check` output, and whether a fresh copy
  (`duh get`) shows the same.

Please don't attach a space with private files. A small reproduction made
from random bytes (`head -c 1000000 /dev/urandom > a.bin`) is ideal.

## Getting set up

Everything builds with [Nix](https://nixos.org/download). You don't need
Rust, Flutter or anything else installed.

```bash
git clone https://github.com/danhab99/duh
cd duh
nix develop            # Rust, rust-analyzer, just
nix develop .#studio   # also Flutter and the bridge code generator
```

Every dependency comes from Nix, and Nix builds them itself: neither
cargo nor pub runs in any build. Each crate is its own derivation (built by
nixpkgs' `buildRustCrate`, which calls `rustc` directly), so a change
rebuilds only the crates it touches. lib, the CLI and Studio's bridge are
one Cargo workspace with one `Cargo.lock`, and every program is built
with the same flags and the workspace's features unified, so each crate,
lib included, is built once for the CLI, Studio and the tests alike. The
crate graph is `Cargo.nix`, made from `Cargo.lock`. Dart packages are one
derivation each too, and Nix writes the package config Flutter reads.

The shells take their dependencies from Nix as well. `cargo` there runs
offline and takes every crate from a folder Nix fetched from the
`Cargo.lock` files. Entering `.#studio` puts Nix's list of Studio's Dart
packages in `studio/.dart_tool`, so Flutter uses those and doesn't run
pub. Pass Flutter `--no-pub` (the `just` recipes do).

| Command | Does |
|---|---|
| `just build` | build the command line through Nix |
| `just check` | everything CI runs: every test, `demo.sh`, the app starting on Linux and (under Wine) Windows |
| `just demo` | run `demo.sh` against the Nix-built binary |
| `just studio` | run DUH Studio |
| `just studio-test` | Studio's tests in the Nix sandbox: the bridge crate's, the widget tests, and the real engine through the bridge |
| `just studio-screens` | render Studio's screens to `studio/test_screens/out/` |
| `just docs-screens` | render them with Nix into `docs/images/` |
| `just studio-generated` | put Nix's generated bindings and Flutter platform code into `studio/`, for working there with Flutter and cargo |

`nix flake check` is the same as `just check`.

## Changing dependencies

Nix reads dependency versions from the lock files and never picks them.
Picking versions (re-locking) is the one step that asks crates.io or
pub.dev, and you run it on purpose, outside the dev shells:

- **A crate:** edit the `Cargo.toml`, then re-lock that crate's folder
  with `nix shell nixpkgs#cargo -c cargo update -p <crate>` (or
  `cargo generate-lockfile`) at the repository root: lib, the CLI and
  Studio's bridge are one workspace with one `Cargo.lock`. Commit it; Nix
  makes the crate graph it builds from (`Cargo.nix`) from the lock file
  each time, so there's nothing else to update.
- **A Dart package:** edit `studio/pubspec.yaml`, re-lock it with
  `nix shell nixpkgs#flutter -c flutter pub get` in `studio/`, and commit
  `pubspec.lock`. Nix reads it from there.

After either step, Nix fetches the new versions the next time you build
or enter a shell.

## How the code is laid out

```
lib/              the engine; every operation lives in lib/src/ops
cli/              the command line: parse, call lib::ops, print
studio/           DUH Studio (Flutter)
studio/native/    the Rust bridge Studio loads (flutter_rust_bridge)
studio/windows/   the one-file Windows launcher
nix/              how Nix builds crates, checks the runtime ban, makes
                  Flutter's platform code, and builds the Windows app on Linux
docs/             the documentation
demo.sh           the standard (below)
```

Only DUH's own code is committed. What tools write is made by Nix at
build time from what is committed:

- the crate graph Nix builds from (`Cargo.nix`), by crate2nix from
  `Cargo.lock` (`nix/cargo-nix.nix`);
- DUH Studio's Dart <-> Rust bindings, by flutter_rust_bridge's codegen
  from `studio/native/src/api` (`nix/studio-bindings.nix`), with rustc
  standing in for `cargo expand`;
- the platform code `flutter create` writes (the Linux and Windows
  runners), with DUH's few changes to it applied (`nix/studio-scaffold.nix`).

`just studio-generated` puts the bindings and the platform code into
`studio/` (git-ignored) for working there with Flutter and cargo.

**New behaviour goes in the library first.** The command line and the app
are thin shells over `lib::ops`: they parse input, call one operation,
and show the result. If you find yourself deciding *what happens* in
`cli/` or `studio/`, it belongs in `lib/`.

## The standard: demo.sh

[`demo.sh`](demo.sh) runs every command the way a person would and checks
the outcome of each one. It rebuilds every file at every save and
compares them byte for byte, shares through a folder and an S3 server,
and damages a space on purpose to prove `check` notices.

DUH is correct when `demo.sh` honestly passes. Changes that alter
behaviour should extend it; a change that makes it fail needs fixing, not
the demo loosening.

## Making a change

- **Tests first for bugs.** Write a test that fails without your fix,
  then make it pass.
- **Small, meaningful commits.** One logical change per commit, with a
  message saying what and why (`fix(lib): …`, `feat(studio): …`,
  `docs: …`).
- **Nix builds everything.** Dependencies come through the flake and the
  lock files; don't add steps that need tools installed by hand.
- **Words matter.** DUH is for artists. In anything a person reads, use
  DUH's words (space, pick, save, draft, label, place), not git's.
  Errors should say what happened and what to do next.
- **The format.** Anything that changes how data is stored must keep
  existing spaces readable, and update [docs/FORMAT.md](docs/FORMAT.md).
- **The docs.** If you change what a command does or says, update
  [docs/](docs/). If you change how the app looks, rerun
  `just docs-screens`.

Before opening a pull request, run `just check`.

## Releases

```bash
just release 0.4.0     # sets the version, checks, commits, and tags
git push origin HEAD v0.4.0
```

The version is in `flake.nix` and nowhere else; Nix puts it into everything
it builds. The tag's message becomes the release: its first line the title,
the rest the notes.

CI builds `nix build .#ci` from that commit on three machines (Linux on
x86_64 and ARM, and an Apple silicon Mac) and attaches the files. `.#ci` holds
only what the machine building it can make: each makes its own app and command
line, and x86_64 Linux makes the Windows ones too. To try all of that without
publishing, push to the `release-targets` branch.

A release has every file or it isn't published. A build that no person has
tried yet still belongs in it, marked experimental: someone who has that
computer can then open an issue, or a pull request with the fix.

## Help wanted

- **macOS.** Nobody working on DUH uses a Mac. The app and the command line
  should build there with `nix build`, without Xcode, but need someone to use
  them. See the [README](README.md#macos) and `nix/studio-macos.nix`.
- **Trying DUH on real projects**, especially big ones, and reporting
  what's slow or confusing.
- Clearing out stored data no save needs any more (garbage collection),
  sending labels, and fetching only part of a large space.
