# Security Policy

## Supported Versions

Only the latest release series of YM Pro receives security updates and bug fixes:

| Version | Supported          |
| ------- | ------------------ |
| 2.3.x   | :white_check_mark: |
| < 2.3   | :x:                |

## Reporting a Vulnerability

If you discover a security vulnerability in YM Pro (for example, in the local Wi-Fi Remote HTTP server, pairing/authentication flow, audio file parsing, or macOS sandbox/entitlements), please report it responsibly rather than opening a public issue:

1. **GitHub Security Advisories (Preferred):** Use the **Security → Advisories → Report a vulnerability** button on this repository to submit details privately.
2. **Direct Contact:** If you cannot use GitHub Security Advisories, open a minimal issue requesting a private contact channel without posting exploit details.

Please include:
- YM Pro version and macOS version
- Steps to reproduce or a proof-of-concept
- Potential impact

You can expect an acknowledgment within a few days, and we will coordinate a fix and release before public disclosure.

## Privacy & Local Network Notes

- YM Pro runs **100% locally** with zero analytics, accounts, or telemetry.
- The **Wi-Fi Remote** feature binds only to your local network when explicitly enabled and requires QR/PIN pairing to issue a session token.
