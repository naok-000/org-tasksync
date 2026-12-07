#!/usr/bin/env bash
# Byte-compile the package with warnings as errors, then run every ERT test,
# split into shards that run in parallel: min(nproc, 8) of them, or
# TASKSYNC_TEST_JOBS (1 runs the whole suite in one Emacs).  Shard K runs the
# tests whose position among the sorted test names is K modulo the shard count.
# On success it prints one summary line; on failure it also prints each failing
# test's output, or the log tail of a shard that ran no tests, and exits 1.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ -z "${IN_NIX_SHELL:-}" ]; then
  exec nix develop --command "$0" "$@"
fi

start=$(date +%s%N)

jobs=${TASKSYNC_TEST_JOBS:-$(nproc)}
if [ -z "${TASKSYNC_TEST_JOBS:-}" ] && [ "$jobs" -gt 8 ]; then jobs=8; fi
if ! [[ $jobs =~ ^[1-9][0-9]*$ ]]; then
  echo "TASKSYNC_TEST_JOBS must be a positive integer, not '$jobs'" >&2
  exit 2
fi

logs=$(mktemp -d)
trap 'rm -rf "$logs"' EXIT

# The tests load the compiled files, which run their slowest test three times
# faster than the source does.
mkdir "$logs/elc"
emacs -Q --batch -L emacs \
  --eval "(setq byte-compile-error-on-warn t
                byte-compile-dest-file-function
                (lambda (f) (expand-file-name (concat (file-name-nondirectory f) \"c\") \"$logs/elc\")))" \
  -f batch-byte-compile emacs/org-tasksync-*.el

args=(-Q --batch -L "$logs/elc" -L emacs -L emacs/test)
for f in emacs/test/*-test.el; do args+=(-l "$f"); done

pids=()
for ((k = 0; k < jobs; k++)); do
  emacs "${args[@]}" --eval "
(let ((i -1) mine)
  (dolist (name (sort (mapcar #'ert-test-name (ert-select-tests t t)) #'string<))
    (when (= (% (setq i (1+ i)) $jobs) $k) (push name mine)))
  (ert-run-tests-batch-and-exit (cons 'member (nreverse mine))))" \
    >"$logs/$k.log" 2>&1 &
  pids+=($!)
done

ran=0 unexpected=0 skipped=0 failed=0
for ((k = 0; k < jobs; k++)); do
  status=0
  wait "${pids[$k]}" || status=$?
  log=$logs/$k.log
  # Ran 21 tests, 20 results as expected, 1 unexpected, 2 skipped (...)
  summary=$(grep -E '^Ran [0-9]+ tests' "$log" || true)
  if [ -z "$summary" ]; then
    failed=1
    echo "Shard $k stopped without its summary line (exit $status); the end of its log:"
    tail -n 30 "$log"
    echo
    continue
  fi
  read -r n u s < <(sed -E 's/^Ran ([0-9]+) tests, [0-9]+ results as expected, ([0-9]+) unexpected(, ([0-9]+) skipped)?.*/\1 \2 \4/' <<<"$summary")
  ran=$((ran + n)) unexpected=$((unexpected + u)) skipped=$((skipped + ${s:-0}))
  if [ "$status" -ne 0 ]; then
    failed=1
    # A test's output runs from the previous test's status line to its own;
    # the status word of an unexpected result is upper case (FAILED, PASSED).
    awk '/^Running [0-9]+ tests/ { out = ""; next }
         /^ *[A-Za-z]+  +[0-9]+\/[0-9]+  / {
           if ($1 ~ /^[A-Z]+$/) printf "%s%s\n\n", out, $0
           out = ""; next }
         { out = out $0 "\n" }' "$log"
    if [ "$u" -eq 0 ]; then
      echo "Shard $k exited $status after its tests; the end of its log:"
      tail -n 30 "$log"
      echo
    fi
  fi
done

tenths=$((($(date +%s%N) - start) / 100000000))
echo "Ran $ran tests in $jobs shards: $unexpected unexpected, $skipped skipped, $((tenths / 10)).$((tenths % 10)) s wall"
exit "$failed"
