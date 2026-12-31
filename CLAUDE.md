# TG Drop Deck, working notes

An accessible soundboard. wxPython, screen-reader first, free and MIT licensed,
released under the TG Studios name alongside [TG Model Master](../TG%20Model%20Master/CLAUDE.md)
and [TG Chord Caller](../TG%20Chord%20Caller/CLAUDE.md).

Rebuilt August 2026 from The Tony Gebhard Show Soundboard 1.2. That app had no
surviving source, only a frozen executable. The class layout, the bank
structure and the whole keyboard map were recovered out of the binary before a
line was written, which is why they match exactly.

## Standing rules

- **No em dashes or en dashes. Anywhere.** Tony's rule, 2 September 2026:
  code comments, docstrings, commit messages, the changelog, the website, the
  user guide, spoken strings, all of it. Use a full stop, a comma, a colon or
  brackets, and write "1 to 0" rather than a range with a dash. An em dash is
  one of the loudest tells that a machine wrote something, and a screen reader
  either skips it or says "em dash", neither of which is the sentence.
  `python tools/nodashes.py` reports them and `--fix` removes them, but **read
  the diff afterwards**: a dash swapped for a comma leaves comma splices, and
  the tool cannot tell a good comma from a bad one.

- **Mac work does not touch Windows files, and Windows work does not touch
  Mac files.** Tony's rule, 8 September 2026: "if we're on mac, you do not
  modify a single windows code. you can look at it for an analysis, but, no
  modifications." The two apps mirror one another in FEATURES. They are
  separate code, separate operating systems and **separate version numbers**.
  Read across the line freely, write across it never.

  This was not a tidiness rule when he made it. `tools/release_mac.py` read
  its version out of `dropdeck/constants.py`, so eight Mac releases bumped
  the WINDOWS app's version from 3.5.2 to 3.5.28 while the newest Windows
  installer in existence was 3.5.2. A Windows build claiming a version above
  anything the feed can serve answers "you have the newest one" for ever, so
  no Windows fix could ever have reached him again. One line, no Windows code
  changed at all, and the update channel was off the air.
  `tests/test_version_separation.py` asserts each build cuts its own version.

Inherited from the other TG Studios apps, and not negotiable here either:

- **wxPython only.** Never tkinter.
- **Every user-facing change gets tested with NVDA actually running.**
- Do not rewrite a control's accessible `Name` on **value** change. Rewriting
  it on an **edit** is required, see the two halves of `SoundButton.refresh`.
- Runs on the **global** Python 3.13.5, no venv, same as the other apps.

And specific to this one:

- **An output stream asks the sound card for NOTHING, and that is load
  bearing.** `C.OUTPUT_BLOCKSIZE` is zero, which means PortAudio calls back
  with however many frames the card is ready for. Every output shipped with a
  fixed 512 until 3.6.0 and on a virtual audio cable that quietly destroyed
  the sound.

  Measured 9 September 2026, Drop Deck's own mixer playing a 1 kHz tone into
  VB-CABLE with the far end of the cable recorded and analysed, ten runs at
  each size, counting how much of the tone never arrived:

  | Output buffer | Runs that lost audio | Median lost | Worst |
  |---|---|---|---|
  | 512 | 7 of 10 | 2.67 per cent | 7.39 per cent |
  | 1024 | 6 of 10 | 0.06 per cent | 0.74 per cent |
  | 2048 | 0 of 10 | none | none |
  | 0 | 0 of 10 | none | none |

  **Zero is not a trade of latency for reliability**, which is the reason it
  is zero rather than 2048: PortAudio reported the same 22 ms with zero as
  with 512, and 85 ms with 2048. A soundboard cannot spend 85 ms on the way
  to a pad.

  What it sounded like: about six gaps a second, four milliseconds each, so a
  1 kHz tone read 974 Hz on a cycle count. Tony, 9 September 2026: "a change
  in pitch, a little choppiness" going into TeamTalk.

  **PortAudio reported no underrun at all throughout**, which is why nothing
  ever said so, and why `Mixer._callback` now times itself against
  `C.LATE_BLOCK_FACTOR` rather than taking the driver's word for it. Do not
  put a number back here without repeating that measurement.
  `C.BLOCKSIZE` is a different thing and is still 512: it is the microphone's
  input stream and the size every test renders by hand.

  **Zero is not worse anywhere**, which was checked and not assumed.
  PortAudio's reported output latency: the system default output 209 ms at
  512 and 180 ms at zero, the same speakers under WASAPI 23 ms and 22 ms,
  the cable 22 ms either way.

  **And that measurement found a separate thing worth knowing: the Windows
  system default output goes through MME, and MME is about two hundred
  milliseconds however it is asked.** The same sound card chosen explicitly
  under WASAPI is twenty two. On a soundboard, whose whole promise is that
  nothing goes between a keypress and a sound, that is a ninefold difference
  sitting behind the word "default". `output_devices()` already lists WASAPI
  first. **Since 4.0.0, System default opens Windows' default card through
  WASAPI shared mode**, never exclusive, with MME only as a fall back that is
  said once (`mixer.wasapi_default`). Measured 24 November 2026: 180.3 ms
  before, 22.0 after. The default microphone goes the same way. PortAudio
  fixes every default when it starts, MME's included, so a Windows default
  changed mid session is not followed until restart, as before.

- **Quicker sound is opt in, and Ordinary is the path above untouched.**
  Kevin Reeves, 31 December 2026, 4.1.0. `speed.py` decides, `fastaudio.py`
  is our own WASAPI stream (ctypes, IAudioClient3 where the card has a small
  step), `asiohost.py` is a SECOND copy of sounddevice over the
  `*-asio.dll` it already ships, so the one everything else uses never loads
  a driver. Things measured that must not be undone:
  - **A card that agrees is not a card that works.** Tony's Realtek accepted
    256 frames to itself and then asked every 512, half speed, no error.
    `prove()` times every quick stream before it is trusted.
  - **One step in hand is not enough on every start**, so `spare` begins at
    a quarter and grows each time the card runs dry, to the one whole step
    PortAudio keeps.
  - **soxr above LQ hands audio over in 19 ms lumps** whatever it is fed, and
    the ring then holds a lump more. Your own voice uses LQ on Quick; a
    source and Ordinary keep HQ. That alone was 17 ms of the presenter's
    voice.
  - **A virtual cable is always played the ordinary way**: nobody listens to
    it and Quick broke up on it.
  - **Exclusive is never offered on Windows' own default card**, because the
    screen reader is on it, and `speed.best` never lands on it.
  - **The microphone and the output on one ASIO driver are one callback**
    (`asiohost.Hub`), so `_Ring._in_step` holds nothing back.
  - A driver is loaded only inside `speed`'s guard: a run that never came
    back from one leaves ASIO alone at the next start.
  No ASIO interface was attached when this was written. ReaRoute, the only
  driver that loaded, runs at the wrong pace with Reaper closed and is
  refused. `tools/check_latency.py`, `check_voice_delay.py` and
  `check_air_delay.py` measure real cards. `tests/test_4_1_0.py`.

- **A source is read ONCE per callback, so mix minus is a SUBTRACTION.**
  `SourceGroup.read_air_minus` returns the air sum and the same sum less one
  member, off the single read everything else already does. Reading a source
  takes the audio away from it, so summing twice would give each sum half a
  voice, and that is not an optimisation to undo: it is the only way both
  sums can be right. Everything upstream of `_soft_clip` is a plain addition,
  which is what makes the subtraction exact, so **the two sums must both be
  finished before either is soft clipped** and a shared array must never be
  clipped twice.

- **The confidence feed cannot loop, and the reason is one method.**
  `send.Confidence.read_air` returns zeros. `SourceGroup` sums `read` into
  what the presenter hears and `read_air` into what goes out, so a member
  that answers nothing to the second one is heard and never sent. That is why
  it is an `extras` member of the group rather than anything cleverer, and it
  is why hearing the send cannot put the send inside itself.

- **A mix minus that is not happening must never look like one that is.**
  `board.send_minus` names a source, by NAME, because a list gets reordered
  and an index would silently start excluding somebody else. A name matching
  nothing means everything goes out, and `DropDeckFrame.send_report` says so
  in as many words. Without that sentence, a source renamed on a Tuesday is a
  call full of echo on a Wednesday with nothing anywhere to explain it.

- **The bank NAMES are the user's; the bank BEHAVIOUR is not.**
  `board.bank_names` is a `{bank: name}` dict shared by reference with every
  `Slot`, which is why renaming a bank is one assignment and eighty labels
  follow. Renaming must stay purely cosmetic: bank 3 is the looping bank and
  bank 4 takes custom hotkeys because of `C.LOOPING_BANK` and `C.BANK_MISC`,
  never because of what the tab says. `_set_bank_name` says so out loud when
  you rename either of them, and `tests/test_feedback_2_4.py` asserts it.
  David Goldfield asked for this; do not let a later feature key off the name.
- **A slot may hold a folder instead of a file**, and then plays a random one
  of its sounds per press, Brian Hartgen's chart-countdown case. `is_folder`
  is `os.path.isdir(filepath)`, so there is no second kind of slot to keep in
  sync. Two rules: **the scan never happens on the trigger path** (the cache
  warmer and the assign dialog do it; a press uses the last scan), and
  **`pick_file` never returns the same file twice running** when there is
  anything else to pick, because that is the difference between random and
  broken.
- **The playlist runs on two decks and a cue point.** Every item says how
  long before its end the next one starts; that number is the crossfade, and
  a crossfade is the outgoing voice riding down while the incoming one comes
  up on the other deck. `PLAYLIST_DECK_A`/`_B` are slot indices above the
  eighty pads, so the mixer needs no special case for any of it. The cue
  arithmetic runs on the **ticked** items only - an unticked track keeps its
  place in the list and is stepped over.
- **A crossfade is measured from where the MUSIC stops, not where the file
  does.** `Track.playable_end` is the duration less `tail_silence`, measured
  once by `audiofile.tail_silence` on the background pass and saved with the
  board. This is the whole of Brian Hartgen's "the song is playing out in
  full and the second one is fading in": an MP3 carries a second or two of
  digital silence on the end, so cueing three seconds from the last sample
  put most of the crossfade inside that silence. Nothing on the cue path may
  go back to using `duration` directly.
