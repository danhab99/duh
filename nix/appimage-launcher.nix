# What an AppImage runs first (its AppRun), which has to make the bundled
# /nix/store appear at /nix/store.
#
# nix-appimage's own does that with a user namespace. Ubuntu 23.10 and later
# don't let programs like this have one, so there it failed before anything
# started. This is the same program, except that it first tries in a child
# process; where it's not allowed, PRoot does the job instead. PRoot redirects
# the app's file access itself, which needs no permission but makes opening
# files slower, so it's only the fallback.
{ pkgsStatic, nix-appimage }:
let
  # PRoot's only library. Its configure script can't make a static build, but
  # it's a single C file that needs little from the header that script feeds.
  talloc = pkgsStatic.runCommandCC "talloc-static" { inherit (pkgsStatic.talloc) src version; } ''
    tar -xzf $src --strip-components=1
    mkdir -p shim $out/include $out/lib/pkgconfig
    cat > shim/replace.h <<'EOF'
    #include <errno.h>
    #include <limits.h>
    #include <stdarg.h>
    #include <stdbool.h>
    #include <stddef.h>
    #include <stdint.h>
    #include <stdio.h>
    #include <stdlib.h>
    #include <string.h>
    #include <unistd.h>
    #define _PUBLIC_ __attribute__((visibility("default")))
    #define memset_s(dest, size, byte, count) memset(dest, byte, count)
    #ifndef MIN
    #define MIN(a, b) ((a) < (b) ? (a) : (b))
    #endif
    #ifndef MAX
    #define MAX(a, b) ((a) > (b) ? (a) : (b))
    #endif
    EOF
    IFS=. read -r major minor release <<< "$version"
    $CC -O2 -Ishim -I. -DHAVE_INTPTR_T -DHAVE_VA_COPY -DHAVE_CONSTRUCTOR_ATTRIBUTE \
      -DHAVE_SYS_AUXV_H -DHAVE_GETAUXVAL \
      -DTALLOC_BUILD_VERSION_MAJOR=$major -DTALLOC_BUILD_VERSION_MINOR=$minor \
      -DTALLOC_BUILD_VERSION_RELEASE=$release -c talloc.c -o talloc.o
    $AR rcs $out/lib/libtalloc.a talloc.o
    cp talloc.h $out/include/
    cat > $out/lib/pkgconfig/talloc.pc <<EOF
    Name: talloc
    Description: talloc
    Version: $version
    Libs: -L$out/lib -ltalloc
    Cflags: -I$out/include
    EOF
  '';
  proot = (pkgsStatic.proot.override { enablePython = false; inherit talloc; }).overrideAttrs (old: {
    # musl declares basename only in libgen.h, and pkg-config has the target's
    # name in front when cross-compiling, which a static build counts as.
    postPatch = old.postPatch + ''
      sed -i '1i #include <libgen.h>' src/cli/cli.c
      sed -i "s/shell pkg-config/shell $PKG_CONFIG/" src/GNUmakefile
    '';
  });
in
pkgsStatic.runCommandCC "AppRun" { } ''
  cp ${nix-appimage}/appruns/userns-chroot/main.c main.c
  cat > fallback.c <<'EOF'
  // Whether this system lets us have a user namespace and mount inside it.
  static bool namespaces_allowed(void)
  {
  	uid_t uid = getuid();
  	if (uid == 0) return true;
  	pid_t pid = fork();
  	if (pid == 0) {
  		_exit(unshare(CLONE_NEWNS | CLONE_NEWUSER) < 0
  			|| write_to("/proc/self/uid_map", "%d %d 1\n", uid, uid)
  			|| mount("tmpfs", mountroot, "tmpfs", 0, 0) < 0);
  	}
  	int status;
  	return pid > 0 && waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0;
  }

  static void run_with_proot(int argc, char** argv)
  {
  	const char* proot = strprintf("%s/proot", appdir);
  	const char* entrypoint = strprintf("%s/entrypoint", appdir);
  	static char exe[PATH_MAX + 1];
  	die_if(readlink(entrypoint, exe, PATH_MAX) < 0, "cannot read link %s", entrypoint);
  	char** args = calloc(argc + 4, sizeof(char*));
  	die_if(!args, "cannot allocate");
  	args[0] = (char*) proot;
  	args[1] = "-b";
  	args[2] = (char*) strprintf("%s/nix:/nix", appdir);
  	args[3] = exe;
  	for (int i = 1; i < argc; i++) args[3 + i] = argv[i];
  	execv(proot, args);
  	die_if(true, "cannot exec %s", proot);
  }

  EOF
  line=$(grep -n '^int main(int argc, char\*\* argv)' main.c | cut -d: -f1)
  { head -n $((line - 1)) main.c; cat fallback.c; tail -n +$line main.c; } > patched.c
  substituteInPlace patched.c --replace-fail \
    '	child_main(argv);' \
    '	if (!namespaces_allowed()) run_with_proot(argc, argv);
  	child_main(argv);'

  mkdir -p $out/mountroot
  $CC -Wall -O2 patched.c -o $out/AppRun
  cp ${proot}/bin/proot $out/proot
''
