# CalCo app core (`frontend-core`)

What the app does, written once in Rust with [Crux](https://redbadger.github.io/crux/):
pages, navigation, requests, caching, validation and dynamic text. A shell draws
the view and carries out the effects it asks for. The iOS app and the Elm web app
run on it.

```text
SwiftUI or Elm page --PageEvent--> app.rs --> page/*.rs --> store.rs (server data)
     ^                                           |
     +----------------ViewModel------------------+--> effects: HTTP, time, ShellOp
```

- `page/`: one model, `update` and view per page. `route.rs` maps paths to them.
  Chat keeps its attachments and card editor under `page/chat/`.
- Shared page helpers live in their own top-level modules: `form.rs`,
  `nutrition_view.rs`, `food_view.rs`, `item_view.rs`, `meal_support.rs` and
  `scanner.rs`. Pages don't import each other.
- `store.rs`, `cache.rs`: what the server owns. A page asks for data in `sync`;
  only pages on screen load.
- `ctx.rs`: the session, shell identity (`Shell`), clock and language, and
  `ShellOp`, the device work a shell does (camera, photos, clipboard, widget,
  scrolling).
- `ffi.rs`, `web.rs`: the C and the JavaScript interface. `src/bin`: the Swift and
  Elm type generators.

## Rules

- Names of types that cross the bridge are unique in the crate and don't clash
  with Swift's or Foundation's. The generator keeps one type per name and drops
  the rest without a warning; `tests/bindings.rs` checks this.
- SwiftUI fields can write their text back on losing focus, so an event that
  repeats the current value must change nothing.
- `Ctx::is_native()` (from its typed `Shell`) marks what differs on native
  shells such as iOS, including tabs that keep their place, a day being read
  again on every visit, and where a saved form leads.
- The Elm generator can't see serde's renames: list a renamed enum in its
  `SNAKE_CASE`.
- Keep `wasm-bindgen` in `Cargo.toml` and `wasm-bindgen-cli` in `flake.nix` at the
  same version.

## Commands

```bash
just test-core
just build-web-core                    # WebAssembly and Elm types, for the web app
just build-ios-core                    # the Swift package, for device and simulator
just build-ios-core --simulator-only
```
