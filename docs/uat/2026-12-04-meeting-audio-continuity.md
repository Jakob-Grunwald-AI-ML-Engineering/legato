# Mac meeting audio continuity, 2026-12-04

The CoreAudio process tap delivered raw zero-filled buffers while a separate recording of the same synthetic speech continued. The failure reproduced in the Tart guest on the capture code from `784bb41c`. This was a provider-free diagnostic run of the production tap and writer. A real Mac call is still needed for [#389](https://github.com/Jakob-Grunwald-AI-ML-Engineering/legato/issues/389) and the remaining [#386](https://github.com/Jakob-Grunwald-AI-ML-Engineering/legato/issues/386) speaker check.

## Evidence

| Comparison | Observation |
| --- | --- |
| Continuous 55-second tone on Apple Virtual Sound Device | The standard path delivered about 90–100 callbacks per second even through runs of 19 consecutive all-zero measurement intervals. |
| Tap-only aggregate, direct IO callback, and drift compensation disabled | Each variant still delivered sustained zero-filled input during playback. |
| Speech explicitly routed to BlackHole with the standard default output | The HAL loopback recording had speech from 18.20 s through 101.29 s with no silent run of 2 s or more at −65 dBFS. The process-tap track had silent stretches of 19.83 s, 19.65 s, and 19.70 s within that speech, after aligning each track at the first audio. |
| BlackHole selected as the sole default output | Playback registered as active, but the standard tap delivered no callbacks. The original guest output was restored. |
| Tap attached directly to the playback process | Startup did not reach a capture-ready state during the reference playback. This comparison produced no audio data. |

The first zero-filled stretches were visible before format conversion, meeting mixing, or transcription. Rebuilding the tap sometimes brought back several seconds of real audio during the same playback, then the zeros returned. The underlying trigger and the behavior of Legato on a physical Mac remain unconfirmed. A [firsthand report on Apple Developer Forums](https://developer.apple.com/forums/thread/825780) describes the same callback pattern in another app on a physical Mac.

## ScreenCaptureKit comparison

An audio-only ScreenCaptureKit stream also delivered zero-filled buffers during the 55-second tone. In a simultaneous run with speech routed to BlackHole, ScreenCaptureKit and the original tap both went silent within the same one-second interval. The independent BlackHole input continued to record the speech. The guest required the broader Screen & System Audio Recording permission even though the probe subscribed only to audio. These results rule out switching to ScreenCaptureKit as a fix for this reproduction.

Direct loopback bypasses the failing capture paths. The early guest witness validated direct capture from the loopback input. The installed package below combines that input and the user’s listening device automatically during a meeting. [Apple Audio MIDI Setup guide](https://support.apple.com/en-mk/guide/audio-midi-setup/ams7c093f372/mac)

## CoreAudio configuration comparisons

The macOS 26.6.2 guest played the same 30-second reference tone in each run on its default output. The original tap was the control. Each variant changed one aspect of tap construction or callback processing. Counts represent consecutive roughly one-second observations in which playback was active and every raw callback contained zeros.

| Variant | Longest run of all-zero observations |
| --- | ---: |
| Original stereo tap | 15 |
| Tap bound to the default device’s first output stream | 15 |
| Start the aggregate before the first tapped audio | 17 |
| Mono global tap | 15 |
| Clear the aggregate callback’s output buffers | 18 |
| Mute the source while the tap reads it | 18 |
| Skip conversion and stream delivery in the callback | 19 |
| Increase the private aggregate’s buffer from 512 to 2,048 frames | 19 |
| Attach the tap after aggregate creation via the tap-list property | 19 |

Apple documents both a [device-bound tap initializer](https://developer.apple.com/documentation/coreaudio/catapdescription/init%28excludingprocesses%3Adeviceuid%3Astream%3A%29) and [attaching the tap after aggregate creation](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps). The guest logged CoreAudio overloads during the runs. Those messages alone do not identify the trigger.

Apple’s unmodified AudioTapSample also reproduced the failure. It used a private stereo tap attached to a private aggregate with the guest output device. Its saved 48 kHz stereo track contained approximately 5.85 seconds of the 30-second reference before becoming silent through the rest of playback. Neither Legato’s converter nor its meeting workflow participated in that capture. The Apple sample recording and the numbered trial logs are in `.claude/tmp/meeting-tap-389/evidence/research/`.

## Real Mac check

In one normal Legato meeting, note the location of a sustained remote turn and whether you hear any words missing from the saved transcript or audio. Check that your own lines appear as **Me** and stay there after speaker processing, and that assigning a name from a remote line keeps it with that voice. The meeting ID or start time is enough to locate the local evidence.

Synthetic tracks, raw callback summaries, and the diagnostic source are in `.claude/tmp/meeting-tap-389/`.

## Automatic loopback routing exploration

The guest-only prototype used the existing BlackHole 2ch input and created a temporary mirrored stereo output combining the guest’s prior output and BlackHole. An ordinary four-channel aggregate became the default but placed the reference on the other channel pair, leaving BlackHole silent. With mirroring enabled, a separate playback process sent its normal default output to the route and Legato’s existing HAL input and writer captured the reference from BlackHole.

The 55-second run had no silence interval of 11 ms or more between the first and last signal at −80 dBFS. The signal occupied 54.90 seconds of the saved track. Normal stop restored the original output, and a separate process also restored it after simulated capture-process loss while the player continued running. When the prototype simulated the user selecting another output, cleanup preserved that selection before the test harness restored the guest baseline. The process-private aggregate did not become the system default. The initial prototype saw a HAL setup stall on the next launch after immediate route removal. The fresh run waited for the route to become idle and completed sequential captures and recovery checks. The VM does not provide audible proof through physical speakers or headphones.

Two uninstalled arm64 release reference builds passed. Apple’s NullAudio executable was 75,016 bytes and libASPL v3.1.2’s SinewaveDevice was 636,304 bytes. These are sample binary sizes, with different example behavior. Apple’s sample implements about 4,200 lines of HAL machinery and outputs silence. libASPL provides the HAL object and callback boilerplate and adds a C++ dependency with license notices. Both still require the loopback implementation. [Apple NullAudio sample](https://developer.apple.com/documentation/coreaudio/creating-an-audio-server-driver-plug-in) · [libASPL source and licensing](https://github.com/gavv/libASPL#license)

The proposed product path is a bundled stereo loopback driver with one-time setup and automatic routing from Record Meeting. Keep audio transport in the driver and device selection, recovery, and recording in Legato. Validate audible playback and route changes on the supported physical outputs before shipping. The prototype source and evidence are under `.claude/tmp/meeting-tap-389/`.

## Installed package acceptance

The arm64 guest package installed both Legato and its driver in one Installer run. The device was absent from CoreAudio after installation and present after reboot, so the package requests the restart. The corrected driver leaves the guest’s prior default input and output selected before a meeting begins.

A fresh tester opened the installed Legato app and used the ordinary Start Meeting and Stop Meeting controls with a synthetic transcription provider. The temporary route became the default output while recording and the original guest output returned on Stop. The saved system track aligned with the 55-second reference at waveform correlation 0.99957. The tester measured two brief raw dropouts of 8.8 ms and 31.5 ms, plus about 2 ms at the tail. The multi-second dropout did not recur in this run.

On the quiet repeat, Stop again restored the output, but the saved track contained four internal dropouts of 214–227 ms. They were present in the lossless recording before AAC conversion. The repeat therefore failed capture continuity. macOS logged audio overloads during the run, but the source of the zero-filled spans has not been isolated.

A separate probe used the same guest output mirror and recorded each driver directly, upstream of the meeting mixer. Neither the BlackHole control nor the Legato driver showed an interior silent interval of 100 ms or longer. Both had shorter drops and shortened signal spans, approximately 53.62 s and 52.14 s respectively for the 55 s reference, so this control does not establish sample continuity.

An instrumented installed-app run isolated the largest driver-level silent span. Of 5,088 frames in that span at 48 kHz, CoreAudio supplied 4,932 as zeros. The remaining 156 were read before the writer had produced them. The diagnostic also counted timestamp skips on both the write and read sides. This supports investigating the macOS output path and callback scheduling before adding a ring-buffer delay. The shipping driver build has these counters off.

Removing the speaker mirror from the guest test also left an upstream loss. During direct playback to the Legato loopback device, CoreAudio supplied 8,432 of the 9,168 frames in the largest driver-level silent span as zeros. The lossless capture had a 177 ms silent interval near the end of the tone. The speaker mirror is not required for this failure to occur in the guest.

The local package used unsigned Installer packaging and guest-only ad-hoc app and driver signatures. Distribution signing and notarization, audible playback on physical output devices, sample rates other than the tested 48 kHz route, and live transcription were outside this guest run.

## Sample-clock follow-up

A 55-second sweep with a changing pitch made it possible to measure gaps without relying on the phase of a repeating tone. With the normal mirrored output, increasing its I/O quantum from 512 to 2,048 frames changed the largest gap from 31.6 ms to 29.0 ms in the file-player trials and from 32 ms to 32 ms with all samples preloaded in memory. The preloaded player still skipped 33,560–39,868 device frames. The original I/O quantum remains in the candidate.

Paired 48 kHz raw CoreAudio and 16 kHz converted captures had the same gaps. The largest was 42.8 ms raw and about 42 ms converted on the mirror, and about 32 ms in both tracks when playing directly to loopback. The raw client counted 74,696 skipped device frames on the mirror and 65,520 on direct loopback. The standalone client loses callback windows before conversion.

The installed app on `6fb32c4d` recorded the same sweep with seven gaps of 208–229 ms inside the sweep. The session counted chunks as contiguous until its mixer overtook the captured sample count. Each catch-up advanced to wall-clock time, creating a larger pause in the saved track and the transcription mix. The timing candidate passes CoreAudio’s sample positions to the session, which places small gaps as they occur and bounds clock jumps by elapsed meeting time.

After the timing candidate was installed and the guest restarted, a fresh tester started a meeting through Legato’s menu, granted the ordinary macOS microphone permission, and recorded the sweep followed by a synthetic remote turn. Stopping saved the system and mixed tracks and restored the original output. The tester used the menu to Stop after the desktop indicator collapsed to a timer.

| 55-second sweep at −70 dBFS, gaps of 5 ms or more | Interior gaps | Gaps of 100 ms or more | Longest gap | Total silence |
| --- | ---: | ---: | ---: | ---: |
| Playback reference | 0 | 0 | 0 ms | 0 ms |
| Installed app before timing fix | 65 | 7 | 229.2 ms | 2,449.9 ms |
| Installed app with timing fix | 29 | 0 | 23.4 ms | 396.2 ms |

Grouping gaps separated by less than 1 ms gave a longest interruption of about 40 ms on the candidate. Strict sample continuity therefore still failed in the guest. The captured speech occupied 45.416 seconds of a 45.430-second reference. Offline Whisper large-v3 produced the same 139 words from the source, baseline recording, and candidate recording after normalizing punctuation, case, and the spelling of one number. The live meeting provider and audible physical output still require the real-call check. The guest probe and paired recordings are in `.claude/tmp/meeting-tap-389/` and the guest artifact share.
