# Build the release binary through the flake, one derivation per crate
# (from Cargo.lock; Nix makes the crate graph).
build:
    nix build .#duh

# A quick build of the same binary for working on duh: the release build's
# crates, but no LTO, so rebuilding after an edit takes seconds. Don't ship it.
build-dev:
    nix build .#duhDev -o result-dev

# Creates 4 large single-character files in outdir: a.txt b.txt c.txt d.txt
generate-test-files outdir size="200000":
    python3 -c "import sys; sys.stdout.buffer.write(b'a' * {{size}})" > {{ outdir }}/a.txt
    python3 -c "import sys; sys.stdout.buffer.write(b'b' * {{size}})" > {{ outdir }}/b.txt
    python3 -c "import sys; sys.stdout.buffer.write(b'c' * {{size}})" > {{ outdir }}/c.txt
    python3 -c "import sys; sys.stdout.buffer.write(b'd' * {{size}})" > {{ outdir }}/d.txt

# Run demo.sh against the Nix-built binary (in a shell that also provides
# rclone for the S3 part), in td or else a fresh temporary folder.
demo_script td="":
    ./demo.sh {{ td }}

# Run demo.sh in the Nix sandbox (the standard duh must meet).
demo:
    nix build .#checks.x86_64-linux.demo --no-link -L

# Build, test and run the demo — everything the flake checks.
check:
    nix flake check -L

# Print duh's version (flake.nix): the CLI's and duh Studio's.
version:
    @nix eval --raw .#version.x86_64-linux

# Make release X.Y.Z: put the version into flake.nix (the only place that
# states it), check everything, commit, and tag. Your editor opens for the
# tag's message: the first line is the release's title, then a blank line and
# its notes. Nothing is pushed; the last lines say how.
release new:
    #!/usr/bin/env bash
    set -euo pipefail
    [[ "{{ new }}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "a version looks like 1.2.3, not {{ new }}" >&2; exit 1; }
    [ -z "$(git status --porcelain --untracked-files=no)" ] || { echo "commit or undo your changes first" >&2; exit 1; }
    if git rev-parse -q --verify "refs/tags/v{{ new }}" > /dev/null; then echo "v{{ new }} already exists" >&2; exit 1; fi
    trap 'git checkout -q -- flake.nix' ERR
    sed -i -E 's/^(        version = ")[0-9]+\.[0-9]+\.[0-9]+(";)$/\1{{ new }}\2/' flake.nix
    [ "$(just version)" = "{{ new }}" ]
    nix flake check -L
    git commit -m "chore: duh {{ new }}" flake.nix
    trap - ERR
    git tag -a "v{{ new }}"
    echo "To publish it:  git push origin HEAD v{{ new }}"
    echo "To try it on every machine first:  git push origin HEAD:release-targets"

# Put what Nix generates for duh Studio into the tree, for working on it with
# Flutter and cargo: the Dart <-> Rust bindings (from studio/native/src/api)
# and Flutter's platform code. All git-ignored; run again after changing
# the bridge's API or updating Flutter.
studio-generated:
    b=$(nix build --no-link --print-out-paths .#studioBindings) && \
      s=$(nix build --no-link --print-out-paths .#studioScaffold) && \
      rm -rf studio/lib/src/rust studio/linux studio/windows/runner studio/windows/flutter && \
      mkdir -p studio/lib/src && cp -r "$b/dart" studio/lib/src/rust && \
      cp "$b/frb_generated.rs" studio/native/src/ && \
      cp -r "$s/linux" studio/ && cp -r "$s/windows/." studio/windows/ && \
      chmod -R u+w studio/lib/src/rust studio/native/src/frb_generated.rs studio/linux studio/windows

# Launch duh Studio, the desktop app (built by Nix).
studio:
    nix run .#studio

# duh Studio's tests, in the Nix sandbox: the bridge crate's own tests,
# widget tests against a fake engine, and the real engine through the bridge.
studio-test:
    nix build .#checks.x86_64-linux.studioTest --no-link -L

# Render duh Studio's main screens to studio/test_screens/out/*.png.
studio-screens:
    cd studio && nix develop ..#studio --command bash -c 'flutter test --no-pub --update-goldens --dart-define=ICONS=$(dirname $(dirname $(readlink -f $(which flutter))))/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf test_screens/screens_test.dart'

# Render the screens with Nix and copy them into docs/images, for the
# README and the guides. Commit the result.
docs-screens:
    nix build .#screens -o result-screens
    mkdir -p docs/images
    install -m644 result-screens/*.png docs/images/
    rm result-screens
