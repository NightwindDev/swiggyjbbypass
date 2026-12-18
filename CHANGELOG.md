# Changelog

## v0.0.4 — iOS 14 resume + update-banner fix (Swiggy 5.0.7)

- Added AppDelegate resume hooks: `applicationDidBecomeActive:`,
  `applicationWillEnterForeground:` and `applicationWillResignActive:` now
  re-apply the jailbreak bypass and rewrite `settings.json`.
- Swizzle any loaded ObjC `amIJailbroken*` / `isJailbroken*` methods that return
  scalars (including AppsFlyerUtils wrappers); re-run once Swift classes are loaded.
- Suppress the forced update banner:
  - `ios_app_update_data`: `force_update_version` and `optional_update_version`
    forced to `0.0.0`, specific-version list and update notes removed.
  - `ios_app_update_framework`: `isEnabled` forced to `false`.
  - Handled both as nested JSON objects and JSON-encoded strings, in the file,
    on read/write hooks, and in `NSJSONSerialization` results.
- IOSSecuritySuite Swift symbol patch retained and hardened (includes thunk spelling).
- Build: arm64 only, deployment target iOS 14.0, `DEBUG=0` so the `.deb` name has
  no `+debug` suffix.

## v0.0.3

- Added AppDelegate resume/foreground hooks so the bypass survives backgrounding.
- Patch Swift `IOSSecuritySuite.amIJailbroken()` to return `false` and swizzle
  ObjC `amIJailbroken*` / `isJailbroken*` selectors.

## v0.0.2

- Added hooks on `NSString`/`NSData` `writeToFile:` and `NSData`
  `dataWithContentsOfFile:` to force `ios_enable_jailbreak_detection=false` on
  read/write, preserving string ("false") versus boolean type.
- `NSJSONSerialization` dict patch added; arm64 build at iOS 14 deployment target.

## v0.0.1

- Initial release by Nightwind: rewrite `ios_enable_jailbreak_detection` in
  `Documents/responses/settings.json` on app launch.