- **The incoming track comes in AT LEVEL and the outgoing one rides down.**
  `C.SEGUE_FADE_IN` is thirty milliseconds and exists only so the first
  sample cannot click. Both tracks ramping is a DJ blend, not a radio segue,
  and it is what made a crossfade sound like a hole. And every handover gets
  at least `C.SEGUE_LEAD`, a fifth of a second, even with the crossfade at
  zero: waiting for a drop's last sample means waiting for a tick to notice
  and then for the next file to open, and you hear both.
- **The running order is a wx.ListCtrl with EnableCheckBoxes, and it has to
  stay one.** A wxCheckListBox on Windows is an owner drawn list box with a
  tick painted on it: MSAA never knows the tick is there, so a screen reader
  announced nothing when you arrowed and nothing when you pressed Space. That
  was the deal-breaker in Brian's report. A list view has real check boxes,
  real columns, and it receives Return, which a list box on a frame never
  does. Three consequences that are easy to undo by accident: **the title is
  column 0** because that is what first letter navigation searches, **no
  running order number goes in front of it** for the same reason, and
  **Space raises ITEM_ACTIVATED as well as toggling the tick**, which
  `_space_pressed` in `playlistview` is there to tell apart.
- **The frame's bare-key hotkeys stand down while a text box has focus.**
  An accelerator table on a frame is consulted BEFORE the control with
  focus, so every digit typed into the crossfade box fired a pad and the box
  could not be typed into at all. Vetoing it in `wxEVT_CHAR_HOOK` does not
  work: measured on wx 4.2.5, the hook runs first and the accelerator fires
  anyway. So the table itself is swapped, in `_apply_accelerators`. Two
  things it has to be driven by, not one: `EVT_CHILD_FOCUS` for speed, and
  `EVT_IDLE` because **focus moving into a wx.SpinCtrlDouble raises no child
  focus event at all** - it is a composite and the focus lands on the edit
  box inside it. Also measured. And `_focused_action` refuses while a text
  box has focus, because Delete and F2 come from the menu bar's own
  accelerators, which no swapping of this table can reach.
- **Playlist rows never say "playing", and pads never relabel under focus.**
  Same rule, two places. What is on air is *spoken* (`_playlist_moved`) and
  answered on demand by `Ctrl+L`. Rewriting the row a screen reader is
  standing on, at the moment a song changes, is the thing this app does not
  do.
- **The microphone ducks by being OPEN.** Not by level, not through a gate:
  `MicInput._publish` puts a flag on the shared `DuckBus` when it opens and
  takes it off when it closes, which is why it ducks a bed playing out of a
  different sound card. A gate that opens on your voice clips the first
  syllable of every sentence; one that hangs open ducks the bed when you
  cough. **Monitoring is added after the duck** in `Mixer.render`, or the
  voice would duck itself, and a monitor that starves or throws returns
  silence rather than stalling the output callback. Duck further while I am
  talking (`board.talk_duck`, 4.0.0, off by default) is a second stage on
  top of that floor: it goes further down only while the voice is above
  `C.TALK_THRESHOLD_DB`, and the open microphone is still what ducks.
- **`_mic_off_air_reason` is the one answer to whether the microphone goes
  out.** Both air functions (`apply_source_mixing`, `_sync_air_taps`) set
  `mic.on_air` from it, and Ctrl+M, the go live summary and the status bar
  say it, so what the app says can never disagree with what goes out. A
  guard asks whether a loop WOULD exist, never what a setting used to be:
  a Preferences guard that compared against the live board was blind to a
  station loaded inside the same window (Jackson and Mark, 24 November 2026).
- **The microphone channel keeps the meaning it was saved with.** `mix` is
  the plain average, exactly 3.10.1's "Both, mixed together" and the Mac's
  `mix`. `voice` picks the side with a voice on it, which takes a microphone
  on one input of a two input interface to full level without the other
  input's hiss, and is the default for the demo and a first start only;
  File, New keeps the board's choice. Picking a side on old boards made a
  one microphone setup 6 dB hotter overnight and two hosts pump at every
  turn, which is why an existing board keeps `mix`.
- **A device source can be stereo, and an existing one is never moved to
  it.** Timaev_music, 13 December 2026: a DJ program on a virtual cable
  arrived in mono here and in stereo in TeamTalk. A device source is a
  `MicInput`, which folds two channels to one, so `mix`, `left` and `right`
  were all mono. `stereo` (4.0.2, `C.SOURCE_CHANNELS`) passes the first two
  channels through and is what a source ADDED starts on. A saved source keeps
  `mix`, and so does a missing or unknown value, because a microphone on one
  input of an interface would move to one side. The microphone is never
  offered `stereo`. `tests/test_4_0_2.py`, and
  `tools/check_source_stereo.py` through a real cable.
- **The on air sound shapes what goes out, never what the presenter hears.**
  `dsp.ProgramChain` runs once each in the stream, both recorders and the
  send, after their bus sums the cards, each with its own state, and the
  mixers skip the air soft clip only while it is active. The leveller holds
  only while `DuckBus.music_down`, a mixer's duck gain really below unity,
  never merely because a microphone is open: holding on an open microphone
  left a hot master 10 dB over the target for as long as somebody talked.
  The ceiling, `dsp.TruePeakCeiling`, is aimed at the true peak with 56
  samples of lookahead (1.2 ms at 48 kHz) on the program path only. Ordinary
  music on Gentle or Firm stays under it; Off, or hard material such as
  noise, can come out up to about a decibel over, which is why Firm starts at
  -3. **Every block is made finite first**: one inf in a glitched file took
  the ceiling's gain to minus infinity and silenced the stream, both
  recordings and the send for the session, still saying ON AIR. Alt+Shift+P
  bypasses it with a 50 ms crossfade, is never saved, is shown wherever the
  air state is, and yields to a bank 4 pad that already had the key. On for
  new boards and the demo, off for boards that existed before it.
- **Loudness is measured on the background pass, never on a press**, and the
  numbers belong to one version of one file: path, size and modification
  time, checked on every pass and when the window comes back. Numbers read
  from a board file may only cut until they are checked here. A trim the
  user set wins, 0 dB included (`trim_set`). Nothing is boosted past its own
  peak headroom, because the presenter's output has no limiter. **A pass
  never writes a new board nobody has touched**, or looking at the demo
  made it the board that opened next time (Mark, 24 November 2026).
- **The send's loop guard goes by the cable's own name, never by the
  registry.** Windows pairs a device's two ends by the card, so a headset's
  speakers and microphone look like a loop and a guest gets taken off the
  air. Only a known virtual cable's other end, or a Loopback or Stereo Mix
  input on the card being sent into, is refused (`routing.loops_back`). A
  false refusal is worse than a missed loop (Mark, 24 November 2026).
- **Nothing opens a microphone except a keypress.** Not startup, not loading
  a board. `mic_monitor`, the device and the gain are saved; whether it was
  ON is deliberately not, and there is a test that says so.
- **The digit map is frozen.** `1`-`0`, `Shift`, `Ctrl`, `Ctrl+Shift`,
  `Alt+Ctrl`, `Alt+Ctrl+Shift` across four banks of twenty. It is muscle
  memory built over years. A new feature gets a new key; it never takes one
  of these. Global hotkeys in 2.1.0 took `Ctrl+G` and nothing else.
- **The function key row moved once, in 2.2.0, and Tony signed it off.**
  `F2` renames, `F3`/`F4` are the sound volume, `F5`/`F6` are still the beds.
  It was `F2`/`F3` volume and `F4` rename, inherited from Soundboard 1.2,
  until David Goldfield pointed out that `F2` renames in every other Windows
  program. Do not "restore" it: `tests/test_feedback_2_2.py` asserts the new
  layout, and the digit map above was not touched.
- **`Ctrl+F` searches, and `Ctrl+E` still does too.** `Ctrl+E` was the search
  key for two releases. A key someone has already learned does not get taken
  away to tidy up; both are registered and both are documented.
- **A global hotkey always needs a modifier.** `globalhotkeys.parse` refuses a
  bare key and there is a test for it. RegisterHotKey on a bare key takes that
  key away from every other program on the machine, including whatever the user
  is typing into.
- **A pad's label is rewritten the instant the user edits the slot, and never
  while it is only the mixer talking.** `SoundButton.refresh` decides which it
  is by comparing `slot.button_label(False)`, the label with the "playing"
  word left out, against `_last_content`. An edit lands immediately, focus or
  no focus, because a screen reader has to answer "did that apply?" without
  the user tabbing away and back; that was Brian Hartgen's 2.3.0 report and it
  made every edit in the app look ignored. A sound starting is still deferred
  until focus leaves, because rewriting the Name under the user's fingers
  restarts the announcement mid sentence, on air. `set_slot` is the third
  case: a pad now pointing at a different slot is relabelled unconditionally.
  `tests/test_feedback_2_3.py` asserts all three.
- **The bed fades are settings, not constants.** `board.bed_fade_in` and
  `board.bed_fade_out`, pushed onto the mixer in `__init__`, `_adopt` and
  `_on_settings`, defaulting to `C.FADE_IN_BED` / `C.FADE_OUT_BED`. **Zero is
  a supported value and means the bed plays exactly as recorded**, a bed cued
  on its first beat cannot ease in. Nothing on the path may use `or` to
  default them; `Board._fade` clamps to `0`-`C.MAX_BED_FADE` and falls back
  only on something that is not a number. Sound effects never faded and this
  setting does not reach them.
- **No two commands may share an id, and a `_BASE` is a RANGE.**
  `ID_STATION_BASE` sat at `wx.ID_HIGHEST + 410` with twenty stations behind
  it, so it ran to 429 and swallowed `ID_SHOT` at 411 and `ID_STREAM_HELP` at
  412, both added later in the 400s by somebody reading the list as single
  numbers. Two handlers bound for one id on one window means **the last one
  bound wins**, `_on_pick_station` is bound after both and never calls
  `Skip`, so `Ctrl+Shift+F` reached the station picker and did nothing. It is
  at 700 now, above the slot block, and `tests/test_3_4_1.py` expands every
  `_BASE` by its span and asserts nothing overlaps.
  **Every test passed for the whole time it was broken**, because they all
  call the handler directly and the fault was in the binding. This is the
  same lesson as the crossfade box and Enter on a playlist row: a key is only
  really tested by pressing it. `tools/check_video_key.py` does that, and it
  runs a KNOWN GOOD key first as a control, so "the simulator could not
  deliver it" is never mistaken for "the app ignored it".
