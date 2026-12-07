@.claude/pstack-models.md

## Tests

- A failing test must point to a defect. Don't write tests that fail when only a wording, a name or a setting value changes, or tests that only check that something exists.
- Assert error types, exit codes and status values, not message text. Pin text only when a program or the other platform reads it.
