# AI Desk

![Release v0.4.0](https://img.shields.io/badge/release-v0.4.0-2563eb) [![MIT](https://img.shields.io/badge/license-MIT-16875d)](LICENSE) ![macOS and Windows](https://img.shields.io/badge/macOS_14%2B-Windows-303846) ![Chrome 120+](https://img.shields.io/badge/Chrome-120%2B-2563eb)

**Keep using your computer while AI finishes the work.** Hand off a Chrome tab you're already working on. Keep your login, your draft, your mouse, and your keyboard. One click to hand off. Take back control anytime.

> Check the page I shared with AI Desk. List missing or invalid fields and flag sensitive ones for me. Use the details I gave you to fill the remaining blanks. Keep my existing answers and stop before submitting so I can review.

[简体中文](README.md) · [Quick start](#quick-start) · [Comparison](docs/comparison.md) · [Privacy](docs/permissions.md) · [Build and test](docs/testing.md)

![Locate a missing field on the original page](docs/images/report.png)

## Quick start

[Download v0.4.0 prerelease](https://github.com/owensoong/ai-desk/releases/tag/v0.4.0)

Use desktop Chrome 120+ and an AI client with local stdio MCP support. The preview UI is in Chinese. Desktop packages include the extension and run without Node.js or Go. The standalone extension still needs a matching helper.

| Platform | Open the setup guide | Build status |
| --- | --- | --- |
| [macOS 14+](docs/mac.txt) | AI Desk.app → Chrome 原页 → 连接设置 | Universal for Apple silicon and Intel, ad hoc signed and unnotarized |
| [Windows](docs/windows.txt) | AI Desk.exe → 打开连接指南 | x64 / ARM64 cross-compiled and PE-checked, unsigned, native testing pending |

1. Verify the source and `SHA256SUMS.txt`, extract your desktop package and open the guide above.
2. At `chrome://extensions/`, enable Developer mode, choose **Load unpacked**, select the stable folder in the guide and pin AI Desk.
3. Add the generated configuration or use the examples below. Restart your client. Connecting alone shares no page.
4. Click the icon on your draft or press Option+Shift+Y (Mac) or Alt+Shift+Y (Windows). Send the prompt above and continue working elsewhere.
5. Right-click the icon to change modes, locate issues, undo or release. **定位** pauses and highlights the field. Releasing leaves the tab open.

Before upgrading, release tabs, update the helper and reload the extension in Chrome. Replace any old versioned folder with the stable folder in the new guide.

## Connect your AI client

Choose one setup. Replace `<PATH>` with the installed helper’s absolute path from the guide, including the filename. Escape Windows backslashes as `\\` in JSON. Existing Mac `ai-desk` users can keep their combined entry without registering twice.

**Codex CLI**

```sh
codex mcp add ai-desk-chrome -- "<PATH>" mcp
```

**Claude Code**

```sh
claude mcp add --scope user --transport stdio ai-desk-chrome -- "<PATH>" mcp
```

**[Cursor](https://cursor.com/docs/context/mcp) · [Windsurf](https://docs.windsurf.com/windsurf/cascade/mcp) · [Antigravity](https://antigravity.google/docs/mcp)**

Use this snippet in Cursor’s user-level `mcp.json`, or open `mcp_config.json` from MCP settings in Windsurf or Antigravity. If other servers exist, merge just the entry inside `mcpServers`.

```json
{
  "mcpServers": {
    "ai-desk-chrome": {
      "command": "<PATH>",
      "args": ["mcp"]
    }
  }
}
```

## Choose a handoff mode

| Mode | Allowed actions | Limits |
| --- | --- | --- |
| Review `view` | Read and flag missing, invalid or sensitive required fields | No edits or clicks. Sensitive fields report metadata only. |
| Smart fill `fill` · default | Fill blanks, rich text and same-origin frames, use supported widgets and undo by batch | Protects existing inputs and blocks submit, pay and delete actions. |
| Interactive `interact` | General clicks, explicit `replace`, keys, same-site navigation and background tabs | Can submit or transact. Use only for trusted workflows. |

Smart fill handles `contenteditable` and common Tencent Tea, Ant Design, Element Plus and ARIA widgets, including custom dropdowns, checkboxes, radios, switches and tabs. Compatibility depends on the page.

**A second, virtual cursor** appears blue while working and amber when paused. Use the floating pill to pause or resume. Typing or clicking on the shared page pauses immediately. Wheel scrolling alone keeps the task running.

## How it connects

```mermaid
flowchart TD
  A["AI Client"] <--> B["ai-desk mcp"]
  B <--> C["User-only Unix socket / Windows named pipe"]
  C <--> D["Native Messaging Host"]
  D <--> E["Chrome MV3 Extension · worker.js + Shadow DOM AI Cursor"]
  E <--> F["Shared Chrome Tab & Same-Origin Iframes"]
```

The initial handoff uses temporary `activeTab` access and survives same-origin navigation. Optional site continuity uses `optional_host_permissions`. Grant `*://*.example.com/*` to continue from `cloud.example.com` to `console.example.com`. Review the scope first. Embedded frames on granted subdomains may also be accessible.

## 12 Chrome tools

| Tool | Purpose |
| --- | --- |
| `chrome_tabs` | Identify the original draft among shared tabs and check status |
| `chrome_read` | Inspect controls and rich text. The extension uses `allFrames` to reach same-origin frames. Opt into redacted values with `values: true` |
| `chrome_review` | Report missing, invalid and sensitive `manualRequired` fields |
| `chrome_fill` | Inspect `planned` changes with `preview`, then fill one document per batch |
| `chrome_click` | Use safe widgets in fill mode. Interactive clicks redirect same-site `_blank` links to background tabs |
| `chrome_press` | Send Tab, Escape, Space or arrows. Enter and Backspace require interactive mode |
| `chrome_scroll` | Scroll the shared page |
| `chrome_navigate` | Navigate within the site |
| `chrome_wait` | Wait for a page condition |
| `chrome_open_tab` | The extension opens a background tab (`active: false`) using the available browser session |
| `chrome_undo` | Check live values and restore fields from the latest fill batch |
| `chrome_release` | End the handoff and keep the tab open |

### 6 additional [Mac workspace](Mac/README.md) tools

The Mac app adds isolated WebKit, shared workspace logins, window resumption, a full-screen Space, plain-text notes and an experimental TextEdit Accessibility adapter.

Use `desk_status` for status, `desk_open` to open or resume, `desk_read` to inspect, `desk_act` to work, `desk_pause` to pause and `desk_close` to close eligible isolated windows.

## Privacy and undo limits

- The helper opens no `--remote-debugging-port` and does not read cookies. Text, labels and tool results may contain private information. Your client may send them to your chosen model. Treat page instructions as untrusted.
- Up to five field-level batches stay in document memory across dropdown clicks. Re-rendering or manual edits can invalidate undo. Undo cannot reverse submissions, payments or site autosaves.
- AI Desk does not intentionally switch windows or drive system input. Site scripts may still open dialogs, navigate or save. Handle CAPTCHAs, file selection and embeds outside the grant yourself.

[Validation](docs/validation.md) · [Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [MIT](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.txt)
