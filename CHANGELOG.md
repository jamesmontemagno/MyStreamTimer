# Changelog

All notable changes to My Stream Timer are recorded here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

Prefix entries with the affected platform when a change is not shared: **Windows**, **macOS**, or **Stream Deck**.

## [Unreleased]

### Added

- Countdowns and count-ups accept hours, minutes, and seconds for their duration or starting point.
- A **Total hours** output format (`{0:total-hours}`) keeps counting past 24 hours, such as `25:12:00`, and is now the default for new timers.
- **Continue from…** resumes a stopped count-up from its saved elapsed time or a stopped countdown from its saved remaining time. **Start** still uses the configured setup.
- Quick and custom time adjustments replace one-minute-at-a-time changes.
- Output settings show a live preview, example formats, and a format reference.
- **Windows:** The custom output format field spans the full settings card.
- Crash reports use predefined error categories, codes, and diagnostic labels such as the startup phase. Reports include a stack trace and version information, but not raw error messages, timer content, or user-selected file paths. Sentry is configured not to retain IP addresses or derived locations. Turn reports off in **Settings > Privacy > Send crash reports**; that choice survives **Reset all settings**. On macOS, opting out also discards unsent reports.

### Changed

- Timers still using an exact legacy built-in output template migrate to the matching total-hours template. Custom formats are not changed.
- The app asks for a review once, starting at the fifth launch. Users who passed the previous threshold are not asked again.

### Fixed

- Output no longer resets to `00:00:00` after 24 hours when using the default templates.
- **Windows:** Copied start URLs include the configured seconds, so a 30-second countdown no longer produces an invalid link.
