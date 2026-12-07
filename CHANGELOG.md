# Changelog

All notable changes to CSV Quick Look are documented here.
Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Changed
- Large files open almost instantly: the preview reads only the first rows, then indexes the rest of the file in the background and fetches rows as you scroll, instead of loading and parsing the whole file first. Opening a 205 MB file previously took several seconds of parsing alone; under Quick Look the first rows are now drawn about 0.25 s after the preview opens
- Sorting and filtering run natively over all rows (up to the max-rows setting) instead of in JavaScript; blank cells sort last
- Very long cells are shortened in the table; hover a cell to see up to 2,000 characters
- The delimiter is detected from how consistently each candidate splits the first rows into the same number of fields, rather than from how often it occurs, so a TSV whose cells contain many commas is no longer shown as one column; `.tsv` and `.tab` files prefer tab when candidates are equally consistent
- The filter is case-insensitive and matches text as it is shown: escaped quotes (`""`) count as one quote, and a cell is searched in the encoding it is displayed in
- If the file shrinks or is rewritten shorter while its preview is open, the preview notices when a read comes up short, says so and asks to reopen it, instead of showing rows that may no longer be in the file. Content appended to the file after it was opened appears only after reopening
- UTF-16 files are converted a piece at a time, using about half the memory they did before; UTF-16 files larger than 256 MB are not previewed, since they have to be converted whole before any rows can be shown
- Only the first 1,000 columns of a very wide file are shown, filtered and sorted, and the preview says how many columns the file has; each page of rows stays small however wide the header is
- Rows are fetched in ranges limited to about 4 MB of the file, and the page keeps at most about 64 MB of rows besides those on screen, so files with very long rows no longer make the preview use hundreds of megabytes or read the same rows again and again; long rows are fetched a few at a time as they scroll into sight
- Pages carry the first 200 characters of each cell; hovering a longer cell fetches its full text (up to 2,000 characters) for the tooltip
- A very long header row is read a piece at a time instead of all at once
- A file that cannot be read in full while it is being opened (because it changed) is reported as changed, rather than shown with columns missing

### Fixed
- Row numbers of files with more than 9,999 rows are no longer cut off: the row-number column widens to fit them
- The preview page (`preview.html`, `table.js`, `style.css`) is now bundled in the extension: `project.yml` listed it under a `resources:` key that XcodeGen ignores, so the generated project built an extension without it and the preview stayed blank
- The extension has the `com.apple.security.network.client` entitlement, without which WebKit's helper processes fail to start in the sandboxed extension and nothing is drawn
- The extension also declares the content types macOS assigns to `.csv` and `.tsv` files (`public.comma-separated-values-text`, `public.tab-separated-values-text`); the identifiers it listed before do not resolve to declared types on current macOS
- Files with Windows (CRLF) line endings are split into rows correctly

## [1.0.2] – 2026-06-03

### Fixed
- Settings (max rows, auto-detect delimiter) now correctly apply to previews — the app and extension were using separate UserDefaults sandboxes; they now share an App Group container
- Truncation notice ("Showing first N of M rows") now appears when a file is capped at the row limit
- Slow trackpad scrolling no longer freezes visible rows mid-scroll
- Delimiter detection no longer misidentifies the delimiter when candidate characters appear inside quoted fields
- `escapeHtml` now escapes single quotes, making it correct by definition
- Row limit was off by one (stored one extra row at the limit)
- Distributed binaries are now built with Hardened Runtime enabled, removing a Gatekeeper block for Homebrew users

### Added
- CI workflow: every push and pull request to `main` now runs a build check
- SECURITY.md with a vulnerability reporting policy

## [1.0.1] – 2026-06-02

### Added
- GitHub Actions release workflow: builds a signed binary and uploads it to each GitHub release automatically
- Homebrew tap (`brew install --cask adamorad/tap/csv-quick-look`)
- TSV file support (`public.tab-separated-values` UTI)

### Fixed
- `autoDetectDelimiter` setting was stored in UserDefaults but never read by the extension — now correctly wired to the parser

## [1.0.0] – 2026-06-01

Initial release.

- QuickLook preview for `.csv` and `.tsv` files
- Virtual scroll (handles 500k+ row files)
- Click-to-sort columns (numeric-aware)
- Live row filter with Escape to clear
- Auto-detect delimiter: comma, tab, semicolon, pipe
- Encoding support: UTF-8, UTF-8 BOM, UTF-16 LE/BE, Windows-1252, Latin-1
- Dark mode support
- Row number column
- macOS 12+ using the modern `.appex` extension format