- **A STATE is a check box and an ACTION is a button.** Source control shipped
  in 3.4.0 with a mode: left and right cycled Mute, Solo, Rename, Remove and
  Space did whichever you had landed on. Tony asked for the mode on
  5 September and asked for it to go on the 8th, and he was right both times.
  A mode has to be remembered and announced, because nothing on screen says
  which of the four you are on. A check box says what it is the moment focus
  lands on it, and Space toggles it the way Space toggles every check box in
  Windows. **A wx.ListCtrl has one check box per ROW, not per column**, so
  mute and solo could never both be ticks in the list: they are two check
  boxes under it and the list keeps saying both as text columns.
  **`SetValue` raises `EVT_CHECKBOX`**, so syncing the boxes to the selected
  row must be guarded (`_syncing`) or arrowing down the list writes the
  displayed value back onto every source it passes, silently muting them.
  There is a check for exactly that.
- **Where Ctrl+B sends the show is a menu, not a checkbox.** `board.live_to`
  picks between the radio station and the video platform, and until 3.4.2 its
  only control was one box on the **Video** streaming page reading "Go live
  here when I press Ctrl+B". So the answer to "where does my show go" lived on
  the page for one of the two answers, and a board with both set up gave no
  sign a choice existed. It is **On air, Streaming location** now, one radio
  group, one dot. The checkbox stays and the two move together, because a
  control someone has already learned does not get taken away.
  **A separator starts a NEW radio group in wx**, so the saved setups cannot
  live in that menu after one: they kept a tick of their own and the menu
  showed two dots at once. They are a submenu, which is also honest, because
  loading a setup overwrites both Preferences pages rather than choosing
  between them.
  **And the menu says the station's NAME.** `server_label` returns "Icecast,
  or Liquidsoap harbor", which is right in the Preferences dropdown where
  somebody is working out which entry covers their server, and nine words to
  say "Blindside Radio" on the way to air. `preflight.where_it_goes` leads
  with the user's own name and falls back to the software only when there is
  none. Tony asked for this in those words.
- **Ctrl+B asks; a pad never does.** `board.ask_before_live` puts a summary
  in front of going live, and that is not a breach of the rule below it: a
  pad is muscle memory in the middle of a show and going live is a decision
  taken once, at the top of one. `GoLiveDialog` makes Go live the default
  button so `Ctrl+B` then Enter is still the whole gesture, and the checkbox
  inside it turns the question off for good. **The way back on is in
  Preferences**, on the Audio streaming page, because a "do not ask again"
  with no way back is a one way door.
- **The asking lives in `toggle_stream`, NOT in `start_stream`**, and that is
  load bearing. `start_stream` is called by anything that wants the show on
  the air; `toggle_stream` is called by a person pressing a key, and only a
  person can answer a question. Putting the dialog in `start_stream` hung
  every test in the repository that goes live, for ever, on a window nothing
  could click: `test_recording` stopped dead at "Recording and streaming at
  the same time" and `test_stream` printed nothing at all. It is the same
  trap as the `wx.MessageBox` one below, in a new place, and
  `tests/test_3_4_1.py` now asserts `start_stream` opens no window.
- **`preflight.py` imports no wx and touches no network**, which is what
  makes every warning testable one at a time rather than by going on the air.
  Anything it needs about the running app is passed in. A new warning goes
  there, not into `start_stream`, and it gets a check in
  `tests/test_3_4_1.py` next to the others.
- **A source that fills a canvas rather than failing cannot fall back**, and
  that is why the pre-flight exists at all. `ImageSource.frame` returns a
  background-filled rectangle for a file that has been moved, so
  `FallbackSource` never fires, `on_fallback` never fires, and the whole
  broadcast is a dark rectangle that looks deliberate. Warn before the air,
  because nothing downstream will.
- **The picture can be changed while live, and the reason it is safe is
  worth keeping.** Size, pixel format and frame rate go on the codec context
  once, inside `RtmpDestination.connect`, before the FLV header and the H.264
  sequence header go out. `_pump_video` asks every source for
  `frame(self.width, self.height)`, so a source is TOLD the size and never
  chooses it. Video PTS counts `_frames_sent` against the audio sample clock,
  so a swap cannot move the timeline: no keyframe is forced and no session is
  renegotiated. `Streamer.set_video_source` holds the new source as well as
  handing it on, because a reconnect rebuilds the destination from the
  settings snapshot and would otherwise put the picture back to whatever it
  was at `Ctrl+B`. **The new source goes on the air before the old one is
  closed**, or a camera's half second to first frame is half a second of card.
- **An `--exclude-module` beats a `--collect-all`, and the loser says
  nothing.** `PIL` had been excluded from the build since it was a tools-only
  dependency, so the first 3.5.0 build shipped every Pillow `.py` file and
  **not one of its native modules**. Nothing raised. Pillow imports fine
  without `_imaging`, the text renderer answers None, the card falls back to
  its blocky font and the overlay draws nothing, all silently, and the
  selftest passed. **The selftest now opens a font and draws a tile and
  checks the pixels**, which is the only check that would have caught it.
  The lesson generalises: for a bundled library, prove it WORKS in the
  frozen build, never that it imports. It also cost a wrong number in
  the changelog: the broken build was 3 MB smaller than the working
  one, so "the download barely grew" was measured against a build
  with the feature missing. **A size taken from a build you have not
  proved is a size for a different program.**
- **A colour is chosen by NAME and judged by NUMBER, never by a swatch.**
  `colours.py` offers a short list of named colours and scores every pair
  with the WCAG contrast ratio, and the picker says the score as you arrow:
  "gold, easy to read, 8.6 to 1". A colour wheel is not an answer for
  somebody who cannot see it, it is the question restated.
  **The number happens to be the right one for video too, and that was
  measured rather than assumed.** 4:2:0 stores colour at half the resolution
  of brightness, so a pair whose contrast is carried by HUE has nothing left
  after encoding: measured 8 September 2026 through the real encoder, the
  pure primaries red and blue have a greyscale edge of 0.0 before encoding,
  and the palette's own red on blue has one twentieth of a good pair's and
  comes back as chroma bleed. WCAG contrast is a brightness ratio, so it
  condemns exactly those pairs without knowing anything about video.
  `tests/test_colours.py` runs the real encoder to prove it, and asserts
  every shipped preset clears the target. **A preset that ships unreadable
  is worse than no presets**, because somebody who cannot check it has no
  reason to doubt it.
- **The picture goes out as BT.709, limited range, and SAYS SO.** Both
  halves were wrong until 8 September 2026 and neither raised anything.
  Measured: `frame.reformat(format="yuv420p")` converts with the **BT.601**
  matrix, so pure red left this app as Y=81 and pure blue as Y=41, where
  BT.709 wants 63 and 32. Every player assumes BT.709 for anything 720p or
  larger, so the app was sending standard definition colour weights on a
  high definition picture. And nothing was tagged, which is the failure that
  actually reaches a viewer: a player that has to guess the range guesses
  wrong, and that is what "washed out" and "crushed" look like.
  `dst_colorspace=C.RTMP_COLOURSPACE` fixes the conversion and `_tag_colour`
  plus the x264 parameters fix the label. **The x264 parameters are not belt
  and braces: an FLV carries no colour metadata of its own, so for an RTMP
  stream the H.264 sequence header is the only place a tag can travel.**
  `tests/test_colours.py` encodes a real FLV, reads the tags back and checks
  white, red and blue land on 235, 63 and 32.
- **Contrast and fraying are two questions, and one number answers one of
  them.** The first version of this said the WCAG ratio caught "both the
  unreadable and the unencodable", and that was too strong. Contrast is a
  brightness ratio and brightness is the half of the picture 4:2:0 keeps
  intact, so it does predict what a viewer can READ. It is blind to the
  edges: a strongly coloured letter keeps its shape and frays at its border
  however good its ratio, and measured at 1 Mbps and 6 Mbps the error on a
  red letter was **the same**, because subsampling and not bitrate is what
  does it. So `fringing()` is a second score with a different repair. Gold on
  navy is the case that proves they are separate: 8.6 to 1, easy to read,
  and 83 per cent saturated. The picker shows them in two columns for that
  reason, and **no shipped preset uses a fraying colour for the WORDS**,
  which is asserted rather than intended.
- **A coloured rule is an even number of pixels high.** Colour is stored one
  sample per two by two block, so an odd-height coloured line straddles two
  of them and shares each with whatever is beside it. Measured: a one pixel
  red rule lost 57 levels of colour, two pixels lost 12, and **three pixels
  lost 17, worse than two**. `height // 240` is 3 at 720p, so the app was
  drawing the worst case at the commonest size. `colours.even()` now rounds
  it, and never below 2.
- **The shot check ASKS; everything else here MEASURES. It is a second
  opinion and it is never load bearing.** `vision.py` sends one still of the
  picture going out to Claude, ChatGPT or Gemini on the user's own key and
  reads the answer back. Three rules, and all three are checks in
  `tests/test_shotcheck.py`. **It is never on the path to air**: it has its
  own key, its own thread, and `toggle_stream` and `start_stream` do not
  mention it, which is asserted by reading their source. **It never raises**,
  because somebody who cannot see the screen cannot debug a traceback in a
  status bar, so every failure is a sentence naming the thing to go and
  change and an HTTP code is never shown. **And a screen is never sent
  without asking, EVERY time.** Not once, not remembered: a yes given about
  one screen is not a yes about the next one, and the person answering
  cannot look at the frame to see what is in it. That asymmetry, that the
  reason the feature exists is the reason its user cannot vet what it
  uploads, is the whole argument for the repeated prompt. Tony chose it on
  8 September 2026 when it was put to him.
  **The key goes in Credential Manager under its own prefix**, never in
  `board.json`: a vision key is billable, so a board sent to somebody else
  would hand them a bill. **The picture described is the one GOING OUT**,
  overlay and all, rather than the camera queried separately, which is
  simpler and more honest: it catches the card still being on air when you
  thought the camera was.
  **Speed is part of the model choice and was measured**, not assumed. Same
  picture, same prompt: `gemini-flash-latest` 66.8 seconds,
  `gemini-3.6-flash` 3.2, `gemini-flash-lite-latest` 1.1, all three usable.
  The slowest was better written and not sixty seconds better. **Defaults are
  moving aliases where a provider publishes one**, because `gemini-2.0-flash`
  was already a 404 and `gemini-2.5-flash` answered "no longer available to
  new users" on a live key the day this was written. And a thinking model
  spends `maxOutputTokens` on thinking FIRST: without a ceiling one returned
  the eighteen characters "There is no camera" and stopped mid sentence.
