# Voice replay

Measures background voice filtering on the user's own recordings: own-voice words admitted and background words admitted, per recording, per setting and microphone, and in total. It runs the production `VoiceTokenFilter` and the production best-of-profiles matcher. Mac only.

## Get recordings

On the iPhone (Settings → Background voices) or the Mac (Settings → Voice), turn on **Keep recordings for testing**, then record the setup or settings. Each recording is a folder with `recording.wav` (16 kHz mono) and `recording.json`: the setting, microphone route, device, platform, date, language and the labelled intervals (`reading` with its sentence, `quiet`). When the app followed the reading with the dictation engine to the end, the folder also has `tokens.json`: the engine's answers during the recording, timed against it. **Export all recordings** shares one zip with every recording and `profiles.json`; AirDrop it to the Mac.

## Run

```bash
scripts/dev/voice-replay.sh ~/Downloads/"Legato voice recordings 2026-11-28 1402.zip"
```

A zip is unpacked once beside itself. Folders are searched for `recording.json`. Options:

- Saved `tokens.json` always wins: those recordings replay offline and free, with or without `--transcribe`.
- `--transcribe` gets Soniox tokens for recordings without `tokens.json` (older recordings, or ones whose word check was not available). **This is a paid live call** (one real-time stream per recording, at real-time pace). The key is the one the app saved (Keychain service `de.gruenwald.legato.soniox`). An unsigned command-line build usually cannot read the app's Keychain item; then set `SONIOX_API_KEY` for that run. Tokens are cached as `tokens.json` next to the recording, so later replays are offline and free.
- `--profiles FILE` chooses the voice to match. Default: the export's `profiles.json`, then the Mac app's saved voice (read only).
- `--exclude-own-profile` drops the profile computed from the recording being replayed (it was recorded with the profile it is tested against).
- `--scores` prints the spread of the filter's scores (the best profile cosine of each window it scored) in reading, quiet and unlabelled audio, per setting: how far the user's voice sits from the background.
- `--sweep` replays a grid of filter thresholds (withhold-below score, scores in a row) and prints own voice and background admitted for each; the voice model scores each window once.
- `--json` prints a machine-readable report. `--models DIR` keeps the pinned voice model elsewhere (default `~/Library/Caches/legato-voice-replay`; downloaded once from the `voice-model-redimnet2-b3-v1` release and hash-checked; files of the earlier CAM++ model there are removed).
- `--save-profiles` also writes the profiles it matched against (rebuilt ones included) as `profiles.json` in the models folder. That folder is then a complete voice folder for `legato meetings speakers --replay --voice-root DIR` (`Sources/LegatoMeetingsCLI/speakers-replay.md`). It holds the user's voice: keep it local.

## Profiles from an earlier voice model

Exports made before the switch to ReDimNet2-B3 (#365) hold CAM++ profiles, which this model cannot compare. The replay rebuilds them in memory, as the app's **Update voice** does (`VoiceIdentityService.rebuildProfiles`): each profile is embedded again from the kept recording it was computed from, from the same reading parts setup used (the words that read each sentence, from `tokens.json`; whole reading intervals without it), and every rebuilt profile's cross floor is measured against the others. A profile without a kept recording in the export is dropped. The report says how many were rebuilt and which were dropped. The export is never written to.

## What the numbers mean

`tokens.json` holds the stream's responses, token times in milliseconds from the recording's first sample; each `t` is the seconds of audio sent when it arrived, so the filter sees as much audio as it would have live. A word runs from a token with a leading space to the next; it belongs to the interval holding its midpoint. **Own voice admitted** counts the sentence's words where the user read them (the reading parts setup uses, from `tokens.json`; without it, every word of a reading interval) that got through whole; **other words while reading** are the remaining words of reading intervals, mostly a TV or another person talking over the reading, though a word the user said off the sentence lands there too; **background admitted** counts words in quiet intervals that got through whole (TV, other people). Words that got through in part, and words outside every interval, are listed separately. A quiet interval is the whole pause: it starts only after the last sentence's speech ended, so anything spoken in it is background. Audio between two intervals (the moment before the next step appears) is in no interval.

The replay uses the filter thresholds the app would: the standard ones, raised per user from each setting's cross floor (how its reading scores against the other settings, saved with the profile since #351). Rebuilt profiles get theirs again; the report prints each rebuilt floor and the resulting policy.
