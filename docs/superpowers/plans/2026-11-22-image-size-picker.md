# Image Size Picker Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the "Original" toggle on a pending photo with a four-way size menu (Low, Medium, High, Original) whose last choice is remembered.

**Architecture:** `ImageEncoder.Preset` grows from two cases to four and owns each size's pixel cap, JPEG quality and labels. `PendingAttachment` records the preset it was encoded at. `AppFeature` keeps the remembered preset in `@Shared(.appStorage)`, uses it for each new pick, and re-encodes from the picker's bytes when the menu changes, through the existing `prepareEffect`. The view swaps the `Toggle` for a `Menu`.

**Tech Stack:** Swift, ImageIO, TCA (`TestStore`, `@Shared(.appStorage)`), Swift Testing, SwiftUI. Core tests: `swift test --package-path ReTiCAMsgrCore --no-parallel --filter <name>` on the Mac host.

**Spec:** `docs/superpowers/specs/2026-11-22-image-size-picker-design.md`

## Global Constraints

- Sizes, exactly: Low 320 px / 0.5, Medium 640 px / 0.65, High 1280 px / 0.75, Original no cap / 0.92. The cap is on the displayed long edge.
- High and Original produce what `standard` and `original` produce today.
- Never upscale. No metadata in the output. Orientation baked into the pixels. JPEG only.
- Menu item copy, exactly: `Low (320)`, `Medium (640)`, `High (1280)`, `Original`. Menu label: `Size: <title>` with titles `Low`, `Medium`, `High`, `Original`.
- A fresh install starts at High. Storage key: `imageSendSize`.
- The 256 KB / 1 MB notes, generated file names, and the wire format do not change. Avatars are untouched.
- Work in a worktree: branch `feat/image-size-picker` at `../ReTiCAMsgr-image-size` (a sibling, so the `../../../pods/*` path dependencies resolve). The spec and this plan are untracked on main: copy both into the worktree and commit them first.
- One shell command per Bash call: no pipes, `&&`, `;`, or inline scripts. Scratch scripts go in `/tmp/ReTiCAMsgr/`.
- `xcodebuild` output goes to `/tmp/ReTiCAMsgr/dd-image-size`. Delete it when the branch is finished and report the space freed.
- After writing or changing tests in a task, run the user's three-step check: all pass; apply that task's mutation table in ONE batch and confirm every listed test fails; revert and confirm all pass. A test that survives its mutation is a defect in the test: fix it and start the check again.
- Custom tappable rows need `.frame(maxWidth: .infinity, alignment: .leading)` and `.contentShape(Rectangle())`.

## Review Focus

1. A photo already smaller than the cap (100×80 at Low) keeps its size. Test in Task 1.
2. A phone photo stored landscape with orientation 6 and GPS, sent at Low: portrait pixels, 160×320, no metadata. Test in Task 1.
3. A size chosen while a file is pending, or nothing is pending, changes nothing and does not overwrite the remembered size. Test in Task 2.
4. A photo picked after a size was chosen earlier uses that size without touching the menu. Test in Task 2.
5. Choosing Original and then High before the first re-encode lands: High wins, and High is what is remembered. Test in Task 2.

---

### Task 1: Four presets in `ImageEncoder`

**Files:**
- Modify: `ReTiCAMsgrCore/Sources/ReTiCAMsgrCore/ImageEncoder.swift:13-51`
- Modify: `ReTiCAMsgrCore/Sources/ReTiCAMsgrCore/PendingAttachment.swift:88` (keep it compiling: `original ? .original : .high`)
- Test: `ReTiCAMsgrCore/Tests/ReTiCAMsgrCoreTests/ImageEncoderTests.swift`

**Interfaces:**
- Produces:

```swift
extension ImageEncoder {
    public enum Preset: String, CaseIterable, Equatable, Sendable {
        case low, medium, high, original          // this order
        public var maxPixels: Int? { get }        // 320, 640, 1280, nil
        public var quality: Double { get }        // 0.5, 0.65, 0.75, 0.92
        public var title: String { get }          // "Low", "Medium", "High", "Original"
        public var menuTitle: String { get }      // "Low (320)", "Medium (640)", "High (1280)", "Original"
        /// min(cap, longEdge); the long edge itself for `.original`.
        public func targetLongEdge(for longEdge: Int) -> Int
    }
}
```

