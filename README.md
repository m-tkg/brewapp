# Brewer

A personal macOS menu bar app for checking and upgrading Homebrew packages.

## Build

Requires macOS 27+, Xcode 27+, and XcodeGen.

```sh
xcodegen generate
xcodebuild -scheme Brewer -destination 'platform=macOS' build
xcodebuild -scheme Brewer -destination 'platform=macOS' test
```

The app runs locally without App Sandbox. The install script builds Release and copies Brewer.app to `/Applications`.
