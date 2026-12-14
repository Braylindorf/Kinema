# Release notes

## 1.0.0 · Build 3 · December 13, 2026

Kinema is a native multitrack video editor for Apple silicon and macOS 26 or later.
This first public release includes the source under Apache 2.0, an ad hoc signed app and
SHA-256 checksums for both archives.

- Edit linked picture and sound, trim against a two-up preview, animate effects, mix tracks
  and queue exports while you work.
- PrismColor 1.0.0 now processes input color, primary corrections, curves, LUTs, keying,
  scopes and Rec. 709 output. You can use a combined shaper and 3D table in a single cube file.
- Full-resolution playback with the RGB parade open kept every video frame on both
  reference sequences in testing on an M1 Pro. The scopes can skip a redraw to keep up.
- Playback waits for the first few pictures after a seek, so sound stays with the picture
  while the decoder catches up. The audio clock keeps playback moving during a gap in
  display callbacks.
- The collapsed source monitor keeps valid layout bounds when switching to Color or Effects.
- Project file drops keep Finder order even when files arrive asynchronously.
- Opening a project with invalid sequence settings or a remote media reference reports an error.

**Upgrading from a development build** — Keep a copy of the project and compare a reference
frame before delivering. Saved effects and keyframes load with their existing IDs. HDR footage,
color wheels, hue curves, mattes and legal-range adjustments can look different under PrismColor.
The timeline and exports are SDR, including 10-bit HEVC.

## Known limitations

- Delivery is Rec. 709 SDR. There is no HDR mastering mode.
- The app is signed ad hoc. macOS may prevent launching a downloaded copy.