- **Ctrl+Alt plus a letter is AltGr, and Windows never delivers it.** Asked
  for as Alt+Ctrl+B on 12 September 2026 and it cannot work. Measured with
  real synthesised keystrokes, same handler, same id, one variable: Ctrl+B
  arrives, Alt+Shift+B arrives, **Alt+Ctrl+B fails three times out of three**.
  wx builds the accelerator quite happily (flags 3, keycode 66) and Windows
  simply never sends it, so the menu advertises a key that does nothing, which
  is the worst shape a key can have. Alt+Ctrl+Shift+S escapes it only because
  Shift takes the chord back out of AltGr territory. **Alt+Ctrl is for the
  frozen digit map and nothing else.** New keys go in the Alt+Shift or
  Ctrl+Shift families, which are measured to work.

- **Run `tests/test_3_4_1.py` the moment you add an id, before you touch
  anything else.** `ID_STREAM_TOGGLE_AUDIO` was given ID_HIGHEST+420, which is
  `ID_SEND_SETUP`, so the new key opened the send window and the handler never
  ran whatever chord was on it. The overlap check has existed since 3.4.1,
  catches it in one second, and was not run: instead the failure was chased
  through three different key combinations and blamed on Windows, which was
  only half true. A guard you do not run is a guard you do not have.

- **A menu mnemonic namespace is one per open LEVEL, which is what Windows
  does.** `tests/test_menus.py` used to pool a top level menu with all its
  submenus, deliberately stricter, and by 3.8.2 that strictness was the
  binding constraint rather than a protection: On air had 22 of 26 letters
  spoken for and the four spare ones (j, q, x, z) appear in no label anybody
  would write, so the menu could not accept another item at all. Within one
  level the rule is unchanged, and that is the half that matters: two items
  you can see at once must never answer the same key.

- **Two destinations need two of everything that NAMES them.** `stream_name`
  was the radio station and was also printed as the video channel, so the go
  live summary said "Blindside Radio, on YouTube Live" about an Icecast
  station and a YouTube channel that have nothing to do with each other.
  `video_name` exists for this and is allowed to be empty, because a platform
  with one address speaks for itself and an invented name is a new untruth in
  place of the old one. The address fields were split in two for exactly this
  reason one release earlier; the name is the same trap wearing a different
  hat, and `stream_bitrate` is still shared and still waiting to bite.

- **The picture belongs to the APP, not to where Ctrl+B is pointed.** Tony,
  12 September 2026: "ice cast, shoucast, is not the same as facebook and
  youtube." Since 3.7.0 a recording carries a picture, so `board.live_to` is
  the wrong question for every picture key, and three of them refused to work
  at all on a radio board: Alt+Shift+V would not open, Alt+Shift+T would not
  open, and Ctrl+Shift+V answered "Nothing" while a picture was being written
  to a file. **Nothing on the picture side may gate on `live_to` again.** The
  one place that question is still right is `_build_picture`, because a
  stream to an Icecast station genuinely has nowhere to put a picture and
  opening a camera for it is a light on in the room for nothing;
  `picturefeed.wanted_for` is that question and it is asked in one place.

- **One picture pipeline, reference counted, because a camera has ONE
  owner.** `picturefeed.PictureFeed`. Four things want the picture (the RTMP
  stream, the file recording, the preview behind the shot check, and the
  framing watcher) and each of them used to build its own with
  `picture.build`. That is not a performance problem, it is a correctness
  one: measured 12 September 2026, a second `CameraSource` on one device
  kills the first one's reader thread **for good**, `start()` will not
  relaunch it, and the app then blames another program for a camera Drop Deck
  is holding itself. `picture.build` has exactly one caller now and it must
  stay that way. Start on the first taker, close on the LAST, and put a new
  source in before taking the old one out.

- **`start()` is where a capture lives, and a source that was never started
  looks perfectly healthy.** This is the whole of the fault Tony reported.
  `ui._record_picture_run` built a source and did not start it, so every
  `frame()` answered None, `FallbackSource` substituted the card, and a
  recording of a card with his station name on it was written with every
  count correct and nothing said. Measured: 175 frames in six seconds, mean
  pixel difference from a freshly drawn card **zero**.

- **"Not yet" and "broken" are different answers.** `FallbackSource` treated
  the first None as a failure, latched onto the card for
  `PICTURE_RETRY_SECONDS` and announced that the picture had stopped, about a
  camera that was still opening. Measured: five of the first eight seconds of
  a split screen recording, and a spoken sentence that was false in the
  alarming direction. `_starting()` tells them apart, and the grace is **opt
  in**: only a source that counts its own `frames_read` can claim it, so a
  stand-in with neither an error nor a frame count keeps the old behaviour
  and the checks in `tests/test_video.py` still describe something real.

- **`Overlay.draw_on` never writes the array it is given, and that is not
  tidiness.** Two silent faults lived in the in-place version. `CardSource`
  hands back `np.asarray(pil_image)`, which is READ ONLY, so it raised
  `ValueError` into a swallowed except and **the overlay had never once been
  drawn on a card, on any path, since 3.5.0**: measured off a real stream, a
  lower third 1.33 grey levels from a bare card, which is absent, while
  Ctrl+Shift+V read the words out. And every source hands back its own
  CACHED array, so drawing in place drew into the cache: changed words piled
  up, and repeated blending converged a panel to fully opaque within four
  passes. A copy is about a millisecond at 720p against a 33 ms budget.

- **More stamp lead puts the content LATER, not earlier.** The name says the
  opposite and it cost two wrong guesses. Swept 12 September 2026 with
  `tools/check_recording.py`, one variable, sixteen seconds a run: lead -2
  gave +1.1 ms, **-1 gave +0.6 ms**, 0 gave -30.0, +1 gave -65.4, +2 gave
  -98.6. Exactly 33 ms a frame and monotonic. `RECORD_TAP_LEAD_FRAMES` is
  -1 because `FrameTap.take` hands over the oldest of two. **Sweep it, do
  not reason about it**, and if `FrameTap.DEPTH` changes, sweep it again.

- **Read the pixels, not the boxes.** The container says a recording's video
  starts 66.7 ms after its audio, and with `empty_moov` there is no edit list
  to correct the reorder delay, so from the headers the sound leads the
  picture by more than a viewer tolerates. Setting `bf=0` fixes the headers
  and **moved real sync 20 ms the wrong way**, measured off the decoded file
  against the decoded audio, for 14 per cent more bytes. The decoder applies
  the offset consistently. Same rule as the BT.601 colour fault, from the
  other direction: the file's numbers are the answer and its headers are not.

- **A one slot handover between two independent clocks loses a quarter of the
  frames.** The producer runs at 30 Hz and the recorder is clocked by the
  audio, so they beat: measured by burning a decodable index into every
  produced frame and decoding the file back, **455 of 1800 pictures (25.3 per
  cent) never arrived** at 640x360, with the same share of the file being
  duplicates, and six of twelve single frame events vanished completely.
  `FrameTap.DEPTH` is 2 and `take()` hands over the OLDEST, which is what
  makes the file carry the motion that was captured. Deliberately not deeper:
  a deep queue lets a slow encoder play stale pictures late, which the
  original one slot design was right to avoid.

- **A card is cheap to encode and a real picture is not, so a static picture
  proves nothing about the encoder.** `RECORD_VIDEO_PRESET` was "medium" and
  had always been encoding a card. Measured with real screen capture: medium
  is 34.57 ms a frame against a 33.33 ms budget, so it cannot sustain 30 fps,
  the ring backs up and the file **deletes audio**. veryfast is 17.85 ms for
  a file about one per cent larger. Any change here needs the measurement
  repeated with a MOVING picture.

- **Two recorders are two files with two faults.** `_on_record_state` was
  handed to both, and `videorecord.FAILED` is the same string as
  `recorder.FAILED`, so a disk fault on the MP4 ran the audio recorder's
  teardown: the WAV was abandoned mid write with its thread still alive, the
  menu label reset, nothing was said about it, and the show ended up in
  neither file. Anything given to both recorders has to work out which one it
  is talking about.

- **`_stream_settings` answers for the DESTINATION, so it is the wrong place
  to ask about the picture.** When `live_to` is the radio station it returns
  the audio dict, which has no `picture` key at all, and `picture.build` on a
  dict with no picture quietly returns a card. The shot check asked it and
  described a card Tony had not chosen, confidently, with no error anywhere.
  `_picture_settings` exists for this and everything about the picture must
  use it. **A missing key that defaults to something plausible is worse than
  a crash**, because nothing ever reports it.
- **Anything that shows the picture must work OFF air.** Tony, 8 September
  2026: "i should be able to check before going live." `preview_picture`
  builds the source, waits for it, draws the overlay on it and closes it
  again, and it is not gated on the destination being RTMP the way
  `_build_picture` is. Two things it must keep doing: **wait**, because a
  webcam is 0.58 seconds to first frame and `FallbackSource` hands back the
  card until then, so a preview that does not wait photographs the card; and
  **close**, because a camera left open by a preview is a light on in the
  room and a device no other program can have.
  **The overlay is drawn by the DESTINATION, not the source**, so any frame
  taken from a source has none of it. A shot check that offers to say whether
  the lower third covers your face cannot do it from a picture the lower
  third is not in.
- **An update that cannot be heard is an update that has hung.**
  `download` accepted a `progress` callback from the day it was written and
  `_fetch` read the whole file in one call, so nothing ever called it: the
  update was a busy cursor and a silence. It reads in blocks now. **The
  percentage is SPOKEN at ten per cent steps**, because a gauge nobody
  focuses is silent and a gauge that speaks four times a second never
  finishes a sentence. A progress callback that raises is ignored, except
  `appupdate.Stopped`, which is how the Stop button reaches a download
  already in flight.
- **`skipifsilent` is why the app never reopened after updating itself.**
  The `[Run]` entry that opens the app carried it, and the app installs with
  `/SILENT`, so the step was skipped by definition while the dialog said
  "the app will close and reopen". `RestartApplications=yes` did not cover
  it either: the Restart Manager only restarts what it closed itself and a
  PyInstaller build does not register with it. There is a second `[Run]`
  entry now, guarded on `WantsRestart`, and the app passes `/restartapp=1`.
