# Carrying the mirror fixes to Hyprland 0.57.2

Omarchy's update replaced the local `hyprland 0.57.1-2.1` with its own
`hyprland 0.57.2-2`, which has neither Hypertile backport. Between 0.57.1 and
0.57.2, `Monitor.cpp`, `Monitor.hpp` and `ProtocolManager.cpp` are unchanged:

| Backport | 0.57.2 | Action |
|---|---|---|
| [mirror-outputs](../mirror-outputs/README.md) | Not fixed. The monitor-added handler still returns for mirrors before registering `modeChanged`. | Carried unchanged |
| [mirror-disconnect](../mirror-disconnect/README.md) | Not fixed. `onDisconnect()` is identical to 0.57.0. | Carried unchanged |

Both `hyprland-0.57.0.patch` files apply to 0.57.2 with zero fuzz, after
Omarchy's three patches; the last mirror-disconnect hunk moves two lines.

## Recipe

The [PKGBUILD](PKGBUILD) is the [0.57.1 recipe](../hyprland-0.57.1/README.md)
moved to Omarchy's `0.57.2-2` (omacom/omarchy-pkgs commit `781dfa36`). It
produces `hyprland 0.57.2-2.1`. Omarchy changed only the version and source
hash; its three patches are still byte-identical to the copies in
`../hyprland-0.57.0/`. As before, the recipe drops the `hyprpm` split package,
and Omarchy's next release replaces this build, so `hypertile-backport-status`
asks for review again.

In a fresh build directory, copy this PKGBUILD, the three Omarchy patches
from `../hyprland-0.57.0/`, `../mirror-outputs/hyprland-0.57.0.patch` renamed
`mirror-outputs.patch`, and `../mirror-disconnect/hyprland-0.57.0.patch`
renamed `mirror-disconnect.patch`. Run `makepkg --log` as the normal user.
Then run the mirror regression against the staged binary before installing.

Omarchy's `0.57.2-9` (omacom/omarchy-pkgs commit `d0ab8ba7`) adds four
patches of its own, copied here: `held-pointer-without-keyboard-focus.patch`,
`hypr-monitor-added-zoom.patch`, `hypr-startup-hold.patch` and
`hypr-startup-cursor.patch`. It also requires `aquamarine>=0.16.0-1.2`. None of
them touches the mirror paths: the zoom patch changes only the zoom reset in
`onConnect()`. Both mirror patches still apply with zero fuzz after all seven
Omarchy patches, so the recipe produces `hyprland 0.57.2-9.1`. Copy the four
new patches from this directory along with the others.

## Validation

Against Omarchy's stock `0.57.2-2`, `test/mirror_outputs_integration.py`
passes in its default mode: Hypertile refuses the unpatched promotion, and a
direct unguarded handoff leaves zero `wl_output` globals.

Against the staged `0.57.2-2.1` binary, `--fixed` passes all four checks:
startup mirror, handoffs, reload, reconnect and promotion; disabled mirror
then source disconnect; null mirror reference; and promotion of both mirrors.
The package carries both markers at `0.57.2-2.1`, and its dynamic libraries
resolve. A physical Dell power or input cycle still validates the hardware
path.

Against Omarchy's stock `0.57.2-9`, the default mode passes again. Against the
staged `0.57.2-9.1` binary, `--fixed` passes all four checks. The nested test
needs the loaded NVIDIA kernel module to match the userspace driver: after a
driver update, reboot first, or EGL fails and every build crashes at startup.

Omarchy's `0.57.2-12` (omacom/omarchy-pkgs commit `91555291`) adds
`modeless-monitor-blur-refresh.patch`, copied here, which skips a monitor with
no mode in the blur refresh in `PropRefresher.cpp`. It does not touch the
mirror paths, and both mirror patches still apply with zero fuzz after all
eight Omarchy patches, so the recipe produces `hyprland 0.57.2-12.1`.
Against Omarchy's stock `0.57.2-12`, the default mode passes, and against the
staged `0.57.2-12.1` binary, `--fixed` passes all four checks.

Omarchy's `0.57.2-20` (omacom/omarchy-pkgs commit `1fc97577`) adds
`hidden-special-keyboard-focus.patch`, copied here, which clears keyboard focus
left on a hidden special workspace's window in `setSpecialWorkspace()`. It does
not touch the mirror paths, the source tarball and dependencies are unchanged,
and both mirror patches still apply with zero fuzz after all nine Omarchy
patches, so the recipe produces `hyprland 0.57.2-20.1`.
Against Omarchy's stock `0.57.2-20`, the default mode passes, and against the
staged `0.57.2-20.1` binary, `--fixed` passes all four checks.
