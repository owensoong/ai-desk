# Contributing to AI Desk

Start with a small, reproducible workflow. For example, describe which field should stay unchanged after a dropdown click. Use synthetic pages and temporary profiles. For suspected vulnerabilities, follow [SECURITY.md](SECURITY.md).

## Local checks

Use Go 1.24+, Node.js 22+, npm and Python 3.9+. Run from the repository root on macOS or Linux. Native Mac tests need macOS 14+ and Apple command line tools.

```sh
go mod verify
go vet ./...
go test -race ./...
npm ci --ignore-scripts
npm run check
node node_modules/playwright-core/cli.js install chromium --no-shell
npm test
python3 -B -m unittest discover -s tests -p 'test_pack.py'
```

See [testing](docs/testing.md) for Mac, Windows and packaging commands. Run Windows integration tests only in a disposable environment. Keep everyday browser profiles and real accounts out of tests.

## Pull requests

- Keep each change focused. Add a regression case that demonstrates the original behavior and checks the fix.
- For page operations, test authorization, pause, stale references and rejection paths. Include a foreground-input check when changing focus or navigation behavior.
- Keep MCP descriptions, client examples, both READMEs and permission notes consistent. Explain new privileges and what data can reach a model.
- List commands, environments, failures and skips. Distinguish cross-compilation from native testing. Add only verified results to [validation](docs/validation.md).
- Review the diff for secrets, home paths, generated guides, browser data, backups and build output. Share only redacted examples.

Use the [MIT license](LICENSE) and preserve applicable third-party notices.
