# SwiftBeanCount: Plain-Text Double-Entry Accounting in Swift

[![License: MIT](https://img.shields.io/github/license/Nef10/SwiftBeanCount)](LICENSE)  [![Latest version](https://img.shields.io/github/v/release/Nef10/SwiftBeanCount?label=SemVer&sort=semver)](https://github.com/Nef10/SwiftBeanCount/releases) ![platforms supported: linux | macOS | iOS | watchOS | tvOS](https://img.shields.io/badge/platform-linux%20%7C%20macOS%20%7C%20iOS%20%7C%20watchOS%20%7C%20tvOS-blue) ![SPM compatible](https://img.shields.io/badge/SPM-compatible-blue)

[Plain-text double-entry accounting](http://plaintextaccounting.org) in Swift, inspired by [Beancount](https://github.com/beancount/beancount) (hence the name). This repository contains a SwiftUI app, a CLI `swiftbeancount`, and various reusable libraries for parsing ledgers, importing transactions, tax calculations, and statement checks.

## Motivation

SwiftBeanCount is a personal project to complement my usage of Beancount and [Fava](https://github.com/beancount/fava), intially started to learning Swift, SwiftUI, native macOS development, GitHub Actions, and test-driven development.

Keeping data in plain-text files lets users use each tool (Beancount vs SwiftBeanCount) where it fits best; compatibility with Beancount is the goal.

## Getting Started


The CLI can be installed / run via [Mint](https://github.com/yonaskolb/Mint) without cloning the repsitory manually:

```
mint {install/run} Nef10/SwiftBeanCount
```
Optionally, you can specific a version to use with @version, or use the latest dev with @main. By default the latest tagged version is used.

Alternativly, after you clone the repo:

- **App:** Open `SwiftBeanCountApp.xcodeproj` in Xcode and run the `SwiftBeanCountApp` scheme. The [app](SwiftBeanCountApp) includes features like importing transaction via files or direct download, tax calculations, a payee list for duplicate detection, and a tool to check downloaded statements for completeness.
- **CLI:** Run `swift run swiftbeancount --help`. See the [CLI guide](Sources/SwiftBeanCountCLI/README.md) for more details.
- **Libraries:** Add this repository as a Swift package dependency and select the products you need from [Package.swift](Package.swift).

For the optional RustLedger backend, run
`python3 Scripts/prepare-rustledger-xcode.py` before building the app in Xcode.
See the [RustLedger build instructions](Rust/SwiftBeanCountRustLedger/README.md#build-in-xcode)
for toolchain requirements, supported destinations, and command-line builds.

## Architecture and Documentation

The app and CLI share a ledger model and parser. Downloaders retrieve service data, mappers convert it into ledger entries, and the importer coordinates imports and duplicate detection. Additioanl tax, statement, and sheet-sync modules build on the same model.

Browse the [API documentation of all included packages](https://nef10.github.io/SwiftBeanCount/documentation/) or use the module links listed below:

| Module | Purpose | Documentation |
| --- | --- | --- |
| [SwiftBeanCountModel](Sources/SwiftBeanCountModel) | Ledger data and accounting logic | [Model](https://nef10.github.io/SwiftBeanCount/documentation/swiftbeancountmodel/) |
| [SwiftBeanCountParser](Sources/SwiftBeanCountParser), [SwiftBeanCountParserUtils](Sources/SwiftBeanCountParserUtils) | Parse ledger files and share parsing helpers | [Parser](https://nef10.github.io/SwiftBeanCount/documentation/swiftbeancountparser/), [Utilities](https://nef10.github.io/SwiftBeanCount/documentation/swiftbeancountparserutils/) |
| [SwiftBeanCountImporter](Sources/SwiftBeanCountImporter) | Import files, pasted text, and downloaded transactions | [Importer](https://nef10.github.io/SwiftBeanCount/documentation/swiftbeancountimporter/) |
| [SwiftBeanCountTax](Sources/SwiftBeanCountTax) | Find and calculate tax slips and taxable sales | [Tax](https://nef10.github.io/SwiftBeanCount/documentation/swiftbeancounttax/) |
| [SwiftBeanCountStatements](Sources/SwiftBeanCountStatements) | Check statement files for completeness | [Statements](https://nef10.github.io/SwiftBeanCount/documentation/swiftbeancountstatements/) |
| [SwiftBeanCountSheetSync](Sources/SwiftBeanCountSheetSync), [GoogleAuthentication](Sources/GoogleAuthentication) | Authenticate and sync transactions with Google Sheets | [Sheet sync](https://nef10.github.io/SwiftBeanCount/documentation/swiftbeancountsheetsync/), [Authentication](https://nef10.github.io/SwiftBeanCount/documentation/googleauthentication/) |
| [WealthsimpleDownloader](Sources/WealthsimpleDownloader), [SwiftBeanCountWealthsimpleMapper](Sources/SwiftBeanCountWealthsimpleMapper) | Download and map Wealthsimple data | [Downloader](https://nef10.github.io/SwiftBeanCount/documentation/wealthsimpledownloader/), [Mapper](https://nef10.github.io/SwiftBeanCount/documentation/swiftbeancountwealthsimplemapper/) |
| [RogersBankDownloader](Sources/RogersBankDownloader), [SwiftBeanCountRogersBankMapper](Sources/SwiftBeanCountRogersBankMapper) | Download and map Rogers Bank data | [Downloader](https://nef10.github.io/SwiftBeanCount/documentation/rogersbankdownloader/), [Mapper](https://nef10.github.io/SwiftBeanCount/documentation/swiftbeancountrogersbankmapper/) |
| [TangerineDownloader](Sources/TangerineDownloader), [SwiftBeanCountTangerineMapper](Sources/SwiftBeanCountTangerineMapper) | Download and map Tangerine data | [Downloader](https://nef10.github.io/SwiftBeanCount/documentation/tangerinedownloader/), [Mapper](https://nef10.github.io/SwiftBeanCount/documentation/swiftbeancounttangerinemapper/) |
| [CompassCardDownloader](Sources/CompassCardDownloader), [SwiftBeanCountCompassCardMapper](Sources/SwiftBeanCountCompassCardMapper) | Download and map Compass Card data | [Downloader](https://nef10.github.io/SwiftBeanCount/documentation/compasscarddownloader/), [Mapper](https://nef10.github.io/SwiftBeanCount/documentation/swiftbeancountcompasscardmapper/) |
| [RitualDownloader](Sources/RitualDownloader), [SwiftBeanCountRitualMapper](Sources/SwiftBeanCountRitualMapper) | Download Ritual receipts and match bank payments | [Downloader](https://nef10.github.io/SwiftBeanCount/documentation/ritualdownloader/), [Mapper](https://nef10.github.io/SwiftBeanCount/documentation/swiftbeancountritualmapper/) |
| [SwiftBeanCountCLI](Sources/SwiftBeanCountCLI) | Ledger checks, statistics, accounts, and tax reports | [CLI](https://nef10.github.io/SwiftBeanCount/documentation/swiftbeancountcli/) |

### Dependency Graph

The diagram shows direct runtime dependencies. Build plugins, tests, and Apple frameworks are omitted.

[![SwiftBeanCount dependency diagram grouped by area, with dashed blue arrows for macOS and iOS dependencies.](Documentation/dependency-graph.svg)](Documentation/dependency-graph.svg)

## Status and Limitations

This is a small hobby project, developed around my own ledger and workflows.

- The Swift parser supports a subset of Beancount syntax. For example, it requires explicit posting amounts and both payee and narration fields; includes, inline arithmetic, links, pad, note, document, and tag-stack directives are unsupported. Plugin declarations are read, but Python plugins are not executed.
- Amounts use Foundation `Decimal` with finite precision. Importers and mappers have service-specific requirements and limitations; check their documentation before use.
- To keep files usable in Beancount, avoid Swift-only extensions such as broader Unicode names or commodity symbols longer than Beancount permits.

## Contributing

Bug reports and pull requests are welcome.

## Copyright and third-party disclaimer

While my code is licensed under the [MIT License](https://github.com/Nef10/SwiftBeanCount/blob/main/LICENSE), the source repository may include names or other trademarks of TransLink, CompassCard, Rogers, Rogers Bank, Tangerine, Scotiabank, Wealthsimple, RBC, N26, Google, EquatePlus, flatexDEGIRO Bank, Ritual, Simplii or other entities; potential usage restrictions for these elements still apply and are not touched by the software license. Same applies for the API design. I am in no way affiliated with them other than being customer.