- `encodeJPEG(_:preset:)` keeps its signature. `standardMaxPixels`, `standardQuality` and `originalQuality` are removed.

- [ ] **Step 1: Write the tests.** In `ImageEncoderTests.swift`, rename every `.standard` to `.high` with assertions unchanged, replace `imageEncoderConstantsMatchSpec`, and add the rest:

```swift
@Test func imageEncoderPresetTableMatchesSpec() {
    #expect(ImageEncoder.Preset.allCases == [.low, .medium, .high, .original])
    #expect(ImageEncoder.Preset.allCases.map(\.rawValue) == ["low", "medium", "high", "original"])
    #expect(ImageEncoder.Preset.allCases.map(\.maxPixels) == [320, 640, 1280, nil])
    #expect(ImageEncoder.Preset.allCases.map(\.quality) == [0.5, 0.65, 0.75, 0.92])
    #expect(ImageEncoder.Preset.allCases.map(\.title) == ["Low", "Medium", "High", "Original"])
    #expect(ImageEncoder.Preset.allCases.map(\.menuTitle)
            == ["Low (320)", "Medium (640)", "High (1280)", "Original"])
}

@Test func imageEncoderTargetLongEdgeNeverUpscales() {
    #expect(ImageEncoder.Preset.low.targetLongEdge(for: 4000) == 320)
    #expect(ImageEncoder.Preset.low.targetLongEdge(for: 100) == 100)
    #expect(ImageEncoder.Preset.medium.targetLongEdge(for: 640) == 640)
    #expect(ImageEncoder.Preset.original.targetLongEdge(for: 4000) == 4000)
}

@Test func imageEncoderLowAndMediumDownscaleTheLongEdge() throws {
    let source = TestImages.png(width: 3000, height: 1500)
    let low = try ImageEncoder.encodeJPEG(source, preset: .low)
    #expect(low.width == 320 && low.height == 160)
    let medium = try ImageEncoder.encodeJPEG(source, preset: .medium)
    #expect(medium.width == 640 && medium.height == 320)
    let tall = try ImageEncoder.encodeJPEG(TestImages.png(width: 1000, height: 4000), preset: .low)
    #expect(tall.width == 80 && tall.height == 320)
    let d = try #require(ImageEncoder.dimensions(of: low.data))
    #expect(d.width == 320 && d.height == 160)
}

/// Review Focus 1.
@Test func imageEncoderSmallPhotoKeepsItsSizeAtLow() throws {
    let out = try ImageEncoder.encodeJPEG(TestImages.png(width: 100, height: 80), preset: .low)
    #expect(out.width == 100 && out.height == 80)
}

/// Same pixels (the source is under every cap), so only the quality differs.
@Test func imageEncoderBytesFallWithTheSize() throws {
    let source = TestImages.png(width: 300, height: 200)
    let sizes = try ImageEncoder.Preset.allCases.map { try ImageEncoder.encodeJPEG(source, preset: $0).data.count }
    #expect(sizes[0] < sizes[1])
    #expect(sizes[1] < sizes[2])
    #expect(sizes[2] < sizes[3])
}

/// Review Focus 2.
@Test func imageEncoderLowBakesOrientationAndStripsLocation() throws {
    let source = TestImages.jpeg(width: 3000, height: 1500, orientation: 6, withGPS: true)
    let out = try ImageEncoder.encodeJPEG(source, preset: .low)
    #expect(out.width == 160 && out.height == 320)
    #expect(!ImageEncoder.hasLocationOrOrientationMetadata(out.data))
    #expect(isRed(TestImages.pixel(in: out.data, x: 140, y: 60)))
    #expect(isBlue(TestImages.pixel(in: out.data, x: 140, y: 260)))
}
```

- [ ] **Step 2: Run** `swift test --package-path ReTiCAMsgrCore --no-parallel --filter imageEncoder`. Expected: compile failure (`low`, `targetLongEdge` unknown).

