# Monitor volume

Settings → Monitor controls a DDC/CI monitor associated with the **current macOS
sound output**. The main display and pointer location have no role in routing.
The feature and keyboard controls both default to Off for existing and new users.

Enable monitor volume, then leave **Monitor for this output** on Automatic. If
the names do not match, select the connected monitor belonging to that output.
TopDrop remembers that association for that audio device. Changing macOS sound
output changes the target automatically; selecting a monitor here never changes
macOS sound output or pins a global target. Duplicate names require selection.

The Settings and menu sliders share one command queue with volume keys. Enable
**Use keyboard volume keys** to request Accessibility permission. Denying this
permission leaves the sliders usable. Ordinary adjustments use five percentage
points, Option–Shift uses one, and mute writes zero then restores a known prior
volume for the same connection. Starting at zero has no invented unmute level;
use the slider to raise the volume. Native-volume outputs, including Mac speakers
and headphones, retain normal macOS keys. This feature does not enable the native
Control Center volume slider for HDMI.

## Failure and recovery

Refresh cancels pending work, rediscovers the target, rechecks key permission,
and reads hardware volume. Sleep, disconnect, output switching, Off, and Quit
release key interception and invalidate pending commands. Changing output during
a held key requires a fresh press. Launch/wake never replays a persisted volume.

A timeout or failed read/write disables the controls with an error and Refresh.
Each helper invocation has a four-second deadline and one recovery attempt.
Rapid drags/key repeats are coalesced. Helper output is bounded and validated;
the slider reports actual readback after writes, rather than assuming success.
A per-user lock prevents two TopDrop copies owning volume control concurrently.
Other display apps do not share this lock; disable their volume-key control to
avoid competing adjustments. TopDrop never stops or uninstalls those apps.

## Architecture and compatibility

CoreAudio supplies the normal default output (not the separate system-alert
output). Audio UIDs are opaque local keys. Display UUID/hardware descriptors are
saved; current numeric display IDs and I/O handles are not persistent identities.
An explicit association takes precedence over a unique conservative name match.
An absent/ambiguous association never silently falls back to the first display.

The bundled, signed `TopDropMonitorDDC` helper isolates Apple Silicon DDC calls
from the UI. Its minimal MIT-derived m1ddc transport is pinned in source and
attributed in `THIRD_PARTY_NOTICES.md`. It exposes only `list`, `readVolume UUID`,
and `setVolume UUID RAW_VALUE`, with JSON results and nonzero error exits. Volume
uses VCP 0x62; replies must validate checksum, result, opcode, maximum, and range.
An available transport does not itself prove monitor volume support.

V1 targets the existing arm64/macOS 26+ package. HDMI, USB-C/DisplayPort, docks,
and monitors vary in DDC support. The Apple Silicon transport uses private Apple
interfaces and must be rechecked on OS upgrades. DisplayLink/virtual/aggregate
audio routing, Intel transport, brightness, and virtual-audio attenuation are
outside this feature. No daemon, Homebrew installation, or root helper is used.

## Acceptance

Run `Scripts/verify.sh`, then
`TOPDROP_OUTPUT_DIR="$PWD/dist/monitor-volume" Scripts/build-app.sh`, and
`Scripts/verify-package.sh dist/monitor-volume`. Use the repository's custom
test runner, not `swift test`.

Verify these on the packaged app:

- Off by default; Settings → Monitor and menu layout readable at normal size.
- Automatic and manual association; saved setting survives relaunch; no launch
  volume change; duplicate names/missing saved target never control another screen.
- Slider, repeat keys, fine steps, mute/restore, zero at startup, rapid mixed input.
- Accessibility denied/revoked/regranted; Off and Quit restore native handling.
- LG HDR 4K ↔ LG SDQHD ↔ Mac speakers/headphones output switching, including
  changing output during a held key and a DDC request.
- Sleep/wake, cable/dock reconnect, monitor-side volume change then Refresh/key
  press, helper timeout, and retry without stale values or a frozen UI.
- Repeated audible changes through the monitor speakers/headphone connection,
  with hardware readback. Display enumeration/readback is not hearing confirmation.

Hardware and rendered UI acceptance must be recorded separately from automated
test/build results. Existing HDMI playback failures are independent of DDC volume
and are not repaired by this feature.

## Display power

Settings → Monitor and the menu bar's Display Power section list external monitors independently of the current sound output. Turn Off sends one DDC VCP D6=05 command to the explicitly selected monitor. The confirmation explains recovery with the physical power button. Refresh Displays reads power support and current state; it never powers a display on or replays an earlier off request.

Power and volume use the same helper queue and ownership lock. Pending volume intents are invalidated before power-off. A monitor reporting a low-power state cannot intercept volume keys, even when macOS still lists it online. A fresh On read permits volume control again. An uncertain power result is never automatically retried. Power capabilities are independent of volume capabilities; unsupported or malformed replies leave the power button disabled.

Power-off does not promise logical disconnection or reduced GPU load. LG HDR 4K reported Off in the hardware investigation while remaining active in macOS, including its HDMI audio route. Other monitor/connection combinations must be tested separately. No restart, software wake, arbitrary VCP writes, or automatic power schedules are exposed.
