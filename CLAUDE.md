# Allspeak

## Watch-phone channels

Pick the WatchConnectivity channel by the kind of data, not per feature. The watch is usually on a lowered wrist with the screen off, so a channel that needs the watch app on screen fails in the hall.

| Data | Channel | Why |
|---|---|---|
| A whole file (subtitles, fingerprint) | `transferFile` | the system delivers it in the background |
| Newest-wins state, phone to watch (session, position, correction, command ack) | `updateApplicationContext` | latest wins, no queue to drain |
| A command or event the watch sends on its own | `transferUserInfo`, with its own send date | the only watch-to-phone channel that works with the wrist down: p99 0.25 s on Violent Night 2 |
| A request from a user tap that needs a reply | `sendMessage` | the watch app is on screen, so the phone is reachable |

- `sendMessage` from the watch reaches the phone only while the watch app is in the foreground or in a workout. On Violent Night 2 it delivered 8 of 578 auto-sync commands.
- `transferUserInfo` has no reply and can hold items for days. The receiver drops a command older than its limit or not newer than the last one it processed, and answers in the application context.
- Before a new channel or a channel change ships, prove it works with the wrist down from a hall log.
- Not yet moved to this rule: user commands, the 1 Hz snapshot (`sendMessage` phone to watch) and the session probe still use `sendMessage`.
- The full transport map is in the header of `Allspeak/Watch/WireProtocol.swift`. Keep the two in step.