- **The shot check ASKS, so it may as well be asked more than once.**
  `AskPanel` is one class used by the shot check and the colours window,
  because it is the same thing in both: a question, a thread, an answer.
  Two rules. A follow-up asks about **the picture that was described**, not
  a fresh one, or "is the plant still there" is answered about a frame taken
  while the presenter was moving. And `vision.converse` sends **one message
  carrying the picture and the conversation as text**, rather than a real
  multi turn exchange: the three providers shape multi turn differently and
  this app does not need the difference, so one shape that works everywhere
  beats three that each work in one place.
- **The colours window answers a question contrast cannot.** WCAG says a
  pair can be READ. It cannot say the look is dated, or that the accent has
  a hazard-tape feel, and those are real things a sighted viewer sees and
  Tony cannot. So the brand is RENDERED to a real frame and sent, rather
  than described as a list of names: a model cannot judge what three names
  look like together any better than the person asking can. The prompt says
  the reader already knows the contrast, tells it to be willing to say the
  thing looks bad, and says outright that a compliment they cannot check is
  worth nothing.
- **A word search is not a check.** `test_shotcheck` asserted "nothing in
  here remembers a consent" by grepping vision.py for "remember", and broke
  the moment `converse` gained a docstring about remembering what was
  already SAID. The property is now asserted as behaviour. Any check that
  greps source for an English word is measuring the prose, not the code.
- **Named places, never a canvas.** `overlay.py` offers four fixed spots that
  cannot overlap, and there is no way to put something at an arbitrary
  position. That is not a shortcut, it is the feature: the research in
  `docs/VISUALS-PLAN.md` could not find one account, anywhere, of a blind
  person laying out a stream independently, because every tool offers a
  canvas and a canvas cannot be checked without looking. Four places can be,
  because "what is on screen" is four lines long and `Ctrl+Shift+V` reads it
  out. **`tests/test_visuals.py` asserts they do not overlap at four
  different frame sizes.** Adding a fifth place means proving the same.
- **Three measurements hold the overlay up, and each is one line from being
  undone.** Render a tile only when its text changes (about 2 ms, against
  redrawing 30 times a second for nothing); blend the tile's RECTANGLE, not
  the frame (about 2 ms against 30 ms, which is the whole budget); and use
  integer maths (float is 42 ms). All three have a check. The end to end
  proof is `tools/check_switching.py`, which now carries the overlay: 3 tiles
  drawn over 900 frames, and the overlay costs 0.2 ms on the streaming
  thread because it is cached.
- **A DESTINATIONS factory stand-in must take `**kw`.** `destination_for`
  gained `video_source` in 3.4.0 and an overlay and a health watcher in
  3.5.0, and each time a test double with a fixed signature failed to
  construct. The failure does not look like a signature error: the stream
  reports "failed" and the test looks like a broken feature. Two debugging
  sessions have gone on this. Take `**kw` from the start.
- **`Image.alpha_composite` holds the GIL and `Image.paste` does not.**
  Measured 8 September 2026 against a simulated 10 ms audio wake-up: with
  `alpha_composite` on a render thread the audio thread was late by up to
  **16.9 ms**, as bad as a pure Python busy loop, and it is 2.01x slower on
  two threads where `paste` is 1.00x. Nothing anywhere near the streaming
  thread may call it. This is not yet reachable code, Pillow is not bundled,
  but it is written here because the day it is bundled is the day somebody
  reaches for the obvious function. See docs/VISUALS-PLAN.md.
- **Screen capture is GDI through ctypes, and it must stay on its own
  thread.** Measured 8 September 2026: a desktop blit costs 16 to 33 ms and
  BLOCKS, because the Desktop Window Manager paces it to the display's
  refresh. The whole frame budget at 30 fps is 33.3 ms, and `_picture()` is
  called inline on the streaming thread, which is the thread carrying the
  audio. A capture on that thread would stall the sound, not just the
  picture. `ScreenSource` reads on `dropdeck-screen` and `frame()` hands back
  the last completed capture, exactly as `camera.py` does.
  `tools/check_switching.py` measures the feed time and would catch a
  regression; it was 15.9 ms against a 33.3 ms budget when this shipped.
  The cost is the same at any destination size, so `StretchBlt` scales on the
  GDI side and the frame arrives at the size the encoder wants.
- **The screen fills the frame and the camera goes in the corner. That was
  measured, not chosen.** A 1280 wide picture split in half leaves the screen
  640 across, and a 1920x1080 desktop at 640 across is not small text, it is
  no text: body copy is a grey smear and headings are shapes. At the full
  1280 the same screen reads perfectly. Side by side needs a 1920 wide
  stream, where each half is 960 and the text survives. Do not "improve" this
  into a 50/50 split at 720p.
- **The sound comes first, and a picture is what gives way.** Tony,
  30 November 2026: a YouTube stream crackled from the moment Hearthstone
  was on air and on screen. `tools/check_game_load.py` runs the whole live
  path at real time with real program captures, the real screen and the real
  encoder publishing to the mock server, plus busy processes standing in for
  a match. On 4.0.0 with six of them: each picture cost 41 ms against a
  33 ms budget, the bus filled, and **775 blocks were dropped in 25 s**;
  with twelve, 1591. A full bus overwrote its oldest audio on every write,
  so the encoder read a splice every ten milliseconds: that is the crackle.
  Three costs, each measured, none of them the encoder (x264 was 3 to 6 ms):
  **`canvas[:, :] = (r, g, b)` is the slowest fill numpy has**, 11.5 ms at
  720p and 23 under load, because its inner run is three bytes; `solid()` and
  `paint()` fill a row and copy it down, 1.0 ms, the same bytes, and the
  screen skips the fill entirely when the capture is the frame. **A
  `VideoFrame.reformat` builds a new swscale context every frame**, 15.4 ms;
  one `VideoReformatter` kept per broadcast is 3.8, same BT.709 numbers.
  And **while more than `RTMP_SHED_SECONDS` of show is waiting, pictures are
  left out** (`_pump_video`, and the same in `videorecord`), the counter
  moves so sync holds, a picture still goes every `RTMP_SHED_KEEP_SECONDS`,
  and a keyframe that is due is never left out. After all three, twelve busy
  processes: 13.7 ms a picture, **no drops, full frame rate**. The stream
  and recorder buses are `AirBus(cut=True)`: full, they lose half of
  themselves once and fade back in, rather than splicing every write. The
  send and the monitor keep the old overflow, because their reader is a
  sound card. `priority.py` puts the process at above normal while
  `going_anywhere()`, only from normal and only back if still there, holds
  Windows' timer at 1 ms for the same span (Python's lock hand over is a
  timed wait, and at the usual 15.6 ms tick a 5 ms wait is 15.6: Jackson
  measured 10 ms threads woken 31 ms late on average, 10.3 at 1 ms; the
  switch interval alone changed nothing), and the program captures ask for
  MMCSS Pro Audio: measured, room misses 13 to 3 and the worst late
  callback 112 ms to 26. Above normal reaches swscale's own threads too, so
  the converter is held to `VIDEO_CONVERT_THREADS` (two): automatic was
  1.5 ms median but 39.5 worst under load, two is 3.9 and 8.0. **x264 keeps
  its automatic count**: capped it was slower at every load. `h264_amf`
  measured 3 ms median with 180 to 240 ms stalls, so it is not the default.
  A program's ring keeps `PROGRAM_RING_MARGIN_SECONDS` (30 ms), not a
  microphone's 5, because nobody hears it live and a game keeps its capture
  thread waiting. "Behind" now says the computer or the connection, by the
  share of time spent writing to the network (`_behind_sentence`), and
  pictures giving way is said once a show; losing audio is said once per
  episode, again after a quiet minute, not once a session. The screen is
  grabbed by what is in view (`screen.pace`): the stream's rate while it
  moves, `SCREEN_STILL_FPS` once still for a second (measured 30 to 9.2
  grabs a second on a still desktop), because every grab costs the game
  graphics time on a shared power budget. `tests/test_4_0_1.py`.
  **Measured by Tiffany and NOT done, because the above leaves twice the
  headroom:** keeping BGRA from capture to encoder (pass 19.8 to 9.7 ms,
  seven files, a red and blue swap risk), `h264_amf` for moving pictures
  (0.8 of a core less, softer text, needs `usage=lowlatency rc=cbr
  filler_data=1 bf=0` and its BT.709 tag fixed by `h264_metadata`), the
  picture on its own thread, and DXGI duplication. Dropping `CAPTUREBLT`
  speeds the blit 39 to 27 ms under a game, after a layered window test.
  **Run check_game_load before and after any change to the picture path**,
  at the real size (1280x720, `--picture split`) and with the game open: a
  still card, an idle machine, or `check_switching.py`'s 640x360 prove
  nothing here.
- **Nothing goes between a keypress and a sound.** No confirmation, no
  animation, no lazy decode on the hot path. Short sounds are decoded into
  memory at assignment time precisely so the key is instant.
- **Sounds in banks 1, 2 and 4 overlap and never cut each other off.** Beds
  toggle. That is the whole interaction model.
- **A bank may be routed to its own sound card**, so `MixerGroup` can hold
  several `Mixer`s. Banks sharing a device share a mixer - the common case
  of one output is still one stream. Ducking is shared through a `DuckBus`
  precisely so routing the beds elsewhere does not silently disable it.
- **Three speech channels, and the user picks how many of them talk.**
  `board.speech_level` is `all`, `essential` or `none` - see
  `constants.SPEECH_LEVELS`.
  - `announce()` is what you cannot otherwise know: a missing file, a key
    Windows refused, a number you asked for. Silent only at `none`.
  - `announce_help()` is a confirmation of something you just did, or a hint
    you have read before. Silent below `all`.
  - `announce_playback()` is the name of a sound you can hear anyway.
  **All three write the status bar at every level**, so nothing this app has
  to say is ever only spoken. `none` is opt-in and is labelled as silencing
  everything; that is Brian Hartgen's request and it was deliberate.
- **The bank hint is spoken once per bank per session.** A screen reader
  already announces the tab, so speaking twenty words of help on top of that
  every time was two announcements for one keystroke. `_hinted_banks` on the
  frame is what makes it once.

