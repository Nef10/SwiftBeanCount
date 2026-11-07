#!/usr/bin/env python3
"""Prepare Rust once, then use ordinary Swift or Xcode build/test commands.

On macOS, default to Mac, iOS device, and simulator XCFramework slices.
On Linux, publish the host static library and pkg-config metadata instead.
"""
from __future__ import annotations

import argparse
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import uuid

from rustledger_xcode import ARTIFACTS, source_inputs, validate


ROOT = Path(__file__).resolve().parent.parent
CRATE = ROOT / "Rust/SwiftBeanCountRustLedger"
LIBRARY = "swiftbeancount_rust_ledger"
REVISION = "c01a3fbb4316c525db7a18275822ab5b0fceff31"
OUTPUTS = (f"lib{LIBRARY}.a", "bindings.swift", f"{LIBRARY}_generated.h", "swiftbeancount-rustledger.pc")


def capture(command: list[str], env: dict[str, str] | None = None) -> str:
    return subprocess.check_output(command, cwd=CRATE, env=env, text=True).strip()


def run(command: list[str], env: dict[str, str]) -> str:
    print("[RustLedger] " + shlex.join(command), file=sys.stderr, flush=True)
    process = subprocess.Popen(command, cwd=CRATE, env=env, text=True,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    lines = []
    assert process.stdout is not None
    for line in process.stdout:
        print(line, end="", file=sys.stderr, flush=True)
        lines.append(line)
    if process.wait():
        raise subprocess.CalledProcessError(process.returncode, command)
    return "".join(lines)


def digest(path: Path) -> str:
    result = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            result.update(block)
    return result.hexdigest()


def build_inputs() -> dict[str, str]:
    """Fingerprint the wrapper and local Cargo path dependencies, excluding build output."""
    metadata = json.loads(capture(["cargo", "metadata", "--locked", "--format-version", "1"]))
    directories = {CRATE}
    for package in metadata["packages"]:
        if package["source"] is None:
            directories.add(Path(package["manifest_path"]).parent)
    inputs = {str(Path(__file__).resolve()): digest(Path(__file__))}
    for directory in sorted(directories):
        for parent, children, files in os.walk(directory):
            children[:] = sorted(name for name in children if name not in ("target", ".git", ".build"))
            for name in sorted(files):
                path = Path(parent) / name
                inputs[str(path)] = digest(path)
    # Cargo can pick up configuration from each ancestor and the user's Cargo home.
    cargo_home = Path(os.environ.get("CARGO_HOME", str(Path.home() / ".cargo")))
    for parent in (CRATE, *CRATE.parents, cargo_home):
        config_dir = parent if parent == cargo_home else parent / ".cargo"
        for name in ("config", "config.toml"):
            path = config_dir / name
            if path.is_file():
                inputs[str(path)] = digest(path)
    return inputs


def configuration(args: argparse.Namespace) -> tuple[dict, dict[str, str]]:
    env = os.environ.copy()
    rust = capture(["rustc", "-vV"])
    version = re.search(r'^channel\s*=\s*"([^"]+)"', (CRATE / "rust-toolchain.toml").read_text(), re.M)[1]
    if not rust.startswith(f"rustc {version} "):
        raise ValueError(f"Expected rustc {version}; install the pinned toolchain. Found {rust.splitlines()[0]}")
    if f"?rev={REVISION}#{REVISION}" not in (CRATE / "Cargo.lock").read_text():
        raise ValueError("Cargo.lock does not contain the pinned rustledger revision")
    host = re.search(r"^host: (.+)$", rust, re.M)[1]
    target = args.target or host
    sdk = None
    if "-apple-ios" in target:
        sdk = "iphonesimulator" if target.endswith("-sim") or target.startswith("x86_64-") else "iphoneos"
        env["IPHONEOS_DEPLOYMENT_TARGET"] = args.deployment_target or env.get("IPHONEOS_DEPLOYMENT_TARGET", "16.0")
    elif target.endswith("-apple-darwin"):
        sdk = "macosx"
        env["MACOSX_DEPLOYMENT_TARGET"] = args.deployment_target or env.get("MACOSX_DEPLOYMENT_TARGET", "13.0")
    elif args.deployment_target:
        raise ValueError("--deployment-target applies only to Apple destinations")
    sdk_identity = None
    if sdk:
        env["SDKROOT"] = capture(["xcrun", "--sdk", sdk, "--show-sdk-path"])
        sdk_identity = {key: capture(["xcrun", "--sdk", sdk, f"--show-sdk-{key}"])
                        for key in ("path", "version", "build-version")}
    # Force the selected target even if a surrounding Cargo configuration chooses another.
    relevant = {key: hashlib.sha256(value.encode()).hexdigest() for key, value in env.items()
                if key.startswith(("CARGO_", "RUST", "CC", "CFLAGS", "CXX", "AR_"))
                or key in ("AR", "SDKROOT", "MACOSX_DEPLOYMENT_TARGET", "IPHONEOS_DEPLOYMENT_TARGET", "PATH")}
    config = {"rust": rust, "cargo": capture(["cargo", "-V"]), "host": host, "target": target,
              "profile": args.profile, "sdk": sdk_identity, "environment": relevant,
              "inputs": build_inputs()}
    return config, env


def valid_entry(entry: Path, key: str) -> bool:
    try:
        manifest = json.loads((entry / "manifest.json").read_text())
        return (manifest["key"] == key and set(manifest["outputs"]) == set(OUTPUTS)
                and all(digest(entry / name) == checksum for name, checksum in manifest["outputs"].items()))
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return False


@contextlib.contextmanager
def locked(path: Path):
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield
        # flock is released by the OS on normal exit, interruption, or process death.


def prepare(args: argparse.Namespace) -> tuple[Path, dict[str, str]]:
    config, env = configuration(args)
    # Published .pc paths are absolute; a relocated cache must publish a fresh entry.
    config["publication_root"] = str(args.cache_dir.resolve())
    key = hashlib.sha256(json.dumps(config, sort_keys=True).encode()).hexdigest()
    cache = args.cache_dir.resolve()
    entry = cache / "artifacts" / key
    cargo_target = Path(env.get("CARGO_TARGET_DIR", str(cache / "cargo"))).resolve()
    env["CARGO_TARGET_DIR"] = str(cargo_target)
    # Protect publication and copying out of Cargo's mutable target directory too.
    with locked(cargo_target / ".swiftbeancount-build.lock"):
        if valid_entry(entry, key):
            print(f"[RustLedger] cache hit: {config['target']} ({args.profile})", file=sys.stderr)
            return entry, env
        print(f"[RustLedger] cache miss: {config['target']} ({args.profile})", file=sys.stderr)
        entry.parent.mkdir(parents=True, exist_ok=True)
        # A killed writer may leave staging directories; none are ever cache hits.
        for stale in entry.parent.glob(f".{key}-*"):
            shutil.rmtree(stale)
        with tempfile.TemporaryDirectory(prefix=f".{key}-", dir=entry.parent) as temporary:
            stage = Path(temporary)
            output = run(["cargo", "rustc", "--lib", "--locked", "--profile", args.profile,
                          "--target", config["target"], "--", "--print=native-static-libs"], env)
            libraries = re.findall(r"native-static-libs:\s*(.+)", output)
            if not libraries:
                raise ValueError("Rust did not report its native static link libraries")
            profile_dir = "debug" if args.profile == "dev" else args.profile
            archive = cargo_target / config["target"] / profile_dir / f"lib{LIBRARY}.a"
            shutil.copy2(archive, stage / archive.name)
            host_env = env.copy()
            if config["host"].endswith("-apple-darwin"):
                host_env["SDKROOT"] = capture(["xcrun", "--sdk", "macosx", "--show-sdk-path"])
            run(["cargo", "build", "--locked", "--bin", "uniffi-bindgen", "--features", "uniffi-cli",
                 "--target", config["host"]], host_env)
            generator = cargo_target / config["host"] / "debug/uniffi-bindgen"
            generated = stage / "generated"
            generated.mkdir()
            # UniFFI 0.29.5 extracts metadata from archives, including cross-compiled ones.
            run([str(generator), "generate", "--library", str(stage / archive.name),
                 "--language", "swift", "--out-dir", str(generated), "--no-format"], host_env)
            shutil.copy2(generated / f"{LIBRARY}.swift", stage / "bindings.swift")
            shutil.copy2(generated / f"{LIBRARY}FFI.h", stage / f"{LIBRARY}_generated.h")
            shutil.rmtree(generated)
            if build_inputs() != config["inputs"]:
                raise ValueError("Rust build inputs changed during preparation; rerun the command")
            # SwiftPM's .pc parser supports double quotes, but not shell single quotes.
            quoted_entry = json.dumps(str(entry), ensure_ascii=False)
            (stage / "swiftbeancount-rustledger.pc").write_text(
                f"Name: swiftbeancount-rustledger\nDescription: Source-built RustLedger bridge\nVersion: 0.1.0\n"
                f"Libs: -L{quoted_entry} -l{LIBRARY} {libraries[-1]}\n"
                f"Cflags: -I{quoted_entry}\n")
            (stage / "manifest.json").write_text(json.dumps({
                "key": key, "configuration": config,
                "outputs": {name: digest(stage / name) for name in OUTPUTS},
            }, indent=2) + "\n")
            if entry.exists():
                shutil.rmtree(entry)
            os.replace(stage, entry)
    return entry, env


def destinations(selected: str, universal: bool) -> dict[str, list[str]]:
    architecture = {"arm64": "aarch64", "x86_64": "x86_64"}.get(platform.machine())
    if architecture is None:
        raise ValueError(f"Unsupported Mac architecture: {platform.machine()}")
    architectures = ["aarch64", "x86_64"] if universal else [architecture]
    groups = {}
    if selected in ("all", "macos"):
        groups["macos"] = [f"{arch}-apple-darwin" for arch in architectures]
    if selected in ("all", "ios"):
        groups["ios"] = ["aarch64-apple-ios"]
        groups["simulator"] = ["aarch64-apple-ios-sim" if arch == "aarch64" else "x86_64-apple-ios" for arch in architectures]
    return groups


def check_targets(groups: dict[str, list[str]]) -> None:
    missing = []
    for target in (target for group in groups.values() for target in group):
        directory = Path(capture(["rustc", "--print", "target-libdir", "--target", target]))
        if not list(directory.glob("libstd-*.rlib")):
            missing.append(target)
    if missing:
        raise ValueError("Install the pinned toolchain's destination libraries first: "
                         "rustup target add --toolchain 1.99.1 " + " ".join(missing)
                         + " (or use --platform macos for a Mac-only build)")


def assemble(stage: Path, groups: dict[str, list[str]], entries: dict[str, Path]) -> None:
    reference = next(iter(entries.values()))
    for entry in entries.values():
        for name in ("bindings.swift", f"{LIBRARY}_generated.h"):
            if digest(entry / name) != digest(reference / name):
                raise ValueError(f"UniFFI interface differs across destinations: {name}")
    shutil.copy2(reference / "bindings.swift", stage / "bindings.swift")
    headers = stage / "headers"
    headers.mkdir()
    header = f"{LIBRARY}FFI.h"
    shutil.copy2(reference / f"{LIBRARY}_generated.h", headers / header)
    (headers / "module.modulemap").write_text(
        f'module {LIBRARY}FFI {{\n    header "{header}"\n    export *\n}}\n')
    command = ["xcrun", "xcodebuild", "-create-xcframework"]
    for name, targets in groups.items():
        directory = stage / name
        directory.mkdir()
        archive = directory / f"lib{LIBRARY}.a"
        libraries = [str(entries[target] / archive.name) for target in targets]
        if len(libraries) == 1:
            shutil.copy2(libraries[0], archive)
        else:
            subprocess.run(["xcrun", "lipo", "-create", *libraries, "-output", str(archive)], check=True)
        command.extend(["-library", str(archive), "-headers", str(headers)])
    subprocess.run([*command, "-output", str(stage / "RustLedger.xcframework")], check=True)
    shutil.rmtree(headers)
    for name in groups:
        shutil.rmtree(stage / name)


def publish(args: argparse.Namespace) -> Path:
    linux = args.platform == "linux"
    if linux:
        host = re.search(r"^host: (.+)$", capture(["rustc", "-vV"]), re.M)[1]
        groups = {"linux": [host]}
    else:
        groups = destinations(args.platform, args.universal)
        check_targets(groups)
    inputs = source_inputs(ROOT)
    entries = {}
    keys = {}
    for targets in groups.values():
        for target in targets:
            entry, _ = prepare(argparse.Namespace(target=target, profile=args.profile,
                                                 deployment_target=None, cache_dir=args.cache_dir))
            entries[target] = entry
            keys[target] = json.loads((entry / "manifest.json").read_text())["key"]
    if inputs != source_inputs(ROOT):
        raise ValueError("Rust inputs changed during preparation; rerun the command")
    identity = {"schema": 1, "format": "static-library" if linux else "xcframework",
                "inputs": inputs, "builds": keys}
    key = hashlib.sha256(json.dumps(identity, sort_keys=True).encode()).hexdigest()
    output = ROOT / ARTIFACTS
    builds = output / "builds"
    builds.mkdir(parents=True, exist_ok=True)
    current = output / "current"
    try:
        if validate(ROOT)["builds"] == keys:
            print("[RustLedger] prepared artifact cache hit", file=sys.stderr)
            return current
    except ValueError:
        pass
    destination = builds / key
    try:
        validate(ROOT, destination)
        print("[RustLedger] prepared artifact cache hit", file=sys.stderr)
    except ValueError:
        # Never remove a generation that an active build may still be reading.
        if destination.exists():
            destination = builds / f"{key}-{uuid.uuid4().hex}"
        with tempfile.TemporaryDirectory(prefix=".preparing-", dir=builds) as temporary:
            stage = Path(temporary)
            if linux:
                entry = next(iter(entries.values()))
                for name in OUTPUTS:
                    shutil.copy2(entry / name, stage / name)
                # The cache entry is an implementation detail; link through the
                # published location, just as Xcode uses the published XCFramework.
                metadata = stage / "swiftbeancount-rustledger.pc"
                metadata.write_text(metadata.read_text().replace(
                    json.dumps(str(entry), ensure_ascii=False),
                    json.dumps(str(current), ensure_ascii=False)))
            else:
                assemble(stage, groups, entries)
            outputs = {str(path.relative_to(stage)): digest(path) for path in sorted(stage.rglob("*")) if path.is_file()}
            (stage / "manifest.json").write_text(json.dumps({**identity, "outputs": outputs}, indent=2) + "\n")
            if inputs != source_inputs(ROOT):
                raise ValueError("Rust inputs changed during packaging; rerun the command")
            os.replace(stage, destination)
    if not current.is_symlink() or current.resolve() != destination:
        link = output / f".current-{uuid.uuid4().hex}"
        try:
            link.symlink_to(destination.relative_to(output), target_is_directory=True)
            os.replace(link, current)
        finally:
            link.unlink(missing_ok=True)
        if not linux:
            # Notify an already-open Xcode that the package's binary target changed.
            (ROOT / "Package.swift").touch()
    return current


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--platform", choices=("all", "macos", "ios", "linux"),
                        default="all" if sys.platform == "darwin" else "linux")
    parser.add_argument("--universal", action="store_true", help="Include both Intel and Apple silicon Mac/simulator slices")
    parser.add_argument("--profile", choices=("dev", "release"), default="release")
    parser.add_argument("--cache-dir", type=Path, default=ROOT / ".build/rustledger")
    args = parser.parse_args()
    try:
        if (sys.platform == "linux") != (args.platform == "linux") or sys.platform not in ("darwin", "linux"):
            raise ValueError("Use --platform linux on Linux; XCFramework preparation requires macOS and Xcode")
        if args.platform == "linux" and args.universal:
            raise ValueError("--universal applies only to Apple destinations")
        with locked(ROOT / ARTIFACTS / ".prepare.lock"):
            directory = publish(args)
        print(f"RustLedger is ready: {directory}")
        if args.platform == "linux":
            print(f"export PKG_CONFIG_PATH={shlex.quote(str(directory))}\n"
                  "swift test --traits RustLedger")
        else:
            print("Use swift build/test --traits RustLedger, or open SwiftBeanCountApp.xcodeproj and build/run.\n"
                  "If Xcode was already open, close and reopen the project to reload the package.")
        return 0
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"[RustLedger] {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
