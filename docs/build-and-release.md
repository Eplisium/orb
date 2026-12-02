# Build and release

How ORB is built, packaged, checked, and released. Everything here runs from the repository root with the Xcode 27 / Swift 6.4 toolchain. No other dependencies are needed except the optional tools noted below.

## Build and test

```bash
set -o pipefail
swift build --build-tests 2>&1 | tee build.log   # debug app + tests
swift test --skip-build --no-parallel            # what CI runs
swift build -c release --product ORB             # optimized app
```

Run the full suite serially (`--no-parallel`): some streaming tests measure wall-clock timing. SwiftPM uses Swift Build (the default since Swift 6.4) and writes products to `.build/out/Products/{Debug,Release}`; `.build/debug` and `.build/release` are symlinks to those folders.

The package has three targets: the `ORBCore` and `ORBDesign` static libraries and the `ORB` executable that links them (see [ARCHITECTURE.md](ARCHITECTURE.md#modules)). `--product ORB` builds all three; `swift build --target ORBCore` builds just the UI-free core. Because the libraries link statically, the packaged app is still a single executable with no frameworks or dylibs to embed.

Release builds are already linked with `-dead_strip`. SwiftPM adds `-Xlinker -dead_strip` to every release link (check with `swift build -c release -v`), so `Package.swift` doesn't set it.

## Package the app

```bash
swift build -c release --product ORB
bash build_app.sh --adhoc --output /tmp/orb-package
bash scripts/verify_bundle.sh /tmp/orb-package/ORB.app
```

`build_app.sh` copies the built executable into `ORB.app`, writes `Info.plist` (version from `VERSION`, build number from the commit count), copies `Resources/AppIcon.icns`, and signs the bundle. Run `bash build_app.sh --help` for every option.

Release packaging (the default) also does the following:

1. `dsymutil` writes the debug symbols to `ORB.app.dSYM` **next to** the bundle, not inside it. Keep the dSYM to symbolicate crash reports from that build.
2. `strip` removes the symbol table from the bundled executable, keeping only what dyld needs (plain `strip`, not `-x`, so the global symbols of the libraries' `package` declarations go too). This runs **before** signing, because stripping changes the file and would break the signature. `strip` keeps the Mach-O UUID, so the dSYM still matches the executable.

The symbol table is about two thirds of the release executable. Measured on 1.2.0 (arm64):

| Artifact | Unstripped | Stripped |
|---|---:|---:|
| `ORB.app/Contents/MacOS/ORB` | 28.4 MB | 9.7 MB |
| `ORB.zip` (ditto) | 7.7 MB | 5.3 MB |
| `ORB.app.dSYM` zipped (separate) | — | 11.3 MB |

`--debug` packaging is never stripped and writes no dSYM. Use `--no-strip` to package an unstripped release build, for example to profile it. dSYM generation reads the object files in `.build`, so package from the same build tree that produced the executable. Each packaging run deletes the previous `ORB.app` and `ORB.app.dSYM` in the output folder.

### Signing

- `--adhoc` (automatic when `CI` is set) signs with `codesign --sign -`. It never creates or imports an identity and never touches `codesign/` or the Keychain. Use it for CI and isolated checks.
- Without `--adhoc`, the script signs with a stable self-signed "ORB Code Signing" identity, using `rcodesign` when it and `codesign/` are present. A stable identity keeps Keychain access and privacy permissions across local rebuilds. If either is missing, the script falls back to ad-hoc signing.

Every path ends with `codesign --verify --deep --strict`.

### Verify a bundle

`scripts/verify_bundle.sh ORB.app [ORB.app.dSYM]` checks the required `Info.plist` keys, that the version matches `VERSION`, and the code signature. When a dSYM is given, or a sibling `ORB.app.dSYM` exists, it also checks the following:

- the executable's UUIDs equal the dSYM's (`dwarfdump --uuid`),
- the dSYM contains DWARF debug info,
- the executable has no debug map left (it was stripped).

To check by hand:

```bash
dwarfdump --uuid ORB.app/Contents/MacOS/ORB ORB.app.dSYM
codesign --verify --deep --strict --verbose=2 ORB.app
```

To symbolicate a crash address: `atos -o ORB.app.dSYM/Contents/Resources/DWARF/ORB -arch arm64 -l <load address> <address>`.

## Formatting (swift-format)

`.swift-format` holds the configuration for the `swift format` tool in the toolchain. It follows the existing style: 4-space indentation, 160-column lines (more than 99% of lines already fit), one space before end-of-line comments, existing line breaks respected, and same-line `;` statements and multi-variable declarations allowed.

```bash
bash scripts/lint_format.sh --summary     # count findings per rule; changes nothing
bash scripts/format.sh Sources/ORBCore/Foo.swift Tests/ORBTests/FooTests.swift   # format specific files
```

CI runs the lint with `--strict`, so any finding fails the build. The whole tree is formatted with `.swift-format`; run `scripts/format.sh <files>` on what you change before committing. A few rules are switched off on purpose because the code uses them deliberately: `OneCasePerLine` (multi-case patterns with shared bindings), `UseSynthesizedInitializer` (explicit `package init`s across modules), `AlwaysUseLowerCamelCase` (wire-format names in tests), `NoBlockComments`, `ReplaceForEachWithForLoop` and `OnlyOneTrailingClosureArgument`. Use `// swift-format-ignore` on the line above for a one-off exception, with a comment saying why.

## Dead code (Periphery)

[Periphery](https://github.com/peripheryapp/periphery) finds unused declarations. Install it with `brew install periphery` or from its release zip, then run:

```bash
bash scripts/periphery.sh                                        # Xcode-style list
bash scripts/periphery.sh --format csv --write-results /tmp/unused.csv
PERIPHERY_SKIP_BUILD=1 bash scripts/periphery.sh                 # reuse the last debug build
```

The script builds the package with tests and then scans the index store. Swift Build writes the index to `.build/out`, not the `.build/debug/index/store` path that Periphery's own build step expects, so the script passes `--index-store-path` itself. `.periphery.yml` keeps SwiftUI previews, Codable properties, Objective-C-visible members and unused protocol parameters. Tests are indexed, so code used only by tests counts as used.

Results are advisory. Check each finding before you delete anything: SwiftUI, Keychain, and C callbacks can reach code that the index can't see.

## Compiler warnings gate

```bash
rm -rf .build                      # warnings are only re-reported for recompiled files
swift build --build-tests 2>&1 | tee build.log
bash scripts/count_warnings.sh build.log [--sources-only] [--summary]
bash scripts/check_warnings.sh build.log
```

`scripts/warnings-baseline.txt` holds the maximum unique-warning counts (`total=`, `sources=`). CI fails when a build exceeds either count. Measure on a clean build. When you remove warnings, lower the numbers in the same commit. Raising them needs a reviewed reason.

## Continuous integration

`.github/workflows/ci.yml` runs on every push to `main`, on pull requests, and on manual dispatch. It runs on the `xcode-27` runner, and its steps are:

1. hygiene check (no `.hermes` paths in `Sources/` or `Tests/`),
2. swift-format lint (blocking),
3. debug build with tests, warning count, and warning gate,
4. serial tests,
5. release build, stripped ad-hoc package, `verify_bundle.sh` with the dSYM,
6. artifacts: `ORB-adhoc-<sha>` (the app zip), `ORB-dSYM-<sha>` (the dSYM zip), and the logs.

To lint the workflows locally, use [actionlint](https://github.com/rhysd/actionlint). `xcode-27` is a custom runner label, so declare it in a config file:

```bash
printf 'self-hosted-runner:\n  labels:\n    - xcode-27\n' > /tmp/actionlint.yaml
actionlint -config-file /tmp/actionlint.yaml .github/workflows/*.yml
```

actionlint also checks `run:` scripts when `shellcheck` is installed.

## Release flow

1. Bump `VERSION` and date the version's section in `CHANGELOG.md`.
2. Push to `main` and wait for CI to pass on that exact commit.
3. Tag and push: `git tag -s vX.Y.Z && git push origin vX.Y.Z`.

`.github/workflows/release.yml` checks that the tag matches `VERSION` and that `CHANGELOG.md` has notes for it. It then runs the tests, builds and packages the release, verifies the bundle and dSYM, and publishes a GitHub Release with these assets:

- `ORB-<version>.zip`: the ad-hoc signed, stripped app,
- `ORB-<version>.dSYM.zip`: the matching debug symbols,
- `SHA256SUMS`: checksums for both zips. Use `shasum -a 256 -c SHA256SUMS --ignore-missing` to verify only the files you downloaded.

A tag with a suffix (`v1.3.0-beta.1`) publishes a pre-release. The app isn't notarized. On first launch, users right-click it and choose **Open**.
