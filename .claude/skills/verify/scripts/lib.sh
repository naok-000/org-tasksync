# Shared by the verify scripts. Source it; do not run it.
# Usage in a script: . "$(dirname "$0")/lib.sh" "$@"; shift   (RUN is then set; the shift drops RUN-DIR)

set -eu

if [ -z "${IN_NIX_SHELL:-}" ]; then
  exec nix develop "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)" --command "$0" "$@"
fi

[ $# -ge 1 ] || { echo "usage: $(basename "$0") RUN-DIR ..." >&2; exit 2; }
RUN=$(realpath -m "$1")

REPO=$(git -C "$(dirname "$0")" rev-parse --show-toplevel)
# Unix socket paths are limited to about 108 bytes, so sockets live in a short directory.
SOCKETS="${XDG_RUNTIME_DIR:-/tmp}/ots-$(printf %s "$RUN" | cksum | cut -c1-6)"
TAG=$(printf %s "$RUN" | cksum | cut -c1-6)

session() { printf 'ots-%s-%s' "$TAG" "$1"; }
devdir() { printf '%s/devices/%s' "$RUN" "$1"; }

# Block until device $1's Emacs answers and no sync runs there (org-tasksync-wait), or fail
# after $2 seconds (default 30). A sync runs in the background, so an Emacs that answers
# is not yet one that has finished syncing.
wait_idle() {
  i=0
  until emacsclient --socket-name="$SOCKETS/$1" \
    --eval "(progn (when (fboundp 'org-tasksync-wait) (org-tasksync-wait)) t)" >/dev/null 2>&1; do
    i=$((i + 1))
    [ "$i" -le $((${2:-30} * 5)) ] || { echo "device $1 did not answer" >&2; return 1; }
    sleep 0.2
  done
}
