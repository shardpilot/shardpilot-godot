extends RefCounted
## Single source of truth for the SDK version and engine-support declarations.

const SDK_VERSION := "0.11.0-alpha"
const ENGINE_FLOOR := "4.5"
const SUPPORTED_ENGINES: Array[String] = ["4.5", "4.6", "4.7"]
