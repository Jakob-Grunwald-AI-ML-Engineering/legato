# Dictation and Magic on Mac

Start dictation with your usual shortcut. The activity opens near the original caret, focused field, or editor window depending on what the app exposes. The draft grows with your speech and scrolls when it reaches the edge of the display.

- **Clean as I speak** (on by default, **Settings → Dictation**): the draft tidies itself as you pause. Words being cleaned shimmer until their pass lands; each pass shows as soon as it lands. Nothing is inserted on its own. Off: the draft stays as heard until Magic.
- **Microphone** pauses or resumes dictation. The filled red microphone shows that Legato is listening. Pausing never inserts; the draft stays (and its last words are cleaned).
- **Magic** cleans the whole draft once more when you click it or tap your Magic shortcut (Right ⌘ by default); all of it shimmers until the result lands. Click the waveform beside Magic or hold the same shortcut to speak an instruction such as “make this shorter.” Click the stop icon or release the held shortcut to apply it. Both start from the words as heard, not from a background pass.
- **Insert** (→) sends exactly the draft as shown to the focused editor’s current caret or selection and closes the activity. Short drafts can type in and longer drafts paste in one go. If text is missing from the editor, copy the draft from **History**. Password drafts are private and do not appear in History.
- **Discard** (←) clears the draft and closes the activity. **Undo Discard** is briefly available from the Legato menu bar icon.

**Settings → Dictation** also holds the one **Cleanup model** (Haiku, Sonnet or Opus; it cleans as you speak, runs Magic and follows instructions) and your **Personal instructions**, which every Claude cleanup follows. Change these bindings in **Settings → Shortcut**, where **Press** sets how the dictation shortcut works: tap or hold (default), tap to start and stop, or hold to talk. Each activity action shows its current shortcut. The activity owns its shortcuts while interactive and releases them on dismissal.

## Internal offline verification

For credential-free Mac testing, launch an internal Debug build with `-LegatoOfflineFixture YES -LegatoDataRoot /absolute/scratch/path` and a separate `LEGATO_MAC_ROOT`. Use the [internal harness](../scripts/device/README.md) to supply synthetic speech through `dictation-debug-tail` and `dictation-debug-line`. End a take with `dictation-debug-stop`.

Use `composer-state` to inspect the staged draft. The bridge actions `composer-magic`, `composer-insert`, `composer-discard` and `composer-undo-discard` operate on that draft. Exercise the actual controls in the running app to verify keyboard routing, focus, positioning and field delivery. An isolated Mac guest lets you exercise system-wide shortcuts without triggering another running copy of Legato.
