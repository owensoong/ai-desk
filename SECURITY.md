# Security policy

## Report privately

Use **Security → Report a vulnerability** in this repository to submit a [GitHub private vulnerability report](https://docs.github.com/en/code-security/security-advisories/guidance-on-reporting-and-writing-information-about-vulnerabilities/privately-reporting-a-security-vulnerability). If the button is unavailable, ask maintainers to enable private reporting in a public issue without sharing vulnerability details.

Include the affected version, OS and architecture, Chrome and client versions, handoff mode, permission scope, expected boundary, observed impact and a minimal reproduction using fictional data. Keep technical details private while maintainers investigate and coordinate disclosure.

Never attach credentials, cookies, browser profiles, real form data, home paths, client configurations, `previous-host.json`, generated setup guides or unredacted logs.

## Scope and immediate action

Report unexpected access to unshared tabs, cross-origin data exposure, sensitive values in results, actions after pause or release, unsafe overwrites and local bridge authorization failures. Identify whether the issue affects the Chrome helper or the Mac workspace. Include the exact affected build even if you cannot reproduce on the latest preview.

If access is unexpected, pause and release the handoff, revoke optional site access and disconnect the client. Check the site's own activity records. Local undo cannot reverse a server-side action. Rotate exposed credentials through the affected service.
