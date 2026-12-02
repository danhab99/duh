# duh has one version (flake.nix). Every file that also states it must agree:
# each Cargo.toml (which the builds compile in as CARGO_PKG_VERSION), and
# studio/pubspec.yaml (before any "+build" part). Read by Nix; nothing runs.
{ pkgs, version, members, pubspec }:

let
  inherit (pkgs) lib;
  rel = path: lib.removePrefix "${toString ../.}/" (toString path);

  fromCargoToml = dir: (builtins.fromTOML (builtins.readFile (dir + "/Cargo.toml"))).package.version;
  pubspecVersion =
    let m = builtins.match "(.*\n)?version: *([^+\n ]*).*" (builtins.readFile pubspec);
    in if m == null then "(none)" else builtins.elemAt m 1;

  stated =
    map (dir: { file = "${rel dir}/Cargo.toml"; v = fromCargoToml dir; }) members
    ++ [ { file = rel pubspec; v = pubspecVersion; } ];
  wrong = builtins.filter (s: s.v != version) stated;
in
pkgs.runCommand "duh-versions" { } (
  if wrong == [ ] then ''
    echo "every file states duh ${version}" > $out
  '' else ''
    echo "duh is ${version} (flake.nix), but:" >&2
    ${lib.concatMapStrings (s: "echo '  ${s.file} says ${s.v}' >&2\n") wrong}
    exit 1
  ''
)