- [ ] **Step 3: Implement** the `Preset` members above in `ImageEncoder.swift`; `encodeJPEG` uses `preset.targetLongEdge(for:)` and `preset.quality`. Update the type's doc comment to the four sizes. Change `PendingAttachment.swift:88` to `original ? .original : .high`.

- [ ] **Step 4: Run** the same command. Expected: all `imageEncoder*` and `avatar*` tests pass.

- [ ] **Step 5: Mutation check** (one batch, then revert):

| Test | Mutation |
|---|---|
| `imageEncoderPresetTableMatchesSpec` | `Preset.original.title` returns `"Full"` |
| `imageEncoderTargetLongEdgeNeverUpscales` | `targetLongEdge` returns the cap without `min` |
| `imageEncoderLowAndMediumDownscaleTheLongEdge` | `Preset.medium.maxPixels` returns 1280 |
| `imageEncoderSmallPhotoKeepsItsSizeAtLow` | same `min` mutation. ImageIO may refuse to upscale on its own; if this test survives, say so in the report and add a comment that it pins ImageIO's behaviour. Do not count it as mutation-verified |
| `imageEncoderBytesFallWithTheSize` | `Preset.low.quality` returns 0.75 |
| `imageEncoderLowBakesOrientationAndStripsLocation` | `kCGImageSourceCreateThumbnailWithTransform: false` |

The table test also fails under the `medium` and `low` mutations; that is expected and not masking, since its own mutation (`title`) touches nothing else.

- [ ] **Step 6: Commit** `feat: four image sizes in the encoder (Low 320, Medium 640, High 1280, Original)`.

---

### Task 2: The pending photo knows its size, and the choice is remembered

**Files:**
- Modify: `ReTiCAMsgrCore/Sources/ReTiCAMsgrCore/PendingAttachment.swift` (`isOriginal` → `imageSize`, `prepare`)
- Modify: `ReTiCAMsgrCore/Sources/ReTiCAMsgrCore/AppFeature.swift` (state near `:197-199`, action `:1026-1027`, reducer `:2626-2683` and every `attachmentOriginalRequested = nil`, `prepareEffect` `:4585-4612`)
- Modify: `ReTiCAMsgr/AttachmentViews.swift:263,271,285` and `ReTiCAMsgr/ChatView.swift:443`: the minimum to compile (the real view is Task 3): `previewKey` uses `imageSize?.rawValue`, the toggle maps on to `.original` and off to `.high`.
- Test: `ReTiCAMsgrCore/Tests/ReTiCAMsgrCoreTests/AppFeatureTests.swift:3302-3367, 3640-3663`; fix the constructor call at `PropagationPushTests.swift:500`.

**Interfaces:**
- Consumes: `ImageEncoder.Preset` from Task 1.
- Produces:

```swift
// PendingAttachment: replaces `isOriginal`. nil for a file.
public var imageSize: ImageEncoder.Preset?
public init(kind: String, name: String, format: String, data: Data, width: Int?, height: Int?,
            originalSource: Data?, imageSize: ImageEncoder.Preset?)

// AttachmentPreparation
public static func prepare(_ item: PickedItem, size: ImageEncoder.Preset, now: Date)
    -> Result<PendingAttachment, PreparationError>      // `size` is ignored for a file

// AppFeature.State
@Shared(.appStorage("imageSendSize")) public var imageSendSize: ImageEncoder.Preset = .high
public var attachmentSizeRequested: ImageEncoder.Preset? = nil   // replaces attachmentOriginalRequested

// AppFeature.Action: replaces attachmentOriginalToggled(Bool)
case attachmentSizeChosen(ImageEncoder.Preset)
```

Behaviour:
- `.attachmentPicked` prepares at `state.imageSendSize`.
- `.attachmentSizeChosen(size)` keeps today's guard (an image is pending, it has `originalSource`, and `size` differs from `attachmentSizeRequested ?? pending.imageSize`). Past the guard it saves `size` to `imageSendSize`, sets `attachmentSizeRequested`, and re-encodes with the pending name kept. A choice the guard rejects saves nothing.

