# Keeps what CI builds, so the next run on any branch or tag starts from it.
#
# GitHub's own cache hides what one tag or branch saved from the others, so
# releases always built everything again. This keeps a Nix binary cache in
# the container registry instead, one per system, with only the paths
# cache.nixos.org doesn't have.
#
#   build-cache pull REPOSITORY:TAG DIR    fetch it into DIR (or make it empty)
#   build-cache push REPOSITORY:TAG DIR    add this machine's own builds, save it
#
# Between the two, Nix uses DIR as a substituter: file://DIR?trusted=true.
{ pkgs }:
pkgs.writeShellApplication {
  name = "build-cache";
  # Nix itself is the machine's: it has to match its daemon.
  runtimeInputs = with pkgs; [ coreutils curl findutils gawk gnugrep gnused gnutar oras ];
  text = ''
    action=$1 ref=$2 dir=$3
    read -ra flags <<< "''${ORAS_FLAGS:-}"
    limit_mb=''${BUILD_CACHE_LIMIT_MB:-4000}

    # Past the limit, the oldest builds go, DUH's own first: every change to
    # DUH replaces those, while the crates and tools it's built from stay the
    # same for months. Nix builds again whatever it then misses.
    trim() {
      local size n=0
      size=$(du -sm "$dir" | cut -f1)
      [ "$size" -gt "$limit_mb" ] || return 0
      find "$dir" -maxdepth 1 -name '*.narinfo' -printf '%T@ %p\n' | while read -r time info; do
        name=$(sed -n 's|^StorePath: .*/[a-z0-9]\{32\}-||p' "$info")
        nar=$(sed -n 's|^URL: ||p' "$info")
        own=1
        case "$name" in duh* | rust_duh* | rust_lib-*) own=0 ;; esac
        echo "$own $time $info $nar"
      done | sort -k1,1n -k2,2n > "$work/oldest"
      local excess=$(((size - limit_mb) * 1024 * 1024))
      while [ "$excess" -gt 0 ] && read -r _ _ info nar; do
        excess=$((excess - $(stat -c %s "$dir/$nar" 2>/dev/null || echo 0)))
        rm -f "$info" "$dir/$nar"
        n=$((n + 1))
      done < "$work/oldest"
      echo "build cache: over $limit_mb MB, dropped the $n oldest"
    }

    case "$action" in
      pull)
        mkdir -p "$dir"
        work=$(mktemp -d)
        # A cache that can't be read isn't the same as none: the run goes on
        # without it, but mustn't save its own over it.
        for try in 1 2 3; do
          if oras pull "''${flags[@]}" --output "$work" "$ref" 2> "$work/error"; then
            tar -xf "$work/cache.tar" -C "$dir"
            echo "build cache: $(find "$dir" -name '*.narinfo' | wc -l) paths, $(du -sm "$dir" | cut -f1) MB"
            break
          fi
          cat "$work/error" >&2
          if grep -q ': not found$' "$work/error"; then
            echo "build cache: none yet"
            break
          fi
          if [ "$try" = 3 ]; then
            echo "build cache: can't be read; building without it, and not saving"
            touch "$dir/unreadable"
          else
            sleep 5
          fi
        done
        rm -rf "$work"
        ;;

      push)
        mkdir -p "$dir"
        if [ -e "$dir/unreadable" ]; then
          echo "build cache: couldn't be read earlier, so it's left as it is"
          exit 0
        fi
        work=$(mktemp -d)
        # Everything in the store that cache.nixos.org didn't sign, except
        # derivations and archives that are as quick to download again.
        nix path-info --all --sigs > "$work/all"
        awk '!/cache\.nixos\.org-1:/ { print $1 }' "$work/all" \
          | { grep -vE '\.(drv|lock|chroot|check|tar\.xz|tar\.gz|zip|crate)$' || true; } > "$work/ours"
        [ -s "$work/ours" ] || { echo "build cache: nothing to save"; exit 0; }

        # A binary cache won't take a path before everything it refers to.
        # cache.nixos.org's description of a path is enough to count as having
        # it; they're taken out again below, and come from there when needed.
        xargs nix-store -qR < "$work/ours" | sort -u > "$work/closure"
        awk '/cache\.nixos\.org-1:/ { print $1 }' "$work/all" | sort -u \
          | comm -12 - "$work/closure" > "$work/upstream"
        mkdir "$work/narinfo"
        awk -F/ '{ h = substr($NF, 1, 32); print "url = https://cache.nixos.org/" h ".narinfo\noutput = " dir "/" h ".narinfo" }' \
          dir="$work/narinfo" "$work/upstream" > "$work/curl"
        if [ -s "$work/curl" ]; then
          curl --silent --show-error --fail --location --retry 5 --parallel --config "$work/curl"
        fi
        cp -rn "$work/narinfo/." "$dir/"

        nix copy --stdin --to "file://$dir?compression=zstd" < "$work/ours"

        (cd "$work/narinfo" && find . -name '*.narinfo') | (cd "$dir" && xargs rm -f)
        trim
        echo "build cache: $(find "$dir" -name '*.narinfo' | wc -l) paths, $(du -sm "$dir" | cut -f1) MB"
        tar -cf "$work/cache.tar" -C "$dir" .
        (cd "$work" && oras push "''${flags[@]}" "$ref" cache.tar:application/x-tar)
        rm -rf "$work"
        ;;

      *)
        echo "build-cache: pull or push, not $action" >&2
        exit 1
        ;;
    esac
  '';
}
