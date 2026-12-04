# duh's version is stated once, in flake.nix, and the builds put it into
# everything that reports it. This fails if a Cargo.toml or pubspec.yaml
# states one too: it would do nothing but go stale. Read by Nix; nothing runs.
{ pkgs, version, members, pubspec }:

let
  inherit (pkgs) lib;
  rel = path: lib.removePrefix "${toString ../.}/" (toString path);
  stating =
    map (dir: "${rel dir}/Cargo.toml") (builtins.filter (dir:
      (builtins.fromTOML (builtins.readFile (dir + "/Cargo.toml"))).package ? version) members)
    ++ lib.optional (builtins.match "(.*\n)?version:.*" (builtins.readFile pubspec) != null) (rel pubspec);
in
pkgs.runCommand "duh-versions" { } (
  if stating == [ ] then ''
    echo "only flake.nix states duh's version, ${version}" > $out
  '' else ''
    echo "duh's version is in flake.nix only; take it out of: ${toString stating}" >&2
    exit 1
  ''
)
