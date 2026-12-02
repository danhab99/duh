# duh reports failures as errors instead of panicking. Each crate's
# Cargo.toml denies the clippy lints for unwrap, expect, panic!,
# unreachable!, todo! and unimplemented! ([lints.clippy]); this compiles
# each of duh's own crates with clippy under its own [lints] table and fails
# on any of them. Tests are allowed to panic: that's how they fail. The
# crates they depend on are the ordinary builds (same flags, so the same
# store paths); only these three are compiled again, with clippy.
{ pkgs, crates, toolchain, clippy, cargoNix, unifyMembers, rustcOpts, members }:

let
  inherit (pkgs) lib;
  # clippy-driver takes rustc's arguments and also runs clippy's lints; the
  # crate builder calls `rustc`, so give it clippy-driver under that name.
  # (It's the same nightly as `toolchain`, so the dependencies it links,
  # built by the ordinary rustc, are compatible.)
  clippyAsRustc = pkgs.symlinkJoin {
    name = "clippy-as-rustc";
    paths = [ clippy ];
    postBuild = ''
      rm $out/bin/rustc
      ln -s ${clippy}/bin/clippy-driver $out/bin/rustc
    '';
  };
  check = { dir, crate }:
    (crates {
      inherit pkgs toolchain cargoNix unifyMembers rustcOpts;
      compilers.${crate} = clippyAsRustc;
      crateOverrides.${crate} = _: {
        lints = (builtins.fromTOML (builtins.readFile (dir + "/Cargo.toml"))).lints;
      };
    }).workspaceMembers.${crate}.build;
in
pkgs.linkFarm "duh-panic-free" (map (m: { name = m.crate; path = check m; }) members)
