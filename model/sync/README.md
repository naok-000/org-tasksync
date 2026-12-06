# TLA+ model of the sync design

This model checks, before any code exists, that the sync design in `docs/DESIGN.md` keeps four rules, by having TLC try every order of steps. It describes the design, not code, so a pass says nothing about whether an implementation is correct.

## The design it checks

- Each device keeps events, each one an edit to one field. An event lists the values it replaced in `replaces`.
- The shared store is a set of events that only grows. Push adds the device's events to it; pull adds the store's events to the device.
- Candidates are events that no event replaces. One candidate is shown as is. Several candidates are a conflict: the latest edit is shown first, and the others are kept.
- On iPhone, the app shows every candidate. An edit replaces them all and becomes an event at once.
- In Emacs, the store and the org file are the only sources of truth. The user edits the org file, which names the store version it was last written from. Import turns a changed file into an event that replaces the value that version shows, and counts only if the store accepts it, in one step. Export writes the value the store's events show into the file and moves the file's version with it, but not while the file holds an edit that has not been imported.

## Rules

| Rule                | In plain words                                                                       |
| ------------------- | ------------------------------------------------------------------------------------ |
| `NoLostTyping`      | Nothing a user types is lost, unless they type over it themselves.                   |
| `NoSilentOverwrite` | An edit replaces only the value its user was looking at.                             |
| `EventuallyAgree`   | Once users stop editing and devices keep syncing, every screen shows the same value. |
| `NoDeadlock`        | Sync never gets stuck before the devices agree.                                      |

## Running it

```sh
./check.sh          # the design must pass, and each broken variant must fail its rule
./check.sh design   # run one config and print TLC's output
```

It needs nix. TLC comes from the repository flake's dev shell. A full run takes about 11 seconds.

Each broken variant shows that a rule can fail:

- `export-unguarded`: export writes into the file even when it holds an edit not yet imported. Right after the iPhone's edit arrives, the text typed in Emacs is lost, and `NoLostTyping` fails.
- `advance-unwritten`: when export may not write the file, it still moves the file's version forward. The next import then replaces a value the user never saw, and `NoSilentOverwrite` fails.
- `replace-not-add`: push replaces the store's events with the device's, and pull replaces the device's events with the store's, as when every device overwrites one shared file. An iPhone edit that was not pushed yet is lost, and `NoLostTyping` fails.
- `replaces-latest`: an Emacs edit replaces the value the device shows now, not the one the user saw. It replaces an iPhone edit the user never saw, and `NoSilentOverwrite` fails.
- `prefer-own`: in a conflict, each device shows its own edit first. The Mac and the Linux machine show different values forever, and `EventuallyAgree` fails.

## Scope

`design.cfg` covers 2 Emacs devices, 1 iPhone, and up to 3 edits: 2,418 states. Edits are numbered in the order they were typed, and the number stands for the edit's time.

The model leaves out:

- Everything but one field of one task. Fields are assumed to pick their values independently. Creating, nesting, archiving, and deleting tasks are not modelled, nor conflicts between them and edits.
- Failures inside push and pull. Each is one atomic step; a git failure or a stop half way is not modelled.
- Unsaved Emacs buffers. The buffer is assumed to be saved.
- How a kept conflict is shown on each device.
- An org file without its `#+TASKSYNC:` line. The design imports its tasks as edits that replace nothing; that fallback is not modelled.
- Wrong device clocks, which can change which side of a conflict is shown first.

## Chart

`chart.cfg` is a small config with one Mac, one iPhone, and up to 2 edits. `view.mjs` holds the words for the state chart. Give `Sync.tla`, `chart.cfg`, and `view.mjs` to pstack's `/statechart` skill to draw the chart and check each rule.
