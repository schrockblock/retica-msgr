# Connection status banner

Status: approved by the user 2026-12-15 (the seven states and their copy, from the mockup in
`.superpowers/brainstorm/24980-1797343536/content/banner-states.html`); written up 2026-12-16.

## Why

On 2026-12-15 a colleague opened the app on a corporate Wi-Fi that blocks TCP port 4242, saw Send
greyed out, and switched to cellular by hand. The app had already fixed this for itself: since
2026-12-03 a dial races a connection kept off Wi-Fi after 2 s (DIALS `via=cellular (fallback)` in
that day's diagnostics, 4.3 s). Nothing on screen said so. People on a blocking network will not
know how to fix it, and will not wait for a route without being told one is being looked for.

Goal (the user's words): "signal to users on blocking corporate wifi that we've detected it and
can solve it", and cover "the statuses that are necessary to enable sending a message".

## What the person sees

A coloured banner directly below the navigation bar, on the conversation list and in a
conversation, with an icon or spinner, a title and sometimes a second line. It appears only when
something is taking a while, and slides in and out.

Hub states (both screens). "The hub" is the app's TCP nodes; a state shows only while NO TCP node
is online, except state 3.

| # | Colour | Title | Second line | Shows when |
|---|---|---|---|---|
| 1 | amber, spinner | Connecting to the hub… | — | a dial has been under way 2 s or more, nothing has failed yet, and it is not off Wi-Fi |
| 2 | blue, spinner | Can't reach the hub over this Wi-Fi. Trying cellular… | — | the current dial is trying a connection kept off Wi-Fi (the race started its off-Wi-Fi leg, or the dial began off Wi-Fi after a Wi-Fi dial failed), and fewer than 2 dials have failed since the hub was last online |
| 3 | green, checkmark | Connected over cellular | The hub isn't reachable over this Wi-Fi, so messages use cellular data. | for 5 s after a hub came online over a dial that had gone off Wi-Fi |
| 4 | red, spinner | Can't reach the hub. Retrying… | Check that Wi-Fi or cellular data is on for ReTiCAMsgr. | 2 or more dials failed since the hub was last online, or 1 failed and the current dial is not off Wi-Fi |
| 5 | grey, wifi.slash | No network | Messages will send when you're back online. | the device has no network at all (path monitor unsatisfied) |

Route states (conversation only, only when no hub state shows and some interface is connected):

| # | Colour | Title | Second line | Shows when |
|---|---|---|---|---|
| 6 | purple, spinner | Finding a route to {name}… | Send turns on once one is found. | the Send gate is closed (peer, or for a group every member, not reachable) for 2 s since the later of: the conversation opened, the app's first interface came up |
| 7 | purple, spinner | Still looking for {name}… | Their phone may be off or out of signal. | the same, after 20 s |

{name} is the conversation's title (peer display name, or group name).

No banner: the person tapped Disconnect; no TCP node is enabled (hub states only); everything is
fine.

## Constraints

- The library gains one event: `TCPEvent.dialingOffWiFi`, emitted at most once per dial, before
  that dial's `.connected` or `.disconnected`, when it starts trying a connection kept off Wi-Fi.
  It is a new case of a public enum: every switch over `TCPEvent` in every app must still compile.
- The app reads it the way it already reads `.path`: by watching the TCP interface's actions.
- The banner is a pure function of app state and the time: thresholds (2 s, 5 s, 20 s) are
  compared against stored dates, and the view re-evaluates once a second. No timers in the
  reducer.
- "No network" needs the path monitor's changes in state, not just a read at dial time.
- The app builds the library from GitHub; until the library change is pushed, the app worktree
  builds against the local ReTiCA main checkout by an uncommitted path swap.

## Left to the builder

Exact colours (system tints, legible in light and dark), icon choice beyond the table, the
transition animation.
