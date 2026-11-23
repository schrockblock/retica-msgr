# Image size picker — design

Date: 2026-11-22. Status: approved by the user in conversation.

## Intent

A Reddit commenter on r/reticulum asked for a picker to resize images before sending, as
MeshChatX has (Low 320, Medium 640, High 1280, Original), because a low quality copy is what
can realistically be sent over RNode, Meshtastic or MeshCore links. Today the app offers only
two choices: 1280 px at quality 0.75, or an "Original" toggle (full size, quality 0.92).

## Goals

- Four sizes for a pending photo: Low, Medium, High, Original.
- Low and Medium produce far fewer bytes than today's smallest option.
- The sender sees the resulting size in KB before sending and can change the choice.
- The last size picked is remembered for the next photo.

## Non-goals

- Byte targets ("fit under 256 KB").
- Formats other than JPEG.
- Per-conversation or per-interface defaults; choosing a size automatically from the route.
- Showing every size's byte count in the menu before one is chosen.
- Changes to avatars, received images, or file attachments.

## Anti-goals

- Upscaling a photo that is already smaller than the chosen cap.
- Any metadata (GPS, EXIF) leaving the phone, or an orientation tag left unbaked.
- Changing what High or Original produce today.

## Approaches

1. **Size menu on the pending attachment, replacing the Original toggle (picked).** Keeps the
   existing flow: pick, see the re-encoded size, change it before sending. Reuses the
   re-encode-from-source path the toggle already has.
2. **Choose the size before picking, as MeshChatX does.** Rejected: the sender commits to a size
   without seeing the bytes, and changing it means picking the photo again.
3. **Byte targets tied to the 256 KB and 1 MB limits.** Rejected: the request is for sizes far
   below those limits, and the limits are about propagation nodes, not slow links.

## Design

| Size | Long edge cap | JPEG quality |
|---|---|---|
| Low | 320 px | 0.5 |
| Medium | 640 px | 0.65 |
| High | 1280 px | 0.75 |
| Original | none | 0.92 |

- The pixel caps match MeshChatX. The lower quality for Low and Medium is our call (bytes are
  what matter over LoRa); the user approved the table.
- `ImageEncoder.Preset` grows from `standard`/`original` to the four sizes. High is today's
  `standard`, byte for byte; Original is unchanged.
- `PendingAttachment` records the size it was encoded at, in place of `isOriginal`.
- The pending attachment bar shows a menu labelled with the current size ("Size: Low") listing
  the four sizes with their caps: `Low (320)`, `Medium (640)`, `High (1280)`, `Original`.
  Choosing one re-encodes from the picker's bytes, exactly as the toggle does now, including
  cancelling an encode in flight and ignoring a repeat of the current choice.
- The chosen size is saved on the device and used for the next photo picked in any
  conversation. A fresh install starts at High. Only an explicit menu choice saves; a failed
  encode does not.
  - Amendment A1 (2026-11-23, final review): the size is saved when its encode lands, not when
    it is chosen. Saving at the choice kept a size whose encode had failed, and with no pending
    photo there is no menu to change it. A choice removed or replaced before it lands is
    therefore not remembered either.
- The 256 KB and 1 MB notes, the generated file name, and the wire format are unchanged.
- The menu is shown on macOS too, where the toggle is shown today.

## Left to the builder

- Where the remembered size is stored (follow how other device-local settings are stored and
  injected for tests).
- The menu's exact control and layout in the bar; the whole row must be tappable.
- Accessibility labels.
- Names of the new action and state fields.
