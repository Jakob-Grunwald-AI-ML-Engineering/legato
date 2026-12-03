# UAT round 3: meeting speakers (#386), 2026-12-03

**Build:** `357451e3` (`feat/meeting-speakers`), Debug + LEGATO_INTERNAL, guest-only ad-hoc copy (cdhash `8a6683e7…`), bundle `de.gruenwald.legato.mac.composer-debug`.
**Environment:** Tart VM `legato-mac-uat`, macOS 26.6.2, headless. Driven only through guest VNC screenshots and clicks. Meeting files and the `meetings` / `meeting-session` log were read over SSH. Live Soniox transcription and Claude summaries were used. "Me" was the Daniel voice (enrolled). Remote voices were Samantha and Rishi (meeting 1), Eddy and Karen (meeting 2), and Moira and Tessa (meeting 3).
**Evidence:** `~/Library/Application Support/LegatoTestVM/artifacts/uat-386-run3/` holds screenshots `00`–`29`, `meetings/*/` (meeting.json, segments.jsonl) and `speakers-checked.log`. The log's first two lines (07:54–07:55) predate this run.
**Spend:** 3 meetings (1:38, 2:06, 1:24) and 4 summaries: 3 automatic and 1 Regenerate.

## Verdict

| Change | Result |
|---|---|
| 1. "Me" live | **Passes, with one miss.** Meetings 2 and 3 relabelled my lines live, including lines from a mixed label. In meeting 1, one 2.6 s sentence of mine stayed "Speaker 5". |
| 2. Name follows voice | **Passes for all three "Check" cases** (shared voice, too short, own voice) and for moving another voice's lines out. The after-meeting move to "Me" worked in meeting 3 (`user found: true`). One misplacement: see meeting 1. |
| 3. No stray speakers | **Passes.** No leftover "Speaker N" holds only "Mhm", "Ja" or similar. |
| 4. Regenerate summary | **Passes.** |

## 1. "Me" while the meeting runs
- **Meeting 1** (screens 03, 04, 07): my "Good morning. I think the second week of January…" first showed "Speaker 2". It became **"Me"** a few seconds later. "That is fine for me." and "Great, then we are done." also showed "Me". **Miss:** "I will book the crane at the yard for Saturday morning." (about 2.6 s) arrived as **"Speaker 5"** and stayed there. The log has no profile check for label 5. Speaker 5 later also held half of a Rishi sentence ("propeller shaft when the boat is out of the water.").
- **Meeting 2** (screens 15, 16): live, Eddy's "Speaker 1" first absorbed my "MHM." and "Ja." into his paragraph. Once my long sentence arrived, the view split them out: "MHM." → **Me**, "Ja. A heavier cloth sounds right…" → **Me**. **Matches** ("holds even when the live transcript first lumped you … under one label").
- **Meeting 3** (screens 24, 26): my short "Ja, gut." and "I will email them today." showed "Speaker 2". These are under 2 s, so this is expected. My 4 s sentence went straight to **"Me"** (similarity 0.85).
- No swapping labels between people in any meeting.

## 2. A name follows the voice
- **Rename field:** live and after the meeting, "Who is this?" opens with the current name **fully selected** (screens 05, 11). The hint reads "Giving two speakers the same name merges them." **Matches.**
- **Meeting 1, other voice moved out:** live, "Speaker 1" held Samantha's opening line and the second half of Rishi's sentence. I renamed it "rishi" **from Rishi's line** (screen 06). After processing (screen 09):
  - Samantha's line moved to a new **"Speaker 6"**.
  - "rishi" kept only Rishi's line.
  - A note appeared: **"Check rishi: the voice it was named at sounds like another named speaker's."**

  This **matches**, but processing also **joined my line "I will book the crane…" onto Samantha's line under Speaker 6**. The summary then gave "Speaker 6: Book the crane at the yard for Saturday morning." That is my action (screen 10). Log: `2 voices … 1 new people, user found: false (v0 system, v1 system)`. This is the known VM limit, but the result is a confident wrong attribution with no note on it.
- **Meeting 2, too short** (screens 19, 20): I renamed "Speaker 3" to "karen" from her 0.24 s "Yes.". After the meeting the note read **"Check karen: the line it was named on is too short to tell the voice."** Her lines kept the name. **Matches.**
- **Meeting 2, shared voice:** I renamed Speaker 1 to "eddy" from his first line. My 1.2 s "Okay, that works." had landed under that label, and it stayed under "eddy" after processing. The note **"Check eddy: the voice it was named at sounds like another named speaker's."** covers it (`user found: false`). **Matches** the "can't tell → note" rule.
- **Meeting 3, own voice** (screens 25, 27): live, I named "Speaker 2" (my two short lines) "tessa" **from my own line**. After processing (`user found: true`), both lines moved to **Me**. The note read **"Check tessa: it was named on a line in your own voice."** **Matches.** Friction: "tessa" is left with no lines at all, so the note names a speaker the transcript doesn't show. Tessa's real line sits under "Speaker 1" with Moira's (2 voices found; likely the VM).

## 3. No stray speakers after processing
- Meeting 1 ended with Me, rishi, Speaker 4, 5, 6. Speaker 5 holds a real half-sentence, not a filler word.
- Meeting 2 ended with eddy, Me, karen. "MHM.", "Ja." and "Thanks, bye." are all under **Me**.
- Meeting 3 ended with Speaker 1 and Me.
- No "Speaker N" holds only "Mhm"/"Ja". **Matches.**

## 4. Summary regenerate
- Every summary shows a **Regenerate** action (screens 10, 22, 28).
- After I merged "Speaker 4" into "rishi" (same name; lines joined to "I can bring the trailer, but only on the weekend of the 11th.", screen 12), the Summary tab showed **"Speakers changed since this summary."** with **Regenerate** beside it (screen 13). It did not regenerate by itself.
- Regenerate removed the note and produced a new summary (screen 14). **Matches.**
- Friction: before regenerating, the stale summary already showed the new names in place. It read "The line was split between rishi and "rishi"", which is confusing.

## Friction
- Meeting 1: Rishi's single sentences were cut across labels (Speaker 4 / Speaker 1, Speaker 4 / Speaker 5). Processing did not reunite them. The summary hedges: "Speaker 4 or Speaker 5: Check the propeller shaft… the owner is unclear."
- The "sounds like another named speaker's" note doesn't say which speaker, so I couldn't tell what to check.
- A label named from your own line can end up empty but still named in a note (meeting 3).
- Transcript scrolling via VNC wheel did not work. I read the last lines from `segments.jsonl` instead.

## Gaps
- The post-meeting move of my lines to "Me" worked only in meeting 3. Meetings 1 and 2 logged `user found: false` (known VM limit), so I couldn't check it with a named mixed label there.
- My short "Ja." in meeting 1 never reached the transcript. One SSH call failed ("Too many authentication failures"), so it may never have played. Not a product finding.
- No real Mac or real remote call: the VM self-voice leak and engine-similar voices (Tessa/Moira merged) limit the after-meeting voice separation.
- I didn't test renaming on older meetings or from the iPhone.

## Cleanup
Legato quit via `ctl terminate`. Ran `reset.sh --me` (meetings: 0, Daniel profile kept). No windows were opened besides Legato's. Edge was left untouched. The VM is still running.
