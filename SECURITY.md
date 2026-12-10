# Security & Privacy Architecture

## Credential & Session Handling

- **Local Execution Only:** Tertia executes Third Space requests directly from the user's own Mac. No Tertia server collects, proxies, or stores Third Space passwords or member session tokens.
- **No Plaintext Password Storage:** Your password is used once during sign-in to obtain a session token and is never written to disk or macOS Keychain.
- **macOS Keychain & Owner-Only Storage:** Apple-signed builds store session metadata in the user's macOS login Keychain. When signing out (`Sign out` or `tertia logout`), Tertia deletes stored credentials and clears cached member bookings.
- **Widget Data Isolation:** The sandboxed `TertiaWidget` extension receives only club preferences, public timetables, an opaque account hash, active class IDs, and one-way SHA-256 row tokens—never member emails, tokens, or booking history.

## Reporting Security Issues

Please report security vulnerabilities privately to `aleshiner@mail.ru` or open a private security advisory on GitHub instead of posting sensitive details in public issues.
