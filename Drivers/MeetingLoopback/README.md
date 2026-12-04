# Legato Meeting Audio

The macOS Core Audio driver provides a stereo 48 kHz loopback with the device UID `de.gruenwald.legato.meeting-loopback`. It copies mixed output into a timestamped history in RAM. Readers request audio by sample time and receive silence for frames that were never written or have expired. Legato manages the system output route, meeting track, and recovery.

## Build

With Xcode and CMake installed, run `Drivers/MeetingLoopback/build.sh /absolute/path/to/build-directory`. The output is `LegatoMeetingLoopback.driver` for macOS 26 on arm64. The first build fetches libASPL v3.1.2, checks its pinned commit, and builds it into the bundle. Subsequent builds reuse that checkout. The build leaves distribution signing to the installer build.

libASPL is MIT-licensed. Its license and associated Apple notices are included in the bundle’s resources.

For guest diagnosis with a continuous synthetic tone and one reader, build with `LEGATO_LOOPBACK_DIAGNOSTICS=ON` into a separate scratch directory. After the last I/O client stops, look for `LegatoLoopback frames:` in the Core Audio log. Counts distinguish silent frames supplied by the source from input reads ahead of the writer, expired history, skipped callback timestamps and missing frames within the written span. The summary describes the largest silent run between two nonzero frames, excluding startup and shutdown silence. The release build defaults to diagnostics off.
