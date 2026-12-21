# SwiftBeanCount Rust ledger bridge

This crate is an optional, stateless UniFFI wrapper around rustledger. It returns owned records and exact decimal text; it does not retain Swift objects or implement a second booking engine.

## Pinned components

- rustledger: `c01a3fbb4316c525db7a18275822ab5b0fceff31`
- Rust toolchain: `1.99.1` (`rust-toolchain.toml`)
- UniFFI runtime and command line generator: `0.29.5` (the generator uses the same locked UniFFI crate with its `cli` feature)

The wrapper's full loader enables rustledger's native plugins and validation. External plugin references produce engine diagnostics when no matching supported runtime is available. Encrypted-file loading is rejected explicitly; the bridge does not invoke GPG or another subprocess.

## Build in Xcode

Install Xcode, Python 3, and the pinned Rust toolchain first. From the repository root, run:

```sh
python3 Scripts/prepare-rustledger-xcode.py
```

This compiles Rust locally and creates an XCFramework plus matching UniFFI bindings in
`Artifacts/RustLedger/current`. The default includes macOS and iOS Simulator for your Mac's
architecture, plus arm64 iOS devices. Install missing destination libraries with the
`rustup target add --toolchain 1.99.1 ...` command printed by the script. Use `--universal`
to also include Intel Mac and simulator slices. To prepare only macOS:

```sh
python3 Scripts/prepare-rustledger-xcode.py --platform macos
```

Then open `SwiftBeanCountApp.xcodeproj` normally, select the project under **PROJECT**,
open **Package Dependencies**, and enable **RustLedger** for the local SwiftBeanCount
package. Select **SwiftBeanCountApp** and your destination, then use Build/Run as usual.
If the project was open during initial preparation, close and reopen it to reload the
package. No special Xcode launch command, environment variables, or `pkg-config` is needed.

Rerun preparation after changing Rust sources, dependencies, toolchain, or build scripts,
or to add destinations. The bindings plugin detects stale or damaged artifacts and reports
the preparation command. Artifacts are ignored by Git and survive Xcode's Clean Build Folder.
Preparation reuses the existing native build cache; do not run it concurrently with an Xcode
build. Cargo compilation is deliberately separate: Xcode must resolve a local binary target
before running build phases, and build-tool plugins cannot reliably supply native linker
inputs or fetch Cargo dependencies.

Disabling RustLedger keeps the Swift backend usable on an unprepared checkout without Rust.
CI selects the parser directly in its checkout's existing app project.

## Command-line builds and tests

Use the same preparation step before ordinary Swift commands. On macOS:

```sh
python3 Scripts/prepare-rustledger-xcode.py --platform macos
swift test --traits RustLedger
```

For iOS tests, prepare with `--platform ios`, then run `xcodebuild test` normally with
the RustLedger package trait enabled. CI sets that default and creates a scheme containing
all package test targets directly in its checkout.

On Linux, install Python 3, `pkg-config`, and the pinned Rust toolchain, then run:

```sh
python3 Scripts/prepare-rustledger-xcode.py
export PKG_CONFIG_PATH="$PWD/Artifacts/RustLedger/current${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
swift test --traits RustLedger
```

The script defaults to the host Linux static library instead of an Apple XCFramework.
The library-path setting lets SwiftPM find its native link requirements; CI sets it for
subsequent steps. Matching Swift bindings are supplied automatically by the same build
plugin on both platforms. Native builds and binding generation are cached under
`.build/rustledger/`; published artifacts live under `Artifacts/RustLedger/current`.

The pinned upstream rustledger project declares GPL-3.0-only. This optional linked backend therefore needs a deliberate distribution and licensing decision before release; the pin does not change the license of the existing Swift package.
