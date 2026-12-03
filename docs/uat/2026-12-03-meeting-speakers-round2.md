# UAT round 2: meeting speakers (#386), 2026-12-03

**Build:** `2fc40d03` (`feat/meeting-speakers`), Debug + LEGATO_INTERNAL, guest-only ad-hoc copy (cdhash `bd84fd02…`), bundle `de.gruenwald.legato.mac.composer-debug`.
**Environment:** Tart VM `legato-mac-uat`, macOS 26.6.2, headless. Driven only through guest VNC screenshots and clicks. The meeting files and the `meetings` log were read over SSH. Live Soniox transcription and Claude summaries were used. "Me" was the Daniel voice (enrolled). Remote voices were Samantha, Rishi, Karen, Moira and Tessa.
**Evidence:** `~/Library/Application Support/LegatoTestVM/artifacts/uat-386-run2/` holds screenshots `01`–`42`, `meetings/*/` (meeting.json, segments, speaker map) and `speakers-checked.log`.
**Spend:** 4 meetings (2:04, 1:24, 0:47, 0:53) and 5 summaries: 4 automatic plus 1 Regenerate.

## Verdict

| Change | Result |
|---|---|
| 1. "Me" live | **Partly passes.** Meeting 1 was clean. In meetings 2–4 my lines often went under a live label shared with Rishi. |
| 2. Name follows voice | **Fails when the named label mixes two voices.** No move and no note. |
| 3. No stray speakers | **Passes without a hand-given name** (meeting 3). **Fails with one** (meetings 2 and 4): my lines stay under the named label. |
| 4. Regenerate summary | **Passes.** |

## 1. "Me" while the meeting runs
- **Meeting 1** (screens 08, 12): all five of my lines showed **"Me"** live, including "Okay." and "Mhm" (transcribed as "Election."). Samantha and Rishi each kept one stable label (Speaker 3 and Speaker 4). Labels did not swap. **Matches.**
- **Meeting 2** (screen 25) opened with my "Ja.". After that, **no "Me" appeared live for my first three lines.** "Speaker 1" held my "Ja.", Rishi's "And I can bring the trailer on the first weekend." and my 3 s sentence "900 is fine for me. Can we pay in 2 parts?".
- **Meeting 3** (screen 32): my voice showed under three live labels: "Speaker 1" ("Ja.", shared with Rishi), "Speaker 3" ("Good. I will bring the antifouling paint…", about 3 s, and "Mhm.") and "Me" (last line).
- **Meeting 4** (screens 37, 39): no "Me" at all, live or after processing.
- The under-2 s limit explains the opening "Ja." lines, but not the 3 s sentences. The pattern held in all three meetings that opened with my short "Ja.": that line seeded a label that Rishi then shared. With the VM voice leak, this may be environmental. It needs a real-Mac check.

## 2. A name follows the voice
- **The rename field works.** Both live and after the meeting, clicking a label opens "Who is this?". The current name is **fully selected** (screens 09, 16), with the hint "Giving two speakers the same name merges them." Rename applies at once, live and afterwards. **Matches.**
- **Meeting 1:** I renamed Speaker 3 to "samantha" live. After processing, the name stayed on Samantha's lines (`nameAnchor` 28.56–34.32 s, her line). I renamed Speaker 4 to "rishi" afterwards and it applied. **Matches.**
- **Meeting 2, finding:** live, I renamed the mixed "Speaker 1" to "rishi" **from Rishi's line**. Processing logged `3 voices, 0 split parts, 0 merges, 0 new people, user found: true`. My lines were left as "rishi":
  - "900 is fine for me…"
  - "then I will book the berth today…"
  - "Thank you both."
  - two "Ja."

  `nameNotes` is empty and no note shows. The summary then gives my actions to Rishi: "Rishi: book the berth today.", "Rishi: transfer the first half of the payment next week." (screen 30). The name stayed on the right line, but my lines in the same label were neither moved nor flagged.
