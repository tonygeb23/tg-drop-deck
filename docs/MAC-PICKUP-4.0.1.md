# Mac pickup for Drop Deck for Windows 4.0.1

**Mac status:** Done in Mac 4.0.1, 2 December 2026: pictures give way to the sound, the stream and recorder rings cut once and fade in, Behind says why, losing audio is said per episode, program sources keep 30 ms, and the Mac's answer to priority is QoS plus a latency critical activity while live. Not released until Tony says so.

What the Windows point release of 30 November 2026 changed that the Mac copy
may need. Written on Windows, which does not touch `mac/`: every line here is
for whoever next works on the Mac, to judge against the Mac's own code. The
Windows detail is the rule "The sound comes first, and a picture is what
gives way" in CLAUDE.md, and `tests/test_4_0_1.py`.

No board fields changed.

## The fault, and whether the Mac can have it

Tony's YouTube stream crackled from the moment a game was on air and on
screen. On Windows the stream's audio and every picture are made on one
thread; under a game's load each picture took longer than the sound it was
paid for, the air bus filled, and a full bus overwrote its oldest audio on
every write, so the encoder read a splice every ten milliseconds.

Two of the three costs were Python specific and have no Mac equivalent (a
numpy fill and a swscale context rebuilt per frame). The design points are
not, and are worth checking on the Mac:

- **Does a picture ever make the sound wait?** If the Mac's encoder is fed
  from one queue for both, a slow picture delays the audio. Windows now
  skips pictures while more than 0.1 s of show is waiting, keeps one every
  half second, never skips a keyframe that is due, and keeps the timeline by
  moving the picture counter.
- **What does a full audio ring do?** Windows' stream and recorder rings now
  lose half of themselves once and fade the next read in, instead of
  overwriting write by write. The send and the monitor keep the old way,
  because a sound card reads them.
- **"Behind" says why.** It used to say a lower bitrate would fix it, which
  is wrong when the computer is the busy one. Windows compares the time spent
  writing to the network with the time spent feeding the encoder. And losing
  audio is said once per episode, again after a quiet minute, not once a
  session.
- **The screen is grabbed by what is in view**: the stream's rate while it
  moves, ten a second once it has been still for a second.
- **Program sources keep a 30 ms margin**, not the microphone's 5 ms, because
  nobody hears them live and a game keeps the capture waiting.

Windows also raises its own process one step and holds the system timer at
1 ms while live. macOS has its own answers to both (audio workgroups and
QoS classes), so this one is a question for the Mac, not a port.
