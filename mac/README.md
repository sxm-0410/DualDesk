# DualDesk (macOS)

Requires Xcode and XcodeGen (`brew install xcodegen`). macOS 14+, Apple silicon.

```sh
cd mac && xcodegen generate
xcodebuild -project DualDesk.xcodeproj -scheme DualDesk -destination 'platform=macOS' build
xcodebuild -project DualDesk.xcodeproj -scheme DualDesk -destination 'platform=macOS' test
```

`DualDesk.xcodeproj` is generated from `project.yml` and is gitignored.

## Signing

The app is currently ad-hoc signed (`CODE_SIGN_IDENTITY "-"`), App Sandbox off, hardened runtime off.
Ad-hoc signatures change on every rebuild, so macOS will forget the Screen Recording permission.
Before working on capture, switch to a stable Apple Development certificate (set `DEVELOPMENT_TEAM`,
`CODE_SIGN_STYLE: Automatic`) so the permission survives rebuilds.

WebRTC: stasel/WebRTC pinned to 158.0.0.