- **The microphone key must never do nothing.** Mashal, 19 September 2026:
  Ctrl+M did nothing at all, installed or portable, after a restart, privacy
  checked. Three different things produce that silence and each now has an
  answer. **A key another program registers for the whole machine never
  arrives**, and Windows tells nobody: `micdiag.held_elsewhere` asks by
  registering the key itself and letting go at once, and the startup line
  names any of our keys that are held, derived from the accelerator table AND
  the menu labels (`_app_keys`), never from a list. Two keys report as taken
  on every machine, Ctrl+Alt+Tab and Alt+F4, and are `micdiag.WINDOWS_OWN`;
  our own global hotkeys look exactly like somebody else's and are excluded.
  A screen reader add-on's keyboard hook cannot be seen at all, which is why
  **Alt+Shift+M** exists as a second key. **A fault in the handler vanished**,
  because a windowed build has no console: `toggle_mic` catches, closes what
  half opened, and SAYS it, and `errorlog.py` catches everything else into
  `errors.log`, silently, with only "where: Kind" going to feedback. **And a
  microphone can open and send nothing**, which is what a privacy block looks
  like on some of Windows' paths: `_check_mic_signal` says so after
  `C.MIC_SIGNAL_CHECK_MS`, using exact zeros, because a real microphone is
  never digitally silent. `tools/check_video_key.py mic` and `micalt` press
  both keys for real. **A failed microphone is retried as the SAME
  microphone by another route** (`micinput.alternatives`), never a different
  one, and MME's 31 character names make that easy to get wrong: two
  headsets that share their first 31 characters are one name to MME, so a
  cut name counts only when exactly one full name starts with it
  (`_ambiguous`). A system default that would not open says
  `SYSTEM_DEFAULT`, never None, or it is never mentioned.

- **A stream key can be checked without broadcasting, and the whole of why it
  is safe is that NOTHING is sent.** `dropdeck/rtmpcheck.py` speaks RTMP by
  hand as far as the answer to `publish` and stops: no FLV header, no
  onMetaData, no codec sequence headers, no media. YouTube's API reference
  defines a stream as `active` when "the user is receiving data via the
  stream" and refuses to transition a broadcast whose stream is inactive, and
  auto start is that same transition, so a publish carrying no data starts
  nothing, notifies nobody and leaves nothing on a channel. **What nobody
  publishes is whether YouTube counts a header as data**, which is why none
  are sent. `RtmpDestination.connect` cannot be borrowed for this: FFmpeg does
  the session and writes the header inside one `start_encoding()` call with no
  way to stop between them. `tests/test_3_8_4.py` asserts against
  `tools/mock_rtmp.py` that zero audio, video and data tags arrive.
  **The two platforms refuse differently and both are a refusal.** Measured 20
  September 2026 with a made up key: Facebook answers `onStatus` with "Publish
  Rejected: Invalid URL", YouTube says nothing at all and closes the socket. So
  `verify` tracks which stage it reached, and a dropped connection counts as a
  refusal **only after the publish has gone out**. The same drop at the
  handshake is the network, and calling that a bad key sends somebody hunting
  for a key that was fine.

- **Every claim the app makes about being on air has to be one it can stand
  behind.** Joshua, 20 September 2026: Ctrl+B said it was going live to
  YouTube and nothing appeared on his channel. Six separate faults could
  produce that sentence and each is now a check in `tests/test_3_8_4.py`.
  **`GoLiveDialog` focuses the TROUBLE box when the broadcast is blocked**,
  because focus landed on the summary, so the window read out where the show
  was going and never read the one sentence saying why it could not, and
  Ctrl+B then Enter (the gesture the manual teaches) answered "staying off
  air" with no reason anywhere. **`_retryable` is consulted on every attempt**,
  not only the first, or a key refused on the way back from a dropped
  connection is retried all night with the reason spoken exactly once.
  **A connection that has carried no audio is not a broadcast**: the pump says
  so in a different sentence when `bytes_sent` is zero, that sentence is not
  retryable, and `stream_status` says "nothing has left this machine yet",
  which it could not before because a duration and a bitrate are things a
  stream sending nothing reports just as happily. **`_say_stream_state` says
  ONE sentence at ON_AIR**: `announce` interrupts, so the second of two was
  cutting off the first. And **a picture that will not build is announced**,
  because a destination with no video track is one YouTube refuses outright,
  and `picturefeed.acquire` used to let `_open` raise with the holder count
  already up, so every frame came back None for ever.

- **Disabling a focused button does not strand focus, it MOVES it, silently.**
  Measured with a real Space press on Check my stream key: disabling it for
  the length of the check handed focus to the next control in the row, "Look
  through the camera now", which then became the dialog's default button, so
  Space and then Enter opened the camera. A flag and a spoken line refuse a
  second press without touching focus at all. This generalises to every
  "disable it while it works" in the app.

- **A socket timeout bounds one read, not a conversation.** `rtmpcheck` read
  until it saw the command it wanted, and every control message on the way
  was a `continue`, so a server sending a ping every fifty milliseconds kept
  it reading for ever inside a ten second timeout: measured, still going at
  thirty seconds, with the button it was started from disabled for the rest
  of the session because the answer never came back. A monotonic deadline
  checked before every read is the only thing that bounds it, and a loop
  counter is not a bound when the other end chooses how cheap an iteration
  is. The same rule holds for the three byte length field: 16 MB is
  declarable, so there is a ceiling on what a server may make this hold.

- **The stream key box must show the key that is really in force.**
  `dialogs._loaded_key` read only the credential store while
  `ui._stream_settings` reads the store OR `board.video_key`, so on a machine
  whose credential store refuses a write the box came up empty over a key that
  was working, and the OK handler, seeing an empty box, forgot it. Opening
  Preferences to change anything at all deleted the stream key. Both read the
  same two things in the same order now. **And a rename carries the key**: it
  is filed under the station's name, and the OK handler reads the old name
  before it assigns the new one.

- **The address of a custom RTMP server is free text going straight to
  FFmpeg**, which writes to a file, an HTTP endpoint or a UDP socket as
  happily as to an ingest. `board._rtmp_address` drops a non RTMP address out
  of a board file and `RtmpDestination.url` refuses one, because boards are
  plain JSON that people send each other and one press of Ctrl+B would
  otherwise have sent a live microphone wherever the board's author chose,
  while the pre-flight read it out as "Custom RTMP server". Measured: a folder
  as the address connected, wrote 6632 bytes and would have said ON AIR.

- **A board file is the user's, and the app must never write over one it did
  not write.** fb40, 19 September 2026: "if I rename, move or copy the json
  file, it acts as if it was never set up." Three faults. Every start opened
  board.json whatever board was in use: `last_board.json` remembers the one
  that was open. Closing saved over a board copied in while the app was open,
  the very act of picking the copy up: `Board.changed_on_disk` compares size
  and time, then a SHA-1, and nothing saves over a changed file; a dirty board
  goes to `sidecar_path()` instead. And a board that would not load was
  replaced by the demo, which then took its path and was autosaved over it:
  `_keep_unreadable` copies it aside first. **`Board.path` is a property whose
  setter clears the fingerprint**, because the demo loaded over a board used
  to carry the demo's fingerprint against somebody's own file.
  **A path taken without reading it is CLAIMED, never assumed.**
  `Board.claim_path` writes down what is there: `NOTHING_THERE` means a file
  appearing later is somebody else's, which is the first run half of fb40
  (the demo used to be saved over a board copied into the settings folder),
  and `UNREADABLE` means never written over at all, for a board that could
  not be read or even copied aside. The demo at startup, File New and Load
  demo all claim. **Nothing that acts on a changed file may show a box**:
  loading it through the Open board path popped "Open failed", closing the
  box re-activated the window, which checked again, for ever. Each version
  of the file is acted on once (`_seen_board_version`), the look happens off
  the window's thread because a dead network share takes most of a minute
  to answer, and a remembered board out of reach is waited for
  `C.BOARD_REACH_SECONDS` and stays remembered for next time
  (`_pinned_board`). All of this came from Mark's audit, with repros.

- **A board that takes another's place never takes its FILE, and every
  replacement goes through `_put_away`.** Siena Trigiani and Rob
  Castrogiovanni, 15 November 2026: boards saved with Ctrl+S came back empty.
  File, New kept the old board's path (it "claimed" it, which only protects
  against somebody ELSE's change), so the two second autosave wrote eighty
  empty slots over the saved board. Load demo did the same, Import had no
  path at all and so wrote board.json, and Open dropped the last two seconds
  of changes. Since 3.10.0: `_put_away` stops the timer and saves a dirty
  board to its own file first; New, Load demo and Import get a file of their
  own from `_give_new_home` that is not written until something changes; the
  timer writes only a dirty board; and close skips a new board nobody
  touched. **Work coming back from a thread must ask `_still_open(board)`**:
  a relink or tag pass that finished after File, New was credited to the new
  board, which lost the repair and wrote an empty file that then opened next
  time (Mark, with repros). `tests/test_3_10_0.py` hashes the outgoing file
  after the timer AND after close, for every one of those paths.

- **None is not allowed to mean two things about a sound card.** Martin
  Sutton, 20 November 2026: "I change my output to another soundcard but it
  doesn't change." `MixerGroup.monitor_device` of None means "Same as the
  soundboard", and as a key of `_mixers` None means the Windows default.
  `_build` added the monitor's None to the cards to open, so a main output on
  any other card left a second stream on the default, `monitor_mixer` found
  it with `_mixers.get(None)`, and the full programme monitor (3.7.0) fed it
  the whole show: the sound moved AND stayed. Since 3.10.1 a monitor of None
  opens nothing, wires no bus and resolves to `primary`. The one time None
  really is the default is a monitor card that would not open, and that is
  `_monitor_fell_back`, kept apart on purpose so the microphone cannot land
  on bank 1's cable (Jackson's fault of 10 September). A bank on its own card
  is never fed to another card unless a monitor card was chosen.
  `tests/test_3_10_1.py`.

- **A menu item's label must never be empty.** wx reads an empty label as a
  request for a stock label, has none for our ids, and asserts. The saved
  setups submenu built one from a station with no name, while the window was
  being built, so such a board could not be opened at all.

