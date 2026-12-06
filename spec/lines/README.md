# Canonical event lines

Both cores, in Emacs Lisp and in Swift, write events into the same git repository. Their logs must not drift apart in form, so the two writers must give the same bytes for the same event. `events.jsonl` holds the lines they must reproduce.

## Format

`events.jsonl` is UTF-8, one event per line, each line ending in `\n`. The lines cover every field, every form of `value` (`null`, `false`, `true`, `[]`, a tag list, a priority, a timestamp string), `replaces` of length 0 to 4, and hard text: Japanese, emoji, double quotes, a backslash, a slash, tabs, newlines inside `body`, an empty string, every ASCII control character, DEL, U+2028, U+2029, U+FEFF, and a letter with a combining accent next to the same letter precomposed.

The form of a line is what `org-tasksync-event-write` writes:

- Keys in the order of DESIGN section 2, with no spaces.
- Non-ASCII text as raw UTF-8, never as `\u` escapes. `/` is not escaped.
- `"` `\` and the controls `\b` `\t` `\n` `\f` `\r` as short escapes; the other controls below U+0020 as `\u00XX` with upper-case hex digits. DEL and everything above are raw.

## Tests

Each core reads every line, writes the event back, and must get the identical bytes. The Swift test also checks that Swift parses each line to the same event as Emacs does.

## Changing the lines

Do not edit `events.jsonl`. Change `generate.el` and run this from the repository root, inside `nix develop`:

```sh
emacs -Q --batch -L emacs -l spec/lines/generate.el
```
