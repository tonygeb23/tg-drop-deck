# Mac pickup for Drop Deck for Windows 4.1.0

**Mac status:** Not looked at. Written on Windows, which does not touch
`mac/`: every line here is for whoever next works on the Mac.

## What Windows gained

File, Quicker sound: it times every way into the sound card and uses the one
chosen. Windows needed it because its shared mixer is slow. Core Audio is
quick already, so **measure before building anything**: most Macs will play at
128 frames or fewer shared, with VoiceOver still on the card.

Two things are worth checking on the Mac whatever its card can do:

- **How late is Hear what is being sent?** On Windows it was 411 ms, nearly
  all of it depth that a send does not need while somebody is listening to
  it. 60 ms in hand, growing each time it runs dry, lost nothing in 19
  seconds through a real cable and brought it to 132.
- **Does the microphone go through a resampler on its way to the ears?** The
  Windows one handed audio over in 19 ms lumps at its usual quality.

## The board file

Nothing new is in a board. The choice is the computer's, in `this
computer.json`. A board saved on Windows with an ASIO driver chosen says
`"device_hostapi": "ASIO"` and a driver's name. The Mac should treat that as
any other card that is not here: play through the default and say so.
