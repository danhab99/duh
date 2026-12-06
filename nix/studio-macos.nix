# DUH Studio for macOS, built on a Mac by Nix alone: no Xcode.
#
# `flutter build macos` is a front for Xcode. As on Windows (see
# studio-windows.nix), a Flutter app is just a few pieces, and each can be
# made without it:
#
#   1. The Dart code compiled to a kernel file, by Flutter's compiler, told
#      the target is macOS.
#   2. That kernel turned into machine code (App.framework) by Flutter's
#      gen_snapshot for macOS and clang, with the flags Flutter's tool uses.
#   3. The small program that opens the window (studio/macos-runner), compiled
#      with clang against Flutter's prebuilt FlutterMacOS.framework.
#   4. DUH's engine, as a dylib.
#
# They're put together as "DUH Studio.app" and signed ad hoc, which Apple
# silicon requires of every program. That isn't a developer's signature:
# macOS asks before it opens a downloaded copy the first time.
#
# gen_snapshot only runs on macOS, so this can't be built on Linux.
{ pkgs, version, studioSrc, studioPubspecLock, studioCrates, toolchain }:
let
  flutter = pkgs.flutter;
  sdk = flutter.sdk;
  engineVersion = flutter.engineVersion;
  # What nixpkgs' compiler, and so every program here, is built for.
  minimumSystem = pkgs.stdenv.hostPlatform.darwinMinVersion;
  dartArch = if pkgs.stdenv.hostPlatform.isAarch64 then "arm64" else "x64";

  engineZip = path: hash: pkgs.fetchurl {
    url = "https://storage.googleapis.com/flutter_infra_release/flutter/${engineVersion}/${path}";
    inherit hash;
  };
  # Both are for Intel and Apple silicon alike.
  framework = pkgs.runCommand "flutter-macos-framework-${engineVersion}" {
    src = engineZip "darwin-x64-release/FlutterMacOS.framework.zip"
      "sha256-pbwMp7OZqm8MyVrr+VKvgIg4Ar4uk+F4PXFkXbuf5Yk=";
    nativeBuildInputs = [ pkgs.unzip ];
  } ''
    unzip -q $src
    mkdir -p $out/FlutterMacOS.framework
    unzip -q FlutterMacOS.framework.zip -d $out/FlutterMacOS.framework
  '';
  genSnapshot = pkgs.runCommand "flutter-macos-gen-snapshot-${engineVersion}" {
    src = engineZip "darwin-x64-release/gen_snapshot.zip"
      "sha256-67qSg9tFYUtOeh/VJZz+8PZjNvtkRHi1CpXW5DYam88=";
    nativeBuildInputs = [ pkgs.unzip ];
  } ''
    mkdir -p $out/bin
    unzip -q $src -d $out/bin
    chmod +x $out/bin/*
  '';

  # 1. Dart → kernel, and the app's assets (fonts, shaders, manifest).
  kernel = flutter.buildFlutterApplication {
    pname = "duh-studio-macos-kernel";
    inherit version;
    src = studioSrc;
    pubspecLock = studioPubspecLock;
    # Only for what it leaves out: the "linux" build brings in GTK.
    targetFlutterPlatform = "web";
    # Flutter's tool asks which macOS it's on (sw_vers).
    nativeBuildInputs = pkgs.lib.optional pkgs.stdenv.isDarwin pkgs.darwin.DarwinTools;
    buildPhase = ''
      runHook preBuild
    '' + pkgs.lib.optionalString (pkgs.stdenv.hostPlatform.system == "aarch64-darwin") ''
      # Flutter's shader compiler for macOS is only made for Intel.
      if ! /usr/bin/arch -x86_64 /usr/bin/true; then
        echo "Building DUH Studio on Apple silicon needs Rosetta: softwareupdate --install-rosetta" >&2
        exit 1
      fi
    '' + ''
      flutter build bundle --no-pub --release --target-platform darwin \
        --asset-dir build/flutter_assets
      ${sdk}/bin/cache/dart-sdk/bin/dartaotruntime \
        ${sdk}/bin/cache/dart-sdk/bin/snapshots/frontend_server_aot.dart.snapshot \
        --sdk-root ${sdk}/bin/cache/artifacts/engine/common/flutter_patched_sdk_product/ \
        --target=flutter \
        --no-print-incremental-dependencies \
        -Ddart.vm.profile=false -Ddart.vm.product=true \
        --delete-tostring-package-uri=dart:ui \
        --delete-tostring-package-uri=package:flutter \
        --aot --tfa --target-os macos \
        --packages .dart_tool/package_config.json \
        --output-dill build/app.dill \
        --verbosity=error \
        package:duh_studio/main.dart
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p $out
      cp build/app.dill $out/
      cp -r build/flutter_assets $out/
      runHook postInstall
    '';
  };

  # 2. kernel → machine code, as Flutter's AOTSnapshotter does it.
  aot = pkgs.stdenv.mkDerivation {
    pname = "duh-studio-macos-aot";
    inherit version;
    dontUnpack = true;
    buildPhase = ''
      ${genSnapshot}/bin/gen_snapshot_${dartArch} --deterministic \
        --snapshot_kind=app-aot-assembly --assembly=app.S ${kernel}/app.dill
      $CC -c app.S -o app.o
      $CC -dynamiclib -fapplication-extension \
        -install_name @rpath/App.framework/App -o App app.o
      $STRIP -x App
    '';
    installPhase = "install -Dm755 App $out/App";
    dontFixup = true;
  };

  # 3. The window.
  runner = pkgs.stdenv.mkDerivation {
    pname = "duh-studio-macos-runner";
    inherit version;
    src = ../studio/macos-runner;
    buildPhase = ''
      $CC -fobjc-arc -O2 -Wall -I${../studio/window/macos} \
        main.m ${../studio/window/macos}/window_card.m -o duh-studio \
        -F${framework} -framework FlutterMacOS -framework Cocoa -framework UserNotifications \
        -Wl,-rpath,@executable_path/../Frameworks
    '';
    installPhase = "install -Dm755 duh-studio $out/duh-studio";
    dontFixup = true;
  };

  # 4. DUH's engine as a dylib.
  native = pkgs.runCommand "duh-studio-native-macos-${version}" { } ''
    install -Dm755 ${(studioCrates pkgs toolchain).workspaceMembers.duh_studio_native.build.lib}/lib/libduh_studio_native-*.dylib \
      $out/libduh_studio_native.dylib
  '';

  app = import ./studio-macos-app.nix {
    inherit pkgs version framework runner aot native minimumSystem;
    assets = "${kernel}/flutter_assets";
  };
in
{
  inherit kernel aot runner native app;

  # For `nix run`, and for the Applications folder Home Manager links.
  package = pkgs.runCommand "duh-studio-${version}" {
    meta.mainProgram = "duh-studio";
  } ''
    mkdir -p $out/Applications $out/bin
    cp -R "${app}/DUH Studio.app" $out/Applications/
    # Not a link: macOS finds the app's files from the path it was started by.
    cat > $out/bin/duh-studio <<EOF
    #!/bin/sh
    exec "$out/Applications/DUH Studio.app/Contents/MacOS/duh-studio" "\$@"
    EOF
    chmod +x $out/bin/duh-studio
  '';

  # For a release: the app alone, zipped with its links kept.
  zip = pkgs.runCommand "duh-studio-macos.zip" { nativeBuildInputs = [ pkgs.zip ]; } ''
    cp -R "${app}/DUH Studio.app" .
    chmod -R u+w "DUH Studio.app"
    find "DUH Studio.app" -exec touch -h -d @315619200 {} +
    find "DUH Studio.app" | LC_ALL=C sort | zip -qXy -@ out.zip
    mv out.zip $out
  '';
}
