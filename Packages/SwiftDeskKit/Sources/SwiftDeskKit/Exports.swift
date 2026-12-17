// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

// Compatibility umbrella module: re-exports Core, Client, and HostCore ONLY.
// Intentionally excludes SwiftDeskHostFull so Store and Mobile builds can never pull
// private APIs or Full Host symbols through SwiftDeskKit.
@_exported import SwiftDeskCore
@_exported import SwiftDeskClient
@_exported import SwiftDeskHostCore
