# deny.toml's [bans], checked by Nix against the crate graph instead of by
# cargo-deny against cargo's: for every platform in [graph] targets, the
# crates that would be built into the binary (build scripts and proc macros
# run only during the build, so they don't count) must not include a banned
# one.
{ pkgs, denyToml, cratesFor }:

let
  inherit (pkgs) lib;
  deny = builtins.fromTOML (builtins.readFile denyToml);
  banned = map (b: b.crate) deny.bans.deny;
  reasons = builtins.listToAttrs (map (b: lib.nameValuePair b.crate b.reason) deny.bans.deny);

  # deny.toml names platforms by Rust target; Nix by its own triple. The
  # graphs are only read, never built, so platforms this machine can't build
  # for (macOS) are allowed.
  nixTriples = {
    "x86_64-unknown-linux-gnu" = "x86_64-unknown-linux-gnu";
    "x86_64-unknown-linux-musl" = "x86_64-unknown-linux-musl";
    "x86_64-pc-windows-gnu" = "x86_64-w64-mingw32";
    "aarch64-unknown-linux-gnu" = "aarch64-unknown-linux-gnu";
    "x86_64-apple-darwin" = "x86_64-apple-darwin";
    "aarch64-apple-darwin" = "aarch64-apple-darwin";
  };
  pkgsFor = target: import pkgs.path {
    localSystem = pkgs.stdenv.buildPlatform.system;
    crossSystem.config = nixTriples.${target};
    config.allowUnsupportedSystem = true;
  };

  violations = lib.concatMap (target:
    let
      root = (cratesFor (pkgsFor target)).rootCrate.build;
      found = lib.unique (builtins.filter (n: builtins.elem n banned)
        (map (d: d.crateName) root.completeDeps));
    in
    map (n: "${target}: ${n} (${reasons.${n}})") found
  ) deny.graph.targets;
in
pkgs.runCommand "duh-bans" { } (
  if violations == [ ] then ''
    echo "bans ok: none of ${toString banned} on ${toString deny.graph.targets}" | tee $out
  '' else ''
    echo "banned crates in the command line's dependency tree:" >&2
    ${lib.concatMapStrings (v: "echo '  ${v}' >&2\n") violations}
    exit 1
  ''
)
