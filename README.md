# CalCo

CalCo is a self-hosted food and nutrition tracker for a small homelab/household setup.

The app is intentionally simple: search or create foods, log what was eaten, snapshot nutrients at log time, and review the selected day. It also supports reusable meals/recipes and CLI-driven catalog imports from external food datasets.

## Mobile Showcase

The same screens in the web app on a phone and in the native iOS app, with the
same demo account. The screenshots follow your light or dark theme.

| Screen | Web | iOS |
| :--- | :---: | :---: |
| **Diary and macro progress** | <picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/dark/web-diary.png"><img alt="CalCo web app on a phone: the diary with the day's calories and macros" src="docs/images/readme/light/web-diary.png" width="260"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/dark/ios-diary.png"><img alt="CalCo iOS app: the diary with the day's calories and macros" src="docs/images/readme/light/ios-diary.png" width="260"></picture> |
| **Food search** | <picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/dark/web-food-search.png"><img alt="CalCo web app on a phone: search results for chicken" src="docs/images/readme/light/web-food-search.png" width="260"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/dark/ios-food-search.png"><img alt="CalCo iOS app: search results for chicken" src="docs/images/readme/light/ios-food-search.png" width="260"></picture> |
| **Nutrition and logging** | <picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/dark/web-food-nutrition.png"><img alt="CalCo web app on a phone: logging 150 g of chicken with its nutrition" src="docs/images/readme/light/web-food-nutrition.png" width="260"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/dark/ios-food-nutrition.png"><img alt="CalCo iOS app: logging 150 g of chicken with its nutrition" src="docs/images/readme/light/ios-food-nutrition.png" width="260"></picture> |
| **Meal builder** | <picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/dark/web-meal-builder.png"><img alt="CalCo web app on a phone: editing a reusable meal" src="docs/images/readme/light/web-meal-builder.png" width="260"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/dark/ios-meal-builder.png"><img alt="CalCo iOS app: editing a reusable meal" src="docs/images/readme/light/ios-meal-builder.png" width="260"></picture> |
| **Custom foods** | <picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/dark/web-custom-food.png"><img alt="CalCo web app on a phone: editing a custom food" src="docs/images/readme/light/web-custom-food.png" width="260"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/dark/ios-custom-food.png"><img alt="CalCo iOS app: editing a custom food" src="docs/images/readme/light/ios-custom-food.png" width="260"></picture> |
| **AI chat** | <picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/dark/web-ai-chat.png"><img alt="CalCo web app on a phone: the assistant proposing breakfast entries to save" src="docs/images/readme/light/web-ai-chat.png" width="260"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/dark/ios-ai-chat.png"><img alt="CalCo iOS app: the assistant proposing breakfast entries to save" src="docs/images/readme/light/ios-ai-chat.png" width="260"></picture> |

## Desktop Showcase

The diary and food search stay visible together on wider screens, and opening a
food keeps the diary in view.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/dark/desktop-diary-search.png">
    <img alt="CalCo on a desktop browser: the diary and food search side by side" src="docs/images/readme/light/desktop-diary-search.png" width="1200">
  </picture>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/dark/desktop-food-detail.png">
    <img alt="CalCo on a desktop browser: the diary and a food side by side" src="docs/images/readme/light/desktop-food-detail.png" width="1200">
  </picture>
</p>

## Stack

- Backend: Rust, axum, sqlx
- Web frontend: Elm 0.19.2, elm-ui, on the shared Rust core (WebAssembly)
- Native frontend: SwiftUI on the shared Rust core, built with Crux (iOS/iPadOS 26)
- Database: SQLite (single file, no database service)
- Tooling: Nix flake, just, Python import scripts

## Current Scope

Implemented:

- Username/password auth with bootstrap admin and admin user management
- Food catalog search/detail, camera and manual barcode lookup, custom food CRUD
- Food logs with nutrient snapshots, daily summaries, recent-item defaults, and
  latest-slot repeat
- Meal/recipe CRUD and meal logging
- Responsive web frontend with configurable diary meal slots
- Native iOS/iPadOS client
- AI chat that proposes foods and logs from text, photos and barcodes; you save them
- Personal API keys and an MCP endpoint for scripts and tools
- CLI import pipeline for USDA SR Legacy, Open Food Facts India, IFCT 2017, and INDB 2024 data

Not the goal right now:

- Analytics dashboards, trends, or charts
- Browser UI for import jobs
- Offline writes/service-worker behavior

## Documentation

- [Features](docs/features.md): product checklist and current scope
- [Architecture](docs/architecture.md): system structure and DDD decisions
- [Backend](docs/backend.md): backend domains, APIs, persistence, and invariants
- [Web Frontend](docs/frontend.md): Elm routes, UI structure, and web design
- [Native Design](docs/ios-design.md): SwiftUI layout and interaction guidance
- [Native Client](frontend-ios/README.md): iOS/iPadOS build, test, and run
- [Button System](docs/buttons.md): unified button API and documented exceptions
- [API Access](docs/api-access.md): personal API keys and MCP
- [Local Development](docs/local-development.md): dev shell, database, env vars, tests, i18n
- [Deployment](docs/deployment.md): NixOS module, reverse proxy, and production setup
- [Imports](docs/imports.md): catalog CLI import pipeline, and the skill with which an AI agent imports a MyFitnessPal diary
- [Testing](docs/testing.md): automated test layout and commands
- [Shared QA Runbook](docs/qa-runbook.md): end-to-end checks for web and native

Setup details live in the docs above, not in this README. Start with
[Local Development](docs/local-development.md) for a working dev environment, or
[Deployment](docs/deployment.md) to run CalCo on a server.

## License

CalCo is free software licensed under the
[GNU Affero General Public License v3.0 only](LICENSE) (AGPL-3.0-only).

Copyright (C) 2026 CalCo contributors.

Self-hosting CalCo for yourself or your household does not trigger any extra
obligations. If you run a modified version as a network service, the AGPL
requires you to offer that service's users the corresponding source code.
