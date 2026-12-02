# duh has one version (flake.nix). Every file that also states it must agree:
# each Cargo.toml and the Cargo.nix made from it (which is what the builds
# compile in as CARGO_PKG_VERSION), and studio/pubspec.yaml (before any
# "+build" part). Read by Nix; nothing runs.
{ pkgs, crates, version, members, pubspec }:

let
  inherit (pkgs) lib;
  rel = path: lib.removePrefix "${toString ../.}/" (toString path);

  fromCargoToml = dir: (builtins.fromTOML (builtins.readFile (dir + "/Cargo.toml"))).package.version;
  fromCargoNix = m: (crates { inherit pkgs; inherit (m) cargoNix; }).workspaceMembers.${m.crate}.build.crateVersion;
  pubspecVersion =
    let m = builtins.match "(.*\n)?version: *([^+\n ]*).*" (builtins.readFile pubspec);
    in if m == null then "(none)" else builtins.elemAt m 1;

  stated =
    lib.concatMap (m: [
      { file = "${rel m.dir}/Cargo.toml"; v = fromCargoToml m.dir; }
      { file = "${rel m.cargoNix} (${m.crate})"; v = fromCargoNix m; }
    ]) members
    ++ [ { file = rel pubspec; v = pubspecVersion; } ];
  wrong = builtins.filter (s: s.v != version) stated;
in
pkgs.runCommand "duh-versions" { } (
  if wrong == [ ] then ''
    echo "every file states duh ${version}" > $out
  '' else ''
    echo "duh is ${version} (flake.nix), but:" >&2
    ${lib.concatMapStrings (s: "echo '  ${s.file} says ${s.v}' >&2\n") wrong}
    echo "(after changing a Cargo.toml, run \`just nix-crates\`)" >&2
    exit 1
  ''
)
