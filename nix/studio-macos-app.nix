# "DUH Studio.app", put together from its built pieces (see
# studio-macos.nix) and signed. Nothing in here runs a macOS program, so it
# works on any system; only its pieces need a Mac.
{ pkgs, version, framework, runner, aot, native, assets, minimumSystem }:
let
  inherit (pkgs) lib;

  plist = name: values: pkgs.writeText name (lib.generators.toPlist { escape = true; } values);
  infoPlist = plist "Info.plist" {
    CFBundleDevelopmentRegion = "en";
    CFBundleDisplayName = "DUH Studio";
    CFBundleExecutable = "duh-studio";
    CFBundleIconFile = "duh-studio";
    CFBundleIdentifier = "dev.duh.studio";
    CFBundleInfoDictionaryVersion = "6.0";
    CFBundleName = "DUH Studio";
    CFBundlePackageType = "APPL";
    CFBundleShortVersionString = version;
    CFBundleVersion = version;
    LSApplicationCategoryType = "public.app-category.productivity";
    LSMinimumSystemVersion = minimumSystem;
    NSHighResolutionCapable = true;
    NSPrincipalClass = "NSApplication";
  };
  # Flutter looks for the app's code by this identifier.
  appFrameworkPlist = plist "App-Info.plist" {
    CFBundleDevelopmentRegion = "en";
    CFBundleExecutable = "App";
    CFBundleIdentifier = "io.flutter.flutter.app";
    CFBundleInfoDictionaryVersion = "6.0";
    CFBundleName = "App";
    CFBundlePackageType = "FMWK";
    CFBundleShortVersionString = version;
    CFBundleVersion = version;
  };

  # An .icns file is PNGs, each behind a four-letter size code and a length.
  icon = pkgs.runCommand "duh-studio.icns" {
    nativeBuildInputs = [ pkgs.librsvg pkgs.python3 ];
  } ''
    for s in 128 256 512 1024; do
      rsvg-convert -w $s -h $s ${../studio/assets/duh-studio.svg} -o $s.png
    done
    python3 - $out <<'EOF'
    import struct, sys
    body = b""
    for code, size in (b"ic07", 128), (b"ic08", 256), (b"ic09", 512), (b"ic10", 1024):
        png = open(f"{size}.png", "rb").read()
        body += code + struct.pack(">I", len(png) + 8) + png
    open(sys.argv[1], "wb").write(b"icns" + struct.pack(">I", len(body) + 8) + body)
    EOF
  '';
in
pkgs.runCommand "duh-studio-macos-app-${version}" {
  nativeBuildInputs = [ pkgs.rcodesign (import ./macos-system-libs.nix { inherit pkgs; }) ];
} ''
  app="$out/DUH Studio.app"
  contents="$app/Contents"
  mkdir -p "$contents/MacOS" "$contents/Resources" "$contents/Frameworks"
  cp ${infoPlist} "$contents/Info.plist"
  cp ${icon} "$contents/Resources/duh-studio.icns"
  cp ${runner}/duh-studio "$contents/MacOS/"
  cp ${native}/libduh_studio_native.dylib "$contents/Frameworks/"

  cp -R ${framework}/FlutterMacOS.framework "$contents/Frameworks/"
  chmod -R u+w "$contents"
  # Only compiling needs these.
  rm -rf "$contents"/Frameworks/FlutterMacOS.framework/{Headers,Modules} \
    "$contents"/Frameworks/FlutterMacOS.framework/Versions/A/{Headers,Modules}

  fw="$contents/Frameworks/App.framework"
  mkdir -p "$fw/Versions/A/Resources"
  cp ${aot}/App "$fw/Versions/A/App"
  cp ${appFrameworkPlist} "$fw/Versions/A/Resources/Info.plist"
  cp -R ${assets} "$fw/Versions/A/Resources/flutter_assets"
  ln -s A "$fw/Versions/Current"
  ln -s Versions/Current/App "$fw/App"
  ln -s Versions/Current/Resources "$fw/Resources"
  chmod -R u+w "$contents"

  # The app must run on a Mac without Nix.
  macos-system-libs "$contents/MacOS/duh-studio" \
    "$contents/Frameworks/libduh_studio_native.dylib" "$fw/Versions/A/App"

  # Ad hoc, from the inside out.
  rcodesign sign "$app"
''
