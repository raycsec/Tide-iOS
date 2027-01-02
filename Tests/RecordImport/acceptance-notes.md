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

### Run 53263085535 (exact aaac0f1): what the 4/8 result proves

Both original acceptance shards ran all four cases. In Legacy, the initial
copy picker was explicitly **cancelled** by its cancellation test. At its
next presentation the system navigated directly to the verified backup
folder and selectable file. The helper didn't tap the Tide container icon
on that route. Three invalid inputs reached the product error UI, and three
valid picks reached preview, discard, merge and duplicate handling. Both the
open-in-place control and actual-export test, each on its own fresh device,
were the first system file selection on that device; the initial folder was
not witnessed. Tapping the Tide container from the provider root did not
expose the expected child. Content filters were not reached. Reopening is a
useful diagnostic comparison, not a substitute for a passing cold first pick.

Standalone Files really did expose a registered **Tide / Default** handler
after tapping Open With. Its AX button's exact label was `Tide, Default`; the
previous list only included `Tide (Default)`. The same menu contained
`Preview with Quick Look`, which is not an acceptable alternative. The file
was not delivered to Tide in that run. Keep distinct assertions for foreground
activation, actual interactive verified preview, unchanged source and the
cold/warm merge. The app-local export itself was real: 135388 bytes and two
records, independently verified. A strict rerun on the shipping deployment
floor (iOS 27.3) is still needed; a 27.3 SDK is not a 27.3 runtime.

The GitHub xcode-27 ARM image used here (20261216.0451.1) documents both the
27.3 SDK and only 27.2 or older *installed simulator devices*. Apple's public
runtime catalog lists the final ARM64 iOS 27.3 runtime 24C64 (8,992,677,376
download bytes); SDK availability is not evidence of a booted runtime. Use
`xcrun simctl list runtimes -j` and verify availability plus actual runtime
build/phone boot on an authorized standard, free runner before running the
eight tests. If a separately approved disposable runner has adequate free
space, Apple's supported component installation path is version-pinned
`xcodebuild -downloadPlatform iOS -buildVersion 27.3 -architectureVariant arm64
-exportPath <empty-private-directory>` followed by `xcodebuild -importPlatform
<downloaded-simruntime.dmg>`. Do not select a beta, silently use 27.2 for a
27.3 validation, or publish automatically based on installing the runtime.
No package was downloaded or installed by this investigation.

