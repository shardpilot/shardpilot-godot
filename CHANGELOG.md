# Changelog

## v0.7.0-alpha

- Added store-specific Promotions lineup revalidation and a bounded cache of
  verified local creatives.
- Added eligible card handles, More Games shelves and store listing navigation.
  The host supplies presentation permission, age and language locally.
- Added separately consented frequency counters and analytics-consented shown,
  clicked and closed events. Query `supports("promotions_shelf")` before init
  to discover the capability.

## v0.6.1-alpha

- Supports Godot 4.5 and later. Install the GDScript addon as a project
  plugin with no third-party dependencies.
- Consent-first event collection includes sessions, batch verdicts, and an
  offline spool. Authenticate with a publishable key or a supplied client token.
- Fetch remote config after initialization and read the latest cached values.
- Report handled errors and abnormal termination, with a persistent crash
  opt-out. A reserved fatal-report quota defers handled reports while fatal
  reports continue to send.
