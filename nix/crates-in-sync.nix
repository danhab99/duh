# Each Cargo.nix must describe the crates its Cargo.lock locks: the same
# names at the same versions. Read by Nix from both files; nothing runs.
# On a mismatch, `just nix-crates` remakes the Cargo.nix files.
{ pkgs, crates, dirs }:

let
  inherit (pkgs) lib;
  fromLock = dir: lib.sort (a: b: a < b) (map (p: "${p.name} ${p.version}")
    (builtins.fromTOML (builtins.readFile (dir + "/Cargo.lock"))).package);
  fromNix = dir: lib.sort (a: b: a < b) (lib.mapAttrsToList (_: c: "${c.crateName} ${c.version}")
    (crates { inherit pkgs; cargoNix = dir + "/Cargo.nix"; }).internal.crates);
  stale = builtins.filter (dir: fromLock dir != fromNix dir) dirs;
  name = dir: lib.removePrefix "${toString ../.}/" (toString dir);
in
pkgs.runCommand "duh-crates-in-sync" { } (
  if stale == [ ] then ''
    echo "every Cargo.nix matches its Cargo.lock" > $out
  '' else ''
    echo "these Cargo.nix files don't match their Cargo.lock; run \`just nix-crates\`:" >&2
    ${lib.concatMapStrings (d: "echo '  ${name d}' >&2\n") stale}
    exit 1
  ''
)
