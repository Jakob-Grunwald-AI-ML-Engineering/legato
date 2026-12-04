# Legato Meeting Audio

The macOS Core Audio driver provides a stereo 48 kHz loopback with the device UID `de.gruenwald.legato.meeting-loopback`. It copies mixed output into a timestamped history in RAM. Readers request audio by sample time and receive silence for frames that were never written or have expired. Legato manages the system output route, meeting track, and recovery.

## Build

With Xcode and CMake installed, run `Drivers/MeetingLoopback/build.sh /absolute/path/to/build-directory`. The output is `LegatoMeetingLoopback.driver` for macOS 26 on arm64. The first build fetches libASPL v3.1.2, checks its pinned commit, and builds it into the bundle. Subsequent builds reuse that checkout. The build leaves distribution signing to the installer build.

libASPL is MIT-licensed. Its license and associated Apple notices are included in the bundle’s resources.
