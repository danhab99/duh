# Rust builds with one derivation per crate (nixpkgs' buildRustCrate, which
# calls rustc directly; cargo never runs). The crates and their features
# come from a Cargo.nix that crate2nix generates from a lockfile.
#
# A crate is rebuilt only when it, its features, its dependencies or the
# flags below change, and two builds that need the same crate the same way
# share one store path.
{ lib }:

{
  # pkgs for the target: pkgs, pkgsStatic, pkgsCross.mingwW64, …
  pkgs,
  # A generated Cargo.nix.
  cargoNix,
  # The rustc for every crate; null for the one `pkgs` has.
  toolchain ? null,
  # Added to every crate's rustc flags (not build scripts' or proc macros').
  rustcOpts ? [ ],
  # Per-crate fixes, merged over nixpkgs' defaultCrateOverrides.
  crateOverrides ? { },
}:

let
  # Crates for build scripts and proc macros come from `buildPackages` (they
  # run during the build). Mark those package sets, all the way down, so the
  # flags below go only to crates that end up in the output, as cargo does
  # with its release profile.
  buildSide = p: p // { duhBuildSide = true; buildPackages = buildSide p.buildPackages; };
  marked = pkgs // { buildPackages = buildSide pkgs.buildPackages; };

  # buildRustCrate names a crate's library from its name, version, features,
  # dependencies and target, not its flags, so a crate built both here and
  # for a proc macro would get one name for two different libraries. Cargo
  # puts its profile into that name; this puts the flags in, as a feature
  # name no crate declares or tests for.
  flagsFeature = "nix-rustc-flags-" + builtins.substring 0 8
    (builtins.hashString "sha256" (toString rustcOpts));
in
pkgs.callPackage cargoNix {
  pkgs = marked;
  buildRustCrateForPkgs = cratePkgs:
    let
      base = cratePkgs.buildRustCrate.override (
        {
          defaultCrateOverrides = cratePkgs.defaultCrateOverrides // crateOverrides;
        }
        // lib.optionalAttrs (toolchain != null) {
          rustc = toolchain;
          cargo = toolchain;
        }
      );
    in
    if cratePkgs ? duhBuildSide then base else
    lib.makeOverridable (args:
      base (args // {
        extraRustcOpts = (args.extraRustcOpts or [ ]) ++ rustcOpts;
        features = (args.features or [ ]) ++ lib.optional (rustcOpts != [ ]) flagsFeature;
        # A crate's own build script and a proc macro run during the build
        # too; they keep plain flags.
        extraRustcOptsForBuildRs = args.extraRustcOptsForBuildRs or [ ];
        extraRustcOptsForProcMacro = args.extraRustcOptsForProcMacro or [ ];
      }));
}
