# A crate graph (Cargo.nix) made by crate2nix from a Cargo.lock, at build
# time, instead of committed: it's generated from files that are committed,
# and nothing outside this repository needs it. The flake imports the
# result (import from derivation).
#
# crate2nix reads the manifests through `cargo metadata`, offline, from
# Nix's crate folder; cargo builds and fetches nothing here. The git
# dependencies' hashes come from the flake (`gitDepHashes`), in crate2nix's
# format, so nothing is downloaded either.
#
# Only the manifests, the lockfile and the files cargo uses to find each
# crate's targets (src/lib.rs, src/main.rs, build.rs) are inputs, so editing
# code doesn't make a new graph. The graph takes the crates' source as its
# `workspaceSrc` argument.
{ pkgs, crate2nix, toolchain, cargoHome, gitDepHashes, root, name }:

let
  inherit (pkgs) lib;
  lock = builtins.fromTOML (builtins.readFile (root + "/Cargo.lock"));
  gitPackages = builtins.filter (p: lib.hasPrefix "git+" (p.source or "")) lock.package;
  repoOf = p: builtins.head (lib.splitString "#" p.source);
  # One hash per repository: the flake names one package of each.
  repoHashes = builtins.listToAttrs (map (p: lib.nameValuePair (repoOf p)
    (builtins.convertHash { hash = gitDepHashes."${p.name}-${p.version}"; toHashFormat = "nix32"; }))
    (builtins.filter (p: gitDepHashes ? "${p.name}-${p.version}") gitPackages));
  crateHashes = builtins.toJSON (builtins.listToAttrs (map (p:
    lib.nameValuePair "${repoOf p}#${p.name}@${p.version}" repoHashes.${repoOf p}) gitPackages));

  manifests = builtins.path {
    path = root;
    name = "${name}-manifests";
    filter = path: type:
      let
        base = builtins.baseNameOf path;
        parent = builtins.baseNameOf (builtins.dirOf path);
      in
      (type == "directory" && !(builtins.elem base [ "target" ".git" "node_modules" "build" ".dart_tool" ]))
      || builtins.elem base [ "Cargo.toml" "Cargo.lock" "build.rs" ]
      || (parent == "src" && builtins.elem base [ "lib.rs" "main.rs" ]);
  };
in
pkgs.runCommand "${name}-Cargo.nix" {
  nativeBuildInputs = [ crate2nix toolchain ];
  passAsFile = [ "crateHashes" ];
  inherit crateHashes;
} ''
  cp -r ${manifests} ws
  chmod -R u+w ws
  cd ws
  export HOME=$TMPDIR CARGO_HOME=${cargoHome}
  cp "$crateHashesPath" crate-hashes.json
  crate2nix generate -f Cargo.toml -o Cargo.nix >&2

  # The crates' source is an argument, not paths beside this file.
  sed -i \
    -e '0,/^{ nixpkgs ? <nixpkgs>/s//{ workspaceSrc\n, nixpkgs ? <nixpkgs>/' \
    -e 's|src = \./\.;|src = workspaceSrc;|' \
    -e 's|src = \./\([^;]*\);|src = workspaceSrc + "/\1";|' \
    Cargo.nix
  if grep -n 'src = \./' Cargo.nix; then
    echo "Cargo.nix still points at paths beside it" >&2
    exit 1
  fi
  cp Cargo.nix $out
''
