---
name: tandem
description: Edit Mike's videos in Tandem, his Mac video editor, through the `tandem` command. Use when a video folder has a .tandem project, or when asked to cut, trim, tighten, place B-roll, add titles, section cards, transitions, captions, stickers, music or sound effects, look at frames, render a review clip, check an edit, do Mike's comments on the timeline, or export a video in Tandem.
---

# Tandem

Tandem is Mike's video editor, built for working in turns with an agent:
you edit the project through the `tandem` command, Mike reviews in the
app, and the timeline shows him exactly what you changed. The guide's
entry point is `docs/AGENTS.md` in the Tandem repo
(`~/dev/me/tandem/docs/AGENTS.md` on Mike's Mac): how editing works, the
command index, and a table of recipes and topics in `docs/agents/` (B-roll,
titles, cards, shorts, captions, sound, review and more). `tandem help
<command>` gives a command's options, and `tandem help <edit command>`
(like `tandem help addTransition`) an edit command's arguments and example.
Read the parts you need before editing.

## Setup

- Run commands from the video folder, or pass `--project <file.tandem>`
  when it holds more than one project.
- `export TANDEM_AUTHOR=claude` (or `--author claude`) so your edits are
  credited to you in the app.

## The loop

Before you change anything, run `tandem status`. If it shows "waiting for
Mike's review: N", stop there, change nothing, and ask him: "There are
still N unreviewed changes in Tandem. Are you sure you want me to
continue?" Carry on only once he says yes. He reviews a round before
asking for the next, and new edits on top of unreviewed ones mix the two
rounds up.

1. **Read.** `tandem status`, `tandem timeline --summary`, then
   `tandem timeline --from 1:20 --to 1:40` for detail. `tandem transcript`
   and `tandem search "<phrase>"` find what's said where. `tandem clips
   --track B-roll --from 1:20 --to 1:40` (or `--media <file>`, `--ids`)
   gives clip IDs; don't dump `timeline --json` to look them up. Tandem
   transcribes camera takes and the voice by itself; for anything else with
   sound (generated B-roll checked for made-up speech, a sound effect or
   music take), `tandem transcribe <id or path>` makes one on-device and,
   with the app closed, waits and prints the word count ("no speech" is an
   answer). Then `tandem transcript <id>`. Background work (transcripts,
   mattes, proxies) is waited for with `tandem wait transcript` (or
   `matte`, `proxy`, plain `tandem wait` for every job), which makes it
   itself when the app is closed. Plain `tandem wait` also makes every
   transcript nothing has made yet (minutes for an hour-long take), so after
   adding a few files wait on them with `--media`, or not at all, and don't
   pipe a wait through `tail`: its progress lines are how you tell it's
   working. Never start `tandem serve` just to get a
   transcript, and never poll `tandem media` or `tandem status` in a sleep
   loop. Only if Tandem's transcript can't do it (a language its
   engines don't support), local Whisper runs offline:
   `taskpolicy -b mlx_whisper --model mlx-community/whisper-large-v3-turbo --language <code> --word-timestamps True -o "$TMPDIR" <file>`
   (one short file per call, a long recording on Tinker Desk; on long recordings with silences add
   `--condition-on-previous-text False`, or it loops one phrase through
   the quiet).
2. **Edit in labelled batches.** `tandem apply '{"label": "B-roll over the
   config file", "commands": [...]}'` makes one undo step, which Mike reads
   by its label. Pass `--expect <revision>` from the read you based the
   edit on (`tandem status --revision` prints just the number), not one
   taken right before applying, so you never edit over his changes. Tandem
   finding new media doesn't make it stale. On a stale revision, read
   again. Try big batches with `--dry-run` first. Name tracks by name
   (`"trackID": "Music"`) rather than looking up IDs, and give one
   `updateClip` patch to many clips with `clipIDs`. The `--json` shapes are
   in docs/agents/json-output.md.
   For a job that touches many things at once (every caption, every push),
   write a short script against the SDK in the Tandem repo's
   `sdk/` folder instead of hand-building JSON or throwaway Python:
   `~/.bun/bin/bun ~/dev/me/tandem/sdk/run.ts "<name>.tandem" script.ts`
   (or `-e '<code>'`). `t.project()` finds clips, transitions and captions,
   `t.edit(label, commands)` dry-runs then applies one labelled batch against
   the revision you read, and it prints only what the script returns.
   `sdk/README.md` has the API and `sdk/examples/` the caption fix, swooshes
   on pushes and music swells. Small edits are still quicker with
   `tandem apply`.
3. **Look.** `tandem frame <time> -o frame.png` for a still,
   `tandem frames <t1> <t2> ...` (or `--every 5 --from T --to T`) for
   several on one labelled contact sheet, never `frame` in a loop stitched
   with ffmpeg,
   `tandem clip <start> <end>` for a 720p review MP4. Look at what you
   changed instead of trusting the numbers.
   For sound, measure with Tandem, not ffmpeg on a review clip:
   `tandem loudness --from T --to T` prints the mix's momentary and
   short-term loudness every step (`--tracks Music` for one track,
   `--step 0.2` for finer rows), `tandem clip T T --tracks Music
   --audio-only` renders a stem to listen to, and `tandem assets show
   <id>` gives an asset's prompt, licence, loudness and file instead of
   its `meta.json`. If Mike says a gain change plays late or not at all,
   believe him and run `tandem loudness --from T --to T --gains`: it
   checks the render against the gain lanes and says by how much a change
   lands late.
4. **Check.** `tandem check --changed` before you hand back (Tandem
   enforces it: `tandem handback` refuses until a rendering check, and
   `check --changed --cuts --listen` if you cut the take, ran since your
   last edit and every problem and note they left is fixed or answered,
   and says what to run). It renders
   what you changed and finds black frames, flickers, green screen that
   didn't key, white blocks and double jumps (B-roll a few frames off a
   camera cut). A flicker it can fix (a frame jumping in a screen
   recording) comes with a `holdFrame`, and a double jump with the
   `updateClip` that runs the shot out to the cut, in the `tandem apply` on
   its last line. Fix every problem it reports. If you cut the take, also
   run `tandem check --changed --cuts` and the listen check for words
   clipped at the cuts, and judge its cut findings by ear rather than
   applying them blind (see "How Mike likes a take cut"). Its notes are
   judgement calls, but go through each one:
   - soft zooms;
   - dead air: 0.8 s or more of a still picture with nothing said and no
     sound effect or music swell. Cut it, or keep it only if the pause
     earns it (see "Longer gaps where they earn it");
   - page changes with no transition: the screen recording turns to a new
     page and nothing covers it. Push it if it's a page in an explainer or
     slides (see "Page changes in an explainer or slides"); a demo button
     that redraws the page can show up too;
   - low frame rates: the screen recording moving at a few frames a second
     (macOS recorded it slowly). Cover it with the camera full screen, as
     Mike did in the Tandem video, or B-roll, or cut it.
   - talk cut: whole sentences of what he says that a cut took out of the
     take (retakes, false starts, redos and fragments aren't counted), most
     of all his opening lines. It quotes them at the join. Put them back
     unless it really is a mistake; if you cut a point for length, say so in
     the hand-back so he can undo it (see "Live demos: cut the mistakes, not
     the material").
   - little or no B-roll: under a quarter of the time he's on camera full
     screen has anything over it (his finished edits cover 35 to 85%). The
     first hand-back has B-roll in: show what he names as he says it, using
     the bare stretches it quotes.
   - mid-sentence pause: half a second or more in the middle of a
     sentence or after a comma. It goes by the words, not just Bark's full
     stops ("using. | The latest" counts). Read it in context, then run the
     `tighten --filmora --kinds` it gives, with the pause's kind set to
     `mid` (see "Pauses by kind").
   - long pause: a pause whose silence (voice to voice, a breath or a low
     bump counting as silence) is past what Mike trims for its kind, from
     his own trims (`tandem pauses --taste`). Run the `tighten` it gives,
     which takes it to what he leaves; keep one only for a beat something
     on screen needs, with `--reason`.
   - PiP that isn't his usual: a camera clip shown small that isn't
     `pipRight`/`pipLeft` with the cutout on. Apply the layout it gives; if
     the matte isn't made yet, wait for it rather than framing his face.
   - bare claim: a line from `tandem claims` said with only his face on
     screen and no `skip` answer. Show it as he says it, or answer it in
     the claims file (see "Proof on screen for every claim").
   - outro stings and wipe: an ask for comments or likes with no `Comment
     below` / `Like and subscribe` segment, or no wipe into the sign-off.
     Run the `tandem segments insert` it gives.

   Fix each note or give the reason it stays when you hand back
   (`--reason "deadAir 3:56 the build animation plays here"`); the
   hand-back lists any you haven't. A problem you've looked at or
   listened to and found a false alarm takes a `--reason` too, saying
   what you saw (`--reason "whiteBlock 1:08.3 an empty ad slot on the real
   page"`); tell Mike which in your message. Don't use `--unchecked` for
   those: it says the checks didn't run.
5. **Hand back.** Open the project in the app for Mike with
   `open "<video folder>/<name>.tandem"` (skip it if `tandem status` says
   the app already has it open), rather than asking him to open it.
   Before handing back, `tandem status` must say `open in: the Tandem
   app`: `open in: nothing else` a few seconds after opening it means the
   app couldn't open it (its alert, or a warning in `tandem status`, says
   why; an app older than the installed build is restarted with `tandem
   quit-app` when none of his projects are open in it). Then
   `tandem handback` with the two to five places he should look at first:
   a stretch of a sweeping change that stands for the rest (one angle pass
   on the Nipunn interview touched 118 clips), the new shot, the thing you
   weren't sure about, each with a few words on what's there (40
   characters at most) and one short line of `note` for the trade-off or
   what to listen for (80 at most; he reads the card at a glance while the
   stretch plays, so the command refuses longer); `question: true` when
   you want his answer, which he leaves as a comment there. Tandem walks him through
   them before the rest of your highlighted changes, so he doesn't read
   times out of the chat. Then tell him in a few lines what you changed
   and why, and that Tandem will walk him through the things to check,
   keeping the chat for what needs a decision. Your edits stay highlighted
   on his timeline until he plays through them or marks them reviewed;
   that's his to do. Next round, `tandem handback` alone says which he
   didn't get to, with any comment he left beside one. If the checks
   truly can't run, `--unchecked "<why>"` hands back anyway; say so to
   Mike.

## Mike's comments

While he reviews, Mike leaves comments at moments on the timeline ("cut
the umm here"). When he asks you to look at them, `tandem comments` lists
each one's ID, time and words, with what's said and playing there. Do
each, label the edit with what you did, and put
`{"removeMarker": {"markerID": "<id>"}}` in the same batch so the comment
goes with the fix (or `tandem comments resolve <id>` after). Comments move
with ripple edits, so list them again after one. Leave any you couldn't
do, and say why when you hand back.

Plan the rounds so his watches count: the first hand-back has everything
in, the cut plus B-roll, sound effects and music, never a dialogue-only cut
first. Mike, 2 Nov 2026: "I've gotten more confidence with this tandem
process so we can kind of like get to a later stage quicker." That replaces
the two-stage cut-then-everything plan; Build Your Own Convex took three
comment rounds plus separate listens for the sound effects and the music.

## What Mike changed

Note the revision you hand back at (`tandem status --revision`). Next
round, `tandem diff --since <that revision>` lists what changed since,
clip by clip, grouped by edit with who made it (Mike's edits are by
`user`) and the times and tracks of each. `tandem history` says where
each edit was too, and both last across app restarts. `--since` also
takes an export (`exports/v3.mp4`, read from the `.mp4.tandem` snapshot
beside it) or a backup in `.tandem/backups`. Never diff `timeline --json`
against snapshots in Python.

To bring back clips Mike took out or an earlier round he wants again,
`tandem restore --from <revision or export> --clips <ids>` (or
`--from-time 2:00 --to-time 3:30 --track B-roll`). It's a dry run until
`--apply`, then one labelled undo step. It restores clips only, not
transitions, media or markers.

## How Mike likes a take cut

- **Cut the pauses with `tandem tighten --filmora --kinds <file>`,** not
  a script of your own and not `--mike`. It finds pauses by volume, as his
  old Filmora silence detection did (under -35 dB, and quiet above 4 kHz so
  a soft final "s" is still a word and a breath is pause, for 0.3 s or
  more), then cuts each to a total gap by its kind (see "Pauses by kind").
  The dry run writes every pause to the file with about eight words either
  side and a guess; read each one, ignoring Bark's punctuation, set its
  `kind`, then run it again with `--apply`, which refuses while any kind is
  empty. It judges each join as `check --cuts` would and leaves out a cut
  that can't be made clean (listed in the plan). Then `check --cuts`. What
  it keeps is anything loud enough, so a
  stray "um", "so" or click stays: run `tandem cut --fillers` first, and
  cut the rest with `tandem cut`. `--mike` (by the transcript's
  punctuation) is only for when he asks for it.
- **Never place an edge from transcript times,** with or without a margin.
  Mike heard Ian "cut off" 10 times over 4 review rounds on the whiteboard
  interview: "it's quite a common problem that we seem to get wrong,
  correctly placing the cut points" (2026-10-22). Word times are 30 to
  200 ms off the sound, sometimes more: "processed" started 0.2 s early, so
  an edge on it cut off "pro". Don't snap to the quietest point near a
  word's end either: the closure before a final "t" or "k" is a silence
  inside the word, so "extract" became "extrac" and "takes" became "ta".
  A final "s" hardly registers below 4 kHz, so look above it too. And a
  clean-sounding cut in the short gap before a sentence's last word drops
  that word whole: "a couple lies about [time.]" on the Ian cold open.
  A filler taken out of running speech ("do that [because of] to keep")
  leaves no pause at all, so the kept word is chopped mid-sound.
- **Cut with `tandem cut`,** not `cutRanges` built from `search` times.
  `tandem cut "<phrase>"` (or `--range <start>-<end>` for a rough cut,
  `--at` for a phrase said twice) puts both edges of each cut in a real
  pause found in the audio and leaves in a filler with no pause round it,
  which is what sounded right on the Ian video. `--fillers` does that for
  every "um" and "uh" in the transcript (`--from`/`--to`, `--protect`).
  Long false starts are cut
  pause to pause anyway. Dry run first, then `--apply`; it's one undo step.
  Keep `cutRanges` for exact cuts you've checked yourself.
- **Then check every join three ways,** after every batch and across the
  whole timeline, not just the joins you touched. In round 3 Mike still
  found two cut-offs, both at edges placed from transcript times and never
  re-checked. No one check is enough alone.
  - `tandem check --cuts` (with `--changed` or `--from`/`--to`) reads the
    take's own sound either side of every cut. Use it rather than an
    energy script of your own (agents wrote one about 15 times).
  - `tandem check --cuts --listen` renders the voice across each join,
    transcribes it, and flags a kept word at the join that isn't heard or
    is cut short, or a piece of a cut word left in. It replaces the
    hand-rolled Whisper listen, which caught the "pro" cut off "processed"
    that every level check passed.
  - Then read every join's take/heard pair in its output, not just the
    problems, for a sentence that no longer says what he said, and
    `tandem clip` around anything that reads wrong. "a little bit [okay]
    that" passes both the levels and the listen: only reading catches it.
    After Mike signed off the Ian video, reading the joins found six more
    cut-offs ("in the recent | point" for "recent past", a lost "It's", a
    stray "do", "the", "this" and "okay"), and the listen found a seventh
    ("about the re- |" for "requests").
- **When Whisper drops an edge word, the edge is wrong.** Whisper fills in
  a partly cut word, so a word missing entirely is mostly gone. On the Ian
  cold open it dropped "time." from "a couple lies about time."; the agent
  overruled it from the waveform, and Mike: "again its cut off here, Ian
  doesnt say what there are a couple of lies about" (2026-10-22). The cut
  sat in the 55 ms gap just before "time", so all of it went. Move the
  edge until the word comes back.
- **Still confirm `check --cuts` with a listen.** Since 22 Oct 2026 it
  uses the transcript's word times to tell a short gap between words from
  a dip inside one (9 of the Ian video's 290 approved joins flagged, down
  from 25). Its fixes move outward first and never drop a kept word, and
  it flags a dropped first or last word, a fragment of a cut word, and a
  word cut with the filler it runs into ("you have [this, like]"). Its word
  times can still be off (Bark put a 45 ms gap between "problem." and
  "There's" inside "There"), so run `check --cuts --listen`, read every
  join's take/heard pair as above, and `tandem clip` around anything it
  flags or that reads wrong before you act on it.
- **Fixes, in order:** move the edge into a real pause nearby (70 ms or
  more, found in the audio), or into the gap between words just before the
  next cut word, even under 70 ms; put back a removed filler of 2 s or less,
  since a natural "um" beats a chopped word; cut a long false start pause
  to pause, even if a word of the restart comes back; a 50 to 80 ms fade
  only as a last resort.
- **Restored words must finish the thought.** "but it does, you know..."
  put back on its own sounded like Ian being cut off.
- **The raw-mic floor rule is a minimum, not proof.** On the raw mic (not
  the voice-isolated mix, whose near-digital silence breaks it), the kept
  audio must sit within about 9 dB of the room's quiet level (the 8th
  percentile over ±3 s) for 40 ms before each out-point and 40 ms after
  each in-point, and no in-point may open on a 15 to 20 ms blip of the cut
  word's tail. The "time." cut passed it: it sat in the gap before the
  word, and the word went missing whole.
- **Pauses by kind,** speech end to speech start, a breath counted as
  pause:
  - **mid** (inside a phrase): 0.12 s. It "should just sound like there
    was no pause".
  - **clause** (a comma, before and/but/so/because/which/if, a list item):
    0.2 s.
  - **sentence** (the next sentence in the same train of thought): 0.4 s.
  - **topic** (a new topic or paragraph): 0.8 s, Filmora's 0.4 s buffer
    each side.
  - **keep** (deliberate: a scripted beat, a demo action on screen,
    "an intentional long pause where I'm showing something on the
    screen"): left alone.

  How it got here, all 12 Nov 2026: he picked Filmora's own method by ear
  over the transcript rules ("the way that I had it in Filmora before ...
  was perfect"). Its 0.8 s everywhere then drew 7 comments on the Convex
  Auth v2 cut: 5 mid-sentence ("don't forget mid sentence no big pause")
  and 2 between sentences at 0.59 and 0.77 s ("longer than needed pause
  here between sentences"). So 0.8 s is only for a change of topic. His
  own trims on the Threadbear launch landed at 0.1, 0.18 and 0.35 s. Bark
  writes a full stop wherever he pauses ("from scratch using. The
  latest", "call this. functions", "halfway through. You don't end up",
  "old convex v one. And now with this convex v2,"), so the kind is read
  from the words, never the punctuation. `tandem cut` leaves a sentence's
  0.4 s across a retake's join.

  These are the starting point; his own trims now set them. Tandem reads
  every pause he trims himself out of each project's history into his
  pause taste (each `tandem check` does, and `tandem pauses --learn`), and
  `tandem pauses --taste` says what he leaves for each kind and from how
  long `check` calls one long. Use those lengths over the ones above when
  they're learned. Judge a pause by `tandem pauses`' "heard as ... of
  silence", which runs voice to voice with breaths and low bumps in it,
  as he hears it (19 Nov 2026: two 0.8 s gaps had read 0.2 s by sound).
- **The kept pause sits on the clip going out. The clip coming in starts
  a frame or two before he speaks.** Mike, Let's Build It technical, 13 Nov
  2026: "you don't start the next clip soon enough. So you end up with like
  my gormless face on screen for like a couple of hundred milliseconds...
  it should start the next clip like one frame or two frames before the
  speech starts... add that extra time onto the end of the previous clip...
  always kind of favor cutting the clip you're transitioning into shorter
  at the start". `tighten` and `cut` now do this themselves: every join
  keeps its pause after the word before and `--lead` (0.05 s) before the
  word after, read from the take's sound (a breath is pause). For an edit
  cut before that (13 Nov 2026) or by hand, `tandem tighten --lead-only`
  (dry run, then `--apply`) rolls every join of the take the same way:
  the clip going out grows only through quiet, joins under a wipe or card
  are left alone, and any roll `check --cuts` would flag is left out.
  Then `check --quick` (B-roll edges follow the moved cuts) and
  `check --cuts --listen`. `tandem check` notes any join still showing
  his face more than 0.1 s before he speaks (`faceWaits`).
- **A fumble with no pause round it still gets cut, by hand.** `tandem cut`
  leaves in a restart that runs straight into the next word, and reporting
  "can't be cut cleanly" got three of them back as comments ("I kind of
  like fumble my words a little bit here. Can you just tidy up"). A restart
  repeats a sound, so cut from that sound's first onset to its second:
  "into the [code, which actu- uh the] coder model" goes from the /k/
  closure before "code" to the one before "coder"; "talking [to him being
  able to play it.] To him or her" from the /t/ closure after "talking" to
  just before the second "To". Find the closures in the take's sound at
  10 ms (a stop's closure is 50 to 80 ms of near silence before its
  burst), `rippleDeleteRange` between them, then read what the listen
  check hears across the join. When he corrects himself, the corrected
  version is the one that stays. A repeated phrase is a retake: cut the
  first ("and a lot of that time it a lot | a lot of the time that
  happened"). `lets-build-it-technical/.work/edit/aud.py` has the helpers.
- **Throat clears and coughs go.** They sit alone between two silences, so
  `tighten` keeps them as sound (its plan lists them as pauses it left
  alone). Find the lone bump (lower and duller than a word) and cut it with
  the silence round it down to the pause's kind.
- **Longer gaps where they earn it:** the end of a paragraph, letting a
  point land, or while something animates on screen (a build finishing, a
  result appearing, a diagram moving). Never cut a pause while a demo
  animation plays, even if he isn't talking. But cut silent holds where
  nothing meaningful happens: clicking around, flicking between pages, the
  Dock popping up, him looking blank before the next section. He flagged
  about 15 of those 1 to 3 s holds as "awkward silence" in Build Your Own
  Convex. Look at the frames: a mean frame difference can't tell an
  animation from a click or a page flick. `tandem check` notes the still,
  silent ones as dead air: Mike only caught one at 3:56 on his final watch,
  and it cost a 13.7 GB re-export. One exception: a celebration line
  ("Congratulations, party time") cuts straight on, even over confetti; he
  doesn't want to sit there silently smiling.
- **A "beat" is about 0.3 s, and even a pause he asked for is about 1 s.**
  On the Examples Page (19 Nov 2026) I kept the dead-air notes as comic
  beats; he cut them himself: a 0.81 s hold after "Savages, right?" down to
  about 0.28 s, and a 2.7 s eye-shift pause (his own editor's note asked
  for an "extended pause") down to about 1.2 s. Don't answer a dead-air
  note with "the pause earns it" unless something moves on screen; trim it
  to those lengths. Judge gaps by `tandem pauses`' "heard as ... of
  silence" (voice to voice); before 19 Nov 2026 its figure ran sound to
  sound and called two 0.8 s gaps (a sentence running on, "...engineering
  land. | Over the past year or so") "heard as 0.2 s" because of a low
  bump in them, and he flagged both as "awkward silence" ("I have to keep
  telling you about these silences"). He also hears a 0.2 s mid-phrase
  hitch ("for that | framework"): cut it to the 0.12 s mid gap.
- **Keep a pause that carries a gesture.** Before cutting a pause, look at
  his face in it: a shrug, a raised eyebrow, a look to camera. "You can
  probably get rid of the cut here, because the nuance of my shrug here is
  what I wanted to show" (Examples Page, the 0.57 s before "good job,
  Cheffy").
- **No clips under 2 s,** where all it takes is putting back a pause of a
  second or less between sentences. Never bring back a thinking pause or a
  long silence to do it. `tighten --filmora --min-clip 2` does this,
  putting back only a sentence or topic pause. It's off by default: with
  mid-sentence pauses closed, most clips are short phrases, and on the Auth
  v2 take it put back 34 sentence pauses, the long gaps he'd just flagged.
  Use it on a long stretch with him full screen and nothing over it.
  Filmora had no minimum clip length, only Volume Threshold, Minimum
  Duration (the shortest silence it cuts) and Softening Buffer; this rule
  is Mike's own, from Build Your Own Convex.
- **The ending:** run on about 4 s after the sign-off, with a 3 s fade to
  black that starts about a second after it, and fade the music out with
  it. A 2 s fade at the end of a 5 s run-on "can probably start to fade
  out a bit sooner" (Muse Wonder, 2026-10-13). Run on with the real
  footage: a freeze of his last frame "looks weird" (What I Need video,
  2026-10-09).
- **Mid-sentence pauses:** the `mid` and `clause` kinds close them (see
  "Pauses by kind"). History worth keeping: closing every gap of 0.2 s or
  more on Build Your Own Convex made 818 cuts in 38 minutes and the
  picture jumped about (2026-10-05), so pauses under 0.3 s are left as he
  said them. On the Threadbear launch
  (a screen demo, 2026-11-03) he still made dozens of 0.2 to 0.5 s
  mid-sentence trims himself: "I thought you had all these fixed". Leave
  his own joins, the card gaps, the prompter-read cold open and his
  sign-off beat alone (`keep`), and never plan across a word a cut has
  half removed. `check --cuts` may flag new joins: apply its
  trim-to-pause fixes, but its put-back fixes undo the cut, so only take
  those where the clip's edge sits under 15 dB below speech and let
  `--listen` judge the rest.
- **Live demos: keep the playback.** When Mike plays the timeline back to
  show the viewer ("let's have a look", "let's listen"), keep that stretch
  even though he's silent: "When I'm explicitly telling the user I'm
  playing something back, don't cut it out just because I'm silent"
  (Tandem video, 2026-10-16; he flagged eight of them). The screen
  recording's system audio track shows it: a cut stretch with Tandem's
  sound in it was playback. Put that audio on its own track under him.
- **Live demos: cut the mistakes, not the material.** Remove silences,
  retakes, false starts and off-camera chat, but keep every point he makes,
  asides and pontificating included, even if it runs long. He trims for
  length himself: "you cut too much stuff out... If there's any section
  that I think that we should cut out, maybe I'll cut it out myself"
  (2026-10-16). When he asks you not to drop anything and to mark possible
  cuts on screen instead, that's about the material too: still cut the
  silences, retakes, false starts and asides to himself ("let me just stop
  that"), and mark only points he makes (a line said twice, a tangent). On
  the Threadbear launch video the first round labelled 47 retakes and false
  starts as possible cuts, and he said: "You should definitely cut out false
  starts and silences and things like that... I meant it's like content"
  (2026-11-03).
  A length he asked for ("under a minute") doesn't change this. On the Exact
  + Convex demo for X (10 Nov 2026) I cut his opener, "I love Expo. Let's
  Build It, my vibe coding app for kids, is built on it", plus four other
  real lines to get from 1:25 to 1:12. He asked "Why have you cut out the bit
  about Let's Build It, my initial opener?" and "If it means that I overrun
  on time, doesn't matter". Cut only the mistakes, silences and asides to
  meet a length, then hand back over length with a list of which points
  would go to hit it, and let him pick. His personal reason for caring
  (the opener) is the last thing to go.
- **Live demos: when he leaves the desk,** go full screen on his camera
  from when he says he's going ("Cup of tea time") until he's back at the
  screen, and cover the time away with a time card meme, with its sound,
  rather than a sped-up fast-forward with a "100x" badge: "I don't think we
  need to do the 100x here... can you download that 'some time later'
  meme?" (Tandem video, 2026-10-17). SpongeBob's card says "A Few Moments
  Later"; its sting sat well about 2 dB above his voice. Full screen also
  hides the screen recording while he's away, where macOS only captures on
  change and it dropped to 4 to 7 fps ("why does this part... go like a
  really low frame rate?").
- **Editor's notes:** Mike says them out loud in the take ("editor's note:
  cut that bit"). Read the transcript for them before cutting, and remove
  both the note and what it points at.

## How Mike likes the rest of the edit

Project folders named below that aren't in `~/dev/convex/convex-videos/`
any more are archived on Bruce: `~/dev/convex/convex-videos/ARCHIVED.md`
says how to bring one back.

### Before the first hand-back, every time

Mike's words on the Convex Auth v2 video (12 Nov 2026), after a first cut
that missed these: "It doesn't seem like you... remember the ways that we
usually like to edit." Check each one before `tandem handback` (it
refuses until `tandem check` has run on your changes, and the check notes
bare claims, missing outro stings and wipes, an unusual PiP, long
mid-sentence pauses and faceWaits, but not the rest of this list):

- **Start the cutout matte when the project is made.** PiP is `pipRight`
  with the cutout, always. A long 4K take mattes for hours, so put one
  camera clip in `pipRight` straight after placing the take (that starts
  the job; `tandem new` reminds you), and never swap to a framed face box
  to save time: "what's going on with the picture in picture here? This is
  not our usual way". `tandem check` notes a PiP that isn't the usual.
- **A Convex wipe at every section change,** the cold open into the first
  section included, not just into and out of demos and the outro: "Can we
  have a swipe here? ... I want section swipes, particularly the outro,
  intro, etc." Except where he talks straight across the change, like a
  question answered in his next line ("do we even need the templates
  page? ... Well, when I was in San Francisco"): "I don't need like an
  artificial transition", Examples Page, 19 Nov 2026. And when he
  tightens a pause at a section change himself, the wipe gets trimmed
  with it: put it back whole, starting 0.47 s before the cut.
- **Proof on screen for every claim, including the lines he rewrote or
  ad-libbed,** not only the script's callouts: "v2 is finally here" (the
  docs or announcement), "non-beta forever" (the old beta label), "no per
  user billing like Clerk or WorkOS" (their pricing pages), "drop it into
  your next project" (the quick start). "We need to show something here",
  "justify what I'm saying". Once the take is placed and cut, run
  `tandem claims`: it lists every line that names something or makes a
  claim. Fill in each in `<name>.claims.json` (a `shot` and `link`, or
  `skip` with why), then pin `tandem claims --markdown claims.md` for
  Mike before building the B-roll. `tandem check` notes what's still bare.
- **Gags he describes on screen keep his face in shot** unless the note
  says full screen: the caveats "whiz down on the side of the screen with
  me still on the screen when I say asterisk", an overlay, not full-frame
  B-roll.
- **Every pause given its kind** in the kinds file, read from the words
  (see "Pauses by kind"). `tandem check` notes the mid-sentence pauses
  still left long, with a fix for each.

- **No face waiting to talk, no fumbles left in.** After the pause pass,
  `tandem tighten --lead-only --apply` if the edit was cut before
  13 Nov 2026 (`tandem check`'s `faceWaits` notes say so), so the
  incoming clip starts a frame or two before he speaks, and cut restarts,
  self-corrections and throat clears by hand where `tandem cut` won't (both in "How Mike likes a take cut"). Read the
  transcript once more for a phrase said twice.
- **Look at his face at full size, a few frames across the take.** On the
  Let's Build It technical video (13 Nov 2026) a yellow food mark sat at
  the corner of his mouth for the whole 16-minute take, it went out on the
  first upload, and Mike caught it afterwards. Crop his mouth and eyes at
  4K from three or four moments before the first hand-back and say what
  you see; a mark, a stray hair or something on his shirt is his call
  (reshoot, leave, or clean it up).
- **Look at every shot against its line before he does:** is it the real
  thing (his app as it is, not a drawing of it), does the example on screen
  back the claim, does anything sit still for over 2 s, does an animation
  get 3 s to be read after it lands, does B-roll end on a camera cut?

From his review comments on the Daytona and Build Your Own Convex videos
(October 2026). The reasons matter more than the numbers.

- **Sync first.** His webcam picture lags his USB mic, so lips and voice
  drift apart (it spoiled the first Daytona upload and the ESLint video). A
  clap test on 2026-10-02 measured about 75 ms (±20 ms). Tandem fixes it
  per file: a camera take's `pictureDelay` makes every clip of it show its
  picture that much later, everywhere, while the sound and cuts stay put.
  Record It takes the lag out as it records (from 2026-10-03; Tandem shows
  those takes "in sync as recorded" and leaves them alone), and older camera
  takes get Tandem's default (0.08 s on his Mac). `tandem sync` shows each
  file's delay; `tandem sync 0.08` sets it on a project made before the
  default. Never slip clips by hand as well, or the delay
  doubles: undo old hand slips (Daytona's +0.09 s) before using it. Don't
  chase exact: the webcam only gives about 22.5 real frames a second (it
  repeats 3 of every 12), so sync wobbles by up to 30 ms whatever you pick.
  Delays land on whole frames of a file with a steady frame rate, and
  `tandem sync` says where.
- **Measure it, on anything filmed: `tandem sync --check`.** Mike spotted the
  James interview's RED wide 55-59 ms out after `tandem sync` had matched its
  sound at confidence 54-59: sound-matching can't see a far camera mic or a
  camera's own offset. The check reads mouths against the voice on a sample of
  each camera file and gives the `tandem sync <delay> --media <id>` fix for any
  clearly a frame or more out; "unclear" means give it a stretch where one
  person talks with `--from` and `--to`. Trust it for that, not for milliseconds. Run the fix it
  prints rather than typing the measured lag. Run it once at the start of an edit;
  `tandem sync <files>` already runs it on the take afterwards.
- **Edits can break sync too.** On the Ian video one `placeMedia` with
  `mode: overwrite` trimmed 60 ms off the next voice clip's head and put
  Ian's voice 60 ms early for 20 minutes. Place or insert instead, and check
  voice-to-picture sync across the whole timeline after every batch.
- **Open on his face.** The first thing on screen is Mike talking to camera,
  and B-roll comes in after his first line. Build Your Own Convex opened on
  24 s of kinetic text, a cartoon and a terminal before his face appeared,
  and a viewer with a TV and stage background said he couldn't tell whether
  the whole video would be voiceover. Mike: "next time ill make sure that I
  show my face early and not launch immediately into broll stuff" (X,
  2026-10-11). Through the first 30 seconds, when people decide whether to
  stay, cut back to him between inserts rather than chaining B-roll.
- **B-roll moves at his pace.** Whip transitions, quick cuts of his words
  and a terminal typing "blazing fast" under his calm voice felt mismatched
  on the same open. Typing in built B-roll goes at a speed you could read
  along to, and transitions stay as calm as his delivery. (Demos where speed
  is the point still play in real time, below.)
- **Before the first hand-back of a long edit, get it reviewed by fresh eyes.** Sub-agents, one per 3 to 5 minute stretch, each read the rules themselves and judge every line against the frames on screen, then you fix what they find (the brief and the steps after it: `~/dev/convex/convex-videos/tools/edit-review/BRIEF.md`). On Sammy Cam that turned "I'm not all that happy with the job" into "wow, it is so much better now... even if that takes longer, burns more tokens... it's 100% worth it" (26 Nov 2026).
- **What happens inside the shot lands on his word, too.** Edges on cuts aren't enough: on Sammy Cam the dog was still on the floor on "there's Sammy on the sofa" ("The timing is all way off here. You're not showing Sammy on the sofa when I say it", 25 Nov 2026). Slip the source so the action (a hop, a dent, a click, a highlight) lands on the word that names it, and never speed a graphic or recording up or down to fill a gap: cue each element to its word at 1.0x and cut back to his face for the rest.
- **B-roll starts and ends on sentence boundaries:** the take's cuts, or a
  real pause between words. Never 0.2 s off a cut or mid-word. If less than
  about 1.5 s of camera would show between two B-roll shots, join them. A
  quick flash back to the camera looks like a glitch. Use `holdEdges` when a
  shot runs short. The same goes for a camera cut under B-roll: a shot that
  starts just after one, or ends just before one, shows a few frames and
  jumps again, "a double jump... it's kind of a bit disorientating" (Ian
  video). Within about 0.75 s, extend the B-roll to the cut, holding its
  edge frame. Check every edge against the take's cuts after placing, not
  only against word pauses: placing by pauses alone left 11 shots 1 to 17
  frames off a cut on the batching video, and Mike caught the first 5 s in,
  "it cuts and then like a few frames later it shows the b-roll... quite
  distracting" (2026-10-27). `tandem check` (`--quick` too) now flags both
  as problems, double jumps and camera flashes, each with the `updateClip`
  that runs the shot out to the cut, in the `tandem apply` on its last line.
- **Show what he says.** When he names a thing (a dashboard table, a docs
  page, a claim someone made, a price), put the real thing on screen while
  he says it. A highlight (the $200 free credit) appears when he says it,
  not before. When he mentions a person (Jamie Turner, Convex's CEO), put
  their photo above their name's lower third. A colleague who already has a
  cartoon from an earlier video can pop in as it instead: on the component
  tree Short he asked for Nicolas from the ESLint video "in the corner...
  pop in from the side or something, And make him say hello like he did in
  the other one" (2026-10-26). Reuse the archived green-screen clips and
  voice, keyed to HEVC with alpha (`avconvert --preset
  PresetHEVCHighestQualityWithAlpha` on Tinker Desk, as it drives the
  hardware encoder; Tandem couldn't read ffmpeg's
  hevc_videotoolbox file), and land the hello in a pause in his speech. The
  build is in `component-tree-switcher/notes.md`.
- **Show what he says in a live demo too.** In his last review of the
  Tandem video, 9 comments were B-roll asks for things he named, live or on
  camera: Filmora when he first names it, then Filmora itself in use (the
  features, cutting pauses by hand), Voice Type, the YouTube comment and the
  X poll he mentions, his What I Need video, ArtCraft's own app pages, and
  the real mash-up videos: "show actually video of this, not just
  screenshots". A news article is the fallback, not the first pick. Web
  pages go in a browser window with the address showing: "make it look like
  this is actually inside a web browser... so people don't think this is
  actually Windows XP". When he says "I'll put some B-roll on after this",
  put it there. His own past demos count: the Voice Type clip came from his
  February X post.
- **One thing at a time.** A card with the wrong and the right example side
  by side was "a bit too much to read at the same time as listen to what
  I'm saying": put each up on its own as he says it (What I Need video,
  2026-10-09). Text he points at must be readable on a phone; if a real
  page's line is too small ("Mad Scientist @ convex.dev" in his X bio),
  mock that bit up bigger rather than shrinking the page.
- **Section cards: about 3.2 s.** 4 to 4.8 s felt a touch long, 2 s far too
  short. "A touch shorter" means a modest change, not the number he floats.
  To lengthen or shorten a card, open or close time only in the take's gap
  under it (`insertTime` or `rippleDeleteRange`). The cards wipe over the
  edges of speech. On an unlocked Music track, a bed spanning the inserted
  point stretches with it on its own (unlock it first if he's locked it,
  and check it did: one near the end of its file warns), but
  other clips that span it don't grow, so lengthen the card itself. Titles and subtitles have
  to make sense on their own: he swapped "Adding it" for "Setup", and
  "VIBES FIRST, THEN DATA" "doesn't really make any sense".
- **A Convex wipe without a card.** For a section change that doesn't
  need a title (into the outro on the James interview, Mike: "that kind of
  convex colours wipe that goes across"), use the library segment
  `tandem segments insert "Convex wipe" --at <cut - 0.47>`: the card's
  yellow, red and plum bands, each a frame wide, 0.93 s with the card's
  in swish (-5.4 dB). They cover the whole frame from 0.38 to 0.55 s, so
  the cut underneath goes about 0.47 s in, and the frame is clear again
  by 0.85 s: keep that clear of the next word. Source:
  `james-spicy-questions/motion-graphics/src/wipe/ConvexWipe.tsx` (60 fps,
  4K, alpha).
- **Music around cards.** The track plays through the whole card and never
  cuts out under it. A new track starts right after a card ends, at chapter
  breaks only. Swell about +14 dB in the card's speech-free middle with
  `audio.gainDB` keyframes (they set the gain outright, times are
  clip-relative), and back down before he speaks. The whimsical underscore
  is for the intro only. Give the outro its own track.
- **Music beds: one per chapter** (he loved them on Build Your Own Convex).
  Generate a test batch of three first (the cold open, a middle chapter and
  the outro) and get his OK before making the rest. Each bed starts on the
  push or cut into its chapter and fades out over 2 s at the next. Ask the
  generator for the chapter's length plus about 10%: ElevenLabs once came
  back 27 s short, fixed with a beat-matched 10-bar repeat and a 1 s
  dissolve. Level every bed to -45 LUFS, about 25 LU under his voice. Swell
  +6 dB only in pauses of 1.6 s or more with no demo sound effects, and
  +8 dB after the sign-off. Check a swell landed with
  `tandem loudness --from T --to T --tracks Music`. A chill lounge kit sat under demo sound effects
  without fighting them: Rhodes, soft pads, round bass and brushed drums at
  about 85 BPM, with no hi-hats, bells, glockenspiel or marimba.
- **Show options in the chat.** When he's picking between looks, beds or
  layouts, put the stills or preview MP4s in Threadbear's `show_options`
  window, not paths: "How do I view those? Can you just show me them in here?"
  (Ian video).
- **Re-check the music after his own edit pass.** He locks the music track
  so his cuts can't slice it, but a locked track never moves, so his ripple
  cuts leave it behind: on the Tandem video the music ran 2.5 minutes past
  the picture and card 4's swell played 2.5 minutes after the card ("why
  does the music suddenly get loud at the end here?"). After any edits that
  change timing (his or yours, with music locked), check that each card's
  swell sits under its card and the outro ends with the picture. Fix by
  unlocking, laying the beds again or moving them, and locking it again
  (mikecann/tandem#33). On an unlocked music track a ripple cut inside a
  bed now moves its gain keyframes after the cut with the timeline, so
  those swells stay on their cards (a swell inside the cut goes with it),
  and time opened inside a bed stretches it so it still ends with its card;
  `tandem check` notes any swell that's off its card all the same (Threadbear launch video: his deletes left two swells 0.44 s and
  1.4 s late before Tandem did this).
- **Linked sounds:** a card's whooshes are linked to it, so trim either with
  `"includeLinked": false` or you drag the other along.
- **On-screen text moves in and out,** in his words. A question or callout
  slides in and slides off (position keyframes), rather than popping in and
  vanishing. He liked the typewriter reveal with a typing sound. Use his
  exact words, a word or phrase at a time as he says them: "WHAT, NOT HOW"
  over "what to do next, not how to do it" "doesn't align with what I
  actually say". A cliché he's sending up gets a gag: "one weird trick"
  went up word by word with WEIRD wobbling to a wobble sound, and "game
  changer" flashed and shook to the meme DJ air horn (What I Need video,
  2026-10-09). A stadium air horn there was "really annoying": he meant the
  tongue-in-cheek hype horn. ElevenLabs only made that one when the prompt
  named it ("reggae dancehall sound system DJ airhorn sample, the famous
  MLG meme air horn") and spelled out its "ba-da-BAAAAH" rhythm and reverb
  tail; check takes with an audio model before placing one.
- **Typing gets a keyboard sound.** A message typed in an app mock-up gets
  keyboard typing from the first character to the send ("I've done that in
  the past on Filmora projects and it worked quite well"), about 13 LU
  under his voice, near the typewriter callouts' level.
- **Demos where speed is the point** play in real time, with no cuts, so
  viewers can see how fast it really is.
- **Demo sound effects land on the picture.** Snap each sound to the first
  frame its element visibly changes, within 80 ms either way. Steps replayed
  from a script's `setTimeout` drift about 6% against the recording, so time
  them from the frames, not the script. Drop duplicates under 34 ms apart
  (the same frame). Use `~/dev/convex/convex-videos/tools/explainer-sfx/` (read its README)
  rather than writing your own.
- **Page changes in an explainer or slides** push: a 0.7 s push in its
  default direction on the Screen track only, with the light swoosh
  (`"sound": {"mediaID": "<id>", "gainDB": -23.3, "offset": -0.39}`, the
  media ID from `tandem assets use elevenlabs:sfx_2ybnc2tu`; docs/agents/sound.md), so he stays put in his
  corner ("don't slide me, just slide the screen"). Pushes, not slides:
  "pushes are better than slides" (BYOC v2). It breaks the sections up
  visually. Check the page flip isn't within half the push's length of the
  cut, or a borrowed frame shows the wrong page. For a flip inside a clip,
  freeze 0.35 s either side of it (`freezeFrame` clips) and push between
  them. Find every page change from the screen recording itself, not from
  your cue list: one built from cues missed 10 on Build Your Own Convex,
  and Mike pushed them by hand. `tandem check` lists the ones with no
  transition as page change notes.
  Not in an off-the-cuff app demo: on the coordinators video (19 Nov 2026,
  him clicking between Threadbear, Capy and Codex) he had all 19 pushes
  taken out, "I don't think we need them in this video". There, app and
  thread switches cut straight; answer the page change notes with that.
  If you take pushes out after freezing either side of a flip, put the
  screen back in step with the camera clip under it, and redo any
  `holdFrame` the unfreeze undid.
- **Picture-in-picture only when he's driving the screen.** When Mike clicks
  and moves the mouse on a recording, he sits in the corner (pipRight) over
  it. When he's reading a script to camera, B-roll goes full screen on the
  B-roll track above him and the edit cuts back to him every so often: no
  corner ("What I need from you" video, 2026-10-09: "this is not a picture
  in picture video"). Give long runs of B-roll a 2 s+ cut-back to him on a
  reaction or bridging line, and tell the B-roll builder which layout it's
  for before it renders, since a corner-safe layout looks off-centre full
  screen. In the left corner (`pipLeft`) he's flipped so he faces the app,
  not off the edge: "when you move me over to the left hand side, can you
  flip me horizontally" (Batching Component, 2026-10-27). `pipLeft` does it;
  if you place him on the left by hand, set `"flipped": true` too.
  Cut back for an aside he acts out, too: "Bruce being one of the
  Mac minis in my house here" wanted his face ("it's the important things
  to focus on my face when I'm saying something like that").
- **Break up long talking-head stretches.** A 10 s opening line in the cold
  open and a 14 s run mid-video both got "break up this big long talking
  head section". Reach for a real screen that carries the example on first.
  A cartoon (`mike-cartoon-broll`) only when it adds a joke or reaction the
  words don't, like the paper avalanche on "so frustrated... so much text".
  Viewers pushed back on generic AI people and on cartoons that just fill a
  gap (October 2026); that skill has the details.
- **Screen recordings fill the frame,** for people watching on a phone:
  one static `zoomToRegion` per page, fitted to the content with a small
  margin, at most 1.5x, and no zoom changes within a page.
- **Split overlays before a ripple edit under them.** B-roll and graphics
  are follow tracks: a ripple cut under one shortens it at its tail, so
  the graphic runs late and loses its ending ("you seem to have cut off the
  end of the motion graphic", Ian video). Blade the overlay at both ends of
  the cut range first. To add time under one, blade it at the join and
  insert a freeze-frame clip (`freezeFrame: true, holdEdges: true`) for
  the added time: extending the left piece replays frames, so the graphic
  jumps back.
- **Sweep for leftovers after any batch of cuts or a rebuild.** Restoring
  cut stretches left 88 clips of 1 to 10 ms (one flickered) and some
  microsecond overlaps that made every later `apply` fail with "Clips X and
  Y overlap". List clips shorter than a frame and adjacent clips that
  overlap at all, and close them up (remove the sliver, pull the next
  clip's start back to it; mikecann/tandem#48 and #49). Fill tiny picture
  gaps, and drop fades on joins that became continuous: they dip mid-word.
- **Ask Mike before a privacy check, when the video may show something
  private.** Screen recordings of his apps, inbox, messages, dashboards,
  terminals, browser tabs or documents can show private text, and a sweep
  by eye misses it: on the Threadbear launch video four spots from earlier
  markers missed a thread's answer listing his personal and work projects,
  readable at three places, and he caught it himself ("We show the
  projects that I'm working on as well, don't we?"). For a video like
  that, run `tandem check --privacy --estimate` and ask him in your
  end-of-turn card whether to run the check: say what makes you think
  something private may show (which recordings, about where) and how long
  the estimate says it takes. A camera-only video doesn't need it, unless
  he holds something readable up to the camera (then ask about `--all`). If he
  says yes, run `tandem check --privacy` over the whole video, and again
  with `--format <id>` for each format the project exports (its warning
  names them). By default it reads every half second, the first frame of
  each change on screen and every frame of each transition, and skips what
  shows only the camera; `--every-frame` reads every frame (text shown
  under half a second) and `--all` reads the camera too (a phone or
  whiteboard on camera, a blur on camera footage). It reads original
  media as export renders it (blurs in place, so text scrolling past a
  fixed blur shows up) and flags emails, phone numbers, addresses, booking
  references, ID, money, crypto, travel, keys, "before they go public"
  notes, lists of names and QR codes, with a `redact` when its source is
  known. Transition or unknown-source findings need a frame inspection;
  missing frames or OCR errors fail the scan. Private-looking authored
  text it reads is still flagged: a matching title cannot prove that text in the
  underlying footage is safe. Look at each flag and every readableText
  note (`tandem frames` across it: the rules can't know a plan is internal
  or a quote is someone else's), show him what it found, and blur only
  what he picks: each `redact` widened to everything private round it and
  applied on its own. Don't treat an earlier "leave the blurs off for now"
  or "unblur everything" as a sign-off on what shows. Re-run it after
  blurring, until it's clean or every flag left is one he's looked at.
- **Before uploading,** watch the start of the export, where sync problems
  show first. The limiter takes about 8 dB off his voice's peaks to reach
  -14 LUFS, and he hears that as artificial, so he asked for -16 after
  Daytona: `updateSettings {"patch": {"loudnessTarget": -16}}`. Set it when
  the edit starts, not at the end: Let's Build It sat at -14 until the
  last round, where the limiter squashed 18 s of it (up to 10 dB off his
  loudest words), and -16 left 4 s. Every export preset masters to the
  project's target and says what it used.

### A hot-takes cold open

The same montage is also the X clip for an interview. On Wayne's Macaly interview (16 Nov 2026), Mike turned down
three single 50 s moments as X clips: "it needs a bit more background music and a bit faster cuts to keep it a bit
more exciting and shorter... more like a montage that we did with the other one, like the James interview". So
make six or seven 3 to 6 s bites of the spiciest lines, with the highlighter text and the swoosh pushes. When the
source is a finished edit with one angle per stretch, cut in tighter on the speaker on every punchline (crops of
the 4K frame) so each hit gets a cut. `macaly-interview/.work/scripts/montage.py` builds one with ffmpeg and the
James cold open's text component, music bed and sound effects, with no Tandem project needed.

Music for these montages: Liz found the dark electronic trailer bed (the James pick) "a bit too dramatic", and
Mike still wanted it dramatic, "but not overly". Beds that are too calm (lo-fi downtempo, indie house, boom-bap)
didn't work, and nor did a strings and hip-hop beat, a keynote synth pulse, lo-fi trap or the James bed 4 dB quieter.
He picked a documentary tension bed, the Diary of a CEO trailer sound: a ticking pulse, a sparse felt-piano motif,
sub bass and soft strings building gently, with no trailer hits, braams or drops (`elevenlabs:music_bmygjdjp`,
16 Nov 2026). Start there for the next montage, with its first soft hit on the first punchline.

The best moments cut together before the first line, to draw people in.
Plain bites butted together "isn't very exciting": "The whole point of the
montage open is supposed to have like text on the screen and you know it
kind of cuts quickly with sound effects and music and all that kind of
stuff" (Ian video, 2026-10-21). The full build is in
`convex-videos/ian-whiteboard-sept-2026/cold-open.md`.

- **Build it last,** once the rest of the video is right: "leave that
  montage until the end... focus on just getting the video right first".
- **About 30 s, six to eight bites,** alternating speakers and angles.
  The model is the editor-made open of the earlier Ian video, "What is the
  Convex WorkPool?" (youtube.com/watch?v=DQZCQ-Y1ZBM): "picked out the
  really spicy, interesting parts... quick cuts and added text over the
  top". The Ian open ran 36 s with seven bites, and he kept them all.
- **Pick the spicy bites, each a finished thought.** Place and
  listen-check every bite edge as in "How Mike likes a take cut": the last
  cut-off Mike heard on the Ian video was the end of a bite.
- **Room between bites:** 0.3 to 0.5 s of real room tone at every join.
  Butting bites about 0.1 s apart made the lines run together. Widen each
  bite into its own pauses, and where a take has none, run the picture on
  silently for 0.2 to 0.3 s.
- **A reaction beat after each punchline:** 0.5 to 0.8 s of the listener
  reacting silently (taken from while they listen), so the text can be
  read before the next bite.
- **A push with a swoosh between bites,** 0.5 s, so they read as separate
  moments: "you have like a sound effect or a swipe... to indicate that
  it's a different topic... Otherwise, you're kind of almost faking what
  the video is about" (2026-10-22). Not a coloured swipe graphic: "just do
  like a push and the kind of swipe sound". Where the shots either side
  sit on different video tracks (close-up over wide), change one angle so
  the push stays on one track.
- **Kinetic text of each punchline, in their exact words,** in Convex
  colours with the highlighter look: white bold text with a soft shadow,
  the punchline on a rough yellow felt-tip swipe (red for the "wrong"
  lines). No solid boxes behind it: he disliked dark boxes and the VS Code
  palette ("use the convex colours"). Show him a few looks as stills over
  real frames. The text has no exit fade: a matching push on Graphics
  carries it off with the picture. `motion-graphics` has the build.
- **Dramatic music:** "dramatic is best for an opening montage like this
  to make it sound exciting". Generate three or four beds and show each as
  a preview MP4 with the montage, fitted so its big moments land on cuts
  (a start offset, or whole bars repeated, with the loop length found by
  self-similarity) and its final hit on the cut into the first line. His
  pick, a dark electronic cue, sat about 8 LU under the voices, far above a
  chapter bed, with a riser into an impact on the last cut.

### A second voice: the Let's Build It announcement (with his son Josh)

A personal video for X and YouTube (October 2026): no Convex branding,
transitions or swipes. Export `youtube1080` for X and `youtube4k` for
YouTube.

- **Lift the quieter voice, not Mike.** Each of Josh's lines gets one gain
  that brings it up to Mike's level (up to +24 dB), ramping in over about
  0.35 s before and out over 0.5 s after, and stopping short of anything
  that isn't Josh (a breath, Mike's next word). Mike stays at one steady
  level: levelling his words up and down was "quite distracting". Where he
  turns from the mic to talk to Josh, lift that whole stretch by one amount
  (+6 dB), and give a phrase that trails off a further 10 dB its own extra
  lift. Keep dips on his loud words small: he took a -9 dB dip on a shouted
  "Cool!" back to about -3.
- **Check each word, not just the line.** A child's word can fade at its
  end inside a lift: the "-tion" of Josh's "question" sat 10 dB under its
  start, so Mike only heard the "Q". Pitch alone mistakes who's talking (a
  120 Hz "Yeah?" was Mike, and Josh's "Dad?" came a second before the line
  it belonged to), so check the picture and where Mike put his comment.
- **Their lines pop up as text, word by word as they say them.** One text
  clip per step holding the words so far, with the left edge fixed so the
  line grows to the right: measure each prefix's width with `tandem frame`
  in a scratch project and set each clip's x. The first step lasts the
  0.25 s pop and later ones at least 0.12 s, so merge words said faster.
  The `words` field only highlights the spoken word, so it can't do this.
  No full word captions on an announcement video: "I don't think people do
  them in announcement videos".
- **iPad recordings show whole,** over a blurred, darkened copy of
  themselves on the track below (scale 1.3, blur 60, exposure -1). Filling
  16:9 crops the app's edges, and he called that cut off.
- **Keep his mic in the corner cutout.** The cutout can drop the desk mic,
  so the screen shows through it. An include repair mask over the mic
  (`video.cutout.repairMasks`, a rounded rectangle in fractions of the
  source frame) fixes every corner clip of the take; check frames across
  them for holes. Slide the corner off when he turns back to stare at the
  camera mid-demo: "a bit weird".
- **A website he names shows as its live homepage,** scrolling slowly in a
  plain browser window (traffic lights, an address bar with the domain)
  over a blurred copy of the page. Playwright captures one frame per scroll
  position and then composes the window at 4K; the recipe is in
  `~/dev/convex/convex-videos/lets-build-it-announcement/.work/screen-build/`.
- **Music goes in before his big watch, on a personal video too.** Let's
  Build It went to export with none, and he noticed afterwards: "we
  haven't got any music in the background". Three ElevenLabs beds by
  section (playful for the intro and demo, warm and curious in the middle,
  heartfelt for the sign-off), all ukulele, acoustic guitar, soft piano,
  brushed drums and warm bass at 95 to 100 BPM, with no bells, glockenspiel
  or marimba under the game's sounds, at -45 LUFS. He passed them first
  time: "musics good".

### A scripted explainer with his own earlier video inside: Let's Build It, the technical follow-up (November 2026)

His comments on the first edit, and what a second full review found (13 Nov
2026). The project is `lets-build-it-technical`.

- **B-roll of an app is the app being used, not a still of it.** A 6 s hold
  on the project shelf got "We should show more than just a static screen
  here." Cut together what the words say from the screen recording: the
  shelf, into a game, the kid's words appearing as he speaks. Punch in
  (1.5x) when the thing to read is small and only background is cropped.
- **Show the app's own screens when he talks about its UI,** not a game a
  kid made in it. "Getting the UI to look like this" and "the state that I
  was happy with" both had a generated game over them.
- **A crop on one person never cuts through another's face.** A 1.33x crop
  on Josh took the top of Mike's head off: "it kind of cuts my face off".
  Use the whole frame. Don't speed up footage of real people to fit, and
  end the shot before he starts mouthing other words (cut back to his face
  for the personal line: "and I'm really quite proud of it").
- **A video of his played inside another plays to its real end.** The
  builder stopped the announcement before the website invite and lost the
  bit after the sign-off: "the cute thing where Joshie turns to me and asks
  me a question... Why did he cut it out?" Take the whole export and end
  just before its own fade to black.
- **"Roll the clip" gets a film roll,** not a Convex wipe: a strip of film
  leader (3, 2, 1, see-through sprocket holes) rolls down over the frame
  with a projector whirr, the cut under it at its middle. It's
  `assets/graphics/film-roll.mov` there (2 s, alpha, source in
  `.work/film-roll/`), placed 1 s before the cut on Graphics.
- **Read every line for "these", "this" and "here".** "Then you have your
  tests like these" had his face over it; it needed the step definitions on
  screen. A highlight belongs on the words that name it: the CI run going
  green starts on "deterministically enforce it", not on the sentence
  before.
- **Set every pause's kind before the first hand-back, B-roll or not.** The
  first cut left 0.8 s after nearly every sentence and 0.3 to 0.6 s inside
  them, and the one he reached ("a slight pause before I say roll the
  clip") he flagged. The kinds pass then took 49 s out of 10 minutes.
- **A pause pass under placed B-roll: speed-fit, don't blade.** A ripple
  cut shortens the B-roll over it at its tail, so every highlight after it
  lands late. Before `tighten --apply`, note the take's own time under each
  B-roll clip's start and end; afterwards put each clip back between those
  two moments and set its speed so the same stretch of media plays (3 to
  17% faster, no jumps, where blading would hitch every scroll).
  `lets-build-it-technical/.work/edit/retime_broll.py save`, then `apply
  --go`. Then `check --quick` for double jumps and one-frame slivers.
- **Keep the pauses under segments and wipes** (`keep`): the card gaps, the
  wipes' cuts, "Comment below" and "Like and subscribe", whose clicks sit
  in a pause and were about to be deleted with it.
- **The second round (16 comments on a full watch), beyond the cutting
  rules above:**
  - *His own app is shown as it really is.* A drawn iPad with a robot and a
    big "Let me build it!" label: "That's not what it actually looks like
    on the iPad. Can you show ... what it actually looks like inside the
    app?" Put the real recording inside the graphic's device frame
    (`OffthreadVideo`), and make the device big enough to read while it's
    the subject.
  - *The example on screen has to support the line.* Over "I couldn't tell
    them apart" the blind picker showed a pair where "the one on the right
    is clearly better. So this might be a bad example to show." Pick the
    pair by looking at it.
  - *After an animation lands, hold it.* Design notes arriving 0.8 s before
    the cut: "doesn't give you a lot of time to see what happened". Run the
    shot on 3 to 4 s (to the next sentence's cut) and start the next one
    later, further in.
  - *No waiting inside app footage.* A 2.5 s hold on "Your turn to
    speak...": "cut that down so there's a bit more action going on".
  - *B-roll runs to the camera's jump cut, not short of it.* Ending the
    Josh shot a line early put a jump cut on his face: "The jump here is a
    little bit abrupt. Can you just show the clip up to the end of this
    clip so then it hides the jump?" This wins over cutting back to his
    face for a personal line.
  - *The first B-roll slides in from the top* right after his first word
    ("Immediately after I say the word this"): a head `slide`, direction
    down, 0.45 s, on the B-roll clip.
  - *No bed under a cold open that runs into a clip with its own music:*
    "it's a bit confusing when it goes into the intro video. Or maybe we
    should have no music at this point at all."
  - *A reaction plays out.* "Didn't finish me laughing here, let me finish
    laughing please": the export faded to black over his laugh, so the raw
    camera take carries on from where the fade starts (same framing), its
    sound fading in as the export's fades out.
  - *Bring the proof forward.* The credits screens came in on "running out
    of credits"; he wanted them from "a paid for application": start a
    shot where its subject is first named, and let it cover the passage.
  - *Work he teases gets shown too:* "Can you justify that by showing a
    thread in Threadbear working on a state machine component maybe?"
    (with anything private hidden). Ask before taking his Threadbear
    window, then `open "threadbear://thread/<id>"`, `computercub scroll
    <window> up|down` and `computercub shot <window> --max 6000` (retina,
    5120 wide). Take the two or three pages you need straight away: he
    carries on using the app and the window moves to another thread. A
    scroll moves about a page, so shots don't overlap and can't be
    stitched: drift each page up slowly and slide to the next. Use only
    the conversation column (the sidebar and Highlights list his other
    threads), keep the title bar pinned, and put a marker on the phrase he
    says. `lets-build-it-technical/.work/threadbear-shot/make.sh`.
- **Cleaning a mark off a whole camera take** (the food by his mouth,
  13 Nov 2026): `lets-build-it-technical/.work/destain/`. `corners.swift`
  finds his lips' left corner on every frame with Apple's face landmarks
  (colour alone confused his nose and ears with his lips); `destain.py`
  finds the mark beside it (pixels more yellow than the skin round them)
  and gives just those pixels the surrounding skin's colour and level,
  keeping the stubble; `run-full.sh` runs it on Tinker Desk (16 minutes of
  4K in about 15). Two traps: camera takes are slightly variable frame
  rate (143 missing 1/30 s steps in 16 minutes), so decode with
  `-fps_mode passthrough` and line patches up by timestamp or they drift
  seconds out of step; and a re-encode loses the audio's lead-in and Record
  It's camera-delay tag, so `merge.swift` puts the cleaned picture with the
  original's untouched sound and tags (check with `tracks.swift` and a
  cross-correlation) before `tandem media replace`.
- **An ffmpeg clip cut with `-ss` before `-i` and a filter can start at
  0.033 s,** and Tandem shows one black frame first. End the filter chain
  with `setpts=PTS-STARTPTS`.

### Shorts cut from a conference talk: James's Abstract keynote

Two 9:16 shorts from a filmmaker's 1080p multi-camera edit of James Cowling's
talk (October 2026), for the team to see in Slack first. The project,
scripts and the speaker tracker are in
`~/dev/convex/convex-videos/abstract-clips/` (`.work/`).

- **Full-bleed, not framed.** Mike compared a framed layout (hook title
  above a square window of the talk over a blurred copy, captions below)
  with a 9:16 crop on the speaker, and picked full-bleed: "the full bleed is
  probably better". Use `tandem new "<Name>.tandem" --portrait` and crop each camera angle
  separately (blade at the filmmaker's cuts). Where the speaker walks, follow
  him with `video.transform.position` keyframes every 0.5 s from a smoothed
  track. Track the upper body only: on the front shot the light wood floor
  pulled a whole-frame track off him. A 1080p wide shot cropped to 9:16 goes
  soft past about 1.35x; the raw camera files would crop better.
- **A film clip or slide inside the talk stays whole,** in a square window
  over a blurred copy. Cropping it to 9:16 split the two actors.
- **The hook title only over the opening shot,** sliding off at the cut to
  the close-up: on full-bleed close-ups it covered the speaker's face. The
  speaker's name ("James Cowling, Convex CTO, at Abstract") stays up longer,
  until the first jump cut (about 7 s), moved up above his head on the
  close-up: Mike asked for it longer. Captions at `--y 0.70`.
- **A pro-filmed edit has no webcam lag.** `tandem new` leaves the 80 ms
  picture delay off takes a camera made (a timecode track, or a make and
  model); if a take still has it, clear it with `tandem sync 0 --media <id>`.
- **A second camera or a separate mic: `tandem sync <files>`,** not a
  script of your own. It lines them up with the camera take by sound, puts
  them in its take and places them in one undo step: the angle on "Angle
  2", off, and the mic on Voice with the camera's own sound muted (a second
  guest's mic on "Voice 2"). Show the angle where it helps with
  `showAngle`; never untick its clips, unlink or slip anything by hand.
  Read the lip-sync report it ends with, and any "only N of M stretches
  agreed" note. Don't check its offset with ffmpeg: ffmpeg keeps an AAC
  file's encoder priming that Tandem's AVFoundation drops, so it reads
  44 ms high (Databased S2E7, Nov 2026).
- **Cutting a speaker's "right?"s:** only where there's a gap after it.
  Where it runs straight into the next word ("economy, right? And..."),
  leave it. The transcript's word times ran about 0.2 s early on this
  footage, so find the edges on a spectrogram, and don't trust the
  transcript view after the cut: it hid "You're" and "That's" that were
  still in the audio. Copy fixed captions across rather than running
  `tandem captions` again, which drops those words.
- **More talks the same way (Seth and the Fireside Chat, 12 Shorts, 4 Nov
  2026):** `~/dev/convex/convex-videos/abstract-talk-clips/.work/tools/build.py`
  does it in four steps: `new` (talk as camera, picture delay 0; an exported
  master has no timecode, so `tandem new` gives it 80 ms and picks the wrong
  file as camera), `place` (a source stretch), `frame` (blades at the
  filmmaker's angle changes and crops each shot to 9:16 on the face Apple
  Vision finds, following it, ignoring audience heads in the bottom of the
  frame; shots with nobody in them stay whole over a blurred copy), then
  `captions` and `titles`. Per-stretch fixes go in `.work/framing/<project>.json`:
  `who` left/right picks the talker in a two-shot, `x`/`z` pin a crop,
  `window` keeps a shot whole (an on-screen graphic, a wide from the back
  where he's tiny). Its `edit-plan.md` has the rest.
- **Hold the crop still on a seated speaker.** Following the face every
  0.4 s panned the frame each time Meagan leaned, and on the wide two-shot
  from the back Vision swapped people, so the crop whipped between her and
  Luke three times in 12 s. Liz: "camera was doing some weird panning in
  this one" (Fireside 4, 6 Nov 2026, after it was already in Ordinal). One
  steady crop per shot now (`build.py frame` only follows with `"follow":
  true` in the framing file, for someone walking a stage). Look at every
  wide two-shot's frames before export: the detector picks the wrong person
  there, so pin its `x` on the talker.
- **Open a Q&A Short on the question.** Every Fireside Short first went out
  starting on the answer ("The biggest one that I think is unsolved..."), and
  Mike: "We don't know what the question is when it starts. So can you
  interweave the question in there at the start?" (4 Nov 2026). Put the
  host's question first, even from a minute earlier or after the answer (Luke's
  "do we buy Salesforce or HubSpot, or build our own CRM?" opened its Short),
  start on the question itself rather than its lead-in ("Shifting gears...",
  "last ninety seconds"), and give a talk's running gag or number its setup
  (Seth's camp story before "the spreadsheet that became...", a hook saying the
  audience made the number). `tandem check` quotes the first 12 s of a
  Q&A Short (fireside, interview, podcast, Q&A or AMA in its name or
  files) with no question in them, and of any Short starting on a
  back-reference (see "Every Short stands alone"). It can't tell a running gag is missing its setup, so read the opening as a
  stranger anyway. Once the question is asked on camera, no hook title
  repeating it: "we don't need to
  show the question on the screen... because it should get asked at the start
  of the video anyway" (Mike, 4 Nov 2026). Keep the small name line.
- **Never share the same opening clip across two Shorts in a batch.** On the
  Abstract Fireside batch, Fireside 1 and Fireside 2 both opened with the exact
  same ~15 s question/setup from Luke and Meagan; because Instagram auto-picks
  an early cover frame and autoplays the opening, Sophie flagged Nov 12 as a
  duplicate upload of Nov 9 even though the clips were completely different
  (26 Nov 2026). Give every Short from the same talk or interview its own
  distinct opening shot/question (never reuse the same opening stretch of
  source timecode across two Shorts).
- **The filmmaker's own insets are crops too.** Seth's master cut to a tall
  "audience cam" phone inset on the left while people typed on calculators:
  it's nearly 9:16 already, so crop straight onto it, and back to the speaker
  when he's the joke.
- **Titles over the chest on seated close-ups.** A fireside close-up puts the
  face at the top of the 9:16 frame, so the names (y 0.61) go just above
  the captions, not at the top. One name per person, only while they first
  talk: the host's as he asks, then the guest's from her first word, each
  for about 4.5 s, then neither (Mike, 4 Nov 2026: "only put the names on
  the screen for each person when they're talking"). `.work/tools/names.py`
  in abstract-talk-clips does it.
- **Fix captions by whole caption, not by word.** A word map (`fixCaptionWords`
  with `"you": "you."`) hit every caption with that word and the SDK run can't
  be undone; replace exact captions instead (`.work/tools/setcaps.ts` in that
  folder, which also deletes filler-only ones).
- **Black first frames after cuts are fixed.** At 29.97 fps a cut could load
  back one 48 kHz sample either side of its frame, so nothing covered that
  frame and it rendered black, and with captions over it `tandem check`
  missed one. Tandem now puts clip edges within a millisecond of a frame on
  it, and check counts a frame black under captions, so the
  `.work/tools/fixblack.py` workaround isn't needed any more.
- **B-roll never freezes.** Holding a 6 s cartoon's last frame for 2.85 s to
  cover a line read as a freeze frame to Mike. Pick a span the clip fits,
  or slow it a touch (0.93x was invisible).

### Shorts cut from his own long video: Muse Wonder (October 2026)

Three 40 to 50 s Shorts of the spiciest moments, to push the long video
while its topic was news. The project is `muse-wonder/Muse Wonder
Shorts.tandem`; `muse-wonder/upload/shorts/` has the exports, the crop spec
and the upload batch.

- **Make them with `tandem short --copy --apply`.** It writes "<Name>
  Short.tandem" beside the long video, laid out and made 1080x1920, so the
  app shows it portrait: "YouTube shorts are always portrait" (Convex 1.47,
  2026-10-16, when a Short made with plain `tandem short` opened landscape).
  The long video's project never changes. Cut the Short down in the copy.
  For a project already laid out with plain `tandem short`, `--copy` keeps
  its placements, and the `adoptFormat` command does the same conversion in
  place.
- **A whole release video as a Short (Convex 1.47):** cut the copy to under
  3:00 by dropping whole sections, not by trimming every item. Re-render each
  screen shot for the phone window (`broll/short/`, 2160x1680, about 36 px
  type, terminal lines wrapped at 47 columns), because a crop of a full-width
  terminal or docs page can't be read. Where the take has a gap (a voice dub),
  fill the camera behind it with a blurred, darkened copy of the shot so the
  top of the frame isn't black.
- **An old Short shown inside a new one goes in the window, small** (Convex
  1.48, 2026-10-26). Full frame, its burned-in captions sat right under the
  new ones: "you have the transcription on the screen showing both of them
  at the same time, which is confusing". Put it in the top window as a card
  (scale 0.42 at y 0.21875 over a blurred copy cropped to the window), with
  the camera in the bottom half, so it reads as the old video playing.
- **When his camera is soft, he goes small and the screen goes big**
  (coordinators video, 19 Nov 2026: "having me smaller on the screen and
  showing more of the screen would be better given that I'm blurry"). The
  default top-and-bottom split put his blurry face across half the phone.
  What he got instead: the screen cropped to the part that matters and
  scaled to fill the top two thirds, captions under it, and him on his
  cutout at scale 0.85 at (0.6, 0.84), bottom right.
- **Pick the moments that carry the video, not the first quotable line.**
  He turned down a Short built round one aside ("pick out some more
  interesting parts"). Fable and Astra both ranked the strongest rant
  first, and the Short he took ran rant, then the demo that proves it,
  then his closing question. For a talky, off-the-cuff video, ask other
  labs to rank the moments when he asks for that, and lead with the
  strongest.
- **A question he asks the viewer types out on screen as he says it**, in
  his exact words with the typing sound, below his face, sliding off as he
  moves on (1.48: "pop up the question on the screen here as I say it").
  In the Short, turn the captions off under it so the words aren't shown
  twice.
- **Check the music is audible before exporting.** Beds added with
  `tandem assets use` and then `normalizeTo: -45` came back with `gain -31 dB`
  as well (1.48, and again on Databased S2E7), so the export had no music.
  Turning `normalizeTo` on now resets that placed gain to 0 and says so, but
  `tandem loudness --tracks Music` over a stretch should still read about
  the level you set.
- **Library segments carry their own scale keyframes.** In a Short made with `tandem short --copy`, the `Comment below` sting came out filling the phone frame, and patching its `video.transform.scale` changed nothing, because the segment animates `video.transform.scale` with keyframes (1.31 hold, 1.44 bump, 0.04 pop out). Scale the keyframes instead (about 0.5, 0.5, 0.55, 0.02 sits it under the captions at y 0.66) (Convex 1.50, 16 Nov 2026).
- **Music placed with `assets use` plays at full level until its file is measured.** `normalizeTo: -45` does nothing while `tandem loudness <media>` says "not measured yet", and the bed sits as loud as his voice. Run `tandem wait jobs --media <id>` for each bed before measuring the Music track (Convex 1.50).
- **Plain white captions with no highlight** (Databased, 2026-11-10: "big
  plain white one-word captions" like its old editor): `tandem captions
  --style plain --max-words 1 --size 150 --apply`, with `--color`, `--font`
  and `--size` to change it. Patching the colour of `caption` captions
  leaves the yellow highlight on; it comes from the preset.
- **Pick moments that stand on their own:** a strong claim with its number,
  a rant, a "this broke" moment. Start about 0.1 s before the first word and
  end in the pause after a finished thought, checked with `tandem pauses`.
- **Every Short stands alone.** Mike turned down a 43 s tip from the Tandem
  video: "it's missing a lot of context around what tandem is. Also, it
  kind of refers back to the video, but people have not watched... you've
  got to really think about them as standalone things... or you've got to
  insert the extra context" (2026-10-20). Read every line as a stranger:
  cut or fix anything that points at the long video ("as you're seeing
  here", "the process I go through", "like I said", "so yeah, that's X",
  "can you get hold of it") or assumes they know the product, and put the
  missing context in the hook title or an on-screen line. A "what is X"
  Short is often the obvious first one to make. `tandem check` (and
  `--changed` once the opening changes) quotes a Short's first 12 s when
  they start on a back-reference ("And...", "So yeah...", "The other
  area...", "Like I said..."): read it, and fix it or say why it stands.
- **Keep the caveats.** Cutting "S tier or Haiku tier" straight after
  "Haiku costs like 40 times less" left out "it's kind of an unfair test"
  and "we weren't running the full model". Mike asked for them back so the
  clip stays fair to what it's knocking.
- **It's watched on a phone held in a hand.** The first cut put each 16:9
  shot whole in the top half and his chest below: "it's quite difficult to
  see the very small text... think about the viewer holding the mobile
  phone". What worked: his face full-frame on top (scripted takes are
  full-frame camera in portrait), word captions just under his chin
  (`tandem captions --y 0.505`), and each shot in a window below, cropped to
  only what he's talking about at that moment. Use
  `~/dev/convex/convex-videos/tools/shorts/portrait_crops.py`: give it each
  clip's region of interest and it writes the portrait crops. Code is
  re-rendered for the Short (a 1000 px window at 36 px, soft-wrapped,
  cropped to the window), and a table keeps only the columns he names, cut
  side by side. Look at every shot at about 540 px wide before showing him.
- **Re-render web B-roll for the window, don't crop it.** Cropping the 16:9
  page captures into the window cut lines off mid-sentence: "the B-roll is
  clipped, it gets cut off" (Tandem Shorts, 2026-10-20). Re-capture each
  page at 2160x1680 in a narrow browser window (380 to 640 CSS px wide, so
  body text lands at about 37 px on the phone), keeping the same pens at the
  same times, and place it full width at y 0.74, scale 1. The renderer is
  `tandem/.work/screen-build/short5.mjs`; `portrait_crops.py` is only for
  footage that can't be re-captured.
- **Platform UI owns the bottom, so B-roll goes on top (Tandem Shorts,
  2026-10-20).** Mike: "on platforms like TikTok or YouTube Shorts, they
  have all the UI down the bottom... the thing that you should be focusing
  on at any time [should be] at the top." This replaces the face-on-top,
  window-below layout above. With no B-roll he's full-frame; while a shot
  shows, it sits in a 2160x1680 window flush with the top (position y
  0.21875, scale 1) and the camera under it drops to the bottom half (scale
  2.4, y 0.80, blade the camera at each B-roll edge). Captions at y 0.47,
  between the window and his cap; hook titles and on-screen tips at y 0.62,
  never in the bottom quarter, where the title, channel and buttons sit.
- **Never the same person twice in the stacked layout.** A crop of the
  board from the same camera up top, over that camera's shot of the person
  below, shows them twice: on the Nipunn Shorts it was Nipunn's arm drawing
  up top over his face below, and Mike pointing at the board up top over
  Mike talking below. Mike: "there's awkward moments where you can see both
  my arm and my face talking at the same time. It seems a bit odd" (30 Oct
  2026). Put a graphic up top while the person is below, or go full frame on
  one shot. `tandem check` flags it as "Same shot twice" (one file on two
  tracks at the same moment), so run it after laying a Short out.
- **Give a Short the context the long video gave.** A viewer arriving at a
  Short hasn't seen the setup: on the Nipunn Shorts nobody had explained
  pages, the cursor, the documents log, snapshots or the tombstone. Mike:
  "Given that when a short, you have much less context from the previous
  parts of the video, I think it's important to help with that lack of
  context by using motion graphics or whatever" (30 Oct 2026). Read the
  Short's words as a stranger and build a graphic for each thing that leans
  on earlier context, in the long video's style and its drawn pieces, timed
  to the Short's own words and rendered for the 2160x1680 top window. The
  worked example is `nipunn-whiteboard-sept-2026/motion-graphics/src/shorts/`
  (seven graphics, `useShort` cues in Short seconds). A long video's own
  16:9 graphics can go in the window too, letterboxed at scale 1, where they
  already explain the moment.
- **A Short that explains a problem ends on the fix.** The first cut of
  the Nipunn backups Short stopped at "a backup of data that never
  existed", and Mike: "It's okay, but it hasn't really got a conclusion
  about how to fix it or what the solution is." A story didn't need one:
  "It is good because it's kind of like an anecdote. It doesn't necessarily
  need a conclusion. It's like a fun anecdote" (30 Oct 2026). So when a
  Short sets up a problem, trim the setup and bring in the speaker's answer
  from later in the long video (Short 1 v3 cut the setup by 6 s, added
  Mike's "what is the better algorithm to do this then?" and Nipunn's
  dance, and stayed at 62 s). An anecdote, a joke or a war story can end
  where it ends. Mike on v3: "what you did with short one is perfect. It
  sets up the problem and then explains how we solve it all within the same
  short", and "each short is designed to be self-contained" (30 Oct 2026).
  Plan every Short that way from the first cut.
- **Centre his face, not the frame.** He sits left of centre in the 16:9
  shot (nose about 39.5% across in the studio camera, 41% in Record It
  takes), and the 9:16 full-frame crop shows only a third of the width, so
  `tandem short` left his face at the left edge ("why is my face not centre
  on these shorts?"). Set each full-frame camera clip's position x to
  0.5 + (0.5 - faceX) x scale: 0.832 and 0.784 at scale 3.16.
- **Measure his face per take, and move captions off it when he's full frame** (Sammy Cam Shorts, 1 Dec 2026). The 39.5% nose figure above didn't hold for the Sammy Cam studio take: Vision measured 48%, and x 0.832 put his face at the right edge. Render a frame and measure (`/usr/bin/swift` Vision face rectangles) before setting x. Captions at y 0.47 sit under the window but land on his mouth at full-frame scale 3.16: put them at 0.47 only while B-roll is up and about 0.73 (his chest) while he's full frame, hook titles at about 0.60. A splice Short (intro from one part, payoff from later) is scripted end to end in `sammy-cam/.work/shorts/` (cut, layout with letterboxed text shots over a blurred backdrop, face tracking for phone takes, captions, bed). The undo stack only holds about 20 edits, so fix a bad splice edge with a rippled `trim` rather than undoing back past the cut.
- **B-roll cut from an edited, published video** (Christmas lights Short, 1 Dec 2026, `~/dev/convex/convex-videos/christmas-lights-short/`): its shots sit between cuts to Mike's old talking head and its own transitions, so a source time picked off a 3 s contact sheet can open or close on a few frames of the old face or a half-wiped split frame. Mike: "At six seconds in it flashes very briefly showing me which is really kind of disorientating." After placing, render `tandem frames` at every such clip's first and last frame (start + 0.02, end - 0.04) and move the source start past any face or wipe. Pick shots from a 360p copy (`yt-dlp -f "bv*[height<=360][ext=mp4]"`): seeking a 4K VP9 file for a sheet took minutes a frame under load. And a coughed or throat-cleared start can come back from the transcript as a real word ("it"): when Mike says he cleared his throat at a time, cut that clip's sound even though the transcript has a word there.
- **Lay one music bed under each Short.** The long video's music track is
  locked, so it doesn't follow the cuts that stitch a Short together, and a
  section card's +14 dB swell landed mid-Short: "The music gets turned up
  loud in the middle of it for some reason" (What is Tandem, 2026-10-20).
  Unlock, remove the beds under the Short, place one bed for its length at
  -45 LUFS with a 0.8 s fade in and 2 s fade out and no keyframes, lock it
  again.
- **Fix the captions' words.** They come from the transcript, so they carry
  its mishearings: "comics" for Convex, "messages" for Meta's, "evils" for
  evals, "roots" for routes, "sinking" for thinking, "news models" for Muse
  models, "M dashes". Patch each caption's `text` and `words` before export.
- **A hook title over the first 2 to 4 s,** in his words ("S tier or Haiku
  tier?"), scaled to about 0.72 so it fits across, sitting over his chest or
  under the window, never over his face.
- **Bringing a project back from Bruce:** the archive there kept each
  file's second but not its milliseconds, so every stored fingerprint
  missed, analyses failed as "file changed" and renders quietly used the raw
  mic ("No isolated voice ... yet"). Tandem from 30 Oct 2026 treats a time
  that only lost its milliseconds as the same file; with an older build, set
  each source file's mtime back to the millisecond in its stored
  fingerprint (`tandem timeline --json`, `media[].fingerprint`, the middle
  number), then `tandem wait jobs`.
- **Export to `exports/`.** `tandem media --refresh` registers every file in
  the folder as media, and Tandem won't overwrite a file that's project
  media.
- **Schedule them apart:** one public straight away, then one a day at the
  long video's slot, each linking the full video in its description. Upload
  with yt-channel-manager's Shorts batch (plan, preflight, his approval,
  run). Then point each Short's "Related video" at the long video
  with BrowserBear once it's public (convex-videos AGENTS.md, `related.sh`).

### A model shoot-out with a live demo: Muse Wonder (October 2026)

Scripted intro, test and grading, with a YOLO walkthrough of three
agent-built apps in the middle (camera in the corner over his screen).
His first review round, 16 comments, became these:

- **Name it, show it.** When he names the contenders, a logo tile for each
  appears as he says it ("one with Opus, one with Wonder..."). The same for
  a model he brings in later ("can you put the logo... to show what Sol
  is?"). Logos come from `tandem assets search "<name>" --online --kind logo`.
- **"People are saying" needs more than one person.** Show two or three
  different people's posts, not the same one again: "Don't just keep
  relying on Theo so much. Not on the same tweet." Capture X posts with X's
  own embed, logged out, like the other shots.
- **Small text gets zoomed.** A leaderboard row he talks about is zoomed
  into as its highlight appears (`zoomToRegion` with `at`), not left as a
  full-page still.
- **Stills move.** A 13 s still of a prompt "rather than just being so
  static... scroll this a little bit": a gentle scale (1.1) and slow pan
  down over the shot.
- **Don't show the answer before he gets to it.** Two panes side by side
  gave away Opus's `.take(200)` while he was still on Muse's `.collect()`:
  show only what he's talking about, then cut to the full picture.
- **Show what he means.** "What I'd have preferred is a 200 plus or
  pagination": a mock-up on the real app's page, labelled as a mock-up.
- **A clip that doesn't fill 16:9** (a 1.44:1 game capture) gets a backdrop
  behind it: "you can see the sides of the video behind". Black was his
  ask; iPad recordings keep the blurred copy.
- **The real thing, labelled.** While he describes how the real product
  should work, show the real product briefly with a small "The real Let's
  Build It" label.
- **A divider before the conclusion.** A section card ("The verdict")
  before "so should I be using it day to day?", not just the music change.
- **A slip he notices gets a light on-screen nod** rather than a re-record:
  he said "Wonderful" for Muse Wonder and asked for a "(Wonder Full?)"
  callout.
- **A "Mike from the future" pickup** goes where its topic is on screen, as
  full-screen camera (no corner) with a "Mike from the future" title in the
  lower third, B-roll of each thing as he names it, and the demo's music
  bed paused under it (a calmer bed plays, then the demo bed resumes where
  it left off). Shots of the apps came from the running apps with made-up
  test accounts, so no real email is on screen.
- **Blur password-manager popups.** 1Password's "Save login?" showed other
  people's saved logins in his screen recording. Find them by scanning the
  recording's frames for the popup's region (mean brightness catches the
  fade in and out; a dark-pixel count missed about 0.1 s each side) and put
  a cropped, blurred copy of the screen on B-roll over each stretch.
  Add the screen file's `start_time` to every ffmpeg frame time first: a
  Record It screen file can start 0.77 s in, and a blur placed without it
  lands that much early (docs/agents/reading.md, "Source times and ffmpeg").

### A long screen demo with phone footage: the Threadbear launch (November 2026)

A 63-minute unscripted take of Mike showing his own app, cut to about 26
minutes over three rounds. What his comments asked for:

- **Full screen only when he turns to the camera at the start of a
  section,** then back to the corner: "while I'm facing the camera directly
  here, just at the start of this section, can you make me full screen";
  "from this clip onwards back to picture in picture". Never switch to full
  screen mid-flow: "leave me picture in picture as I'm talking here because
  the jump is a bit weird".
- **Move the corner when it covers what he's showing:** `pipLeft` while he
  shows patches on the right ("I'll be covering up a lot of the patch stuff
  on the right hand side"). A phone recording shown over the desktop
  shrinks to the top right while he points at the desktop ("I can't see
  the desktop"), with position and scale keyframes on the phone clip, its
  frame and any redaction copies alike.
- **Show the thing as he names it,** everywhere: the project pickers of the
  apps he compares, the previous video he mentions, the rule he describes
  (B-roll from that earlier video, fetched from the archive on Bruce), the
  menu he opens (a zoom), the setting he describes (a look-alike), and
  evidence for any number he gives ("back this up with evidence visually":
  a terminal look-alike of the real `du -sh` of his agent logs). Where he
  explains how something works, a motion graphic: "what the kind of
  architecture is", "how the data moves around and why".
- **Old messages read as old.** His real past messages in a look-alike
  confused him as an "early version"; zoom them out on a dark backing with
  a date caption underneath.
- **Zooms on a screen recording stay at about 1.6x** or less: 1.8 to 2.2x
  turned small UI text soft ("this text is a little bit blurry when it's
  zoomed in"). Text-aware upscaling is being looked at separately.
- **Gags he asked for:** a Windows logo with a crying emoji popping up on
  "sorry Windows users"; a cartoon of his Mac mini Bruce as an Aussie bloke
  in a cork hat (Codex image tool), who from Sammy Cam on says "G'day mate!"
  every time he appears (`shared:Sound effects/Bruce/Bruce says G'day
  mate.wav`, the moment he lands on screen, at `normalizeTo: -26`, but
  not again within a minute or so: "a couple too many... might get a bit
  annoying"); the pairing QR code replaced with a
  Rickroll QR rather than blurred ("it'd be funny to see if anybody actually
  tries scanning that QR code").
- **The outro, as usual:** a title-less `Convex wipe` segment before the
  sign-off section (give it room: a beat of silence either side of the
  cut), his closing question handwritten (Caveat) beside him as he asks
  it, the `Comment below` segment on "let me know in the comments" and
  `Like and subscribe` on "drop me a like and sub".
- **Music under every chapter,** not just test beds: "for some reason
  there's no music in the middle of it". A bed per chapter in one family
  (Rhodes, soft guitar, round bass, brushed drums, 85 to 95 BPM), each
  swelling under its section card; a chapter longer than its bed carries on
  with a second copy of the same bed from further in, crossfaded over 3 s
  on a second music track.

### A quick personal live demo for X: the pool model (October 2026)

A 3-minute one-take demo of his 3D pool model in the browser
(`convex-videos/pool-project/`), cut, B-rolled and exported in one sitting.
What he changed, in the order he asked:

- **Corner for the whole thing.** Opening on his face full screen and going
  to the corner for the demo wasn't what he wanted: "make it picture in
  picture for the entire thing". When the screen is the subject from the
  first line, he's in the corner throughout.
- **Bottom-right, but out of the way of the UI he clicks.** He tried
  bottom-left (mirrored; `pipLeft` now flips the camera itself) and went back to the right:
  "when I click stuff on the right hand sidebar can you just hide me for a
  second or move me out of the way". Find the clicks from the recording
  (frame differences in the sidebar's region), not the transcript; skip
  plain mouse travel. Slide him off to the right over 0.45 s
  (`video.transform.position` keyframes on every camera clip in the
  stretch, easeIn out, easeOut back) and merge stretches less than about 2 s
  apart so he doesn't pop in and out.
- **No corner over B-roll.** Him in the corner over full-screen B-roll "just
  looks weird". Slide him off for B-roll the same way, and move the Camera
  track above B-roll (`moveTrack`) so the slide shows.
- **Phone footage goes in a phone, not full screen.** "Put the footage in a
  mobile phone, have it sliding in from the side... not complete takeover
  the screen". A landscape phone frame PNG (transparent screen, dynamic
  island, soft shadow) on Graphics over the clip on B-roll, the clip scaled
  and cropped to the screen hole, both sliding in from the right with the
  same position keyframes and out to the left, over the screen recording.
- **Show each source as he lists it.** "Phone video... satellite... drone
  photos... surveying... 2D drawing" got a shot each, from his project
  archive (`~/dev/me/the-pool`). Crop plans and surveys to the drawing:
  their title blocks carry his address and the designer's phone and email.

### A short Convex demo for X and YouTube: Exact + Convex (November 2026)

A scripted opener on camera, a YOLO demo of an agent-built app on Mac,
iPhone (his own phone recordings) and web, then a short close
(`convex-videos/exact-convex-demo/`). He asked for "under a minute" and
it ended at 4:08 after four rounds, nearly all of them putting back what
the first cuts took out. What he asked for:

- **A Convex wipe in and out, always, on short videos like this.** The
  library's `Convex wipe` segment as it goes from the opener into the demo
  and from the demo into the outro: "I think we should always do that...
  a really good way to break up the sections. Just adds a nice touch of
  professionalism" (10 Nov 2026). Give each one a beat of his own silence
  either side (run the clip on into the pause if the take has it) and keep
  the frame clear of his next word.
- **A length he asks for is soft. Cut mistakes, not material.** I cut his
  "Let's Build It" opener and the demo's asides to chase a minute and he
  asked why: "If it means that I overrun on time, doesn't matter". In the
  YOLO demo he wanted far less cut: "you just cut out way too much of me
  talking... that's why it's starting to not make sense". Cut only the
  window-dragging, the redos ("let me just redo that bit"), long silences
  and a phrase said twice in a row ("tighten this up... where I say the
  same thing twice"). Close mid-sentence silences, which he still flags.
- **B-roll on the first hand-back, even on a one-minute video.** Show what
  he names as he names it: his own product (the Let's Build It homepage),
  the announcement post he's reacting to, and the source for each claim
  ("please justify what I'm saying by showing on the screen. The tweets,
  for example"). Prefer the maker's own posts and demos (here Charlie
  Cheever's thread and his demo video, via X's embed and the syndication
  API's `mediaDetails` mp4) over his own footage, so the opener doesn't
  show "the same stuff that we're about to show like 30 seconds later".
- **When he reads a post out, highlight it as he reads it.** One still per
  sentence with that sentence marked (Range wrapping in the embed page),
  switched on his words: "Can you highlight on screen as I read this out?"
- **Lips must match.** Swapping in his picture from a few seconds later
  (so he was looking at the screen as he explained) got "Yeah, this is no
  good. The lips need to match." Keep the take's own picture under his
  voice; if he wants the doing on screen, show it on B-roll instead.
- **Phone recordings over a desktop demo sit small and low** (about 60%,
  bottom centre) when the desktop behind them matters: at full height it
  "blocks the code... a bit too much".
- **No word captions on the landscape video,** for X or YouTube. I added
  them for X's muted autoplay; he took them off at export: "I think we can
  remove the onscreen transcription" (10 Nov 2026). Leave them for the
  portrait Short, where they belong, and ask before adding them to a
  landscape video.
- **Start the cutout matte early.** Tandem mattes the whole camera file
  from the start, so an 8-minute 4K take took hours and every review round
  showed the full camera rectangle in the corner ("Is that why it's not
  showing?").

### A phone app demo as a portrait Short: Walkies (October 2026)

A webcam take of Mike talking through his iPhone app, plus the phone's own
screen recording, made into a sub-3:00 YouTube Short
(`convex-videos/walkies/`). He asked for portrait himself ("should we do
this as a portrait video?... under the 3 mins").

- **Sync by eye when the phone has no voice.** An iOS screen recording
  carries only app sounds, so `tandem sync` scored 14 and refused. The
  file names (Record It's camera start and iOS's
  `ScreenRecording_<date> <time>`) gave the offset to the second, and a
  named moment confirmed it (the Woodhenge pin zoomed in as he said
  "Woodhenge"). Put the phone file in the camera's take with
  `updateMedia` (`takeID`, `takeOffset` = seconds into the take it
  started), then `placeMedia` both. With an explicit `sourceStart`,
  placeMedia gave both files the same media time and ignored the phone's
  offset (mikecann/tandem#63): check the screen clip's source range after.
- **Layout he passed:** the phone recording full height with a blurred,
  darkened copy behind it filling the sides; Mike in a rounded face-cam
  box (cutout off, cropped to his face, white border, shadow) bottom-left
  above YouTube's title area. The cutout corner looked like a floating
  torso in portrait. Slide the box off over pages it would cover (the shop
  list) and back after. Where the phone just sits on a still map while he
  talks, go full-frame on his face.
- **Cut talk before features.** To get under 3:00 I cut the shell shop,
  and Mike stopped the upload: "you didn't actually show the shop... cut
  down a little bit of the talk at the end of the chef stuff... so we can
  get some of the other features that the app has got in there". In a
  demo Short, what the app can do on screen beats him talking over a
  still screen.
- **Hide notification banners** (Gmail and X pop-ups mid-recording) with
  a `freezeFrame` copy of a clean frame, cropped to the top strip, on
  B-roll, where the picture under the banner is still. `tandem check`
  used to hang on these; it doesn't now (mikecann/tandem#62).

### A two-person whiteboard interview: Ian Macartney on time in Convex (October 2026)

Mike interviews Ian, a Convex engineer, at a whiteboard (37:45, about 10
review rounds, `convex-videos/ian-whiteboard-sept-2026/`): a wide camera of
both, a close-up of Ian, and a mic on Ian that picks up both voices. Its
cut-offs are in "How Mike likes a take cut", its cold open above. The
Nipunn interview from the same shoot (40:45,
`convex-videos/nipunn-whiteboard-sept-2026/`) used everything here and
needed two review rounds plus the cold open; its `edit-plan.md` is the
quicker model to copy.

- **Name the angles,** and change angle on a cut: C, Ian's close-up (the
  close-up track on over the wide); W, the wide; W2, a slightly tighter
  wide (`zoomToRegion` {x 0.065, y 0.04, w 0.87, h 0.87}); P, Ian's
  punch-in from the wide ({0, 0, 0.714, 0.714}); M, Mike's single from the
  wide ({0.375, 0.17, 0.625, 0.625}). Change angle at a jump cut that
  isn't under B-roll, but only once the framing has held about 4 s, and
  never flash the close-up or P for under 3 s. Changing at every jump cut
  on the Nipunn interview (same shoot) zoomed between W and W2 every 1 to
  2 s in quick stretches: "a few too many zoom in and zoom out cuts here
  and in other places" (2026-10-27). W2 is only 1.14x on W, so cut
  straight between them it reads as a zoom, not a new angle. Holding 4 s
  took 302 visible changes down to 175 and he passed it; the tool is
  `nipunn-whiteboard-sept-2026/.work/angles/fewer.py`.
- **No slow zooms.** "Is it you that's moving the camera around here?
  Because it's kind of disorientating a little bit", and "I don't think
  it's appropriate necessarily for this video" (2026-10-21). All 77
  animated close-up pushes came out. Steady framings only.
- **Show whoever's talking:** "While I'm talking you should show me on
  screen, or at least zoom out to the wide angle." On one shared mic
  neither level nor pitch tells them apart, so label the turns from the
  transcript and check the uncertain ones against frames. M for Mike's
  short turns; for long ones alternate W and W2, because he often points
  at the board, or Ian is writing on it.
- **Hide the camera operator's moves** (reframes, focus pulls) with the
  other angle.
- **Fill a mic dropout from a camera's mic.** Ian's mic dropped out for
  11.6 s. The wide camera's sound covered it, EQ'd with ffmpeg's
  `firequalizer` to the mic's long-term spectrum and raised 36 dB. Check
  the gap's loudness after: it first went in at -60 LUFS.
- **People mentioned get a photo and a lower third,** found from their
  company's pages (Emma from the Convex About page). A nickname earns a
  gag: Ian as "the GOAT" got a cartoon goat in a circle above his lower
  third, with a bleat.
- **Handwritten section titles,** writing on like a marker on the
  whiteboard over the camera dimmed behind, as sentence-case questions
  ("Is time a lie in Convex?") with no "08 / 10" counter. Mike picked them
  from four looks. `motion-graphics` has the build and the timing. Each
  asks the question on screen at that moment and leaves the answer to the
  section: "I like these questions but they do give the game away a little
  bit" (Nipunn interview, 2026-10-27). His model was "What's next for
  backups?"; six reworded titles followed it, like "How does the log
  help?". Use the speaker's own question where there is one.
- **Voice isolation on the interview mic in the first cut.** Ian's Voice
  clips had Apple voice isolation at 1; Nipunn's went into round 2 at 0
  and Mike heard the aircon: "have you applied the same sort of sound
  treatment that we did on the Ian video?" (2026-10-26). Set it on every
  Voice clip when you first cut the take (it took the hum under 150 Hz
  down 15 to 60 dB and speech about 1 dB).
- **Back up the jargon with the real reference.** When they name a term
  and its history (OLTP and OLAP, "nineteen seventy something"), Mike
  asked for the Wikipedia page "just to confirm that we got this right".
  Pick the article whose first paragraph says it plainly and has no
  fundraising banner or warning boxes over the lead.
- **Graphics never cover Ian drawing or pointing at the board,** and draw
  things the way he drew them (also in `motion-graphics`).
- **A review copy for the guest,** once Mike has reviewed every agent edit: `tandem export --preset youtube1080`
  (5.7 GB for 37 minutes, about 10 minutes), put in the Convex Dropbox
  with rclone on Bruce, since the laptop has no Dropbox app. scp it to
  `bruce:/Volumes/CannMedia/ConvexFootage/exports/`, `rclone copyto` it
  into `dropbox:/Convex Workspace/Video/Sept-office-interviews/3. Exports/`
  under a name that says it's an edit (the raw interview exports live
  there too), check the size with `rclone lsf --format sp`, make the link
  with `rclone link "<path>"`, and delete the staging copy on Bruce.

### A seated rapid-fire Q&A: James Cowling's "Spicy Questions" (November 2026)

Mike asks about 34 questions, James answers, two RED cameras and one lav
on James (`convex-videos/james-spicy-questions/`). His first watch, 17
comments, changed these rules for a conversation like this:

- **Loose pacing, not the whiteboard tightening.** `tighten --mike` and a
  dead-air pass made "janky silence cutouts... it cuts out some of the
  nuance, it's okay to have a bit of silence in this video". In a seated
  conversation, keep natural silences: only shorten a pause over about
  3 s (to about 1.2 s), and cut only content (false starts, retakes,
  off-camera chat) and clean fillers.
- **His asides to the edit are editor's notes even without the words.**
  "I'm not sure about this question, but I'll ask anyway", "Only got four
  questions left", "Yep. Yep. This is interesting." before a question:
  cut them and keep the question. Also trim the wait after an answer ends
  before his next question to a natural beat.
- **Question titles stay up long enough to read.** Handwritten on the wall
  as he asks (no "N of 33" counter, which he dropped), held about words x
  0.25 s + 1.5 s after they're written; stay on his shot longer rather
  than cutting the title short. Every question gets one, including a
  follow-up asked mid-answer.
- **On-screen text over his face ends before the B-roll starts** ("This
  text should not overlap the b-roll here"), its fade done by the cut.
  Dark handwriting straight on the wall was too hard to read; his pick for
  a question beside his face (Examples Page) was white handwriting on a
  dark translucent box: "maybe white or white with black background".
- **Name tags over each person,** a two-line title above their own head,
  his too ("Mad Scientist at Convex"), not one centred card. No avatar
  circle when the person is on screen ("we can see our face"), and no
  drop shadow under the yellow line (it only looks right under white).
- **Shorts from it (layout A):** full-bleed on whoever's talking, the
  question handwritten big as he asks it, then parked small at the top
  only long enough to read, then off: "I don't think we need to show the
  question on the screen the whole time." Name tag at the bottom under
  the captions, not above the head. No music: he turned down chill
  lounge, seven dramatic beds and eight lighter styles (boom-bap, funk,
  pizzicato, house, synthwave, swing, surf, chiptune), then "maybe we just
  don't put music on the shorts" (3 Nov 2026).
- **A cartoon of someone not in the room gets their name on it** ("JAMIE"
  on his jumper) so viewers know who it is. Once per beat: Mike deleted
  the copy that switched sides on the cut and the second smug pop, keeping
  one questioning Jamie and one smug one.
- **Show who and what they mention:** a cartoon of a colleague named in a
  story (Jamie sliding in, eyebrow raised; popping up smug on "Jamie's
  always right"), and pop-ups of the real thing named (a product's site,
  the event video).
- **Sound on a single far lav:** voice isolation on audio someone already
  cleaned sounded "too much AI audio compression". He compared Adobe
  Podcast (best, but he won't depend on uploading), SAM and self-hosted
  models, and picked RoFormer dereverb then DeepFilterNet 3 capped at
  12 dB (`convex-videos/tools/voice-enhance/`, run it on RunPod). It
  softens quiet word edges, so re-run `check --cuts --listen` over every
  join after swapping a voice file in; DeepFilterNet's digital silence
  can drop whole quiet words, so find and fix dropouts too. In the end he
  used Adobe Enhance for that one-off, blended 0.8 Adobe + 0.2 original
  ("too clean" alone; check Adobe's words, it changed 7).
- **Hum in the blended-back original:** a mains buzz on one take was odd
  harmonics of 60 Hz from 420 Hz to 11 kHz, and notching only the first
  six and four near 3.8 kHz left it audible ("I'm hearing that background
  buzz", on a Short, 4 Nov). Before shipping a blend, list every harmonic
  over the pause floor (`tools/voice-enhance/src/blend/` has the
  measuring and `dehum2.py`, which notches only the original's share:
  blend minus 0.8 x Adobe), not just the low ones.

### A remote two-person podcast: Databased (Restream, November 2026)

Jamie and James on Restream, edited from Liz's Dropbox folder
(`convex-videos/databased-s2e7/`): the Restream composite mp4 (its layout,
tweets and branding already in), a mixed m4a, and each person's own mic
file.

- **Use each person's own mic, never the composite's sound.** The Restream
  mix clipped about 55,000 samples (+3.1 dBFS) where James leaned into the
  mic, and Mike heard it "blow out"; the separate mic files barely clipped
  and don't bleed into each other. Put them on Voice and Voice 2, mute the
  composite, `normalizeSpeech` (it adds the compressor and limiter). Do it
  in the first cut, not after he hears it.
- **Sync the mics with `tandem sync`, then check them against the picture.**
  Since mikecann/tandem#105 it places each mic (a second one on "Voice 2")
  at the right offset (S2E7: James +4.4154 s, Jamie +4.4171 s). Before
  that it was 151 ms out on this mp4, and an ffmpeg cross-correlation by
  hand was 44 ms out the other way: ffmpeg keeps an AAC .m4a's 2112-sample
  encoder padding at the start and Tandem drops it. So don't measure
  offsets in ffmpeg. The check that settles it: `tandem clip T T+30
  --tracks Voice --audio-only`, cross-correlated with the camera file's own
  audio at the same source time, should be within a few ms.
- **Restream's picture has no webcam lag:** `tandem sync 0` on the mp4.
- **Keep what the founders say.** Swears, other companies named, Convex's
  own incidents: it's their podcast, so it stays unless they say in the
  episode to cut it (Mike, 9 Nov 2026). Cut the pre-show and their asides
  to the editor ("Mike, just cut around this"), and keep the pacing loose.
- **Read a restart before cutting it.** On S2E7 the only spoken
  description of the first tweet sat inside a false start, so audio-only
  listeners never heard what it was about until it went back in.
- **The rest of the episode** (intro card, thumbnail, YouTube, the ~30 s
  social cut and how Mike wanted it to look) is in
  `convex-videos/databased/README.md`.

## Rules

- Insert at a cut's exact time, read from the clips (`start + duration`),
  not added up from file lengths. Tandem puts an insert within half a frame
  of a cut on the cut, but further in it splits the clip: a take placed as
  long as its camera file (282.045 s), not its screen file (282.1 s), so an
  insert at the sum left a 55 ms sliver of the next clip (the Tandem
  video). Read the warnings: placing a take says which file set its
  length, and an insert that leaves a piece under a quarter second says
  where the clip really starts.
- Build ffmpeg input lists explicitly. In zsh an unquoted `$LIST` isn't
  split, so `-i $f` swallowed the whole list and ffmpeg took the other
  names as outputs and overwrote five B-roll stills with `-y`.
- Tandem's media times are the file's own timestamps, but `ffmpeg -ss`
  counts from the file's start. Add the stream's `start_time` (ffprobe)
  when you analyse a source with ffmpeg: Record It's camera files start at
  0.1 s and its screen files anywhere from 0.33 s to 0.77 s, with the
  sound a little earlier than the picture, enough to clip a word or put a
  redaction on before the QR code shows. Read each stream's own.
- Change the project only through `tandem` (apply, undo, and tools run
  with `--apply`). Never edit `.tandem` files or anything in a `.tandem/`
  folder by hand or with scripts.
- When Apple's voice isolation isn't enough, or you need to pull out or
  keep something else (crowd chatter, room music, one speaker), use SAM
  Audio: `tandem separate <file> "<prompt>"...` (all prompts in one
  command: each run rents a GPU, about US$0.30 to US$0.50), then
  `audio.separation` on the clips with levels chosen for the video. For a
  street interview keep some room under the voice (residual 0.15 to 0.5);
  the voice alone sounds unnatural there. docs/agents/sound.md has it.
- To use a voice cleaned up outside Tandem (a de-reverb, DeepFilterNet),
  swap the file under the clips with `tandem media replace <media id>
  <file>`, not by placing it again. It checks the length matches within
  a frame and that it starts at the same moment by sound (an ffmpeg copy
  of an .m4a is 44 ms long at the start: trim the start, as it says, never
  the end), and makes the loudness and transcript again from the new file;
  the James interview's swap through a bare `updateMedia` path kept the
  old file's loudness, 3 dB out, before Tandem dropped the fingerprint
  itself (30 Oct 2026). Don't `tandem media --refresh` in between.
- Rename a project with `tandem rename [<project>] <new name>`, never `mv`:
  it takes the undo history, journal, review, backups and list icon in
  `.tandem/` with it and keeps its place on the app's project list (Mike
  numbering the Abstract Shorts 01 to 04). It refuses while the project is
  open in the app, so ask Mike to close it first.
- Never run `open tandem://...` or `tandem url`, and never install, quit
  or restart the Tandem app (bar `tandem quit-app` for a stale build, as in
  hand-back), or launch it for anything except opening the
  project at hand-back. While it restarts, commands wait for it (up to 90 s).
- Mike may be editing at the same time: keep batches small, label them, and
  always pass `--expect`.
- Undo only your own edits: `tandem undo --expect <revision>`, and
  `--count N` to undo several in one go (each undo is a new revision).
  It undoes nothing if a step is someone else's edit (it names it) or there
  are fewer than N steps. Don't reach for `--others` to get past that: the
  edit is probably Mike's, so check `tandem history` and ask.
- Use what Tandem does natively instead of workarounds:
  - `holdEdges` on a clip to hold its first or last frame, never a still
    exported from it (stills go stale and flicker);
  - `addTransition` for transitions (from the CLI, give each push its swoosh
    with `sound`, as docs/agents/sound.md shows);
  - `tandem cards` for section cards;
  - `zoomToRegion` for zooms, keeping 1080p shots at or under 150% on a 4K
    frame;
  - `redact` to hide a QR code, an email or a phone's notifications over a
    stretch, never copies of the clip cropped and linked by hand, and
    `tandem check --privacy` to find what needs it;
  - `placeMedia` with `anchor` (or `tandem assets use --anchor`) for
    stickers;
  - `tandem segments` for Mike's saved intro, outro and like-and-subscribe
    pieces;
  - `tandem join` (a dry run, then `--apply`) to make clips that play the
    file straight through one clip again, after putting a cut back, never a
    lift and trim by hand.
- New files you make (B-roll, sound effects, stills) go in the video
  folder, then `tandem media --refresh` adds them. Temporary files
  (ProRes masters before converting to HEVC with alpha, test renders) go
  in `$TMPDIR` or the scratchpad, never the video folder: Tandem adds
  anything that appears there. A file no clip uses leaves the project
  quietly when it's deleted, but it churns the media list meanwhile. A
  subfolder with a `package.json` (`motion-graphics/`) only counts its
  `out/`, so a Remotion project's `public/` and `src/` are safe to write.
- Find music, sound effects, stickers and icons with `tandem assets search`
  and add them with `tandem assets use <id> --at <time>`. Mike's shared
  library is `~/Movies/Tandem Library`.
- To export, `tandem export` writes the finished video (4K for a 4K frame)
  into `exports/`, once Mike has reviewed every agent edit. While any wait
  for him (`tandem status` lists them), it refuses and names the latest: on the
  Threadbear launch video an agent exported four times while its privacy
  blurs still waited, and Mike said "I didn't actually verify the blur
  looks good. I need to verify all that before you export it." Hand back
  and let him review in Tandem, then export. `--preset review` still
  exports, with a warning, for a copy to watch; `--unreviewed` makes a
  check export of a final preset (a 4K look at a zoom, say), never one to
  publish or send.
- **At sign-off, before the final export,** run `tandem rounds --log
  ~/dev/convex/convex-videos/review-log.jsonl`. It says how the review went
  round by round (Mike's comments and what they were about, the trims he
  made himself) and adds the video's line to the channel's log. Compare it
  with the last few lines of the log, and put what the comments keep
  asking for into this skill (or the skill it belongs in), so the next
  video's first hand-back doesn't need them.