Sources: [GitHub's exact image inventory](https://github.com/actions/runner-images/blob/xcode-27-arm64/20261216.0451/images/macos/xcode-27-arm64-Readme.md),
[Apple's public runtime catalog](https://devimages-cdn.apple.com/downloads/xcode/simulators/index2.dvtdownloadableindex),
[Apple's component installation instructions](https://developer.apple.com/documentation/xcode/downloading-and-installing-additional-xcode-components).

### One approved public ARM runner, no automatic fallback

The exact-runtime workflow runs only on the dedicated
`verify/tide74-ios273` branch and the first push attempt in the public
`raycsec/Tide-iOS` repo. There is no dispatch or release trigger. GitHub
[documents the standard label](https://docs.github.com/en/actions/reference/runners/github-hosted-runners):
`xcode-27` is 3 M1 cores, 7 GB RAM and 14 GB SSD on the public free tier.
That *published disk specification is not the actual free bytes on a future
runner*. No larger label or account credits are assumed. The job measures
workspace, temp and developer-volume free bytes on its assigned Mac; it
never adds values that may refer to the same APFS storage pool. It requires
at least 12 GiB on **each** for an existing final 24C64 runtime, or at least
40 GiB before attempting one official download/import. The latter comfortably
exceeds the published storage specification and may therefore stop before
downloading. Apple lists 8,992,677,376 download bytes; that is not enough
alone to estimate space for staging, installation, the build and a simulator.

The acquisition receipts distinguish: insufficient space, wrong runtime,
download error, import failure, registration, actual phone boot, and product
result. Download and import are limited to 24 and 12 minutes, with a 12 GiB
remaining-space floor while they run; the exported image is discarded from
its private runner temp directory afterwards. The whole job is bounded to
180 minutes; no retry, paid runner, cleanup of preinstalled images, shared
runtime cache or Apple SDK artifact. Images aren't built into an IPA.

A single build is reused on this **one machine**; each of the six groups
uses a fresh simulator and new Files state. The two independent Save-to-Files
fixtures run on the matching group's device; all three originals are compared
before/after as usual. Require matching per-group booted device, runtime/build
and actual xcresult destination, no clone or fallback, original eight methods
all executed and passed, zero failed/skipped, plus two separate genuine
fixture-publish passes. The check emits an aggregate receipt only after all
prior integrity and interaction gates pass. Mocked boundary tests, runtime
registration, or successful package download **do not** count as Apple tests.

### Targeted post-boot proof (candidate following run 53269138788)

On that run Apple's catalog/install check registered final 27.3 build 24C64
on the 3-core ARM standard host: 45,373,468,672 bytes free before, then
36,255,825,920 bytes free. One download was sufficient; no separate import
was needed. `bootstatus` for the first private device subsequently finished.
The later global `simctl list runtimes -j` timed out after 40 seconds. **No
product UI result** was established by this run. These disk measurements apply
only to that host and workflow, not to a future runner or a different app.

The `verify/tide74-ios273-targeted` candidate preserves pre-boot registration
of the precise available Apple runtime (identifier, actual version and build),
binding that observation to the Actions run ID, attempt and source commit.
Each of six groups requests its own exact phone type and runtime via
`simctl create` and uses its *returned* UUID. After bounded, successful
`simctl bootstatus <UUID> -b`, it queries four non-secret values **from that
device** with `simctl getenv <UUID> <key>`: UDID, unique device name, runtime
version and runtime build. It does not query the host, set device environment
values, infer a build from an SDK, or enumerate the entire registry again.
Apple's open-source [libdispatch implementation](https://github.com/swiftlang/swift-corelibs-libdispatch/blob/main/src/init.c)
uses `SIMULATOR_RUNTIME_BUILD_VERSION` to distinguish simulator software from
the underlying Mac kernel. See also [Apple's simctl presentation](https://developer.apple.com/videos/play/wwdc2019/418/)
and [Xcode's command-line tool reference](https://developer.apple.com/documentation/xcode/xcode-command-line-tool-reference).
Availability of each target value on this precise new Xcode image still needs
native verification. Missing/contradictory/timed-out fields block rather than
substitute a default. A small receipt distinguishes creation, boot completion,
the last target query, and actual matched fields; it is not a product pass.

All original per-case and source-file invariants remain. Actual xcresult
destination UUID, iOS version, OS build and architecture are independently
checked, not replaced by the boot receipt. Cross-group destination reuse is
still rejected. Only eight passing product cases, zero skips/failures, two
matching fixture publishes and verified unmodified originals can finish the
original acceptance. No change to app code, scope, 40 GiB/12 GiB limits,
payment tier, or release policy. Run `python3 -B -m unittest discover -s
Tests/RecordImport -p 'test_*runtime*.py'` for portable admission and target
protocol checks: fixture executables alone are not Apple simulator results.

### Result-bound exact-destination evidence (private candidate after 53273524427)

The standard host really registered iOS 27.3 (24C64) and completed
`bootstatus` on two runs. On **53269138788**, a subsequent global
`list runtimes` timed out; on **53273524427**, the first subsequent
`getenv <created UUID> SIMULATOR_UDID` timed out after 45 s. Neither ran
a product case. These observations do **not** establish that the simulator
can execute installs or XCTest, or that Tide's import behavior is correct.

Only the optional identity-query layer is removed. The same-run,
same-commit available registration (exact ID, version and build), successful
`simctl create` with explicit phone/runtime, and the *returned UUID's*
bounded `bootstatus -b` are mandatory. The launch receipt deliberately
does not claim it observed a device OS, or produce any passing test proof.
There is no global or target inspection command between boot and actual
compilation. A failure to compile, install, read the test fixture or run
a real case is still a failure. Required commands have per-operation time
bounds; timing receipts log stage, not argv or data. Optional unified-log
collection is bounded and occurs after the native result check. The runner
still has a 118-minute test step/180-minute job bound, and an empty runner
must pass its original 40/12 GiB preflight; no duplicate download or retries.

For each actual `.xcresult` we invoke Apple's [test-results summary
command](https://developer.apple.com/documentation/xcode-release-notes/xcode-16_3-release-notes)
and reject a missing, mixed, cloned or wrong destination: one iOS Simulator,
arm64, exact device ID from this group's creation and boot, OS 27.3 and
build 24C64. No SDK matching, host environment or inferred build fallback.
All original method filters and name/pass assertions still apply. Each real
report must have exactly the expected number passed and zero failed, skipped
or expected failures; six distinct devices, eight original product methods,
two separate successful fixture exports on their groups' devices, matching
unchanged source SHA/size/mode/mtime before/after, and actual exported
archives remain required. Missing result evidence blocks aggregation.

The actual older [27.2 source run](https://github.com/raycsec/Tide-iOS/actions/runs/53263085535),
artifact 18452054194, contains separate XCTest target destination records
for ExternalFiles, its fixture publish, ExportShelf and OriginalFiles.
Inspection of those Apple-generated bundles found simulated iPhone 18 Pro,
arm64, OS 27.2 (24B8117) with the **27.3 SDK**; the first product/fixture
share an ID and the other groups have distinct IDs. That is evidence the
result actually distinguishes runtime from SDK, and explicitly **would not
pass** this candidate's gate. The Linux inspection of stored metadata is not
a substitute for Apple's result reader: acceptance uses only the real
`xcresulttool` on the Mac. Native execution of this new candidate is pending;
do not publish based on portable tests, old results, boot, or registration.

### Literal simulator ID at the tool boundary (after 53275367245)

The [preceding run](https://github.com/raycsec/Tide-iOS/actions/runs/53275367245)
completed registration and boot. The actual compiler invocation in artifact
18457465343 requested `platform=iOS Simulator,id=3a40b40e-8c56-41ff-b93a-225a381786a7`.
Xcode exited 70 after 193.527 s, *not* the 1,440 s operation timeout.
Its own **compatible** destinations contained exactly the same logical UUID,
spelled `3A40B40E-8C56-41FF-B93A-225A381786A7`, iOS 27.3, arm64, with
the exact created group's name. The simulator also printed that spelling at
boot; scoped shutdown/delete both succeeded. No product method ran. This
does not prove casing is the only possible host issue.

The [older 27.2 run](https://github.com/raycsec/Tide-iOS/actions/runs/53263085535)
passed `simctl create` output straight to Xcode. In its actual retained
ExternalFiles, ExportShelf and OriginalFiles XCResults (artifact 18452054194),
the command-line destination selectors are uppercase UUIDs, including
`9B7AA816-FD56-492B-85B6-37A0C726104F` for the successful ExportShelf case.
The 27.3 proof helper instead serialized `str(UUID(output))` into the shell,
which changed that tool-facing string to lowercase. [Apple's TN2339](https://developer.apple.com/library/archive/technotes/tn2339/_index.html)
documents selection by identifier; it does not promise case-insensitive
matching. Preserve the validated, hyphenated UUID string from the tool
unchanged for all destination arguments (do not force uppercase either).
Keep a separate normalized UUID for exact identity comparison against the
actual XCResult. Test the real Bash destination-builder and captured argv
with upper-, lower- and mixed-case synthetic tool outputs. No alternate
device, query, retry, timing change, change to products, or relaxed checks.
Only a subsequent successful native invocation can establish this repaired
destination selection on the actual 27.3 host.

### Exact 27.3 first-entry prerequisite, after run 53285220631

[Official failure](https://github.com/raycsec/Tide-iOS/actions/runs/53285220631):
3 original cases passed, 2 cold file-picker cases failed, and 3 were not
executed because two independent fixture publishes failed (not five product
failures). Source: the complete official artifact, SHA-256
`3ef6192bd26df49940bc67127f228fb70fb182f511c243a0677c7ac60062609b`.
The OS was verified from native results: iOS 27.3 (24C64), arm64.

**Save fixture.** Both failed Apple result bundles showed the source's own
folder, the native toolbar title `Tide Import Source, Actions Menu`, Save
(`DOCPicker.actionButton`), and the unique `BackButton` labeled **Back**.
The activity log recorded a tap on the fixture export action but no tap on
Back or Save. The test accepted only a back button labeled with the name of
the *parent* location. Accept the observed generic label only in that exact
native Save context, and prove navigation reached the local provider root
before permitting Save. The external provider destination and all three
originals still have to pass independent byte, mode and modification checks.

**Product cold picks.** In both failing groups the test actually tapped the
84×84 thumbnail in the Tide container cell. The recording shows a brief
empty Files view, then the local root again. There is no selected backup,
no `did-pick` stage, and no basis to label this a decode, checksum or
wrong-password bug, or to change where the automated test taps. Apple's
[directoryURL](https://developer.apple.com/documentation/uikit/uidocumentpickerviewcontroller/directoryurl)
is a starting-location hint, not proof of entry. The successful Legacy test
already at the correct folder is not proof of a first-entry fix.

**Avoid another full uninformative run.** Start with the real external
publish and cold product entry on their original disposable devices.
Proceed past each gate only if its *original native test* sees the unique,
enabled expected document at the required location before selecting it.
The external group additionally needs the verified native publish and its
independent complete byte audit; partial audits aren't promoted into
receipts. If the prerequisite fails, stop before later groups and keep the
first scoped failure AX, screenshot and a compact diagnostic excerpt. A
ready gate is **not** an import pass. This branch doesn't bypass a failing
original, substitute a local shelf, manufacture a document URL/callback, or
publish a build. The same eight original cases, two fixture-publish proofs,
six independent destinations and unchanged files are still mandatory.

### Own Documents product route (candidate after run 53294942331)

The [native gate](https://github.com/raycsec/Tide-iOS/actions/runs/53294942331) on exact
27.3 / 24C64 accepted the external source (copy, original, and folder-grant paths).
The original first-use picker still returned to the local provider root after a
verified tap on Tide's own container. No file URL reached the app. Five original
tests were not run after early termination. This result alone doesn't establish
a UIKit, profile, Files indexing or UTType root cause.

Use the app's existing direct Documents access for a genuinely new user path:
browse root-level and nested user folders from the local backup sheet, read only
the selected regular file and use the original full archive verifier and merge
confirmation. No recursive scan, persisted grant, temporary file, synthesized
provider URL or cross-container read. Exclude symlinks, hidden folders, logs
and caches. File operations are descriptor-relative at every path component.

The additional UI case `testOwnedRootBrowseGenuineExport` is separate from the
eight Files acceptance methods. It is **not** proof of cold native Files access,
and must run on Apple before claiming UI verification. No workflow trigger or
existing gate changed. Apple's [File Provider documentation](https://developer.apple.com/documentation/fileprovider)
describes providing access to shared Documents; [directoryURL](https://developer.apple.com/documentation/uikit/uidocumentpickerviewcontroller/directoryurl)
is a best-effort hint. Don't use an unregistered File Provider domain, file
provider private path, Documents' sandbox URL from another app or fake callbacks.

The optional same-device differential (TIDE_COMPARE_OWN_PROVIDER=1) can observe
the same synthetic file through standalone system Files only *after* the exact
OriginalFiles failure was recorded. It neither supplies an alternative file
nor changes the original failure. Success would distinguish the receiver's
embedded picker from standalone Files on that simulator; failure would leave
the common local provider path, registration and native test navigation open.
Do not infer an Apple authorization rule from either outcome in isolation.

### Independent owned-route acceptance candidate (product 3b44fca)

One dedicated, first-push-only free public workflow, on the same exact arm64
27.3 / 24C64 runtime and Xcode build, with the same 40 / 12 GiB and elapsed
time limits. No tool credentials, product modifications, release or retries.
The added seventh fresh simulator tests the owned Documents route **first**:
the actual two-record app export, a one-record root file, and a three-record
file with the same name in QA Documents/二级目录. They are distinct archives.
The source comparer checks pre/post content, times and read-only permissions.
Discard, explicit merge and relaunch duplicate handling must all pass.
A separate named real XCTest result and owned-feature receipt do **not**
count as any of the eight original tests. The original six fresh destinations,
eight cases, two fixture publishes and origin/integrity gates remain intact.
The earlier known cold failure is now retained as a failure while the same
bounded run collects otherwise missing independent original evidence and
optional independent Files observation; that observation cannot turn it green.
