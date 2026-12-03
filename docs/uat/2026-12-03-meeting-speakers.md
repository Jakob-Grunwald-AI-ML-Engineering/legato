# UAT: Mac meeting speakers (#386), 2026-12-03

**Build:** source `30ac69b1` (`feat/meeting-speakers`), Debug + LEGATO_INTERNAL, guest-only ad-hoc copy, bundle `de.gruenwald.legato.mac.composer-debug`.
**Environment:** Tart guest `legato-mac-uat`, macOS 26.6.2, headless, driven only through guest VNC screenshots and clicks. Live Soniox transcription, Claude summaries from the key file. Voice profile enrolled with Daniel ("me"). Remote voices were Samantha, Rishi, Moira, Tessa and Karen.
**Known limit:** in the VM, "me" also leaks onto the system track, so recognising "Me" depends only on the voice profile.
**Evidence:** `~/Library/Application Support/LegatoTestVM/artifacts/uat-386-run/` (host), 00–40 `*.png`.

## What I did

I ran three meetings of 1:33 to 2:23, with three or four voices each. I renamed speakers during two of them and after all three. I made 4 Claude summary calls in total: 3 automatic summaries and 1 Regenerate.

## 1. "Me" while the meeting runs: partial

- **Meeting 1:** the first sentence showed as `Me`. The next sentence, spoken by the same voice straight after, was `Speaker 2`, and later lines from my voice went back and forth between `Speaker 2` and `Me` (04, 05, 08).
- **Meeting 2:** my opening line first showed as `Speaker 1`. About 30 s later it changed to `Me` in place, with a new colour (20, 21).
  - The live text also had `Me · Great.` and `Speaker 2 · Great.` as two lines at the same moment. After processing they became one `Me` line reading "Great. Great." (24).
  - A later sentence of mine appeared as `Speaker 5` and kept that label after processing.
- **Meeting 3:** my first line showed as `Speaker 1`, and that same label later held Rishi's engineering update (30).
- Labels no longer swapped once a line had one, apart from the in-place Speaker 1 → Me change.
- **Verdict:** better than generic labels, but my voice was not reliably `Me` live. Some of this may be the VM leak. Recheck on real hardware.

## 2. Names follow the voice: not shown

- **Live rename works.** I renamed a line during the meeting (`Speaker 4` → `rishi`). Later lines from that label showed `rishi` immediately (08).
- **Renaming a label that mixes two voices:**
  - In meeting 2, I named Samantha's line `sam` while the same label also held Moira. After processing, Moira's lines were still `sam` (24).
  - In meeting 3, I named Rishi's line `rishi` while the same label also held my "Welcome to the project review." After processing, my line was still `rishi`, and so was "So the release date stays at the 20th of January. I will inform the client today." (33).
  - The summary then made the wrong owner of an action item: "rishi: Inform the client about the release date today." (34).
- **Processing found nothing to move.** In all three meetings the app log said "0 split parts, 0 merges, 0 new people, user found: false" (meeting 1: 2 voices; meeting 2: 2 voices from 4 speakers; meeting 3: 3 voices). `nameNotes` was empty every time, and no check note appeared anywhere.
- **Not seen:** a name moving to another person, or the "please check" note. The speaker check never split or reassigned anything, probably because "user found: false" and the leak made voices merge.
- **Merging into Me works.** After meeting 1, I renamed `Speaker 2` to `me` (lower case). It merged into `Me` and the adjacent lines joined up (15).

## 3. Tiny leftover speakers removed: fail

- Meeting 2 still had `Speaker 3` with only "Ja." and "Mhm." (2 words, unnamed; Tessa's voice) after processing (24).
- The same meeting also kept `Speaker 5` (8 words, really my voice). It reached the summary as "Speaker 5: Write the radio requirement into the club newsletter." (25).
- Meeting 3 kept `Speaker 3` (Karen), but that speaker also has real content, so it is correct to keep.
- These speakers may be the ones the fold should have caught, if it only runs once the user is found.

## 4. Summary Regenerate and staleness: pass

- Every summary shows a `Regenerate` link at the bottom (13).
- **Merge banner:** after the `Speaker 2` → `me` merge, the summary showed "Speakers changed since this summary." with `Regenerate` (16). The body already showed "Me" in place of "Speaker 2".
  - Clicking Regenerate returned a new summary in under 2 s and removed the banner (17).
  - The new text says "The speaker asked…" instead of naming Me, which is weaker than before.
- **Plain rename:** renaming `Speaker 3` → `tesa` to a new name gave no banner (27). That is expected.
- **Second merge:** merging `Speaker 5` into `me` showed the banner again (29). It did not regenerate by itself. The banner was still there after quitting and relaunching the app (37).
- **Not seen:** the banner after processing changes speakers, because processing never changed any.

## Friction and other findings

- **Dropped speech (high).** The live transcript lost the second half of long remote turns, and it never appeared afterwards:
  - Rishi: "We estimate about twelve thousand euros more…"
  - Moira: "…until March, and the crane comes on the fifth"
  - Karen: "…which we will deliver next week" (the line ends with "which.")
  - Rishi: "and we expect two weeks of testing…"
  - The words are also missing from `segments.jsonl`.
- **Mic text under a remote label.** Two of my sentences ended up inside a remote speaker's line, for example "…by Friday. Otherwise the testing will be delayed. Understood." under `rishi`. This is probably the leak.
- **Rename field.** It is sometimes pre-selected and sometimes has the caret at the start, so typing produced "samSpeaker 3" once (09). The hint "Giving two speakers the same name merges them." is clear.
- **Moving list.** While text was arriving, the transcript scrolled under the pointer, so a click on a label missed once.
- **Popover status.** It said "Idle" while a meeting was recording (03).
- **Name case.** Names keep the case typed (`rishi`, `sam`), and the summary title-cases them ("Sam", but "rishi" in one action item).

## Coverage gaps

- The name moving to another person, the "check" note, and the banner after processing were not reachable: processing never split, merged or found the user in this VM.
- Real-hardware "Me" accuracy without the leak, and German filler from real speakers, were not tested.
- I did not rename a speaker after the meeting and then re-run processing, because the UI has no re-run action.

## Handback

I quit Legato and ran `reset.sh --me`. That left 0 meetings and kept the Daniel profile. Only Edge was left open, as at the start, and the VM is still running.
