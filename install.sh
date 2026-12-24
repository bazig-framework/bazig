#!/bin/sh
# Keep the entire install inside one command so a truncated download cannot run it.
(
set -eu
fail() { echo "Bazig: $*" >&2; exit 1; }
[ "$(zig version)" = 0.17.1 ] || fail "Install Zig 0.17.1 first."
version='@BAZIG_VERSION@'
commit='@BAZIG_COMMIT@'
base="${HOME:?}/.bazig"
root="$base/$version"
bin="$root/zig-out/bin"
mkdir -p "$base"
if [ ! -e "$root" ]; then
    stage=$(mktemp -d "$base/.install.XXXXXX")
    trap 'rm -rf "$stage"' EXIT
    git init -q "$stage/src"
    git -C "$stage/src" fetch --depth=1 https://github.com/bazig-framework/bazig.git "$commit"
    git -C "$stage/src" checkout -q --detach "$commit"
    (cd "$stage/src" && zig build install-cli)
    [ "$("$stage/src/zig-out/bin/bazig" --version)" = "Bazig $version" ] || fail "Unexpected CLI version."
    mv -Tn "$stage/src" "$root"
fi
[ "$(git -C "$root" rev-parse HEAD)" = "$commit" ] || fail "Refusing to replace $root."
[ -x "$bin/bazig" ] && [ -f "$root/src/root.zig" ] || fail "Check the existing directory at $root."
case ${SHELL:-} in
    */bash) profile="$HOME/.bashrc" ;;
    */zsh) profile="${ZDOTDIR:-$HOME}/.zshrc" ;;
    *) profile="$HOME/.profile" ;;
esac
line='export PATH="$HOME/.bazig/@BAZIG_VERSION@/zig-out/bin:$PATH"'
if ! grep -Fqx "$line" "$profile" 2>/dev/null; then
    printf '\n%s\n' "$line" >> "$profile"
fi
printf 'Bazig %s installed. Updated %s. Open a new terminal or run\n%s\n' "$version" "$profile" "$line"
)
