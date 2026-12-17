ScreenSwoop（随屏）是一个完全独立自研（Clean-Room，Apache-2.0）的 Apple 原生远程桌面工具，专为 macOS 被控端与 macOS / iOS / iPadOS 控制端打造。

架构与原则：
- 核心引擎：`Packages/SwiftDeskKit`（纯 Swift，基于 Apple 原生 `Network.framework` QUIC、`CryptoKit`、`ScreenCaptureKit`、`VideoToolbox`、`AudioToolbox`、`Metal`、`CGVirtualDisplay`），零第三方运行时依赖，完全兼容 iOS/iPadOS App Store 上架。
- 客户端：`app/`（macOS SwiftUI + AppKit + Metal）与 `mobile/`（iOS/iPadOS SwiftUI + Metal）。
- 中转服务：`relay/`（零知识开源 Go 中转服务器，端到端 X25519 + ChaCha20-Poly1305 加密，预留认证扩展口子，支持自托管与官方托管共用同一套代码）。
- 严格保持 Apache-2.0 洁净室实现，不得引入任何 AGPL/GPL 或 RustDesk 协议/代码/官方节点依赖。
- 首次正式上线前，无需兼容旧开发版本，也无需迁移其设备身份、设置或其他本地数据。开发和代码审查时，不将这类兼容性或迁移需求列为缺陷。当前版本仍须保证数据持久化和跨进程一致性。

目标：最美的、最流畅的体验。
This project is all yours, you can do anything to reach the product goal.
