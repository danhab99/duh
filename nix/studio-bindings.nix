# duh Studio's bindings between Dart and Rust, written by
# flutter_rust_bridge_codegen at build time instead of committed: the Dart
# side (studio/lib/src/rust) and the Rust side (studio/native/src/
# frb_generated.rs), from the bridge's API (studio/native/src/api).
#
# The codegen reads the crate through two cargo commands. `cargo metadata`
# only reads manifests (offline, from Nix's crate folder). `cargo expand`
# would compile the crate with cargo; here it's answered by rustc directly
# (`-Zunpretty=expanded`, which is what cargo-expand runs) against the
# crates Nix already built for the bridge, so cargo builds nothing.
# `bridgeDeps` is the bridge crate's build; only its dependencies are used.
{ pkgs, codegen, flutter, toolchain, cargoHome, dartTool, bridgeDeps, root }:

let
  inherit (pkgs) lib;
  src = builtins.path {
    path = root;
    name = "duh-studio-bindings-source";
    filter = path: type:
      let
        rel = lib.removePrefix (toString root + "/") (toString path);
        base = builtins.baseNameOf path;
      in
      (type == "directory" && !(builtins.elem base [ "target" ".git" "build" ".dart_tool" "rust" ]))
      || builtins.elem base [ "Cargo.toml" "Cargo.lock" "build.rs" ]
      || (lib.hasPrefix "studio/native/src/" rel && rel != "studio/native/src/frb_generated.rs")
      || builtins.elem rel [
        "lib/src/lib.rs" "cli/src/main.rs"
        "studio/flutter_rust_bridge.yaml" "studio/pubspec.yaml" "studio/pubspec.lock"
        "studio/analysis_options.yaml"
      ];
  };

  bridgeToml = (builtins.fromTOML (builtins.readFile (root + "/studio/native/Cargo.toml"))).package;

  # Every crate the bridge links (not the bridge itself, which needs these
  # bindings), by file, for rustc's -L and --extern.
  libsOf = d: "${d.lib}/lib";
  deps = bridgeDeps.completeDeps;

  # `cargo`, as the codegen uses it.
  cargo = pkgs.writeShellScriptBin "cargo" ''
    case "$1" in
      metadata)
        exec ${toolchain}/bin/cargo "$@" ;;
      expand)
        # Run from the bridge crate, as `cargo expand --lib`.
        mkdir -p "$TMPDIR/deps"
        for d in ${lib.concatMapStringsSep " " libsOf deps}; do
          ln -sf "$d"/*.rlib "$d"/*.so "$d"/*.dylib "$TMPDIR/deps/" 2>/dev/null || true
        done
        externs=()
        for d in ${lib.concatMapStringsSep " " libsOf bridgeDeps.dependencies}; do
          for f in "$d"/*.rlib "$d"/*.so "$d"/*.dylib; do
            [ -e "$f" ] || continue
            n=$(basename "$f"); n=''${n#lib}; n=''${n%-*}
            externs+=(--extern "$n=$f")
          done
        done
        # What cargo tells every crate it compiles.
        export CARGO_PKG_NAME=${bridgeToml.name} CARGO_CRATE_NAME=${bridgeToml.name} \
          CARGO_PKG_VERSION=${bridgeToml.version} CARGO_MANIFEST_DIR="$PWD"
        status=0
        ${toolchain}/bin/rustc src/lib.rs --crate-name ${bridgeToml.name} \
          --crate-type lib --edition ${bridgeToml.edition} -C panic=abort \
          -Z unpretty=expanded $RUSTFLAGS \
          -L dependency="$TMPDIR/deps" "''${externs[@]}" || status=$?
        # The codegen carries on past a failed expansion; the build doesn't.
        echo $status > "$TMPDIR/expand-status"
        exit $status ;;
      *)
        echo "the bindings build doesn't run cargo $*" >&2
        exit 1 ;;
    esac
  '';
in
pkgs.runCommand "duh-studio-bindings" {
  nativeBuildInputs = [ cargo codegen flutter toolchain ];
} ''
  cp -r ${src} ws
  chmod -R u+w ws
  cd ws/studio
  export HOME=$TMPDIR CARGO_HOME=${cargoHome}
  mkdir -p .dart_tool
  install -m644 ${dartTool}/*.json .dart_tool/
  # The module the codegen writes; the crate needs it to exist to expand.
  : > native/src/frb_generated.rs
  flutter_rust_bridge_codegen generate --no-build-runner --no-auto-upgrade-dependency >&2
  if [ "$(cat $TMPDIR/expand-status 2>/dev/null)" != 0 ]; then
    echo "expanding the bridge crate failed (see above)" >&2
    exit 1
  fi

  mkdir -p $out
  cp -r lib/src/rust $out/dart
  cp native/src/frb_generated.rs $out/frb_generated.rs
''
