# TLA+ model of background sync in Emacs

This model checks the background sync of `docs/EMACS.md` (unit 9) before the code exists. TLC tries every order in which the user types and saves while a sync runs. It describes the design, not the code, so a pass says nothing about whether an implementation is correct.

## The design it checks

- The Emacs user types into a buffer and saves it to disk. Any number of times, a trigger starts a sync, one at a time.
- Read: if the buffer has no unsaved changes, the sync imports the file against its base and remembers what the file held. A file with unsaved changes sits out the sync.
- Send: in the background, the sync adds the imported event to the store and fetches. It may fail and keep nothing.
- Write: only if the file still holds what Read saw and the buffer has no unsaved changes, the sync writes the value the clone's events show, with every other candidate in the `:CONFLICT:` drawer, and moves the file's version.
- Emacs may quit after Send and before Write.
- The base of an import is what the file's version shows, moved forward along this device's own events: an event of this device whose `replaces` is exactly the base's candidates was made from this file, so the base becomes that event.
- The iPhone edits, pushes and pulls as in `model/sync`.

## Rules

| Rule                | In plain words                                                             |
| ------------------- | -------------------------------------------------------------------------- |
| `NoLostTyping`      | Nothing a user types is lost, unless they type over it themselves.         |
| `NoSilentOverwrite` | An edit replaces only values its user saw, in the buffer or in the drawer. |
| `NoSelfConflict`    | The Emacs user's own edits never show as a conflict with each other.       |
| `NoDuplicate`       | Each edit is sent once.                                                    |
| `EventuallyAgree`   | Once the users stop, Emacs and the iPhone end up showing the same value.   |

## Running it

```sh
./check.sh          # the design must pass, and each broken variant must fail its rule
./check.sh design   # run one config and print TLC's output
```

It needs nix. TLC comes from the repository flake's dev shell. A full run takes about 8 seconds.

Each broken variant shows that a rule can fail:

- `write-unsaved`: Write checks only the file on disk, not the buffer. The user types while a sync runs, the sync writes over the buffer, and `NoLostTyping` fails.
- `stale-base`: Read always builds on the file's version. The user saves, the sync sends the edit, the user types again before Write, so Write is refused; the next sync's edit replaces the old base, not the first edit, and the two edits conflict: `NoSelfConflict` fails.
- `stale-base-dup`: the same variant, with Emacs quitting after Send and before Write. The next sync imports the same edit again, and `NoDuplicate` fails.
- `no-drawer`: Write does not add the other candidates to what the user has seen, as if the `:CONFLICT:` drawer were missing. A later edit replaces a value its user never saw, and `NoSilentOverwrite` fails.
- `write-after-send`: Write is refused unless the sync sent something. Emacs and the iPhone can stay apart for good, and `EventuallyAgree` fails.

## Scope

`design.cfg` covers 1 Emacs device, 1 iPhone, and up to 3 edits: 5,687 states. The broken variants are bounded by `Bounded`, since their events can repeat without end.

The model leaves out:

- Everything but one field of one task in one file. Several files, new tasks, moves and archiving are assumed to follow the same base rule field by field.
- A second Emacs device. `model/sync` covers several devices with an atomic sync; the base moves only along a device's own events, so another device's events are not affected.
- How a trigger is timed. A sync may start whenever none runs, which covers saves, timers and focus.
- Failures inside Write, and an undo that makes a buffer unmodified again.
