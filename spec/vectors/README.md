# Test vectors for picking values

Both cores, in Emacs Lisp and in Swift, read every `*.json` file here and must agree with it. The rules are in `docs/DESIGN.md` section 4. A change to how values are picked starts with a change here.

## Format

Each file is one JSON object:

| Key           | Meaning                                                       |
| ------------- | ------------------------------------------------------------- |
| `description` | What the file shows, for people.                              |
| `events`      | A list of events, each exactly as DESIGN section 2 writes it. |
| `expected`    | One entry per task and field that has an event.               |

An `expected` entry has these keys:

| Key        | Meaning                                                                                                                                                                       |
| ---------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `task`     | Task ID.                                                                                                                                                                      |
| `field`    | Field name.                                                                                                                                                                   |
| `shown`    | The value to show, in the JSON form of DESIGN section 3 (`null`, `false`, `[]` for an empty value).                                                                           |
| `conflict` | `true` when the candidates do not all have the same value.                                                                                                                    |
| `others`   | The values of the candidates other than the shown one, latest first (by `at`, then greater `id`). It is empty with one candidate, and may hold equal values with no conflict. |

For a `parent` field, `shown` and `others` are those after the loop rule of DESIGN section 4, "Loops". The set-aside event is a candidate, so its value is in `others`, while `shown` is the value it replaced. A move whose replaced events are not in the file is never set aside (a core's fallback, in `loop-skips-a-move-whose-replaced-event-is-absent.json` and `loop-of-creations-is-kept.json`), and `conflict` is then true or false by the values of the picked event and the candidates, as everywhere.

A core must give exactly the listed task and field pairs, no more and no fewer, whatever order the events arrive in. The test runs each file with the events in several orders.

Event IDs in these files end in a number, so that "the greater `id`" is easy to read. Events are never invalid here: bad lines are tested by each core on its own.