- **A program source is found by its EXECUTABLE, whenever it is running.**
  Tony, 19 September 2026: Chrome opened again was a new process and nothing
  went looking for it. `_watch_program_sources` rides the refresh tick every
  `C.SOURCE_WATCH_SECONDS`, one process snapshot while the program is away,
  and `Source.find_again` waits `C.SOURCE_SETTLE_SECONDS` after a close so a
  program shutting down cannot say "back" and then "closed". `find_pid`
  returns the process with the WINDOW or the SOUND, found by executable.
  **Do not walk it up to the top of the program's process tree.** Tried and
  measured 19 September 2026: a capture handed a grandparent heard nothing
  from the grandchild that was playing (`test_proccapture` "and hears it",
  run under a Python parent). Only with no window and no sound yet is the
  topmost same-name process taken. **The watcher never holds the window's
  thread**: one `running_names()` snapshot for every waiting source, and the
  capture started with `wait=False`, announced when a LATER look finds it
  open, because Windows may take four seconds to answer and that is four
  seconds of a frozen soundboard mid show. A program is given
  `C.SOURCE_SETTLE_SECONDS` after it first appears, for launchers like
  Firefox's that hand over and exit. Mute and solo go to `start(soloed=)`
  BEFORE the capture starts, or a muted program is live for a moment. And a
  timer's `NameError` is invisible: the watcher shipped to test without
  `proccapture` imported in ui.py, and only the error log said so.

## The Mac copy

`mac/` is the same product on macOS: native Swift and AppKit for VoiceOver,
reading and writing the same `board.json`, versioned in lockstep with this
one. Read [mac/CLAUDE.md](mac/CLAUDE.md) before touching it. Every porting
decision and its reason is there, including why the wxPython app could not
simply be run on a Mac and why one key on the frozen digit map had to move.
The Mac manual is a page of its own, tgstudios.app/drop-deck-guide-mac, kept
honest by `mac/check_guide.py` the way `tools/check_guide.py` keeps this one.
Releasing either copy is [../RELEASING.md](../RELEASING.md): the Windows
steps are the numbered sections and the Mac steps are the section near the
end, run by `tools/release_mac.py`. Both end with `release_mac.py feeds`,
which proves both platforms' update feeds the way the apps read them.

## Layout

```
dropdeck/
  constants.py   banks, hotkey labels, fades, help text, one source of truth
  audiofile.py   the two decoders behind one door, tags, and the run out
  slot.py        one button's state, how it describes itself, folder picking
  playlist.py    the running order, its cue points, and the two decks
  playlistview.py the list, its tick boxes and its row menu
  micinput.py    the microphone: capture, gain, monitoring, ducking
  plids.py       command ids the row menu and the frame both need
  engine.py      voices: memory playback, disk streaming, gain envelopes
  mixer.py       output streams, per-bank routing, ducking, the two masters
  board.py       eighty slots on disk, legacy import, relinking
  speech.py      accessible_output2, with a fallback to doing nothing
  dialogs.py     hotkey capture, search, level, audio settings
  ui.py          the frame, the four tabs, the accelerator table
  globalhotkeys.py  Windows RegisterHotKey, on its own listener thread
  singleinstance.py one copy at a time; identical to the Prompt Vault's copy
  appupdate.py   signed update manifest; identical in shape to the Prompt Vault
  appicon.py     the drawn mark, and the .ico the build stamps in
  preflight.py   what Ctrl+B is about to do, and what is wrong with it
  screen.py      the desktop as a picture source, and the camera in its corner
  overlay.py     four named places on top of the picture, and what is in them
  vision.py      asking a model that can see what the shot looks like
  colours.py     the brand, by name, and whether a pair can actually be read
  health.py      noticing the picture has gone black or frozen, and saying so
  send.py        the on air mix out of a sound card, for another program here
  micdiag.py     why the microphone is not working: keys, privacy, error codes
  errorlog.py    the faults a windowed build would otherwise lose, to errors.log
  loudness.py    BS.1770 loudness in numpy, and the matching trim
  speed.py       how quick the sound is on this computer: the choice, the test
  fastaudio.py   WASAPI by hand: the smallest shared step, or a card alone
  asiohost.py    ASIO drivers, one shared stream, and the probe in a child
  speeddialog.py the Quicker sound window, and the one that undoes itself
  wincom.py      calling COM by its slot, shared with proccapture
  routing.py     which device is which, and the send's loop guard
tools/
  run_private.py     every test file on a private desktop, speech silenced.
                     THE way to run tests while somebody is at the machine
  audiopost.py       levels and seamless loops for generated audio
  make_demo_pack.py  the forty-piece demo pack, via ElevenLabs
  check_guide.py     fact-checks the published user guide against the app
  check_keyboard.py  real keystrokes into the real window. Run it by hand
  check_switching.py a real time broadcast that changes picture, then decodes
                     what arrived. The counterpart to check_stream_quality
  check_game_load.py the whole live path at real time with a game running:
                     program captures, screen, encoder, busy processes.
                     Counts clicks, room misses and bus drops. Silent
  check_send.py      a real send into a real virtual cable, recorded off the
                     other end and counted for gaps. The only check that can
                     prove the thing 3.6.0 was built to fix
  check_video_key.py real Alt+Shift+V into the real window, with a known good
                     key first as a control. Run it by hand. `mic` and
                     `micalt` press Ctrl+M and Alt+Shift+M
  check_reattach.py  a real program captured, closed and started again as a
                     new process with a new tone: the source must say so and
                     carry the new tone. Makes two quiet tones on the speakers
  shot_golive.py     pictures of the two 3.4.1 windows, and a layout audit
```

**Two decoders, one door.** `audiofile.py` tries libsndfile and falls back to
FFmpeg through PyAV, which is what makes `m4a`, `m4b`, `aac`, `wma` and `opus`
play at all. Three rules there: the extension list is what the decoders can
really decode, so nothing is offered that would then fail at the moment
somebody presses a key; PyAV is imported lazily, because it loads sixty
megabytes of FFmpeg and a board of WAVs must not pay for that at startup; and
tags are read with mutagen, which decodes nothing, so a file with broken tags
still plays. The build needs `--collect-all av`, or the whole family is
silently refused in the release and works fine from source.

`engine.py` and `mixer.py` know nothing about wx. That is deliberate, it is
why `tests/test_engine.py` can render the entire mixer and inspect the samples
with no sound card present.

## Where this is going

Tony's direction, 2 September 2026, deliberately **slow and steady**, none of
it is scheduled and none of it displaces a listener request:

**Drop Deck should eventually handle live streaming**, taking influence from
Station Playlist rather than copying it:

- an **encoder**, so the board can feed a live stream directly;
- a **microphone input**: an input device picker beside the existing output
  one, with gain, and the fade options the beds already have;
- which means the mixer grows a capture side. `MixerGroup` already holds
  several output `Mixer`s and a shared `DuckBus`; an input is a new kind of
  source into the same sum, and ducking a bed under a live mic is the same
  mechanism as ducking it under a drop.

**Done as of 2.5.0:** the input device, its gain, monitoring with an output
of its own, and ducking everything musical while the microphone is open.

**What is left is the encoder, and it has one architectural constraint that
must not be designed away.** Tony, 2 September 2026:

> everything will still go to the streaming, regardless of what output device
> it's sent to, the encoder picks up on all channels. however, if someone is
> streaming live to an encoder, but also doing a live show that includes
> output channels to go specific places, it will do that too.

So there are two quite different things and the encoder is not one of the
outputs:

- **Physical routing is per channel.** A bank can go to its own sound card,
  monitoring can go to the presenter's headphones, and those exist so a
  broadcaster can ride levels on a desk. `MixerGroup` already holds one
  `Mixer` per distinct device for exactly this.
- **The encoder takes the PROGRAM: the sum of everything, whatever it was
  routed to.** A drop sent to a separate card is still part of the show and
  still has to reach the stream. A `MixerGroup` today has no such sum - each
  `Mixer` renders only its own voices - so the encoder needs a program bus:
  every `Mixer.render` also adding its block into a shared program buffer
  that the encoder drains, in the same non-blocking "silence rather than a
  stall" way `MicInput.read` already works.

Monitoring is the one thing that must NOT be in the program sum. The
presenter hearing themselves in their headphones is not part of what the
audience hears, and putting it in the stream would send the voice twice.

The order to do the rest in is the order that keeps a working app at every
step: the program bus first, with a test that proves a bank on a second card
still reaches it, then the encoder on top. Nothing here justifies breaking the
frozen digit map or the "nothing between a keypress and a sound" rule, both of
which get harder, not easier, with a live stream attached.

## The user guide lives on the website

`Websites/tgstudios.app/content/pages/drop-deck-guide.md`, published at
tgstudios.app/drop-deck-guide, and opened from **Help, User guide** via
`C.USER_GUIDE_URL`. On the web rather than in the app so a confusing sentence
can be fixed the same day rather than at the next release.

**Run `python tools/check_guide.py` whenever a key changes.** Documentation
that lives in another repository is the kind that goes stale in silence, so it
is checked rather than remembered: it pulls every backticked keystroke out of
the guide, checks each against the accelerator table the app really builds, and
checks the numbers the guide quotes against `constants.py`. Keys handled
somewhere other than the table are listed in it **with the reason**, so an
unexplained miss is a real miss. Since 4.0.0 it also catches a key described
as a different command, which is how "Ctrl+B for radio" sat in five places
for two releases. **Run it as `python tools/run_private.py tools/check_guide.py`**:
it builds the real frame, so it uses a temporary settings folder, stands in
Credential Manager, opens no sound card, makes no update check, and loads
plugins only with `--with-plugins`. An audit run that loaded every VST3
plugin hung for 200 seconds and left Waves helper processes running.
`tools/make_guide_section.py --write` renders the in-app streaming help into
chapter 27 and touches nothing else; it needs a wrapper to get `--write`
through `run_private`.

One trap, and it caught me: the guide is hard-wrapped markdown, so any quoted
phrase longer than a few words straddles a newline. The checker normalises
whitespace before matching. Without that it reports the guide as wrong for
being wrapped - which is the checker being wrong, and the sort of "fix" that
would have had me editing correct prose.

## Things that will bite

