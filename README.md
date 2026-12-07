<div align="center">

# CSV Quick Look

**A macOS QuickLook extension that turns CSV files into a proper spreadsheet preview**

![macOS](https://img.shields.io/badge/macOS-12%2B-black?logo=apple&logoColor=white)
![Swift](https://img.shields.io/badge/Swift-5.9-orange?logo=swift&logoColor=white)
![License](https://img.shields.io/badge/license-MIT-blue)

![demo](screenshots/demo.gif)

</div>

---

macOS ships with a plain-text preview for `.csv` files. CSV Quick Look replaces it with a spreadsheet-style view that handles files with hundreds of thousands of rows without breaking a sweat — just press **Space** in Finder.

## Features

- **Instant preview** — press Space on any `.csv` or `.tsv` file in Finder
- **Fast on large files** — the first rows appear at once; the rest of the file is read in the background and fetched as you scroll, so files of hundreds of MB open instantly
- **Column sort** — click any header to sort ascending/descending (numeric-aware, blanks last)
- **Row filter** — live search across all columns, Escape to clear; sort and filter run natively over the whole file

  ![filter + sort](screenshots/preview-filter.png)

- **Auto-detect delimiter** — comma, tab, semicolon, or pipe, chosen automatically
- **Encoding support** — UTF-8, UTF-8 BOM, UTF-16 LE/BE, Windows-1252, Latin-1
- **Dark mode** — follows the system appearance automatically

  ![dark mode](screenshots/preview-dark.png)

- **Row numbers** — always visible as a sticky left column
- **Truncation notice** — shown when the file exceeds the configured row limit

## Requirements

| | |
|---|---|
| macOS | 12 Monterey or later |
| Xcode | 15 or later (to build from source) |

No dependencies. No network access. Fully sandboxed.

## Install

### Homebrew (recommended)

```bash
brew install --cask adamorad/tap/csv-quick-look
```

Then enable the extension:

**System Settings → Privacy & Security → Extensions → Quick Look → enable CSV Quick Look**

> On macOS 12–13: System Preferences → Extensions → Quick Look.

---

### Build from source

If you prefer to build yourself (e.g. to customise the bundle ID):

**1. Clone**

```bash
git clone https://github.com/adamorad/csv-quick-look.git
cd csv-quick-look
```

**2. Update the bundle ID** *(optional)*

In `project.yml`, change the `bundleIdPrefix` to your own reverse-domain:

```yaml
options:
  bundleIdPrefix: com.yourname   # ← change this
```

**3. Open in Xcode and run**

```bash
open CSVQuickLook.xcodeproj
```

Select the **CSVQuickLook** scheme → **My Mac** → **⌘R**. The app installs the extension on launch.

**4. Enable the extension** as above.

## Settings

Launch **CSV Quick Look.app** at any time to adjust:

| Setting | Default | Description |
|---|---|---|
| Auto-detect delimiter | On | Detects comma, tab, semicolon, or pipe. When off, comma is used. |
| Max rows to display | 100,000 | Upper limit for the preview: rows beyond it are not shown, sorted or filtered. Large files open quickly whatever the value. |

## How it works

The extension is a standard `QLPreviewingController` backed by a `WKWebView`:

1. **Swift** opens the file without loading it, detects the delimiter, and parses the header and the first page of rows.
2. It loads a local `preview.html` into the web view and passes those rows to `initTable(…)`.
3. Meanwhile it indexes the rest of the file in the background: a quote-aware byte scan that records where every 32nd row starts, without decoding any fields. Progress is pushed to the page as the row count grows.
4. **JavaScript** draws a virtual-scroll table and asks Swift for pages of rows as they scroll into view (`window.webkit.messageHandlers.csv`); Swift reads each page from the nearest recorded row position.
5. Sorting and filtering run in Swift over the whole file; the page then reads from the resulting row list in the same way.

## Project structure

```
csv-quick-look/
├── Shared/
│   ├── CSVScanner.swift              # Byte-level row scanner, field parser, encoding and delimiter detection
│   └── CSVDocument.swift             # Lazily read file: row index, paged reads, filter and sort
├── CSVQuickLook/
│   ├── App.swift                     # SwiftUI app entry point
│   └── ContentView.swift             # Settings UI
├── CSVQLExtension/
│   ├── PreviewViewController.swift   # QLPreviewingController + WKWebView bridge
│   └── Resources/
│       ├── preview.html              # Page shell
│       ├── style.css                 # Light + dark themes
│       └── table.js                  # Virtual scroll, sort, filter
├── Tests/CSVCoreTests/               # Parser and document tests (`swift test`)
├── Tests/js/table.test.js           # Row fetching and cache of table.js (`node Tests/js/table.test.js`)
├── Package.swift                     # Builds Shared/ on its own for the tests
└── project.yml                       # XcodeGen spec
```

## Contributing

Pull requests are welcome. Open an issue first for significant changes.

Run the parser tests with `swift test`, and the tests of the page's row fetching with `node Tests/js/table.test.js`. After adding or removing source files, regenerate the Xcode project with `xcodegen generate`.

The JS/CSS frontend can be iterated without rebuilding the Swift target — edit the files in `CSVQLExtension/Resources/` and reload the QuickLook preview.

## Star history

<a href="https://star-history.com/#adamorad/csv-quick-look&Date">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=adamorad/csv-quick-look&type=Date&theme=dark" />
    <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/svg?repos=adamorad/csv-quick-look&type=Date" />
    <img alt="Star History Chart" src="https://api.star-history.com/svg?repos=adamorad/csv-quick-look&type=Date" />
  </picture>
</a>

## License

MIT — see [LICENSE](LICENSE).