- [ ] **Step 1: Write the tests.** In `AppFeatureTests.swift`: update `pendingImage` (`imageSize: .high`) and `pendingFile` (`imageSize: nil`); in `attachSendPickingAnImagePreparesAStandardJPEG` replace the `isOriginal` line with `#expect(p.imageSize == .high)`; in `attachSendPickingAFilePassesThrough` add `#expect(p.imageSize == nil)` on its pending attachment. Replace the two toggle tests and add three. Each uses the existing `makeStore`, `attachPNG` (1600×1200), `peerA`, and the pick → `clock.advance(by: .milliseconds(1))` → `receive(.attachmentPrepared)` sequence already in the file:

```swift
@MainActor @Test func attachSendSizeChoiceReencodesFromTheSource() async
// pick; then for (size, w, h) in [(.original, 1600, 1200), (.low, 320, 240), (.medium, 640, 480), (.high, 1280, 960)]:
//   send(.attachmentSizeChosen(size)); #expect(attachmentPreparing); advance; receive prepared
//   #expect(pendingAttachment?.width == w, .height == h, .imageSize == size)
//   #expect(pendingAttachment?.name == "IMG_20231114_221320.jpg")
// then, exhaustivity .on: send(.attachmentSizeChosen(.high)) changes nothing;
//   send(.attachmentRemoved) { pendingAttachment = nil; attachmentPreparing = false; attachmentError = nil }

@MainActor @Test func attachSendSizeChoiceIsSaved() async
// pick; send(.attachmentSizeChosen(.low)); #expect(store.state.imageSendSize == .low) BEFORE advancing the clock

/// Review Focus 4.
@MainActor @Test func attachSendNextPickUsesTheSavedSize() async
// makeStore { s in s.openPeerHex = peerA; s.$imageSendSize.withLock { $0 = .low } }
// pick; advance; receive prepared
// #expect(p.width == 320 && p.height == 240 && p.imageSize == .low)

/// Review Focus 3.
@MainActor @Test func attachSendSizeChoiceWithoutAPendingPhotoSavesNothing() async
// Two stores, both starting with imageSendSize = .medium: one with pendingAttachment = pendingFile(),
// one with nothing pending. exhaustivity .on: send(.attachmentSizeChosen(.low)) changes nothing.
// #expect(store.state.imageSendSize == .medium); #expect(!store.state.attachmentPreparing)

/// Review Focus 5. Replaces attachSendToggleBackWhilePreparingWins.
@MainActor @Test func attachSendChoosingBackWhilePreparingWins() async
// pick and land; send(.attachmentSizeChosen(.original)); send(.attachmentSizeChosen(.high)); advance
// receive { prepared p where p.imageSize == .high && p.width == 1280 }
// exhaustivity .on: finish(); send(.replyCancelled); off
// #expect(pendingAttachment?.imageSize == .high); #expect(attachmentSizeRequested == nil)
// #expect(store.state.imageSendSize == .high)
```

- [ ] **Step 2: Run** `swift test --package-path ReTiCAMsgrCore --no-parallel --filter attachSend`. Expected: compile failure.

- [ ] **Step 3: Implement** the interfaces above. `prepareEffect(_:size:)` takes the preset. Rename every `attachmentOriginalRequested` (nine resets). Update the comments that say "Original toggle". Make the app target compile as described under Files.

- [ ] **Step 4: Run** the same command, then `swift test --package-path ReTiCAMsgrCore --no-parallel --filter PropagationPush`. Expected: pass.

- [ ] **Step 5: Mutation check** (one batch, then revert):

| Test | Mutation |
|---|---|
| `attachSendPickingAnImagePreparesAStandardJPEG` | `imageSendSize` defaults to `.medium` |
| `attachSendPickingAFilePassesThrough` | `prepare` gives a file `imageSize: .original` |
| `attachSendSizeChoiceReencodesFromTheSource` | `.attachmentSizeChosen` passes `pending.imageSize` (the old size) to `prepareEffect` |
| `attachSendSizeChoiceIsSaved` | the save below the guard writes `pending.imageSize` instead of `size` |
| `attachSendNextPickUsesTheSavedSize` | `.attachmentPicked` prepares at `.high` |
| `attachSendSizeChoiceWithoutAPendingPhotoSavesNothing` | a second save of `size` added above the guard |
| `attachSendChoosingBackWhilePreparingWins` | the guard compares with `pending.imageSize` only (drop `attachmentSizeRequested ??`) |

