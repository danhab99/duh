{
  description = "duh — deduplicative update helper";

  inputs = {
    nixpkgs.url      = "github:NixOS/nixpkgs/nixos-unstable";
    rust-overlay.url = "github:oxalica/rust-overlay";
    flake-utils.url  = "github:numtide/flake-utils";
    # Packs duh Studio and everything it needs into one AppImage file.
    nix-appimage = {
      # Pinned before 3f60392, whose AppRun mounts the bundle one level too
      # deep (/nix/store/store/…) on machines without a /nix/store, i.e.
      # every distro but NixOS. Unpin once that's fixed upstream.
      url = "github:ralismark/nix-appimage/6cdc3f8faa6e37ba2c5d745803b16125688b6b88";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-utils.follows = "flake-utils";
    };
  };

  outputs = { self, nixpkgs, rust-overlay, flake-utils, nix-appimage, ... }:
    # Not Intel Macs: Nix and nixpkgs no longer support them, and Apple and
    # GitHub are stopping too.
    flake-utils.lib.eachSystem [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ] (system:
      let
        overlays = [ (import rust-overlay) ];
        pkgs = import nixpkgs {
          inherit system overlays;
        };

        # duh's version, the command line's and duh Studio's. It's stated here
        # and nowhere else (`checks.versions`): the builds below put it into
        # everything that reports it. cargo and Flutter run by hand, in the
        # dev shells, say 0.0.0. `just release` changes it.
        version = "0.3.4";

        # One toolchain (pinned by flake.lock) for both the package and the dev shell.
        rustToolchain = pkgs.rust-bin.nightly.latest.default.override {
          extensions = [ "rust-src" "rustfmt" "clippy" ];
        };
        # Packages build with the same nightly but without rust-src: when
        # it's present, rustc writes paths into it into every binary's panic
        # messages, and the whole toolchain (1.6 GB) lands in the closure.
        buildToolchain = pkgs.rust-bin.nightly.latest.minimal;
        # The same nightly with Windows' standard library: the CLI and duh
        # Studio for Windows both use it, so they share every crate build.
        windowsToolchain = pkgs.rust-bin.nightly.latest.minimal.override {
          targets = [ "x86_64-pc-windows-gnu" ];
        };

        crates = import ./nix/crates.nix { inherit (pkgs) lib; };
        # Each Cargo.lock's crate graph, made by crate2nix at build time
        # (nix/cargo-nix.nix), not committed.
        cargoNixFor = root: name: import ./nix/cargo-nix.nix {
          inherit pkgs gitDepHashes cargoHome root name;
          inherit (pkgs) crate2nix;
          toolchain = buildToolchain;
        };
        workspaceCargoNix = cargoNixFor ./. "duh";
        launcherCargoNix = cargoNixFor ./studio/windows/launcher "duh-studio-launcher";
        # A build from the workspace's graph.
        workspaceCrates = args:
          let
            given = args.crateOverrides or { };
            # What CARGO_PKG_VERSION is in the two crates that report it. lib
            # isn't one, so a new version doesn't build it again.
            withVersion = { inherit version; };
            # The bridge's generated half (studioBindings), placed into its
            # source wherever it's built, before any other override.
            withBindings = attrs: {
              postUnpack = (attrs.postUnpack or "") + ''
                cp ${studioBindings}/frb_generated.rs "$sourceRoot/src/frb_generated.rs"
              '';
            };
          in
          crates ({
            cargoNix = workspaceCargoNix;
            src = ./.;
            inherit unifyMembers;
          } // args // {
            crateOverrides = given // {
              duh = attrs: withVersion // (given.duh or (_: { })) attrs;
              duh_studio_native = attrs:
                let first = withBindings attrs // withVersion;
                in first // (given.duh_studio_native or (_: { })) (attrs // first);
            };
          });
        # The workspace's members (Cargo.toml); their features are unified
        # in every build from Cargo.nix, as cargo does for a workspace.
        unifyMembers = [ "duh" "duh_studio_native" "lib" ];
        # The command line, crate by crate. Every crate gets the release
        # profile's code generation; the binary itself is linked with fat LTO
        # across all of them, and stripped.
        cliCrates = cratePkgs: toolchain: cliCratesWith cratePkgs toolchain [ "-C lto=fat" "-C strip=symbols" ];
        cliCratesWith = cratePkgs: toolchain: binaryOpts: workspaceCrates {
          pkgs = cratePkgs;
          inherit toolchain;
          rustcOpts = [ "-C panic=abort" ];
          crateOverrides.duh = attrs: {
            extraRustcOpts = attrs.extraRustcOpts ++ binaryOpts;
          };
        };

        # The same binary for working on duh: every crate is the release
        # build's (same store paths, already built), but the binary is linked
        # without LTO and compiled in parallel. Rebuilding after an edit to
        # lib takes seconds instead of minutes; don't ship it.
        duhDev = pkgs.runCommand "duh-dev-${version}" {
          binary = (cliCratesWith pkgs buildToolchain [ "-C codegen-units=16" ]).workspaceMembers.duh.build;
          meta.mainProgram = "duh";
        } ''
          mkdir -p $out/bin
          cp "$binary"/bin/* $out/bin/
        '';
        # duh Studio's bridge to lib, crate by crate. duh reports errors
        # instead of panicking (checks.panicFree), so like the CLI it's built
        # with panic=abort, and every crate it shares with the CLI is the
        # same build. The library itself gets thin LTO, and is stripped.
        studioCrates = cratePkgs: toolchain: workspaceCrates {
          pkgs = cratePkgs;
          inherit toolchain;
          rustcOpts = [ "-C panic=abort" ];
          crateOverrides.duh_studio_native = attrs: {
            # Only the shared library Dart loads; with an rlib beside it,
            # rustc can't run LTO.
            type = [ "cdylib" ];
            extraRustcOpts = attrs.extraRustcOpts ++ [ "-C lto=thin" "-C strip=symbols" ];
          };
        };
        # The library, under the name the app loads (buildRustCrate adds a
        # hash to the file name).
        studioNative = pkgs.runCommand "duh-studio-native-${version}" { } ''
          mkdir -p $out/lib
          cp ${(studioCrates pkgs buildToolchain).workspaceMembers.duh_studio_native.build.lib}/lib/libduh_studio_native-*.so \
            $out/lib/libduh_studio_native.so
        '';

        # The runtime ban (deny.toml), checked on the CLI's crate graph for
        # every platform it lists.
        cliBans = import ./nix/bans.nix {
          inherit pkgs;
          denyToml = ./deny.toml;
          cliFor = cratePkgs: (workspaceCrates {
            pkgs = cratePkgs;
          }).workspaceMembers.duh.build;
        };

        # Each member's tests, built with its test harness and run. They use
        # the same panic=abort crates as the programs (nightly's
        # panic-abort-tests runs each test in its own process), so testing
        # builds nothing but the test binaries.
        testsOf = member: (workspaceCrates {
          inherit pkgs;
          toolchain = buildToolchain;
          rustcOpts = [ "-C panic=abort" ];
          # Only on the test binary; the member's ordinary build stays the
          # one the programs use.
          crateOverrides.${member} = attrs: pkgs.lib.optionalAttrs (attrs.buildTests or false) {
            extraRustcOpts = attrs.extraRustcOpts ++ [ "-Z panic-abort-tests" ];
          };
        }).workspaceMembers.${member}.build.override { runTests = true; };
        # lib's documentation examples, compiled against the built lib as
        # `cargo test` would: rustdoc --test, with lib and its dependencies.
        libDoctests =
          let
            built = (workspaceCrates {
              inherit pkgs;
              toolchain = buildToolchain;
              rustcOpts = [ "-C panic=abort" ];
            }).workspaceMembers.lib.build;
          in
          pkgs.runCommand "duh-lib-doctests" {
            nativeBuildInputs = [ buildToolchain pkgs.stdenv.cc ];
            libs = map (d: "${d.lib}/lib") ([ built ] ++ built.completeDeps);
          } ''
            mkdir deps
            for d in $libs; do ln -sf "$d"/*.rlib "$d"/*.so deps/ 2>/dev/null || true; done
            externs=()
            for d in ${pkgs.lib.concatMapStringsSep " " (d: "${d.lib}/lib") ([ built ] ++ built.dependencies)}; do
              for f in "$d"/*.rlib "$d"/*.so; do
                [ -e "$f" ] || continue
                n=$(basename "$f"); n=''${n#lib}; n=''${n%-*}
                externs+=(--extern "$n=$f")
              done
            done
            rustdoc --test ${./lib}/src/lib.rs --crate-name lib --edition 2024 \
              -C panic=abort -Z unstable-options -Z panic-abort-tests \
              -L dependency=deps "''${externs[@]}" | tee $out
          '';
        duhTests = pkgs.linkFarm "duh-tests" {
          lib = testsOf "lib";
          cli = testsOf "duh";
          studio-native = testsOf "duh_studio_native";
          lib-doctests = libDoctests;
        };

        versions = import ./nix/versions.nix {
          inherit pkgs version;
          members = [
            ./lib
            ./cli
            ./studio/native
            ./studio/windows/launcher
          ];
          pubspec = ./studio/pubspec.yaml;
        };

        # The same nightly with clippy, which only the panic check uses.
        clippyToolchain = pkgs.rust-bin.nightly.latest.minimal.override {
          extensions = [ "clippy" ];
        };
        panicFree = import ./nix/panic-free.nix {
          inherit pkgs;
          crates = workspaceCrates;
          toolchain = buildToolchain;
          clippy = clippyToolchain;
          rustcOpts = [ "-C panic=abort" ];
          members = [
            { dir = ./lib; crate = "lib"; }
            { dir = ./cli; crate = "duh"; }
            { dir = ./studio/native; crate = "duh_studio_native"; }
          ];
        };

        # The CLI as a package: the binary, from the crate graph, once lib's
        # and the CLI's tests and the runtime ban have passed (they're built
        # once and shared by every platform's package; nothing of them ends
        # up in it).
        mkDuh = cratePkgs: toolchain: extra: pkgs.runCommand "duh-${version}" ({
          binary = (cliCrates cratePkgs toolchain).workspaceMembers.duh.build;
          checks = [ cliBans duhTests versions panicFree ];
          meta = with pkgs.lib; {
            description = "deduplicative update helper";
            homepage = "https://github.com/danhab99/duh";
            license = licenses.mit;
            mainProgram = "duh";
            maintainers = [{
              name = "Dan Habot";
              email = "dan.habot@gmail.com";
            }];
          };
        } // removeAttrs extra [ "postInstall" ]) ''
          mkdir -p $out/bin
          cp "$binary"/bin/* $out/bin/
          ${extra.postInstall or ""}
        '';

        # The native build also installs the manual pages, written by duh
        # itself from its command definitions: `man duh`, `man duh-save`, …
        duh = mkDuh pkgs buildToolchain {
          nativeBuildInputs = [ pkgs.installShellFiles ];
          postInstall = ''
            reported=$("$out/bin/duh" --version)
            [ "$reported" = "duh ${version}" ] || { echo "duh reports \"$reported\", not ${version}" >&2; exit 1; }
            "$out/bin/duh" __man man
            installManPage man/*.1
          '';
        };

        # Release builds of the CLI that run anywhere, not only under Nix:
        # fully static for Linux (musl), with nixpkgs' Rust for musl, and
        # cross-compiled for Windows with the same nightly as everything else.
        duhStatic = mkDuh pkgs.pkgsStatic null { };
        duhWindows = mkDuh pkgs.pkgsCross.mingwW64 windowsToolchain { };

        # The command line for macOS, for Macs without Nix: the system's
        # libraries instead of the store's, and signed ad hoc, as Apple
        # silicon requires. Built on a Mac.
        duhMacos = pkgs.runCommand "duh-macos-${version}" {
          binary = (cliCrates pkgs buildToolchain).workspaceMembers.duh.build;
          nativeBuildInputs = [ pkgs.rcodesign (import ./nix/macos-system-libs.nix { inherit pkgs; }) ];
        } ''
          install -Dm755 "$binary/bin/duh" $out/bin/duh
          macos-system-libs $out/bin/duh
          rcodesign sign $out/bin/duh
        '';

        # The command line as a download. A .tar.gz because a program
        # downloaded by itself isn't executable.
        cliTarball = cli: pkgs.runCommand "duh-command-line.tar.gz" { } ''
          tar --sort=name --mtime=@315619200 --owner=0 --group=0 --numeric-owner \
            -C ${cli}/bin -czf $out duh
        '';

        # The git repos every Rust build of duh depends on (see
        # lib/Cargo.toml): the opendal and reqsign forks, and plainwire. One
        # hash covers all the crates in a repo, fetched once.
        gitDepHashes = {
          "opendal-core-0.59.5" = "sha256-t4lGzC0+02qxAEdE2p3i4xCII1pEalEIeeD7PaOwHME=";
          "plainwire_opendal-0.0.0" = "sha256-x5X9QkHZQ84ANDIuof5dYJ4ol5OKx0XKhvi4riFkQkw=";
          "reqsign-google-3.0.4" = "sha256-5WoLABlMbb/vlVmeAzTF02bXdcPXl0iWhVdvhN9R/kY=";
        };

        # Every crate any of duh's lockfiles names, fetched by Nix from the
        # checksums in those lockfiles, in one folder.
        lockFiles = [
          ./Cargo.lock
          ./studio/windows/launcher/Cargo.lock
        ];
        cargoVendor = pkgs.symlinkJoin {
          name = "duh-cargo-vendor";
          paths = map (lockFile: pkgs.rustPlatform.importCargoLock {
            inherit lockFile;
            # Only the hashes for this lockfile's git crates: importCargoLock
            # rejects the rest.
            outputHashes = pkgs.lib.filterAttrs (key: _: builtins.any
              (p: "${p.name}-${p.version}" == key)
              (builtins.fromTOML (builtins.readFile lockFile)).package) gitDepHashes;
          }) lockFiles;
        };
        # The git repos the lockfiles take crates from ("git+URL?rev=R#R"),
        # each pointed at the same folder: Nix fetched those crates too.
        gitSources = pkgs.lib.unique (pkgs.lib.concatMap (lockFile:
          map (p: builtins.head (pkgs.lib.splitString "#" p.source))
            (builtins.filter (p: pkgs.lib.hasPrefix "git+" (p.source or ""))
              (builtins.fromTOML (builtins.readFile lockFile)).package)) lockFiles);
        gitSourceReplacements = pkgs.lib.concatMapStrings (source:
          let
            parts = pkgs.lib.splitString "?rev=" (pkgs.lib.removePrefix "git+" source);
          in ''

            [source."${source}"]
            git = "${builtins.head parts}"
            rev = "${builtins.elemAt parts 1}"
            replace-with = "nix"
          '') gitSources;
        # The dev shells' CARGO_HOME: cargo works offline and takes every
        # crate from Nix's folder above, so it never talks to crates.io.
        # Cargo resolves nothing here: a crate missing from the
        # folder is an error, not a download.
        cargoHome = pkgs.writeTextDir "config.toml" ''
          [net]
          offline = true

          [source.crates-io]
          replace-with = "nix"

          [source.nix]
          directory = "${cargoVendor}"
          ${gitSourceReplacements}
        '';

        # The Dart <-> Rust bindings, written by the codegen at build time
        # (see the file).
        studioBindings = import ./nix/studio-bindings.nix {
          inherit pkgs cargoHome;
          inherit (pkgs) flutter;
          codegen = pkgs.flutter_rust_bridge_codegen;
          toolchain = rustToolchain;
          dartTool = studioDartTool;
          bridgeDeps = (studioCrates pkgs buildToolchain).workspaceMembers.duh_studio_native.build;
          root = ./.;
        };

        # The platform code `flutter create` writes, made by Nix from the
        # pinned Flutter instead of committed (see the file).
        studioScaffold = import ./nix/studio-scaffold.nix {
          inherit pkgs;
          inherit (pkgs) flutter;
        };

        # Studio's source as committed, plus the generated Dart bindings and
        # the version.
        studioSrc = pkgs.runCommand "duh-studio-source" { } ''
          cp -r ${studioOwnSrc} $out
          chmod -R u+w $out
          mkdir -p $out/lib/src
          cp -r ${studioBindings}/dart $out/lib/src/rust
          echo "version: ${version}" >> $out/pubspec.yaml
        '';
        studioOwnSrc = builtins.path {
          path = ./studio;
          name = "duh-studio-own-source";
          filter = path: type:
            let base = builtins.baseNameOf path; in
            !(builtins.elem base [ "target" "build" ".dart_tool" "native" "macos-runner" ])
            # Rendered screens, which `screens` below makes.
            && !(base == "out" && builtins.baseNameOf (builtins.dirOf path) == "test_screens");
        };

        # duh Studio's screens, rendered from a believable fake project in
        # light and dark: the README's and the tutorial's pictures.
        # `just docs-screens` copies them into docs/images.
        screens = pkgs.flutter.buildFlutterApplication {
          pname = "duh-studio-screens";
          inherit version;
          src = studioSrc;
          pubspecLock = studioPubspecLock;
          buildPhase = ''
            runHook preBuild
            flutter test --no-pub --update-goldens \
              --dart-define=ICONS=${pkgs.flutter.sdk}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf \
              test_screens/screens_test.dart
            runHook postBuild
          '';
          installPhase = ''
            runHook preInstall
            mkdir -p $out $debug
            cp test_screens/out/*.png $out/
            runHook postInstall
          '';
        };

        # Studio's tests in the sandbox: the widget tests against a fake
        # engine, and the real engine through the bridge (the library Nix
        # built above).
        studioTest = pkgs.flutter.buildFlutterApplication {
          pname = "duh-studio-test";
          inherit version;
          src = studioSrc;
          pubspecLock = studioPubspecLock;
          buildPhase = ''
            runHook preBuild
            DUH_STUDIO_NATIVE=${studioNative}/lib/libduh_studio_native.so \
              flutter test --no-pub test/
            runHook postBuild
          '';
          installPhase = ''
            runHook preInstall
            mkdir -p $debug
            touch $out
            runHook postInstall
          '';
        };

        # Studio's pub lock, which Nix reads as JSON (it can't parse YAML):
        # converted here, at build time, from the committed pubspec.lock.
        studioPubspecLock = pkgs.lib.importJSON (pkgs.runCommand "pubspec.lock.json" {
          nativeBuildInputs = [ pkgs.yq ];
        } "yq . ${./studio/pubspec.lock} > $out");


        # Studio's .dart_tool, as Nix's Flutter builds set it up: the package
        # list (every package a store path Nix fetched from pubspec.lock) and
        # the package graph Flutter reads beside it. The studio dev shell
        # installs these, so Flutter there never needs pub.
        # The package config depends only on pubspec.yaml and the lock, so
        # it comes from Studio's own source (not built; only read).
        studioPackageConfig = (pkgs.flutter.buildFlutterApplication {
          pname = "duh-studio-packages";
          inherit version;
          src = studioOwnSrc;
          pubspecLock = studioPubspecLock;
        }).packageConfig;
        studioDartTool = pkgs.runCommand "duh-studio-dart-tool" {
          nativeBuildInputs = [ (pkgs.python3.withPackages (p: [ p.pyyaml ])) ];
        } ''
          mkdir -p .dart_tool $out
          cp ${./studio/pubspec.yaml} pubspec.yaml
          cp ${studioPackageConfig} .dart_tool/package_config.json
          python3 ${pkgs.path}/pkgs/build-support/dart/pub2nix/package-graph.py \
            > .dart_tool/package_graph.json
          cp .dart_tool/*.json $out/
        '';

        # duh Studio, the desktop app: `nix run .#studio`.
        studio = if pkgs.stdenv.isDarwin then studioMacos.package else studioLinux;

        # For macOS, as an .app, built on a Mac (see the file).
        studioMacos = import ./nix/studio-macos.nix {
          inherit pkgs version studioSrc studioPubspecLock studioCrates;
          toolchain = buildToolchain;
        };

        # Font settings for Studio on Linux: this flake's, with one font that's
        # always there (makeFontsConf adds DejaVu) and wherever the machine
        # keeps its own.
        studioFonts = pkgs.makeFontsConf {
          fontDirectories = [ ];
          # By default it reads the machine's /etc/fonts.
          includes = [ "${pkgs.fontconfig.out}/etc/fonts/conf.d" ];
          impureFontDirectories = [
            "/run/current-system/sw/share/X11/fonts"
            "/usr/share/fonts"
            "/usr/local/share/fonts"
            "~/.local/share/fonts"
            "~/.fonts"
            "~/.nix-profile/share/fonts"
          ];
        };

        studioLinux = pkgs.flutter.buildFlutterApplication {
          pname = "duh-studio";
          inherit version;
          src = studioSrc;
          pubspecLock = studioPubspecLock;
          # Flutter's Linux runner, from the scaffold. Flutter writes the
          # plugin registrant into it as it builds; that's why this build
          # isn't told --no-pub. Pub itself still doesn't run: Nix wrote the
          # package config from pubspec.lock, one derivation per
          # package, and Flutter skips pub for a config it didn't write
          # ("Skipping pub get: generated by third-party").
          preConfigure = ''
            cp -r ${studioScaffold}/linux linux
            chmod -R u+w linux
          '';
          # A launcher entry, so the app shows up in rofi, application menus
          # and anything else that reads share/applications.
          nativeBuildInputs = [ pkgs.copyDesktopItems ];
          desktopItems = [
            (pkgs.makeDesktopItem {
              name = "duh-studio";
              desktopName = "duh Studio";
              genericName = "Version history for your files";
              comment = "Keep every version of every file";
              exec = "duh-studio %f";
              icon = "duh-studio";
              categories = [ "Utility" ];
              keywords = [ "version" "history" "backup" "duh" ];
            })
          ];
          postInstall = ''
            cp ${studioNative}/lib/libduh_studio_native.so "$out/app/$pname/lib/"
            # `duh-studio` for dmenu and the shell; `duh_studio` is Flutter's name.
            ln -s duh_studio "$out/bin/duh-studio"
            install -Dm644 ${./studio/assets/duh-studio.svg} \
              "$out/share/icons/hicolor/scalable/apps/duh-studio.svg"
          '';
          # Studio brings its own graphics driver and font settings, always, so
          # it can't matter what the machine has.
          #
          # Left alone, Nix's OpenGL uses the machine's drivers, from
          # /run/opengl-driver. Only NixOS has that, and a Mesa there that's
          # newer than this flake's nixpkgs needs a newer glibc than Studio's
          # and can't be loaded; either way the app aborted as it started. So
          # it's this flake's Mesa: Intel, AMD, and software rendering.
          #
          # NVIDIA's own driver can't be brought along (it has to match the one
          # in the machine's kernel), and its X server has no OpenGL to offer
          # Mesa. There, Flutter draws without OpenGL, on the processor.
          #
          # The machine's /etc/fonts can be newer than Studio's fontconfig too,
          # which then complains about every line it doesn't know. Its fonts
          # are still found, for scripts that Studio's own don't cover.
          extraWrapProgramArgs = pkgs.lib.concatStringsSep " " [
            "--unset __EGL_VENDOR_LIBRARY_DIRS"
            "--set __EGL_VENDOR_LIBRARY_FILENAMES ${pkgs.mesa}/share/glvnd/egl_vendor.d/50_mesa.json"
            "--set __GLX_VENDOR_LIBRARY_NAME mesa"
            "--set LIBGL_DRIVERS_PATH ${pkgs.mesa}/lib/dri"
            # Mesa looks for GBM and Vulkan drivers too, and would load the
            # machine's.
            "--unset GBM_BACKEND"
            "--set GBM_BACKENDS_PATH ${pkgs.mesa}/lib/gbm"
            "--unset VK_ICD_FILENAMES"
            # Nor the add-ons a system registers for every Vulkan program.
            "--set VK_LOADER_LAYERS_DISABLE ${pkgs.lib.escapeShellArg "~implicit~"}"
            "--set VK_DRIVER_FILES ${pkgs.mesa}/share/vulkan/icd.d/lvp_icd.${pkgs.stdenv.hostPlatform.parsed.cpu.name}.json"
            # Where OpenGL on X11 (GLX) finds that Mesa.
            "--prefix LD_LIBRARY_PATH : ${pkgs.mesa}/lib"
            "--set FONTCONFIG_FILE ${studioFonts}"
            "--run"
            (pkgs.lib.escapeShellArg ''
              if [ -e /proc/driver/nvidia/version ]; then
                export FLUTTER_LINUX_RENDERER="''${FLUTTER_LINUX_RENDERER:-software}"
              fi
            '')
          ];
          meta.mainProgram = "duh-studio";
        };

        # The built app starts headless and reaches duh's engine.
        studioSmoke = pkgs.runCommand "duh-studio-smoke" {
          nativeBuildInputs = [ pkgs.xvfb-run pkgs.coreutils ];
        } ''
          export HOME=$PWD
          # The sandbox has no graphics drivers, like a distro other than
          # NixOS as far as Nix's OpenGL can see. Only the X server is
          # given Mesa here: the package has to bring its own.
          LIBGL_DRIVERS_PATH=${pkgs.mesa}/lib/dri \
          __EGL_VENDOR_LIBRARY_DIRS=${pkgs.mesa}/share/glvnd/egl_vendor.d \
          LD_LIBRARY_PATH=${pkgs.mesa}/lib \
            timeout 180 xvfb-run -a -s "-screen 0 1280x800x24 +extension GLX" \
            env -u LIBGL_DRIVERS_PATH -u __EGL_VENDOR_LIBRARY_DIRS -u LD_LIBRARY_PATH \
            FLUTTER_LINUX_RENDERER=opengl \
            ${studio}/bin/duh_studio --smoke 2> >(tee errors >&2) | tee $out
          grep -qx "duh Studio: engine ${version}" $out || { echo "expected engine ${version}" >&2; cat $out; exit 1; }
          # The engine answers even when the window can't draw.
          if grep -E "Failed to create OpenGL context|Could not make the context current" errors; then
            echo "duh Studio has no working OpenGL" >&2; exit 1
          fi
          # (The sandbox has no /etc/fonts, so look for it in the settings.)
          if grep -i fontconfig errors || grep '<include[^>]*>/etc/fonts' ${studioFonts}; then
            echo "duh Studio's font settings aren't its own" >&2; exit 1
          fi
        '';

        # Studio starts on a system newer than this flake. There, the machine's
        # graphics driver needs libraries Studio's can't give it, and its
        # /etc/fonts has settings Studio's fontconfig doesn't know. 0.3.3
        # crashed on one. The sandbox can't have such a system, so PRoot shows
        # the app one: a driver that can't be loaded, at the paths NixOS uses.
        studioNewerSystem = pkgs.runCommandCC "duh-studio-newer-system" {
          nativeBuildInputs = [ pkgs.xvfb-run pkgs.proot ];
        } ''
          export HOME=$PWD
          mkdir -p driver/lib/gbm driver/share/glvnd/egl_vendor.d fonts/conf.d
          echo 'int newer(void) { return 1; }' > newer.c
          $CC -shared -fPIC newer.c -o libnewer.so
          echo 'int newer(void); int driver(void) { return newer(); }' > driver.c
          $CC -shared -fPIC driver.c -L. -lnewer -o driver/lib/libEGL_mesa.so.0
          rm libnewer.so
          cp driver/lib/libEGL_mesa.so.0 driver/lib/libGLX_mesa.so.0
          cp driver/lib/libEGL_mesa.so.0 driver/lib/gbm/dri_gbm.so
          echo '{"file_format_version": "1.0.0", "ICD": {"library_path": "/run/opengl-driver/lib/libEGL_mesa.so.0"}}' \
            > driver/share/glvnd/egl_vendor.d/50_mesa.json
          echo '<fontconfig><include>/etc/fonts/conf.d</include></fontconfig>' > fonts/fonts.conf
          echo '<fontconfig><match><edit name="family"><const>newer</const></edit></match></fontconfig>' \
            > fonts/conf.d/48-newer.conf

          cat > app <<EOF
          #!${pkgs.runtimeShell}
          unset LIBGL_DRIVERS_PATH __EGL_VENDOR_LIBRARY_DIRS LD_LIBRARY_PATH
          export FLUTTER_LINUX_RENDERER=opengl
          exec proot -b $PWD/driver:/run/opengl-driver -b $PWD/fonts:/etc/fonts ${studio}/bin/duh-studio --smoke
          EOF
          chmod +x app
          # Only the X server is given Mesa here.
          LIBGL_DRIVERS_PATH=${pkgs.mesa}/lib/dri \
          __EGL_VENDOR_LIBRARY_DIRS=${pkgs.mesa}/share/glvnd/egl_vendor.d \
          LD_LIBRARY_PATH=${pkgs.mesa}/lib \
            timeout 180 xvfb-run -a -s "-screen 0 1280x800x24 +extension GLX" ./app > log 2>&1 || { cat log >&2; exit 1; }
          cat log
          grep -qx "duh Studio: engine ${version}" log
          if grep -E "Failed to create OpenGL context|Could not make the context current|Fontconfig" log; then
            echo "duh Studio used the machine's graphics driver or font settings" >&2; exit 1
          fi
          cp log $out
        '';

        # The Windows .exe starts under Wine and reaches duh's engine.
        studioWindowsSmoke = pkgs.runCommand "duh-studio-windows-smoke" {
          nativeBuildInputs = [ pkgs.wine64 pkgs.xvfb-run pkgs.coreutils ];
        } ''
          export HOME=$PWD WINEPREFIX=$PWD/wine WINEDLLOVERRIDES="mscoree,mshtml="
          timeout 300 xvfb-run -a wine ${studioWindows.exe} --smoke > log 2>&1 || true
          grep "duh Studio" log | tee $out
          grep -qx "duh Studio: engine ${version}" $out || { echo "expected engine ${version}" >&2; cat log; exit 1; }
        '';

        # duh Studio as one file for any Linux, with everything it needs inside.
        studioAppImage = nix-appimage.lib.${system}.mkAppImage {
          program = "${studio}/bin/duh-studio";
          name = "duh-studio.AppImage";
          apprun = import ./nix/appimage-launcher.nix {
            inherit (pkgs) pkgsStatic;
            inherit nix-appimage;
          };
        };

        # duh Studio for Windows, as one .exe, built here (see the file).
        studioWindows = import ./nix/studio-windows.nix {
          inherit pkgs version studioSrc studioScaffold studioPubspecLock crates studioCrates launcherCargoNix;
          toolchain = windowsToolchain;
        };

        # Everything a release ships that this system builds, in one folder:
        # its own app and command line, and on x86_64 Linux the Windows ones
        # too. CI builds it on every system in the release workflow's matrix
        # and uploads its files as they are. The files are links to the builds
        # themselves, not copies: uploading reads through them, and the store
        # doesn't hold every release file twice.
        #
        # The names are for people who don't know what x86_64 or aarch64 is:
        # the program, the system, then the computer as its owner would
        # describe it. The release page explains each one, so a new file needs
        # a line there too (.github/workflows/release.yml).
        ci = pkgs.linkFarm "duh-release" {
          x86_64-linux = {
            "duh-studio-linux-intel-amd.AppImage" = studioAppImage;
            "duh-studio-windows.exe" = studioWindows.exe;
            "duh-command-line-linux-intel-amd.tar.gz" = cliTarball duhStatic;
            "duh-command-line-windows.exe" = "${duhWindows}/bin/duh.exe";
          };
          aarch64-linux = {
            "duh-studio-linux-arm.AppImage" = studioAppImage;
            "duh-command-line-linux-arm.tar.gz" = cliTarball duhStatic;
          };
          aarch64-darwin = {
            "duh-studio-mac-m1-or-newer.zip" = studioMacos.zip;
            "duh-command-line-mac-m1-or-newer.tar.gz" = cliTarball duhMacos;
          };
        }.${system};

        # demo.sh sets the standard: it must pass against the Nix-built binary.
        demo = pkgs.runCommand "duh-demo" {
          nativeBuildInputs = with pkgs; [
            bash
            coreutils
            gawk
            gnugrep
            gnused
            python3
            rclone  # serves S3 for the demo's remote section
            time
          ];
        } ''
          mkdir work
          DUH=${duh}/bin/duh bash ${./demo.sh} "$PWD/work" > $out || { cat $out; exit 1; }
          cat $out
        '';
      in
      {
        packages = {
          inherit duhTests cliBans duhDev studioScaffold studioBindings;
          inherit ci duh studio screens;
          # What CI keeps between runs (see the file).
          buildCache = import ./nix/build-cache.nix { inherit pkgs; };
          default = duh;
        } // pkgs.lib.optionalAttrs pkgs.stdenv.isLinux {
          inherit duhStatic duhWindows studioAppImage;
          # `nix build .#studioWindows` is the .exe; its pieces build alone
          # as .#studioWindows.kernel, .aot, .runner, .native, .bundle.
          studioWindows = studioWindows.launcher // studioWindows;
        };

        checks = {
          inherit duh demo versions panicFree;
        } // pkgs.lib.optionalAttrs pkgs.stdenv.isLinux {
          inherit studioTest studioSmoke studioNewerSystem;
        } // pkgs.lib.optionalAttrs (system == "x86_64-linux") {
          inherit studioWindowsSmoke;
        };

        devShells = {
          default = with pkgs; mkShell {
            buildInputs = [
              cargo-machete
              gdb
              just
              pkg-config
              pkgs.rust-analyzer
              rustToolchain
              time
            ];

            RUST_SRC_PATH = "${rustToolchain}/lib/rustlib/src/rust/library";
            CARGO_HOME = cargoHome;
          };

          # What demo.sh needs, with the Nix-built duh.
          duh = pkgs.mkShell {
            buildInputs = with pkgs; [ duh python3 rclone time ];
          };

          # Working on duh Studio: Flutter and Rust. The generated parts
          # (bindings, Flutter's platform code) come from Nix's builds:
          # `just studio-generated` puts them in the tree.
          # Crates and Dart packages both come from Nix: cargo through
          # CARGO_HOME, Flutter through the .dart_tool above, which entering
          # the shell installs. Run Flutter with --no-pub so it uses them.
          studio = pkgs.mkShell {
            buildInputs = with pkgs; [
              flutter
              rustToolchain
              pkg-config
              just
              yq
            ];
            CARGO_HOME = cargoHome;
            DUH_DART_TOOL = studioDartTool;
            shellHook = ''
              root=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
              if [ -f "$root/studio/pubspec.yaml" ]; then
                mkdir -p "$root/studio/.dart_tool"
                install -m644 "$DUH_DART_TOOL"/*.json "$root/studio/.dart_tool/"
              fi
            '';
          };
        };

        apps = {
          duh = flake-utils.lib.mkApp {
            drv = duh;
            exePath = "/bin/duh";
          };

          studio = flake-utils.lib.mkApp {
            drv = studio;
            exePath = "/bin/duh-studio";
          };

          default = self.apps.${system}.duh;
        };

        inherit version;
      }
    );
}
