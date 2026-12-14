# Mac pickup for Drop Deck for Windows 4.0.2

**Mac status:** Not looked at. Written on Windows, which does not touch
`mac/`: every line here is for whoever next works on the Mac.

## One board field gained a value

A source's `channel` could be `mix`, `left` or `right`. On Windows 4.0.2 it
can also be `stereo`, for a source that is a sound card or a cable, and a
source added in the Audio sources window starts on it. A source saved before
4.0.2 keeps `mix`.

**Check what the Mac does with a board that says `"channel": "stereo"`.** If
it reads an unknown value as `mix`, a board made on Windows plays in mono on
the Mac and nothing is lost. If it writes the board back, check it does not
turn `stereo` into `mix` on the way, or a board shared between the two loses
the setting every time the Mac saves it.

## The fault, and whether the Mac has it

Timaev_music, 13 December 2026: a DJ program sent into a virtual cable arrived
in Drop Deck in mono and in TeamTalk in stereo. On Windows a device source is
a `MicInput`, which folds two channels to one and sends that up the middle,
so all three of its channel choices were mono.

The Mac already keeps a captured PROGRAM in stereo (3.5.27). The question for
the Mac is the other kind: a DEVICE source, such as BlackHole or Loopback
carrying music. If it is folded to mono the way a microphone is, the Mac has
the same fault and wants the same fourth choice.

## What Windows did

- `C.SOURCE_CHANNELS`: `stereo` "Stereo, as it arrives", `mix` "Both, mixed
  together to mono", `left`, `right`. `C.DEFAULT_SOURCE_CHANNEL` is `stereo`.
- `MicInput._callback` passes the first two channels through with the gain
  when `channel == "stereo"`. The microphone is never offered it.
- `tests/test_4_0_2.py`, and `tools/check_source_stereo.py` through a real
  cable.
