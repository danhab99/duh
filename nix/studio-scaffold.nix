# The platform code `flutter create` writes for duh Studio: the Linux and
# Windows runners and their CMake files. It isn't duh's code, so it isn't in
# the repository; Nix makes it from the pinned Flutter whenever a build
# needs it, the same way every time.
#
# duh's own changes to it are applied here, declaratively, instead of being
# edits to committed copies. If a Flutter update changes the template so a
# change no longer applies, the build fails and says which one.
#
# The plugin registrants (`*/flutter/generated_plugin*`) aren't here either:
# they depend on duh's packages, so Flutter writes them during the builds
# that know those (see flake.nix and nix/studio-windows.nix).
{ pkgs, flutter }:

pkgs.runCommand "duh-studio-scaffold-${flutter.version}" {
  nativeBuildInputs = [ flutter ];
} ''
  export HOME=$TMPDIR
  flutter config --no-analytics >/dev/null
  flutter create --offline --no-pub --platforms=linux,windows \
    --project-name duh_studio --org dev.duh app >/dev/null

  mkdir $out
  cp -r app/linux app/windows $out/
  chmod -R u+w $out

  # The name people see: "duh Studio", not the package name. On Linux it's in
  # the window's own title bar (GNOME, Wayland) or the window manager's.
  substituteInPlace $out/linux/runner/my_application.cc \
    --replace-fail 'gtk_header_bar_set_title(header_bar, "duh_studio")' \
      'gtk_header_bar_set_title(header_bar, "duh Studio")' \
    --replace-fail 'gtk_window_set_title(window, "duh_studio")' \
      'gtk_window_set_title(window, "duh Studio")'

  cd $out/windows/runner
  substituteInPlace main.cpp \
    --replace-fail 'window.Create(L"duh_studio",' 'window.Create(L"duh Studio",'
  substituteInPlace Runner.rc \
    --replace-fail '"CompanyName", "dev.duh"' '"CompanyName", "duh"' \
    --replace-fail '"FileDescription", "duh_studio"' '"FileDescription", "duh Studio"' \
    --replace-fail '"InternalName", "duh_studio"' '"InternalName", "duh Studio"' \
    --replace-fail '"ProductName", "duh_studio"' '"ProductName", "duh Studio"'
  # The template stamps the year it ran; pin the line, so the scaffold is
  # the same whenever it's made.
  grep -q '"LegalCopyright", "Copyright (C) [0-9]* dev.duh. All rights reserved."' Runner.rc
  sed -i 's/"LegalCopyright", "Copyright (C) [0-9]* dev.duh. All rights reserved."/"LegalCopyright", "Copyright (C) 2026 duh. All rights reserved."/' Runner.rc

  # Built with MinGW, not MSVC: windres wants forward slashes, and MinGW's
  # linker doesn't embed the manifest as MSVC's does, so the resource script
  # carries it (per-monitor DPI awareness and the Windows 10+ entry).
  substituteInPlace Runner.rc \
    --replace-fail '"resources\\app_icon.ico"' '"resources/app_icon.ico"'
  cat >> Runner.rc <<'EOF'

// MinGW's linker doesn't embed the manifest as MSVC's does, so the resource
// script carries it: per-monitor DPI awareness and the Windows 10+ entry.
1 24 "runner.exe.manifest"
EOF
''