- **Meeting 4, finding:** I renamed the mixed "Speaker 1" to "rishi" **from my own "Ja." line** (a 0.18 s anchor). Processing logged `2 voices … user found: false`. Every line of mine stayed "rishi". One line merges Rishi and me: "I can help to unstep the mast on Saturday. Great. Saturday works well for me as well. Bring some gloves…". No note appeared (screen 40). The summary reads "Rishi: bring gloves and the mast crane key on Saturday." That is my action (screen 41). A name anchored on a sub-second line of the wrong voice is the case where I expected the "please check" note.
- I never saw the "visible note asking you to check" in any meeting.

## 3. No stray speakers after processing
- **Meeting 1:** no stray. The one-word lines from me ("Okay.", "Election.") stayed "Me". Samantha's "Ja." stayed with "samantha". **Matches.**
- **Meeting 3** (no rename): processing moved my opening "Ja." from Speaker 1 to **Me** and merged Speaker 3 into **Me** (`mergedSpeakers {P3: P4}`). The result is Me, Speaker 2 (Karen) and Speaker 1 (Rishi), with no stray labels (screen 33). **Matches.** Small slip: my "Good." was appended to Rishi's line: "And I will be at the yard at 8 in the morning. Good."
- **Meetings 2 and 4:** my short lines ("Ja.", "Ja.", "Okay.") did **not** end up as "Me". In meeting 4, "Okay." sits under Speaker 2 (Karen) and both "Ja." lines sit under "rishi". In both meetings, a hand-given name sat on the label that held my lines. The access note says "hand-named people are kept as before". That rule appears to block the Me correction. Change 2 says a wrong line should move or be flagged, so the two rules conflict.
- Moira's remote "Ja." was folded into Karen's line by transcription ("Ja. Please also bring the insurance papers…"), so it never formed its own speaker. Tessa's "Mhm." was folded the same way.

## 4. Summary refresh
- After each meeting, the summary tab showed Summary, Decisions, Action items and a **Regenerate** button (screen 14). It showed no stale note. That is correct, because the summary was written after speaker processing (meeting 3: speakers 07:24:42, summary 07:24:45).
- A plain rename ("Speaker 4" to "rishi") rewrote the names inside the existing summary. It showed no stale note (screen 17).
- **A merge** ("rishi" renamed to "samantha") showed a banner: **"Speakers changed since this summary."** with **Regenerate** (screen 20). The banner was still there after 30 s, so nothing regenerated by itself (screen 21). Clicking Regenerate produced a new summary that credits Samantha, and the banner cleared (screen 23). **Matches.**
- Not observed: a summary written *before* processing changed the speakers. In every meeting, processing finished first.

## Friction
- The rename popover covers the next two or three transcript lines, so you can't check who said what while naming.
- Live, a rename applies to the whole label, so a mixed label renames my own lines too ("rishi: 900 is fine for me"). Nothing tells the user that the name is tied to the clicked line.
- After a merge, the existing summary mixes "Samantha" and "samantha" until it is regenerated, because the rename text is substituted literally.
- My live lines are sometimes split oddly. "Great, then I will book…" became "Me: Great," and "rishi: then I will book…".

## Seen but not counted (known limits)
- Remote speech cut short (#389): Rishi's "…it is about four thousand extra" became "…a quote from the sales." Rishi's "Perfect, I will check the trailer lights…" became "Perfect. I will check the—", under Karen's label. In meeting 4, "…the shrouds are sharp" became "The shrouds are.". I did not compare these against `system.m4a`.
- The VM leaks my voice onto the system track. Meeting 4 ended with "user found: false", in line with the access note's warning about short meetings.

## Not tested
- **The "please check" note:** I could not make it appear. The two cases where I expected it (meetings 2 and 4) produced none.
- **A summary going stale through processing alone:** processing always finished before the summary.
- **Real-Mac behaviour without the voice leak:** VM only.
- **Proper-case names:** VNC typing drops capitals, so names were typed in lowercase.

## Hand-back
- Legato is quit and `reset.sh --me` has run: 0 meetings, Daniel profile kept.
- Mic and System Audio were allowed at the first meeting for this build.
- Edge and the pre-existing windows were left untouched. The VM is still running.
