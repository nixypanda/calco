# CalCo app core (`core`)

What the app does, written once in Rust with [Crux](https://redbadger.github.io/crux/):
pages, navigation, requests, caching, validation and dynamic text. A shell draws
the view and carries out the effects it asks for. The iOS app runs on it; the
Elm web app does not yet.

```text
SwiftUI page --PageEvent--> app.rs --> page/*.rs --> store.rs (server data)
     ^                                    |
     +-------------ViewModel--------------+--> effects: HTTP, time, ShellOp
```

- `page/`: one model, `update` and view per page. `route.rs` maps paths to them.
- `store.rs`, `cache.rs`: what the server owns. A page asks for data in `sync`;
  only pages on screen load.
- `ctx.rs`: the session, clock and language, and `ShellOp`, the device work a
  shell does (camera, photos, clipboard, widget, scrolling).
- `ffi.rs`, `src/bin`: the C interface and the Swift type generator.

## Rules

- Names of types that cross the bridge are unique in the crate and don't clash
  with Swift's or Foundation's. The generator keeps one type per name and drops
  the rest without a warning; `tests/bindings.rs` checks this.
- SwiftUI fields can write their text back on losing focus, so an event that
  repeats the current value must change nothing.
- `ctx.native` marks what differs on iOS, such as tabs that keep their place and
  a day being read again on every visit.

## Commands

```bash
just test-core
just build-ios-core                    # the Swift package, for device and simulator
just build-ios-core --simulator-only
```
