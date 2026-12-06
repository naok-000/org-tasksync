# Conflicts

When two devices edit the same field before seeing each other's edit, every device ends up showing the later edit, and the other value is kept as a conflict (DESIGN section 4).

## Sub-features

- `conflict-later-wins` both devices show the edit typed later.
- `conflict-kept` the losing value stays among the field's candidates on every device.
- `conflict-same-value` two edits to the same text are not a conflict.

## How to get to it (user POV)

- Edit the same heading on two devices without syncing in between, then sync both, twice.

## Driving it with tmux

Preconditions: the baseline of `README.md`.

- **conflict-later-wins.** On mac: change the title to `Buy oat milk`, `C-x C-s`. Then on linux: change it to `Buy soy milk`, `C-x C-s`. Sync mac, sync linux, sync mac. Both screens and both files on disk show `* TODO Buy soy milk`.
- **conflict-kept.** On each device: `look.sh "$RUN" <device> '(let ((c (org-tasksync-candidates (car (org-tasksync-store-list (org-tasksync--store)))))) (let (r) (maphash (lambda (k v) (when (and (eq (cdr k) (quote title)) (cdr v)) (push (mapcar (function org-tasksync-event-value) v) r))) c) r))'` prints `(("Buy soy milk" "Buy oat milk"))`.
- **conflict-drawer.** After `conflict-later-wins`, both files show a `:CONFLICT:` drawer under the heading with `- title (mac, <time>) :: Buy oat milk`.
- **conflict-resolve-delete.** On linux: `M-<`, `C-s`, `-l "- title ("`, `Enter`, `C-a`, `C-k`, `C-k`, `C-x C-s`, sync linux, sync mac. Neither file has a drawer, the title stays, and linux's last store event sets `title` with two IDs in `replaces`.
- **conflict-same-value.** Both devices change the title to the same text before syncing; after syncing, the `look.sh` expression above shows two equal values, and `org-tasksync-conflict-p` on them is nil.

## Gotchas

- Which edit is "later" comes from each device's clock; both devices here share one clock, so typing order decides.
- `keys.sh -l` sends text that starts with `-` literally; older copies of the script passed it to tmux as a flag.
