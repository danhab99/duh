# The platform code `flutter create` writes for DUH Studio: the Linux and
# Windows runners and their CMake files. It isn't DUH's code, so it isn't in
# the repository; Nix makes it from the pinned Flutter whenever a build
# needs it, the same way every time.
#
# DUH's own changes to it are applied here, declaratively, instead of being
# edits to committed copies. If a Flutter update changes the template so a
# change no longer applies, the build fails and says which one.
#
# The plugin registrants (`*/flutter/generated_plugin*`) aren't here either:
# they depend on DUH's packages, so Flutter writes them during the builds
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

  # The name people see: "DUH Studio", not the package name. On Linux it's in
  # the window's own title bar (GNOME, Wayland) or the window manager's.
  substituteInPlace $out/linux/runner/my_application.cc \
    --replace-fail 'gtk_header_bar_set_title(header_bar, "duh_studio")' \
      'gtk_header_bar_set_title(header_bar, "DUH Studio")' \
    --replace-fail 'gtk_window_set_title(window, "duh_studio")' \
      'gtk_window_set_title(window, "DUH Studio")'

  # Quick save's window moves (studio/window/linux): the window becomes the
  # card in front of the editor, and goes back.
  # Its own card on Wayland desktops with overlays needs gtk-layer-shell,
  # linked ahead of everything else: it stands in for part of
  # libwayland-client, so it has to be found first.
  cp ${../studio/window/linux}/*.h ${../studio/window/linux}/*.cc $out/linux/runner/
  substituteInPlace $out/linux/runner/CMakeLists.txt \
    --replace-fail '"my_application.cc"' '"my_application.cc" "window_card.cc" "notify.cc" "overlay_card.cc"' \
    --replace-fail 'target_link_libraries(''${BINARY_NAME} PRIVATE flutter)' \
      'pkg_check_modules(LAYER_SHELL REQUIRED IMPORTED_TARGET gtk-layer-shell-0)
target_link_libraries(''${BINARY_NAME} PRIVATE PkgConfig::LAYER_SHELL)
target_link_libraries(''${BINARY_NAME} PRIVATE flutter)'
  substituteInPlace $out/linux/runner/my_application.cc \
    --replace-fail '#include "flutter/generated_plugin_registrant.h"' \
      '#include "flutter/generated_plugin_registrant.h"
#include "window_card.h"' \
    --replace-fail '  fl_register_plugins(FL_PLUGIN_REGISTRY(view));' \
      '  fl_register_plugins(FL_PLUGIN_REGISTRY(view));
  window_card_register(window, view);'

  cd $out/windows/runner
  substituteInPlace main.cpp \
    --replace-fail 'window.Create(L"duh_studio",' 'window.Create(L"DUH Studio",'

  # Quick save's window moves (studio/window/windows), as on Linux.
  cp ${../studio/window/windows}/window_card.h ${../studio/window/windows}/window_card.cpp .
  substituteInPlace CMakeLists.txt \
    --replace-fail '"flutter_window.cpp"' '"flutter_window.cpp" "window_card.cpp"'
  substituteInPlace flutter_window.cpp \
    --replace-fail '#include "flutter/generated_plugin_registrant.h"' \
      '#include "flutter/generated_plugin_registrant.h"
#include "window_card.h"' \
    --replace-fail '  RegisterPlugins(flutter_controller_->engine());' \
      '  RegisterPlugins(flutter_controller_->engine());
  WindowCardRegister(flutter_controller_->engine()->messenger(), GetHandle());'
  substituteInPlace Runner.rc \
    --replace-fail '"CompanyName", "dev.duh"' '"CompanyName", "duh"' \
    --replace-fail '"FileDescription", "duh_studio"' '"FileDescription", "DUH Studio"' \
    --replace-fail '"InternalName", "duh_studio"' '"InternalName", "DUH Studio"' \
    --replace-fail '"ProductName", "duh_studio"' '"ProductName", "DUH Studio"'
  # The template stamps the year it ran and "All rights reserved"; DUH is
  # MIT OR Apache-2.0, and the line is pinned so the scaffold is the same
  # whenever it's made.
  grep -q '"LegalCopyright", "Copyright (C) [0-9]* dev.duh. All rights reserved."' Runner.rc
  sed -i 's/"LegalCopyright", "Copyright (C) [0-9]* dev.duh. All rights reserved."/"LegalCopyright", "Copyright (C) 2026 Dan Habot. MIT OR Apache-2.0."/' Runner.rc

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
