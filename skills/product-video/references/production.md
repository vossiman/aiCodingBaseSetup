# From approved shots to a cut

## Plan each transition and cue

For a signature transition, find a shape, action or sound that belongs to
both shots. Sketch the last frame of one and the first of the next. Match
the anchor's position, size and direction across the cut. For example, a
branch point in a Git graph can become the seed of a flower. A simple cut
is stronger when the audience needs to study the result.

For instance, a board for shot 03 might read as follows.

> **03 · 4.0–6.5 s · Two workspaces**
> Left, the original diff stays fixed. Right, an edit appears in a new
> checkout. Both panes come from the same recorded demo. Hold the changed
> lines side by side before cutting back to the untouched file.
> No narration. Caption “Your edits stay put.” A key clicks at 4.2 s, the
> music drops out at 5.0 s and the result holds in silence.
> I'd keep both files visible so the viewer can compare. Would you prefer
> that or a tight cut back to the original for a bigger reveal?

Keep a cue sheet alongside the frames. For each shot mark narration, exact
caption, ambient sound, synchronised effects, any music change and silence.
Give each cue a start, end and source. Try letting the next sound start
before the picture changes. Fit timing to recorded speech. Keep speech clear
over effects and music. Check the story also works muted when appropriate.

Capture from the intended build with safe demo data. Check footage for
notifications, personal details, credentials and uncleared media, including
broadcasts, in-game music and background audio. Use original or authorised
assets. Keep source and permission notes. Use the user's audio workflow or
the available original sound tools. Never lift audio from a reference.
Label concept imagery and placeholders. Distinguish them from product proof.

## Make the first moving shot

Use an existing project and renderer when available. Choose real captures
for interaction and gameplay, code for precise type and motion, and a 3D
render only when it adds something the capture cannot show. Pre-render
expensive shots independently. Keep each shot replaceable on one timeline.

For a new code-driven film, [HyperFrames](https://github.com/heygen-com/hyperframes)
can render a local HTML project. Set `HYPERFRAMES_NO_TELEMETRY=1` for all
HyperFrames commands. Skip external feedback and reports unless explicitly
requested. Use its skills for rendering guidance if present.

Check Node, Chrome and FFmpeg. For a new composition, use a temporary build
directory outside `out/`. Pin the renderer locally there with the package
manager. Copy only deliverables and rebuild inputs (including manifest and
lockfile) back as regular files. Keep caches, `node_modules` and symlinks
out of the handoff. Symlinks prevent `aicoding-worktree --done` from
transferring the files. Start rebuild instructions with the install step.

For a Canvas-only composition, set a fixed size, frame rate and duration on
the root, mark it `data-no-timeline` and draw frame zero. Redraw from absolute
seconds in an [`hf-seek` listener](https://hyperframes.heygen.com/concepts/frame-adapters)
using `event.detail.time`. Seed randomness and preload local assets. Compare
two exported frames during intended motion. With `data-no-timeline`, a
frozen canvas can pass the automated checks.

With the project's HyperFrames CLI, run these from the composition directory.
Adjust the time range to include the lead-in and landing of the chosen shot.
Use fresh output names for each pass.

```sh
export HYPERFRAMES_NO_TELEMETRY=1
npx --no-install hyperframes check
npx --no-install hyperframes render --strict --start 2 --end 6 -o proof-01.mp4
```

Omit the range for a full cut. Record the renderer version, required assets,
fonts and exact rebuild command with the source. If rendering is blocked,
finish the usable board and capture list and identify the missing input.

## Check the actual export

Inspect both sides and the middle of transitions, the first and last frames,
and the proof at delivery size. Check readability, cropping, caption sync,
unintended holds, dropped frames and audio cuts. Verify duration, dimensions,
frame rate and expected audio tracks with `ffprobe` or equivalent. Report what
you actually saw and heard, and any unverified playback. Deliver the cut,
editable source, approved script and board, captions if agreed and rebuild
instructions. Call out any remaining placeholders before calling it final.
