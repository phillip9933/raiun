# Apple platform and distribution support

Research checked 28 November 2026. This records Apple documentation and project gates; it does not claim App Store approval or physical-device acceptance.

## App Store fit

I found no App Review rule that bars an independent cloud-storage client because it overlaps with Files or iCloud Drive. This is an inference from the published guidelines, not a guarantee of approval. Guideline 4.2 requires useful, app-like functionality; 4.1 bars copycat design and impersonation and restricts others' names, brands and icons. Keep Raiun clearly identified as an independent client, use its own branding and native interaction, and avoid implying that it is Apple Files, iCloud, or the official OpenCloud app.

Guideline 2.5.15 says apps that let people view and select files should include items from Files and the user's iCloud documents. Raiun currently browses a configured OpenCloud server and saves local offline copies. The new upload flow uses the native document picker for Files/provider sources; its actual iCloud/provider delivery and copy lifecycle still require physical acceptance. App Review also expects accurate metadata, a privacy-policy link in the app and store metadata, working backend services, and a reviewable account-based flow; provide an active demo account or a complete demo mode when submitting.

## Background execution limits

Downloads and new transfers start in the foreground. With App Lock off, a
manual picker upload can request short UIKit continuation when it submits
the PUT. A scoped ordinary download can request it after validating the GET
response. Both requests belong to their originating scene. iOS controls the
allotted time, and expiration cancels the transfer. Persistent sync and
restart recovery require separate platform mechanisms. Physical continuation
and locked-device checks remain pending.

- A background `URLSession` transfers HTTP(S) files in a system process while Raiun is suspended or system-terminated, then can relaunch Raiun for completion handling if the app is not force-quit. Recreate the session with its stable identifier at launch. Apple's documentation says user force-quit prevents automatic relaunch. Background-session redirects are always followed, even when the app implements a redirect delegate; this differs from Raiun's present redirect-refusal policy and must be resolved before using it for downloads.
- `BGAppRefreshTask` and `BGProcessingTask` are scheduled requests. The system decides when to run them; a requested earliest start is not a start-time promise. Processing tasks can be interrupted or terminated when the user starts using the device. They suit deferred refresh/maintenance, not a predictable sync timer.
- Work started in the foreground may receive limited background time to finish. The app must handle expiration and cancellation. Do not promise uninterrupted sync or automatic transfer recovery after a user force-quits Raiun.

Before adding background downloads, test durable task identity and callback restoration, protected staging, account removal while a task is active, lost connectivity, redirect behavior, relaunch after system termination, and explicit user force-quit. Keep the current foreground experience available when background execution is unavailable.

### Continued processing on iOS 26 and later

