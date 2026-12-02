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
  # A different compiler for some crates, by crate name.
  compilers ? { },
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
      # The compiler, named outright: buildRustCrate's own default for a
      # cross target is the compiler that runs *on* that target, which it
      # only reads a path from, but Nix then builds it (and an LLVM) anyway.
      rust = if toolchain != null then toolchain else cratePkgs.buildPackages.rustc;
      # A dependency is only ever linked as a Rust library, so of the kinds
      # a crate asks to be built as, only those are built: a crate that also
      # offers itself as a C library (cdylib, staticlib) for other languages
      # doesn't get that built and linked for nothing. A crate's own build
      # can still ask for more through crateOverrides.
      linkable = t: builtins.elem t [ "lib" "rlib" "proc-macro" ];
      onlyLinkable = types:
        if builtins.any linkable types then builtins.filter linkable types else types;
      # On Windows (MinGW) Rust's std links pthreads; buildRustPackage adds
      # it for every build, buildRustCrate doesn't.
      mingwInputs = lib.optionals cratePkgs.stdenv.hostPlatform.isMinGW [ cratePkgs.windows.pthreads ];
      # A build script may point the linker at a folder in the crate's own
      # source (`cargo:rustc-link-search=native=<source>/lib`, as winapi's
      # import libraries do). buildRustCrate passes that path on to the
      # crates that link it, but the source is gone by then; keep each such
      # folder in the crate's output and point the flag there instead.
      keepNativeLibs = ''
        if [ -f "$lib/lib/link" ]; then
          for dir in $(grep -o -- "-L native=$NIX_BUILD_TOP/[^ ]*" "$lib/lib/link" | sed 's/^-L native=//' | sort -u); do
            [ -d "$dir" ] || continue
            kept="$lib/lib/native/''${dir#"$NIX_BUILD_TOP"/}"
            mkdir -p "$kept"
            cp -r "$dir"/. "$kept"/
            sed -i "s#-L native=$dir\( \|\$\)#-L native=$kept\1#g" "$lib/lib/link"
          done
        fi
      '';
      baseWithRust = args: base (args // {
        rust = compilers.${args.crateName or ""} or rust;
        buildInputs = (args.buildInputs or [ ]) ++ mingwInputs;
        postInstall = (args.postInstall or "") + keepNativeLibs;
      }
        // lib.optionalAttrs (args ? type) { type = onlyLinkable args.type; });
    in
    if cratePkgs ? duhBuildSide then lib.makeOverridable baseWithRust else
    lib.makeOverridable (args:
      baseWithRust (args // {
        extraRustcOpts = (args.extraRustcOpts or [ ]) ++ rustcOpts;
        features = (args.features or [ ]) ++ lib.optional (rustcOpts != [ ]) flagsFeature;
        # A crate's own build script and a proc macro run during the build
        # too; they keep plain flags.
        extraRustcOptsForBuildRs = args.extraRustcOptsForBuildRs or [ ];
        extraRustcOptsForProcMacro = args.extraRustcOptsForProcMacro or [ ];
      }));
}
