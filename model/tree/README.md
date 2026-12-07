# TLA+ model of the outline

This model checks, before any code exists, that the loop rule in `docs/DESIGN.md` section 4 ("Loops") keeps the outline free of loops on every device and makes every device show the same outline, by having TLC try every order of moves and syncs. It describes the design, not code.

## The design it checks

- Every task starts with a creation event: task 2 under task 1, the others at the top level, so a creation can be part of a loop.
- A device moves a task with a `parent` event that replaces the candidates it shows, and never moves a task under its own descendant in the outline it shows. Devices exchange events through a store that only grows.
- A device's outline is computed from its events alone: each task's parent is its picked candidate; while the parents form a loop, the newest `parent` event in the loop that replaces something is set aside, and its task takes the value that event replaced instead.

## Rules

| Rule                    | In plain words                                                                 |
| ----------------------- | ------------------------------------------------------------------------------ |
| `NoLoop`                | Every device's outline is a tree: every task reaches the top level.            |
| `OnlyMovesSetAside`     | Every loop contains a move, so breaking it never undoes a task's creation.     |
| `SameEventsSameOutline` | Two devices that hold the same events show the same outline.                   |
| `EventuallyAgree`       | Once moves stop and devices keep syncing, every device shows the same outline. |

## Running it

```sh
./check.sh          # the design must pass, and each broken variant must fail its rule
./check.sh design   # run one config and print TLC's output
```

It needs nix; TLC comes from the repository flake's dev shell. A full run takes about half a minute.

Each broken variant shows that a rule can fail:

- `no-resolve`: loops are left as they are, and `NoLoop` fails.
- `oldest`: the oldest event in the loop is set aside, which can be a creation that replaces nothing, so the loop stays and `NoLoop` fails.
- `prefer-own`: each device sets aside its own newest move, so two devices with the same events show different outlines, and `SameEventsSameOutline` fails.
- `prefer-own-agree`: the `prefer-own` variant, checked only for `EventuallyAgree`. The two devices never settle on the same outline, and the property fails (`check.sh` otherwise stops at the invariant first).
- `move-replaces-nothing`: a move replaces no candidate, so a loop can hold no move that replaces something, and `OnlyMovesSetAside` fails.

## Scope

`design.cfg` covers 2 devices, 3 tasks and up to 3 moves: 18,071 states. Loops do form in this space, including loops through a creation; a probe asserting that no loop ever forms fails. Within these bounds one set-aside always breaks a loop, so the rule's repeat step is not exercised; the randomized test in the Emacs package covers longer histories.

The model leaves out:

- Every field but `parent`, and archiving.
- How a set-aside move is shown; DESIGN shows it in the `:CONFLICT:` drawer.