Reviewed 1 December 2026. `BGContinuedProcessingTask` can continue an operation
that a person starts explicitly in the foreground. It permits CPU and network
work and supplies system progress and cancellation controls. Apple excludes
automatically triggered backup, maintenance and photo-sync work from this use.
This API does not provide a continuous sync worker. See Apple's
[background-task guidance](https://developer.apple.com/videos/play/wwdc2025/227/).

The app must report measured progress, handle expiration and signal completion.
Force-closing the app cancels running tasks without a cancellation notification.
It therefore cannot rely on the expiration handler as its only cleanup path.
See [long-running tasks](https://developer.apple.com/documentation/backgroundtasks/performing-long-running-tasks-on-ios-and-ipados).

For Raiun, the proposed first step is an optional continuation wrapper around
the existing bounded transfer engine, with foreground operation on iOS 18.
User-requested staging or future encryption preparation could also fit. This
is a design inference, not implemented behavior. Preserve redirect refusal,
account checks and existing credential/file protection. Background runtime does
not authorize storing vault keys or weakening locked-device protection.
The foreground upload-progress candidate adds measured, bounded sent-byte
delivery; its native validation remains pending. Validate that delivery before
wrapping uploads; a spinner or fabricated percentage does not meet this
requirement. Sent bytes remain distinct from the server's final acknowledgement
and the client's response verification.

Before implementation, resolve the current Xcode 16.4 compilation lane's access
to the newer SDK APIs. Then test scheduler refusal, cancellation, lock/unlock,
token expiry, account removal and termination with durable non-secret operation
records. Recovery must distinguish interrupted work from an uncertain server
mutation; it must not retry writes automatically. Keep system-owned background
URLSession transfers as a separate design decision because their redirect and
restoration behavior differs from the current engine. No background capability
or entitlement has been added by this review.

## Build, signing and acceptance gates

Xcode 16.4 with the iOS 18.5 SDK is the current repository CI baseline. It can support source/debug validation but is **not sufficient for App Store Connect submission** as of this review: since 28 April 2026, Apple requires iOS submissions to use Xcode 26 or later and the iOS 26 SDK. This is an SDK/toolchain requirement, separate from the app's iOS deployment target (currently iOS 18). The current-Xcode lane has executed: Debug/test and unsigned Release Simulator compilation passed at `c3eb012`, while other gates failed. See the exact results in the parity document. Unsigned device-SDK compilation and bundle inspection passed at `15684ec`; this creates no installable signed distribution build. A Simulator build, including a successful Release Simulator build, is not a signed distribution archive or Store validation.

The iOS 18.5 Simulator SDK targets iOS 18.4 to work around a Swift WebKit
overlay load failure. The validation workflow records and checks the Simulator
executable's actual deployment target. iPhone and iPad device builds target
iOS 18.0. [WebKit bug 293831](https://bugs.webkit.org/show_bug.cgi?id=293831)

Apple permits Xcode development and installation on a developer's own devices without paid program membership. App Store Connect, TestFlight, distribution certificates and provisioning resources require Apple Developer Program membership and account access. An internal TestFlight build of 0.1.0 was processed. Public distribution and validation of the 2.0.0 candidate are separate steps.

Before claiming device acceptance, install a current-source, appropriately signed build on a physical iPhone and iPad, record exact app/build/OS identity, and exercise sign-in and server trust, account switching/removal, file browse/download/offline reopen/cancel/relaunch, locked-device storage behavior, VoiceOver and Dynamic Type. Use a dedicated test server/account and synthetic files. Record failures and unsupported cases. This project has not completed that physical acceptance matrix.

## File-protection verification

The iOS 18.5 and 26.5 Simulator runs at `15684ec` return no file-protection attribute. The [Swift Foundation implementation](https://github.com/swiftlang/swift-foundation/blob/511394753aa873fd390674301594b4bb8460a74b/Sources/FoundationEssentials/FileManager/FileManager%2BFiles.swift#L698) excludes protection-class access on Simulator. This source explains the observed limitation; it is not proof of the exact implementation inside each SDK binary.

Filesystem tests continue to check bytes, private permissions, copy ownership and cleanup on Simulator. An observed protection class must still be Complete. Two separate physical-device tests require the attribute and exact Complete class; Simulator reports these as explicit skips. Independent Foundation controls record whether direct protection APIs report the class. Passing Simulator tests cannot establish encryption or access denial while the device is locked. Production protection settings remain unchanged.

## Sources

- [App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/) — sections 2.5.15, 4.1, 4.2, and account-based review requirements.
- [Apple Developer membership programs](https://developer.apple.com/help/account/membership/programs-overview) — free development and membership distribution resources.
- [Apple Developer Program](https://developer.apple.com/programs/) — TestFlight, App Store Connect and program benefits.
- [App Store submission requirements](https://developer.apple.com/news/upcoming-requirements/) — Xcode 26/iOS 26 SDK requirement since 28 April 2026.
- [Xcode system requirements](https://developer.apple.com/xcode/system-requirements/) — supported Xcode, SDK and deployment target matrix.
- [Downloading files in the background](https://developer.apple.com/documentation/foundation/downloading-files-in-the-background) and [background URLSession configuration](https://developer.apple.com/documentation/foundation/urlsessionconfiguration/background%28withidentifier%3A%29) — transfer lifecycle, force-quit and redirect behavior.
- [Choosing background strategies](https://developer.apple.com/documentation/backgroundtasks/choosing-background-strategies-for-your-app) and [using background tasks](https://developer.apple.com/documentation/uikit/using-background-tasks-to-update-your-app) — scheduling and expiration limits.
