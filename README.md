# Pearl Hub

A self-custody **Pearl ($PRL)** wallet and mining monitor for iPhone, iPad and Mac, written in native SwiftUI. The Android app is [terryops/prl-hub-android](https://github.com/terryops/prl-hub-android).

[App Store](https://apps.apple.com/app/id6777132941) · [Telegram channel @prl_hub](https://t.me/prl_hub)

## Features

- **Self-custody wallet**: create or restore wallets (12 or 24 words), keep several on one device and switch between them, receive, and send. Read-only wallets watch an address without a recovery phrase. The recovery phrase is encrypted in the Keychain, and viewing it or confirming a transfer requires Face ID / Touch ID. Transactions are signed on the device.
- **NOCK wallet** (off until switched on in Settings → Wallet & Security): the same recovery phrase also opens a Nockchain (NOCK) account, at the same address the official `nockchain-wallet` and Iris derive from it: balance (with block rewards still inside their 100-block lock shown apart), history, receive and send.
- **Mining monitor**: network hashrate and difficulty, a pools overview, and per-address monitors for AlphaPool, F2Pool, HeroMiners, Kryptex, Lucky Pool, Pearl Fortune, Jetski, Peryn and Pearlhash.io.
- **Widgets**: an iOS home-screen widget and a macOS desktop widget.
- **Price alerts (Pearl Hub Pro)**: push notifications when PRL reaches a target price or moves sharply within 5 minutes, 1 hour or 24 hours, even while the app is closed. Unlocked by a one-time in-app purchase.
- **Payment alerts (Pearl Hub Pro)**: a push when PRL arrives at an address you choose.
- **Offline alerts (Pearl Hub Pro)**: a push when a worker on one of your pool monitors has been offline for 10 minutes up to 2 hours, an optional reminder while it stays offline, and another when it is back online.
- **Trading (optional)**: a SafeTrade PEARL/USDT trading tab that uses your own API keys (stored in the Keychain). It is compiled in only when the `TRADE_ENABLED` condition is set; on macOS the account part (keys, balances, orders) also needs `TRADE_ACCOUNT`, which Mac App Store builds leave out, so their tab shows the public market only.
- **16 languages**: English, 简体中文, 繁體中文, 日本語, 한국어, Español, Português (Brasil), Français, Deutsch, Italiano, Русский, Türkçe, Tiếng Việt, Bahasa Indonesia, हिन्दी, ไทย. Notifications arrive in the language the app is set to.

## How it works

- **Keys stay on the device.** `OysterMobile.xcframework` is a [gomobile](https://pkg.go.dev/golang.org/x/mobile) binding of the Pearl wallet code from [pearl-research-labs/pearl](https://github.com/pearl-research-labs/pearl). It generates the mnemonic, derives addresses, and signs transactions offline. `NockMobile.xcframework` does the same for NOCK: it is written in Rust in [`tools/nock-mobile`](tools/nock-mobile) on top of [nockbox/iris-rs](https://github.com/nockbox/iris-rs) (MIT).
- **Chain data** comes from Blockbook indexers. The App Store builds ask Pearl Hub's own node (`node.pearlhub.net`) first and Pearl's public indexer (`blockbook.pearlresearch.ai`) second, and broadcast signed transactions to both; the own node takes an app key that is not in this repository, so builds from this source use the public indexer only (`Sources/WidgetShared/NodeAccess.swift`). NOCK reads and sends go straight to two public Nockchain nodes, `rpc.nockbox.org` and the official wallet's default node, and a NOCK address's full history comes from nockscan.com's public API. None of these hold an account: the app only reads public chain data and submits transactions it has already signed.
- **Alerts** use a small service (`pearlhub.net`, open source at [terryops/prl-hub-server](https://github.com/terryops/prl-hub-server)) that checks the PRL price every minute and, for offline alerts, asks the pools' public APIs about the monitors you switched them on for; it sends notifications through Apple Push Notification service. The app sends it the device's push token, the alert conditions, the app language, your push hours with their time zone, Apple's signed record of the Pro purchase, for offline alerts only the pool and payout address of those monitors, and for payment alerts only the watched address and its name (`Sources/App/PriceAlerts.swift`, `Sources/App/OfflineAlerts.swift`, `Sources/App/IncomeAlerts.swift`). No alert configuration is sent until you turn an alert on, and recovery phrases, private keys and balances never leave the device.
- **Public pool and network data** use the same `pearlhub.net/v1/pools` snapshot as Web. The service combines public feeds and caches them for five minutes; the app's overview and calculator share one request. No mining address or account is required. If shared data is unavailable or stale, the app falls back to the original public sources. Prices already share `/v1/price`; exchange rates and per-miner statistics retain their existing sources. Personal PPS settlement audit samples stay on the device.
- **Updates**: the wallet page asks Apple's public App Store lookup (`itunes.apple.com`) for the latest version number, with no address or identity, to show a "new version" banner (`Sources/App/UpdateChecker.swift`).
- **Everything a request carries**, and what is stored where, is listed in the app under **Settings → Security Overview** (`Sources/Settings/SecurityInfoView.swift`). The web frontend is [terryops/prl-hub-web](https://github.com/terryops/prl-hub-web).

## Building

Requirements: Xcode 26 or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

1. Download `OysterMobile.xcframework.zip` and `NockMobile.xcframework.zip` from [Releases](../../releases) and unzip both into `vendor/`, so that `vendor/OysterMobile.xcframework` and `vendor/NockMobile.xcframework` exist. To build NockMobile yourself instead, run `tools/nock-mobile/build-xcframework.sh` (needs `rustup` and `protobuf`; see [`tools/nock-mobile/README.md`](tools/nock-mobile/README.md)).
2. In `project.yml`, set `DEVELOPMENT_TEAM` to your own Apple team. Replace the bundle id `com.prl.wizard` and the App Group `group.com.prl.wizard` (in `project.yml` and the `*.entitlements` files) with identifiers you own.
3. Run `xcodegen generate`, open `PRLHub.xcodeproj`, and run the `PRLHub_iOS` or `PRLHub_macOS` scheme.

To include the trading tab, add `TRADE_ENABLED` to `SWIFT_ACTIVE_COMPILATION_CONDITIONS`.

Price alerts need the Push Notifications capability on your App ID (the entitlements declare `aps-environment`), and they only work against the official alert service with the official bundle id. The Run schemes use `StoreKit/Pearl.storekit`, so the Pro purchase can be tested locally without App Store Connect.

## License

Copyright (C) 2026 Cyber Corner

Pearl Hub is free software, released under the [GNU General Public License v3.0](LICENSE).

`OysterMobile.xcframework` is distributed as a prebuilt binary. It is built from Pearl's wallet code, which is ISC-licensed. `NockMobile.xcframework` is built from `tools/nock-mobile` in this repository and [nockbox/iris-rs](https://github.com/nockbox/iris-rs) (MIT). For third-party notices, see **Settings → Open Source Licenses** in the app (`Sources/Settings/LicensesView.swift`).