Masking, as reasoned when these were chosen (not yet run):
- The "saved" and "without a pending photo" rows edit the same save but coexist: the below-guard write runs last, and the "without a pending photo" test starts at `.medium` so the default mutation cannot fail it.
- `attachSendChoosingBackWhilePreparingWins` is the weak spot: in the batch it also fails from the default and re-encode rows, so the batch cannot show its own row is caught. After the batch, revert everything, apply its row alone, and confirm it fails (Original lands instead of High).
- `attachSendSizeChoiceReencodesFromTheSource` likewise also fails from the default row; run its row alone too.
If either solo run passes, the test is not testing what it claims: fix it and restart the check.

- [ ] **Step 6: Run the whole core package** `swift test --package-path ReTiCAMsgrCore --no-parallel`. Expected: pass (known flakes aside; rerun a failure once in isolation before treating it as real).

- [ ] **Step 7: Commit** `feat: a pending photo records its size, and the chosen size is remembered`.

---

### Task 3: The size menu

**Files:**
- Modify: `ReTiCAMsgr/AttachmentViews.swift:254-316` (`AttachmentComposerBar`)
- Modify: `ReTiCAMsgr/ChatView.swift:438-444`

**Interfaces:**
- Consumes: `PendingAttachment.imageSize`, `ImageEncoder.Preset.title` / `.menuTitle` / `.allCases`, `AppFeature.Action.attachmentSizeChosen`.
- Produces: `AttachmentComposerBar(pending:preparing:error:onRemove:onSizeChosen:)` with `onSizeChosen: (ImageEncoder.Preset) -> Void`.

- [ ] **Step 1: Replace the toggle** with a `Menu` holding a `Picker` over `ImageEncoder.Preset.allCases` (item text `menuTitle`, so the current size carries the checkmark). The menu's label is `Size: \(title)` plus a small `chevron.up.chevron.down`, `.font(.caption)`, with `.contentShape(Rectangle())`. Shown only when `pending.isImage`, `pending.originalSource != nil` and `pending.imageSize != nil`; `.disabled(preparing)`. Accessibility label `Image size`, value the title. The same code serves iOS and macOS. Update the struct's doc comment and `previewKey`.

- [ ] **Step 2: Wire** `onSizeChosen: { store.send(.attachmentSizeChosen($0)) }` in `ChatView.swift`.

- [ ] **Step 3: Build for iOS** `xcodebuild build -project ReTiCAMsgr.xcodeproj -scheme ReTiCAMsgr -destination 'generic/platform=iOS Simulator' -derivedDataPath /tmp/ReTiCAMsgr/dd-image-size`. Expected: `BUILD SUCCEEDED`.

- [ ] **Step 4: Build for macOS** with `-destination 'platform=macOS,arch=arm64'` and the same derived data path. Expected: `BUILD SUCCEEDED`.

- [ ] **Step 5: Look at it** on an iOS simulator (xcodebuildmcp-cli skill): open a conversation, attach a photo from the library, and screenshot (a) the bar showing `Size: High` with a KB figure, (b) the open menu with four items and the checkmark, (c) the bar after choosing Low with a smaller KB figure, (d) a second photo starting at `Size: Low`. Report the three KB figures for one photo at Low, Medium and High: the spec's "around 10–20 KB at Low" was an estimate and the user should see the real numbers. If the simulator cannot be driven, say so plainly; do not claim the look was checked.

- [ ] **Step 6: Run the hosted tests** `xcodebuild test -project ReTiCAMsgr.xcodeproj -scheme ReTiCAMsgr -destination 'platform=macOS,arch=arm64' -only-testing:ReTiCAMsgrTests -derivedDataPath /tmp/ReTiCAMsgr/dd-image-size`. Expected: pass.

- [ ] **Step 7: Commit** `feat: a size menu on the pending photo replaces the Original toggle`.

- [ ] **Step 8: Clean up.** Confirm nothing is building (`pgrep -fl xcodebuild`), measure `/tmp/ReTiCAMsgr/dd-image-size` with `du -sh`, delete it, and report the space freed. Keep the screenshots.
