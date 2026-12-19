# Earlier frames during Home Screen drags

This opt-in experiment targets a finger dragging between SpringBoard pages
on the iPhone guest (24B156). The normal APK build leaves it out. It changes
private Objective-C methods in the running guest process, so use a test
installation. No firmware files or shared cache need patching.

## How it works

On 24B156, UIKit starts a Home Screen update with a model time, a deadline
one refresh period later and an estimated presentation another period
later. The compositor often receives the update in time for the earlier
frame but waits for the later one.

The library checks the private method signatures before installing any
hooks. A passive `UIUpdateLink` on the Home scroll view identifies the
update. Once its times and the Core Animation setters agree, the next
frame of a continuing drag can start one period earlier. A change in
cadence, a skipped update or a missing commit requires a new match.
A nested transaction keeps the DisplayLink callbacks' automatic commit
constraint local to those callbacks. UIKit still flushes the outer
transaction. Input timestamps and GPU synchronization are unchanged.

SpringBoard can deactivate a widget as it crosses the screen edge and
rebuild it on the way back. The library defers that transition for up
to eight widgets within half a screen of the edge during the same drag.
The distance and count are experimental limits. The pan recognizer
determines when the drag ends, since `isDragging` can stay set during
the snap after a cancellation.

## Limitations

On a Xiaomi 17, the compositor usually had the Home update a full refresh
period before it used it. Advancing the frame during a drag reduced the
median wait from 18.7 to 1.9 ms at 60 Hz and from 10.8 to 2.2 ms at 120 Hz.
Direction changes also appeared earlier on the Android layer. These are
short runs with separate baseline recordings. At 120 Hz, 22 of 699 layer
presentation intervals lasted at least 1.5 periods, compared with 19 of
1,300 in the baseline. Frame pacing still needs work.

Frame timing applies to the whole SpringBoard transaction, including any
other animations in that update. The frame start is a prediction based on
the previous update. The current update's UIKit timings become available
only after that call. This has only been tested on the iPhone guest above.

## Try it

On a Mac with Xcode, select a device with `ANDROID_SERIAL` and a debuggable
iDroid installation with the iPhone guest already set up. From the repo root,
build and stage the signed guest library.

```sh
spikes/home-frame/build.sh
(
  export IDROID_TARGET=app
  . scripts/device.sh
  dput build/home-frame/idroid-home-frame.dylib "$D/root/usr/libexec/idroid-home-frame.dylib"
)
```

Append these four lines to the app's [boot arguments](../../docs/development.md#configuring-and-inspecting-the-apps-boot)
in `files/ikernel.args` and restart the guest. Use a boot without an existing
`--only` filter or `DYLD_INSERT_LIBRARIES` override.

```text
--only
SpringBoard
--guest-env
DYLD_INSERT_LIBRARIES=/usr/libexec/idroid-home-frame.dylib
```

For a single test boot, remove the four lines once the Home Screen appears.
The next full guest restart disables the library. Leave the file in place
until then in case SpringBoard restarts.

## What to check

* Drag between Home Screen pages until a widget is just offscreen, then
  reverse without lifting your finger. Check for missing icons and stale
  widgets. Repeat with a quick page change, a release and a cancellation.
  The snap animation should resume the original timing.
* Compare the same gesture at the same refresh rate. Check visible motion
  and long presentation intervals alongside input-to-SwapEnd latency. A
  shorter submit time alone cannot show whether the picture moved sooner.

The standalone timing checks require only a C11 compiler.

```sh
mkdir -p build/home-frame
cc -std=c11 -Wall -Wextra -Werror spikes/home-frame/test.c -lm -o build/home-frame/test
build/home-frame/test
```
