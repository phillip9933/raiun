# iOS background download callback probe

This Simulator-only app tests one ordinary synthetic download at a time. It
uses the transfer boundaries in Raiun source
`9574aed45b00d6ea1300b86544f29e88f640e03a` for comparison. The probe has its own
bundle ID and container. It has no Raiun account, credential, Offline catalog
or extension.

## Boundaries

- The app queues an exact loopback GET after a foreground user action. A
  protected receipt stores the task identifier, lowercase UUID token, fixture
  account epoch and fixed route before the task resumes. The ETag carries
  HTTP-required quotes. Session and task identifiers contain no quotes.
- The UIKit event handler stores the completion before it recreates the
  session with the same fixed identifier. A serial main-thread delegate
  handles file and task callbacks and drains the stored completions on
  `urlSessionDidFinishEvents`. The unified log includes a process-start event
  to distinguish a new process from a callback in an existing process.
- The delegate verifies receipt identity, current-process admission, protected
  data, account epoch, exact initial and final URL, status 200, exact strong
  ETag, declared size, absence of a range, identity encoding and actual size.
  It reads at most 4,097 bytes synchronously within the download callback.
  It writes a UUID-named copy with complete file protection and verifies the
  protection attribute before reporting a staged outcome.
- A new process starts sealed. It can recognize a restored receipt and drain
  UIKit without staging. Retire rotates the synthetic account epoch. A
  protected-data-loss notification clears process admission. The controls
  deliberately leave the synthetic request active to test a late callback.
  Production account removal also cancels work.
- A physical lock can make the receipt unavailable for terminal cleanup.
  If a callback cannot settle a pending receipt, remove the disposable app
  from the owned test Simulator before a new run.

## Run the isolated Simulator probe

On a Mac with Xcode and a booted disposable iOS 18 or newer Simulator, use this
directory as the working directory. Set `probe_simulator` to the Simulator
identifier and `probe_derived` to the derived-data directory in task-owned
scratch. Use only the controlled responder on TCP 18765 and use an isolated
test machine without external network egress.

```sh
swift test
xcodebuild -project BackgroundDownloadProbe.xcodeproj -scheme BackgroundDownloadProbe \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath "$probe_derived" build
xcrun simctl install "$probe_simulator" \
  "$probe_derived/Build/Products/Debug-iphonesimulator/BackgroundDownloadProbe.app"
```

Run `python3 loopback.py` in a separate terminal. Launch the probe outside the
debugger. The server binds only to `127.0.0.1:18765`. Its redirect points to a
second fixture path on the same listener. Close the listener after the run.
Filter the Simulator unified log to subsystem
`app.raiun.background-download-probe.v1` to retain ordered native events.

| Case | Expected observations to record |
| --- | --- |
| Admit, queue **normal** | One protected receipt and a single staged leaf with the expected size and protection attribute in the disposable container. |
| Queue **weak**, **wrongTag**, **wrongSize**, **partial**, or **encoded** | No stage. Record an earlier transport failure separately from metadata refusal. |
| Queue **redirect** | If the server sees both 302 and 200, the client followed the redirect. The app must refuse the changed final URL and leave no stage. A failure before the second request leaves final-URL refusal unverified. |
| Admit, queue **slow**, then seal or retire during the 15-second hold | Synthetic account denial and no stage. On retire then re-admit, the task still belongs to the retired epoch. |
| Admit, queue **slow**, leave the app during the hold | Record whether UIKit delivered an event, the process identity, whether staging took place and the completion count. |
| If iOS terminates the suspended app and relaunches it | Look for a new process start, exact session event, matched receipt or fail-closed storage denial, no stage, and one drained completion. Manually invoking the delegate or reopening the app leaves OS relaunch unverified. |
| Swipe to force-quit | Record separately from system termination. Automatic relaunch is not expected. |

## Evidence and limits

Five Python cases passed on Linux. They cover responder behavior and
socket-free HTTP handler serialization. A real loopback attempt failed at
socket creation in this sandbox, before listening. Static checks validated
the scheme XML, project references and exact loopback ATS exception. This host
has no Swift or Xcode. Four Swift policy tests, native compilation, file
protection and callback behavior remain unverified. Apple describes
`taskDescription` as app-owned metadata. Its availability after a daemon
reattachment remains unverified. The fixture refuses an absent or changed
description without falling back to the numeric task ID.

Simulator file attributes cannot establish hardware-backed protection.
Physical acceptance requires an authorized disposable device fixture, a
trusted private synthetic endpoint, lock/unlock and actual cancellation and
wake observations. This Simulator-only project has no provisioning. A phone's
loopback address is local to the phone. iOS decides when to start the task and
when to resume or relaunch the app.

## Production boundary

Background URLSession follows redirects without calling the redirect delegate.
The fixture can refuse local staging at the final URL, after the network
request has already happened. Raiun's current foreground downloader refuses
that request before following the redirect. The daemon owns the temporary
bytes before the callback. Its protection class and streaming byte bound
remain unverified. The credential-free loopback result cannot clear those
product boundaries. Any product integration would reuse Raiun's account
admission and protected staging policy.

[Apple background download lifecycle](https://developer.apple.com/documentation/foundation/downloading-files-in-the-background) · [UIKit relaunch handler](https://developer.apple.com/documentation/uikit/uiapplicationdelegate/application(_:handleeventsforbackgroundurlsession:completionhandler:)) · [Download file callback](https://developer.apple.com/documentation/foundation/urlsessiondownloaddelegate/urlsession(_:downloadtask:didfinishdownloadingto:)) · [Session drain callback](https://developer.apple.com/documentation/foundation/urlsessiondelegate/urlsessiondidfinishevents(forbackgroundurlsession:)) · [Task description](https://developer.apple.com/documentation/foundation/urlsessiontask/taskdescription) · [Complete file protection](https://developer.apple.com/documentation/foundation/nsdata/writingoptions/completefileprotection)
