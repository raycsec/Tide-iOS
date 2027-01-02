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
