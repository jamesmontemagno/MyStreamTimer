# Copilot instructions

## Changelog

- Every new feature or user-facing bug fix must add an entry to the `## [Unreleased]` section of [CHANGELOG.md](../CHANGELOG.md) in the same change.
- Use the existing `Added`, `Changed`, `Fixed`, and `Removed` headings. Create a heading only when it has an entry.
- Write entries for users: describe the visible behavior, not the implementation.
- Prefix platform-specific entries with **Windows**, **macOS**, or **Stream Deck**. Leave shared changes unprefixed.
- Do not add entries for refactors, tests, CI, or dependency updates unless users can notice the change.
- Do not log a fix for a bug that was introduced and fixed within the same unreleased change.
