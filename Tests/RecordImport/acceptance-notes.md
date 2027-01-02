# Real Files backup acceptance (Beta 74)

This suite targets registered `.tidebackup` documents through the actual system file picker. It uses a separate test-source application's read-only Documents and a same-byte local control. No document-provider callbacks or production document URLs are fabricated. No installed app or user data is changed on a physical device.

## What the previous evidence established

Run 53240294262 (artifact 18444240925): the local shelf round trip passed; the other seven test cases did not establish a successful external file selection. In particular:

* The folder-grant recording showed the correct “On My iPhone” container grid four times, followed by the test backing out when the compact toolbar omitted its title.
* In the external copy and standalone Files runs, the test synthesized a tap on a 122 × 190 point container cell. The icon was only 84 × 84 points at the top. After the tap, the grid still showed the two containers. No selected-file callback fired.
* In the export case the failure tree and video showed a real document browser despite the timeout waiting for a localized close button. The last folder was empty even though the export was subsequently verified inside the newly installed Tide container. Reinstalling Tide under one persistent Files process did not provide independent document-provider history.

These are test-navigation and isolation findings, **not** proof that a user's grey file is caused by a particular UTI. The second Beta 74 candidate's product changes (copy/original read policy, folder grant lifetime and document routing) remain under test.

## Required proof before publishing

The test taps the thumbnail anchored to the named system cell and verifies the next expected child. It recognizes a provider root by its actual test-source container rather than a toolbar title. Each group runs with new Documents providers on its own fresh simulator. The final file must still be enabled and hittable; selection must return a verified interactive preview, preserve source bytes, handle cancellation/invalid archives and either merge or discard as requested. The standalone Files cold/warm “Open With” test requires actual app activation. This does not claim physical iPhone, iCloud or third-party provider validation.

### Fourth candidate: publish a real external fixture

Run 53249598497 / artifact 18447204575 recorded the synthesized touch at
(201, 242) inside the actual 84 × 84 icon at (159, 200). The recording shows
Files beginning a folder transition, briefly showing an empty view, then
returning to the provider root; the standalone Files handler and both
picker modes did not reach a source document. This is **not evidence** of a
disabled backup row, an app delegate failure, or an invalid archive. The
host had pre-seeded pathnames in the separate helper's Documents. The third
job produced evidence for four of eight checks, not a passing suite.

On a new disposable device the separate sender now uses Apple's actual
**Save to Files** document picker to publish a normal named folder at
**On My iPhone**. A separate setup case must get the native export delegate's
destination; an independent read-only audit confines it to this simulator's
data directory, outside both app containers, and checks all three original
documents against the exact same local control. Tide receives **no paths or
callbacks** from the fixture or runner. Only actual Files taps and its own
production picker/delegate or OS Open With can deliver a document. The
published bytes, size, read-only modes and modification times must match
before and after. A failed publication is a *fixture failure*, never an
import pass. Negative, original, local-shelf and real export scenarios are
preserved. The original eight acceptance cases are split into two disjoint
four-case jobs; both must pass. Do not infer iCloud, physical phones, or
other provider behavior from this simulator test.

### Simulator fixture compile diagnostics

The Apple SDK type-check is a prerequisite for both Files shards. It runs on
the same Xcode image without creating a simulator. It **does not** import a
backup or count toward the eight UI cases. A compiler failure retains both
a short diagnostic summary and the full public CI build transcript (gzip).
An unchanged fixture reproduces the previous compile defect independently
of picker navigation or product import behavior.
