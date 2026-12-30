# Changelog

## v0.4.0 · Preview

- Choose read-only review, default smart fill or interactive control. Smart fill protects existing inputs and restricts clicks to supported widgets.
- Review sensitive required fields through metadata, preview planned changes and fill same-origin frames and editable rich text. Dropdown clicks preserve up to five batches of field undo.
- Pause or resume from the floating status pill. The virtual cursor changes color on pause. Wheel scrolling alone no longer interrupts work.
- Opt into site access for subdomain continuity. Interactive sessions can navigate within the site and open background tabs.
- Added `chrome_press`, `chrome_navigate`, `chrome_wait` and `chrome_open_tab`, bringing Chrome to 12 tools alongside the six Mac workspace tools.
- Windows x64 and ARM64 remain previews pending native validation. See the [verification record](docs/validation.md).

## v0.3.2

- Guarded common disruptive click targets and tested background work while another tab received input.

## v0.3.1

- Added local issue location and connection diagnostics to help users find missing fields and troubleshoot setup.

## v0.3.0

- Added read-only review, filtered waits, extension health checks and up to five batches of undo.

## v0.2.0

- Introduced one-click handoff of signed-in Chrome drafts with local helpers for macOS and Windows.

## v0.1.0

- Introduced the Mac workspace with independent WebKit browsing, plain-text editing and offline acceptance tests.
