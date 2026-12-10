# Tertia for Third Space Members

**Tertia** is a native macOS menu-bar app, official **WidgetKit** desktop widget, CLI (`tertia`), and MCP server (`tertia mcp`) for browsing **Third Space London** timetables across all 17 clubs, receiving class reminders, syncing booked classes to Apple Calendar, and booking available (`48H OPEN`) or newly opening classes from your Mac.

---

## Visual Overview

<table>
  <tr>
    <td align="center" width="50%">
      <strong>Signed-In Booking (Dark Mode)</strong><br />
      <img src="docs/images/menubar-booking-dark.png" alt="Tertia macOS menu-bar popover signed in showing BOOK and BOOKED CANCEL pills on 48H OPEN classes" width="360" />
    </td>
    <td align="center" width="50%">
      <strong>Public Timetable (Ivory Light Mode)</strong><br />
      <img src="docs/images/menubar-light.png" alt="Tertia macOS menu-bar popover in ivory light mode showing public timetable without sign in" width="360" />
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <strong>Public 48H Window Badges (Dark Mode)</strong><br />
      <img src="docs/images/menubar-dark.png" alt="Tertia macOS menu-bar timetable in dark mode with 48H OPEN pills" width="360" />
    </td>
    <td align="center" width="50%">
      <strong>17-Club London Selector</strong><br />
      <img src="docs/images/menubar-club-open-dark.png" alt="Tertia custom macOS club selector dropdown listing Third Space London clubs" width="360" />
    </td>
  </tr>
</table>

### Official macOS Desktop Widgets (`WidgetKit`)

<table>
  <tr>
    <td align="center" valign="top" width="30%">
      <strong>Small Widget</strong><br /><br />
      <img src="docs/images/widget-small-dark.png" alt="Tertia small macOS WidgetKit desktop widget showing next class and BOOKED status" width="170" />
      <br /><br />
      <strong>Medium (Dark)</strong><br /><br />
      <img src="docs/images/widget-medium-dark.png" alt="Tertia medium dark macOS WidgetKit desktop widget showing 3 upcoming classes" width="320" />
    </td>
    <td align="center" valign="top" width="35%">
      <strong>Medium (Light)</strong><br /><br />
      <img src="docs/images/widget-medium-light.png" alt="Tertia medium light macOS WidgetKit desktop widget" width="320" />
    </td>
    <td align="center" valign="top" width="35%">
      <strong>Large Widget</strong><br /><br />
      <img src="docs/images/widget-large-dark.png" alt="Tertia large dark macOS WidgetKit desktop widget showing 5 upcoming classes" width="320" />
    </td>
  </tr>
</table>

---

## Download & Installation

> Signed Apple Developer notarized releases are coming soon to [GitHub Releases](https://github.com/evgesha9400/tertia/releases).

- **Platform:** Apple Silicon Macs (`arm64`) running **macOS 14 Sonoma** or later.
- **CLI & MCP:** Available directly inside the app bundle at `Tertia.app/Contents/Helpers/tertia`.

---

## Privacy, Local-Only Execution & Security Model

- **Zero Credential Servers:** Tertia runs locally on your Mac. Your Third Space login credentials go directly from your Mac to Third Space and are never stored on disk, in macOS Keychain, or on any Tertia server.
- **macOS Keychain Storage:** Signed builds store your active session token in your standard macOS login Keychain (`club.tertia.macos`) and remove it completely on sign-out.
- **Public Timetables Without an Account:** Browsing timetables across all 17 clubs, desktop widgets, and local reminders work without signing in using public schedule pages.
- **Four-Trigger Member Sync:** Signed-in requests run only when you sign in, click **Refresh**, book or cancel a class, or when a class you armed reaches its 48-hour opening. Zero background polling timers run against your account.
- **Single-Shot Auto-Book:** Automatic booking runs locally only while `Tertia.app` is open and your Mac is awake, sends at most one booking request at opening + 2 seconds, and never retries or joins waitlists.
- **Apple Calendar & 3-Hour Late-Cancel Guard:** Confirmed bookings sync to Apple Calendar via `EventKit`, and cancellations inside Third Space's 3-hour late-cancel window require explicit confirmation.

---

## Disclaimer

Tertia is an independent, unofficial application for Third Space London members. It is not affiliated with, endorsed by, or connected to Third Space Holdings Limited or Fisikal. Members remain responsible for complying with Third Space's terms of service.
