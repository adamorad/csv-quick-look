<div align="center">

# CSV Quick Look

**Select a CSV or TSV file in Finder, press Space, and get a table you can sort and search.**

Free and open source, for macOS 12 and later.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="screenshots/table-dark.png">
  <img alt="An orders CSV shown as a table with column headers, row numbers, a filter box and a row count" src="screenshots/table-light.png" width="860">
</picture>

</div>

> [!WARNING]
> **The current download (1.0.2) does not work.** It is missing the files that draw the table and it is not notarized by Apple, so macOS may block it or keep showing its own preview. Building from source has the same missing files. Files with Windows-style line endings are also read incorrectly. Details are in [#2](https://github.com/adamorad/csv-quick-look/issues/2). To hear about the next version, choose **Watch > Custom > Releases** at the top of this page.

## Why use it

| | macOS on its own | CSV Quick Look |
|---|---|---|
| CSV files | Basic table | Table with fixed headers and row numbers |
| TSV files | Plain text | The same table |
| Sort by a column | No | Click a header |
| Search the rows | No | Type in the filter box |
| Row and column count | No | Always shown |

Type to filter, then click a header to sort what is left:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="screenshots/filter-dark.png">
  <img alt="The same file filtered to rows containing lamp and sorted by total, highest first" src="screenshots/filter-light.png" width="860">
</picture>

It also:

- shows up to 500,000 rows, drawing only the ones on screen
- works out whether the file uses commas, tabs, semicolons or pipes
- reads UTF-8, UTF-16, Windows-1252 and Latin-1 files
- follows your light or dark appearance
- makes no network requests, so your files stay on your Mac

## Install

**1. Install it with [Homebrew](https://brew.sh)**

```bash
brew install --cask adamorad/tap/csv-quick-look
```

Or download the zip from the [latest release](https://github.com/adamorad/csv-quick-look/releases/latest) and move the app to Applications.

**2. Open CSV Quick Look once**, so macOS finds the extension.

**3. Turn the extension on**

| Your macOS | Where to find it |
|---|---|
| 15 or later | System Settings > General > Login Items & Extensions > Quick Look |
| 13 and 14 | System Settings > Privacy & Security > Extensions > Quick Look |
| 12 | System Preferences > Extensions > Quick Look |

**4. Select a file in Finder and press Space.**

## Settings

Open the CSV Quick Look app to change these:

| Setting | Default | What it does |
|---|---|---|
| Auto-detect delimiter | On | Finds the separator for you. When off, it uses commas. |
| Max rows to display | 100,000 | From 1,000 to 500,000. Higher numbers use more memory. |

## Build from source

You need Xcode 15 or later. There are no other dependencies.

```bash
git clone https://github.com/adamorad/csv-quick-look.git
cd csv-quick-look
open CSVQuickLook.xcodeproj
```

Choose the **CSVQuickLook** scheme and **My Mac**, then press **Cmd R**.

Swift reads and parses the file (`Shared/CSVParser.swift`), and a small local web page draws the table (`CSVQLExtension/Resources/`). You can work on that page without rebuilding the app.

## Contributing

Bug reports and pull requests are welcome. For a bigger change, please open an issue first. See the [changelog](CHANGELOG.md) for what changed in each version.

## License

[MIT](LICENSE)
