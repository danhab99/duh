# `macos-system-libs FILE...`: makes programs Nix built for macOS run on a Mac
# without Nix. nixpkgs links a few libraries that macOS has too from the
# store; this points them at the system's, and fails on anything else from
# the store. It breaks the files' signatures, so sign them afterwards.
{ pkgs }:
pkgs.writeShellApplication {
  name = "macos-system-libs";
  runtimeInputs = [ pkgs.llvmPackages.bintools-unwrapped pkgs.gawk pkgs.gnugrep pkgs.coreutils ];
  text = ''
    for f in "$@"; do
      case "$f" in
        *.dylib) llvm-install-name-tool -id "@rpath/$(basename "$f")" "$f" ;;
      esac
      for lib in $(llvm-otool -L "$f" | awk 'NR > 1 { print $1 }' | grep '^${builtins.storeDir}' || true); do
        case "$(basename "$lib")" in
          libiconv.2.dylib | libc++.1.dylib | libc++abi.1.dylib | libresolv.9.dylib | libz.1.dylib)
            llvm-install-name-tool -change "$lib" "/usr/lib/$(basename "$lib")" "$f" ;;
          *)
            echo "$(basename "$f") needs $lib, which a Mac without Nix doesn't have" >&2
            exit 1 ;;
        esac
      done
    done
  '';
}
