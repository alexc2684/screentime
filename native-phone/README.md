# PhoneTime

This optional native build reads app usage from iPhones synced with your Mac. It works alongside Dayflow and Google Calendar in Codex. It does not write to either service. The Python exporter elsewhere in this repository is not used.

## Install

1. Turn on Screen Time, App & Website Activity, and Share Across Devices on both devices using the same Apple Account. Sharing can also synchronize limits.
2. In this directory run `bash test.sh` and `bash build.sh` on macOS 14 or later with Xcode. Builds use system Swift, SQLite and zlib only.
3. Copy `build/PhoneTime.app` to Applications. Give only PhoneTime Full Disk Access in System Settings, then open it. This permission is broad. Review the source before granting it. The app is signed locally. Rebuilding can require fresh approval.
4. Click the iPhone in the menu bar to refresh, check status, enable Open at login or quit. Login Items in System Settings works too.
5. Keep the separate unprivileged reader at a stable path. From this directory run `codex mcp add phone-time -- "$PWD/build/phone-time-mcp"`. Start a new Codex conversation and ask for phone_status. Do not grant the helper Full Disk Access.

## Compare time

Ask Codex to read Dayflow's timeline and pass active Mac intervals to phone_usage. Exclude Idle and setup cards. For a day spanning midnight, fetch adjacent Dayflow dates and clip to the same requested range. Use ISO timestamps with offsets. Compare the resulting overlap with the calendar. A scheduled meeting does not prove attendance. Counts represent foreground activity, not attention. If multiple iPhones are synced, time on them is combined as a union. Per-app totals can overlap.

## Optional focus check

Run `python3 focus_check.py YYYY-MM-DD 09:00 12:00` on the Mac with Dayflow, FFmpeg and Tesseract installed. This separate on-demand script uses existing Dayflow captures and does not require PhoneTime permissions. It reads only the top strip for text recognition and keeps the results in memory. It groups Gmail and finance samples within 60 seconds and flags changes between recognized AI topics within 30 seconds. Some topic changes support the same task. These counts are estimates, not lost time. The layout is tuned to 1662 × 1080 captures with Brave and Codex. Changes in display scaling, window layout or language may give poor results.

## Privacy and limits

The collector reads Apple's sync metadata and iPhone App.InFocus records every 15 minutes. It also checks Knowledge for iPhone model metadata and, if no Biome sessions were available, synced iPhone app usage. No network requests, account identifiers, phone names, screenshots, or web addresses are included in the snapshot. Automatic mode requires iPhone model metadata. If a phone was paired again and its model is missing, use Choose iPhone to confirm a specific synced iOS device by name or last file update. The app remembers a hash of the chosen identifier in local preferences. The choice limits collection to that device. Automatic clears this choice. Known iPads cannot be selected. Names and device identifiers are never included in the usage snapshot. Apple can change these formats. Sessions still open or longer than six hours are omitted. App identifiers are displayed as recorded. This estimate may differ from Apple's totals.

The collector replaces a local, unencrypted owner-only snapshot at `~/Library/Application Support/PhoneTime/recent.json` with up to 14 days of completed activity each refresh. When stopped the last snapshot remains. The stdio reader reads this one file. The reader does not contact Dayflow or Google. Results requested by an assistant enter that assistant's conversation. Check sync status, skipped records and latest session time. No synced data means unknown usage.

To remove, disable Open at login, quit PhoneTime, revoke its permission, and run `codex mcp remove phone-time`. Remove the app, reader, and private snapshot if no longer needed.
