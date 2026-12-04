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
  runtimeInputs = with pkgs; [ coreutils curl findutils gawk gnugrep gnutar oras ];
  text = ''
    action=$1 ref=$2 dir=$3
    read -ra flags <<< "''${ORAS_FLAGS:-}"
    # Past this, the next save starts over with only what that run used.
    limit_mb=4000

    case "$action" in
      pull)
        mkdir -p "$dir"
        work=$(mktemp -d)
        if oras pull "''${flags[@]}" --output "$work" "$ref"; then
          tar -xf "$work/cache.tar" -C "$dir"
          echo "build cache: $(find "$dir" -name '*.narinfo' | wc -l) paths, $(du -sm "$dir" | cut -f1) MB"
        else
          echo "build cache: none yet"
        fi
        rm -rf "$work"
        ;;

      push)
        mkdir -p "$dir"
        if [ "$(du -sm "$dir" | cut -f1)" -gt "$limit_mb" ]; then
          find "$dir" -mindepth 1 -delete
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