- **The real time risk is the GIL, not the CPU.** Measured offline on
  24 November 2026 with everything running at once: all four program chains
  use 6 per cent of one core at 48 kHz and 11 at 96 kHz, yet the 96 kHz
  microphone's 5.3 ms block finished 95 per cent of the way through under
  load, because pure Python on another thread (the tag pass, mutagen) holds
  the lock. No block was late in 64,000, but count late blocks on a real
  96 kHz card before trusting it, and keep heavy Python off every thread
  while a show is running.
- **Tests run on a private desktop while anybody is at the machine.**
  `tools/run_private.py` starts each file with `CreateDesktop` and
  `STARTUPINFO.lpDesktop`, gives it an accessible_output2 that says nothing,
  and puts the clipboard back, because a frame that takes focus takes the
  foreground from somebody working with NVDA and speaks to them. It skips
  `test_proccapture` and `test_sourcelist`, which play a tone on the real
  speakers, and `test_framing`, which opens a real camera, unless
  `--with-sound` or `--with-camera`. **A test or tool that builds the frame
  must set APPDATA and `TGDROPDECK_DATA` to temporary folders before it
  imports `dropdeck`**, or it reads and writes the real board and uses up
  its once only notices: `os.environ.setdefault("APPDATA", ...)` does
  nothing on Windows, where APPDATA is always set.
- **A timer swallows whatever its callback raises.** `_announce_startup` runs
  inside a `wx.CallLater` and asked a `MixerGroup` for a `stream` attribute it
  has never had. From 2.1.2 to 2.3.0 that raised on every single launch, so the
  app said nothing at startup at all, including "3 files missing" and "audio
  could not start", and nothing anywhere reported it. It is `is_running` now,
  answered by both `Mixer` and `MixerGroup`, and `_announce_startup` wraps
  `_startup_line` so a future failure lands in the status bar instead of
  vanishing. **Anything you put in a timer callback needs the same treatment.**
- **A wx.CallAfter with no wx.App raises**, and inside the hotkey listener
  thread that killed the thread *before it reached the message loop*, leaving
  every combination registered with Windows, firing nothing, and unavailable to
  every other program until the process died. Unregistering now happens in a
  `finally`, and the hop to the UI thread is guarded. A test asserts the thread
  is still alive after registering.
- **A text tool that rewrites code it was not asked to rewrite is worse than
  no tool.** The first `nodashes.py` ran tidy-up regexes over whole files to
  clean up after its own replacements. One of them, `,\s*\)` to `)`, turned
  `("",) * SLOTS_PER_BANK` into `("") * SLOTS_PER_BANK`: bank four's hotkey
  labels became an empty string rather than a tuple of twenty, and the app
  would have raised the moment anybody opened bank four. It was caught by
  reading the diff, which is the only reason it is not in a release. The tool
  now edits nothing but the dash character on lines that contain one.
- **Do not point PyInstaller's `--distpath` inside Dropbox.** `--clean` dies on
  "cannot access the file because it is being used by another process" every
  time. The whole build goes to `%LOCALAPPDATA%\TG Studios Build\drop-deck`
  and only the zip and the installer are copied back.
- **Some things can only be tested with a real keystroke.** Two of the eight
  faults in Brian Hartgen's September 2026 report were invisible to every
  test in `tests/`, because both were about what Windows does with a key
  BEFORE any of this app's code sees it: Enter never reaching a list box on a
  frame, and the accelerator table eating a digit before the crossfade box
  got it. Calling the handler by hand proved nothing in either case.
  `tools/check_keyboard.py` drives the real window with `wx.UIActionSimulator`
  and it is in tools rather than tests on purpose: it needs the foreground,
  and on a desktop somebody is using it does not always get it. It says
  "skipped" rather than reporting a failure it cannot stand behind. It must
  run inside `MainLoop`; keystrokes dispatched outside an event loop get no
  accelerator translation at all, which is the very thing being tested.
- **A worker thread with no COM apartment cannot open a WASAPI stream, and
  the error names the wrong thing entirely.** Measured 11 September 2026,
  with a wx dialog on screen and the cable test on a background thread,
  opening a device that had resolved correctly to WASAPI:

      Error starting stream: Unanticipated host error [PaErrorCode -9999]:
      'GetNameFromCategory: usbTerminalGUID = 7D1E ' [Windows WDM-KS error]

  A WDM-KS error, for a WASAPI device, meaning neither. The same call from
  the main thread worked every single time, and the same call on a worker
  thread with no dialog open also worked, which is exactly the shape of
  fault that gets written off as flaky and left in. Three runs out of three
  failed with the dialog up; three out of three passed with
  `CoInitializeEx` on the worker, in either apartment model.
  `cabletest._Apartment` is it, MULTITHREADED because an apartment threaded
  worker owes a message loop and a two second measurement has no window.
  **It never uninitialises an apartment it did not open**, because on the UI
  thread the one that opened it is wx.
  Nothing else in this app opens a stream off the UI thread, which was
  checked rather than assumed. Anything that starts to, needs this.
  **And the only reason it was found is that `tools/check_cable.py` presses
  the real button**: `tests/test_cabletest.py` checks every verdict against
  audio made by hand and passed throughout, because it calls the measurement
  directly. Same lesson as `ID_STATION_BASE` and the crossfade box.

- **A modal message box in a test hangs it for ever.** `wx.MessageBox` waits
  for a click that a test cannot give, and `test_feedback_2_4` drives a path
  that raises one on purpose: assigning an empty folder is refused with a
  message box. It hung about one run in three, always after every check had
  passed, so it showed only as an exit code. That file stands `wx.MessageBox`
  in now, which also lets it assert that the user was told rather than only
  that the folder was refused. **Any test that reaches a modal path needs the
  same stub.**
- **There is still an intermittent hang at frame teardown, roughly one run in
  many.** Seen twice, in different suites, always with every check already
  passed. `test_playlist` runs in 3 seconds normally and then occasionally
  does not finish at all. Every background thread the frame starts is
  `daemon=True`, so none of them holds the interpreter, and the modal box
  above was a different cause with the same symptom. Not yet found. If you
  are chasing it, `faulthandler.dump_traceback_later(45, exit=True)` around
  `runpy.run_path` is what located the modal one.
- **A daemon thread inside libsndfile at interpreter shutdown segfaults.** The
  cache warmer decodes on a background thread, and tearing the process down
  under it crashed on exit about one run in three - after every check had
  passed, so it only showed as an exit code. `stop_background_work()` is called
  from **both** `_on_close` and `Destroy`, because **Destroy does not raise
  EVT_CLOSE** and the tests tear frames down that way.
- **The selftest must close the mixer.** An open audio stream keeps the process
  alive after the report is printed, so a selftest that forgets looks exactly
  like one that hung.

- **libsndfile's Vorbis encoder kills the process** on a one-shot write of more
  than a few seconds. No exception, no traceback, the interpreter just exits.
  Write OGG in blocks through `sf.SoundFile`, which `audiopost._write_chunked`
  does. This cost an afternoon; do not "simplify" it back to `sf.write`.
- **Dropbox holds a newly created file open** long enough to break
  `os.replace`. Every atomic write here retries.
- **The ElevenLabs music endpoint ignores `output_format`** and returns MP3 at
  48 kHz whatever you ask for. It also returns slightly more audio than you
  asked for, MP3 encoder padding, so beds are requested two seconds long and
  trimmed to an exact loop.
- **A test renders far faster than real time**, so a streaming voice starves
  purely because its reader thread never gets a turn. `test_engine` waits on
  `Voice.buffered_frames`; the sound card does that pacing in the real app.
- Duck depth, the fade defaults and the preload threshold all live in
  `constants.py`. The tests assert against those constants, so changing one
  does not silently invalidate a test. The bed fades are only *defaults*
  there now, the live values are on the board.

## The demo pack

Forty files in `demo/`, about 8 MB, generated by `tools/make_demo_pack.py`.

**Always run `--check` first and tell Tony the credit cost before generating.**
The tool skips anything already on disk, so it is safe to re-run after a
failure. Effects are peak-normalised to −1 dBFS; beds are loudness-matched to
−20 dBFS RMS with a limiter rather than by turning the whole track down, then
crossfaded into an exact thirty-second loop.

Two beds sit a couple of decibels under the rest on purpose, `dark_tension`
and `suspense_pulse` are sparse and high-crest, and flattening them to match
would ruin what they are for.

**The demo pack is disclosed as AI generated** in the README, the About box and
the board file itself. That disclosure is the licensing position: nothing in it
is recorded or sampled from a commercial library, which is what makes it safe
to bundle with a free app. Do not add any sound to the pack that did not come
out of the generator.

## Boards

`%APPDATA%\TG Studios\TG Drop Deck\board.json`, or whichever board was open
last, which `last_board.json` beside it remembers.

**Where that folder is, is one function: `board.config_dir`, worked out once
per run and remembered.** A PORTABLE copy keeps it in `userdata` beside the
executable, which is HarmonicaPlayer's request of 20 September 2026 and is
what portable is supposed to mean: a copy that leaves its board in AppData is
portable in name only. The order is `TGDROPDECK_DATA`, then a `userdata`
folder that is already there (which is how an installed copy opts in), then a
portable copy making one for itself, then AppData. **Any of the first three
that cannot be written to falls through to the next** and the fall is
announced, because this runs before wx exists and before the error log is
installed, so nothing in it may raise and nothing in it may go quiet.
`appupdate.is_portable` answers the portable question the one way that cannot
be fooled by a path: Inno Setup leaves an uninstaller beside what it installs
and nothing puts one in a zip.

**Three things carry a settings folder and each was a way to lose one.**
Moving to `userdata` rewrites `last_board.json`, which holds an ABSOLUTE path
and usually points at the board in the folder the user has just been told
they may delete. `appupdate.unpack_beside` copies `userdata` into the new
folder, or a portable update is a program that has forgotten everything. And
`appupdate.finish_update` SKIPS `userdata` when it copies staging over the
running copy, because that is the only folder in there that is the user's
rather than the program's. `tests/test_3_8_4.py` asserts all three.

Saved on change (two second
debounce) and on exit, atomically, and never over a file that changed outside
the app since it was read.

A board may store paths relative to itself, that is how the shipped demo
resolves wherever the app lands. Absolute paths are used for everything the
user assigns. `Board.load` resolves relative paths against the board's own
folder, so both work without a flag.

Tony's old bank from the 1.2 app is parked in `boards/TG Show bank.json`. Many
of its files no longer exist, the E: drive is gone and a Dropbox folder was
renamed, which is what **File → Relink missing sounds** is for.
