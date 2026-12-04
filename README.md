# 🖥️ x-resize-multi

**Auto-resize and a correct mouse pointer for XFCE guests with two (or more) monitors on KVM/QEMU + SPICE.**

Use it when you run Kali (or another XFCE/Xorg guest) in **virt-manager / KVM**, open it with **virt-viewer** in multi-monitor mode, and you see one or more of these:

- `Waiting for display 2` never goes away, or the second screen is the wrong size
- the guest doesn't resize when you resize the viewer window
- the mouse pointer is accurate on the left but drifts further off toward the right

> **Credit where it's due:** this project is an independent multi-monitor rewrite inspired by
> [**h0ek/x-resize**](https://github.com/h0ek/x-resize), which solves the same problem for a single screen.
> No code was copied from it. See [Credits](#-credits).

---

## 💡 Why this exists

XFCE doesn't act on the resize notification that `spice-vdagent` sends
([Debian bug #935896](https://lists.debian.org/debian-xfce/2019/08/msg00133.html),
[xfce4-settings #142](https://gitlab.xfce.org/xfce/xfce4-settings/-/issues/142)).
The usual workaround, used by `x-resize` and similar tools, is to run `xrandr` whenever the screen changes.

Those workarounds configure **one** output (`Virtual-1`). With two monitors the second output is never placed
to match the viewer, and the pointer mapping goes wrong.

## ⚙️ What it does

- Watches RandR events (`xev -root -event randr`) and debounces bursts.
- Applies the preferred mode (the size the SPICE client asked for) to **every connected output** and lines them up
  **left to right, top-aligned**: `Virtual-1` at `0x0`, `Virtual-2` right of it, and so on.
- Turns off outputs the viewer has disconnected.
- After a layout change, restarts the session `spice-vdagent` so `spice-vdagentd` learns the **combined** screen size.
  Without this the mouse can be mapped onto a stale, smaller area (accurate on the left, drifting to the right).
- Optional `--evdev` mode: forces the QEMU/SPICE tablets onto the evdev driver and calibrates them to the whole screen.
- Runs as a **systemd user service** (`x-resize-multi.service`) and starts after login.

## 🧩 Requirements

**Guest** (Kali / Debian-based, XFCE on **Xorg**):

- `spice-vdagent` running (one `spice-vdagentd` + one `spice-vdagent` process)
- the QXL X driver: `xserver-xorg-video-qxl`
- the SPICE channel (`com.redhat.spice.0`, added by default in virt-manager)

**VM hardware** (virt-manager):

- **One** QXL video device with enough heads, for example in `virsh edit <vm>`:
  ```xml
  <video>
    <model type='qxl' ram='65536' vram='65536' vgamem='16384' heads='2' primary='yes'/>
  </video>
  ```
- SPICE display (not VNC).
- Recommended: remove the virtual **Tablet** input device. It is single-monitor legacy; multi-monitor pointer
  handling goes through `spice-vdagent`.

**Host:** open the VM with `virt-viewer` (not virt-manager's built-in console, which has no multi-monitor support):

```bash
virt-viewer --connect qemu:///system <vm-name>
```

then **View → Displays → Display 2**.

> If `apt` can't find `xserver-xorg-video-qxl` on Kali, download the amd64 `.deb` from Debian's package pool and install it
> with `sudo apt install ./xserver-xorg-video-qxl_*.deb`.

## 🚀 Install

Run as **your normal user** inside the guest (it only uses `sudo` for `apt` and `/etc/X11`). Read the script before you run it.

```bash
wget -O setup-x-resize-multi.sh https://raw.githubusercontent.com/YOUR_USER/x-resize-multi/main/setup-x-resize-multi.sh
chmod +x setup-x-resize-multi.sh
./setup-x-resize-multi.sh
```

Options:

| Command | What it does |
| --- | --- |
| `./setup-x-resize-multi.sh` | Install (default, no input-driver changes) |
| `./setup-x-resize-multi.sh --evdev` | Also install `xserver-xorg-input-evdev` and force the tablets onto evdev with whole-screen calibration. Log out/in afterwards. Try this only if the pointer is still off. |
| `./setup-x-resize-multi.sh uninstall` | Remove everything this installer created |

The installer also disables leftover services from other variants (`x-resize`, `x-resize-xfce`, `mate-x-autoresize`)
so they don't fight over the screen.

## 🔍 Check that it works

```bash
systemctl --user status x-resize-multi
journalctl --user -u x-resize-multi -f
```

Enable Display 2 or resize a viewer window and you should see something like:

```
[x-resize-multi] xrandr --output Virtual-1 --mode 1920x1080 --pos 0x0 --primary --output Virtual-2 --mode 1920x1080 --pos 1920x0
[x-resize-multi] restarting spice-vdagent so it re-reports the screen size
```

## 📜 What gets created

| File | Purpose |
| --- | --- |
| `~/.local/bin/x-resize-multi` | RandR listener, layout logic, agent restart, optional calibration |
| `~/.config/systemd/user/x-resize-multi.service` | systemd user unit |
| `/etc/X11/xorg.conf.d/70-tablet-evdev.conf` | only with `--evdev` (marked `# created by x-resize-multi`) |

Packages installed if missing: `x11-xserver-utils`, `x11-utils`, `xinput` (plus `xserver-xorg-input-evdev` with `--evdev`).

## 🧠 Troubleshooting

1. Session must be Xorg: `echo $XDG_SESSION_TYPE` should print `x11`.
2. Agents: `pgrep -a spice-vdagent` should show exactly one `spice-vdagentd` (root) and one `spice-vdagent` (you).
3. Outputs: `xrandr --listmonitors`. The script lines outputs up in name order (`Virtual-1`, `Virtual-2`, …).
4. **Pointer still off?** Compare what the daemon thinks the screen size is with the real one:
   ```bash
   echo 'SPICE_VDAGENTD_EXTRA_ARGS="-dd"' | sudo tee /etc/default/spice-vdagentd
   sudo systemctl restart spice-vdagentd
   xrandr | head -1
   sudo journalctl -u spice-vdagentd -b | grep -E "uinput-update-size|guest xorg resolution" | tail -5
   ```
   `uinput-update-size` should equal the combined size from `xrandr`. If it doesn't, the agent is reporting a stale size.
   Delete `/etc/default/spice-vdagentd` when you're done to turn debug logging off.
5. Still off: try `./setup-x-resize-multi.sh --evdev`, and make sure the virtual USB tablet is removed.

## ⚠️ Limitations

- Xorg only (the script exits cleanly on Wayland).
- Monitors are arranged **horizontally, top-aligned, in output-name order**. That matches what virt-viewer sends for
  side-by-side windows; other arrangements aren't handled.
- Written for SPICE + QXL (`Virtual-N` outputs).
- Restarting `spice-vdagent` after a layout change briefly interrupts clipboard sharing.

## 🔎 Tested

| Guest | Desktop | Host viewer | Monitors | Result |
| --- | --- | --- | --- | --- |
| Kali Linux (rolling) | XFCE (Xorg) | virt-viewer, virt-manager/KVM | 2 | resize and pointer OK |

Other setups are untested. Reports and pull requests are welcome.

## 🙏 Credits

- **[h0ek/x-resize](https://github.com/h0ek/x-resize)** is the project this one is based on in spirit: the idea of a
  RandR-listening service that fixes resizing on Kali/XFCE under KVM and keeps the pointer aligned. `x-resize-multi` is
  an independent rewrite that extends that approach to multiple monitors. Thank you to the original author.
- Background and related work that the original `x-resize` README also credits:
  [xfce4-settings #142](https://gitlab.xfce.org/xfce/xfce4-settings/-/issues/142),
  [apteryks/x-resize](https://gitlab.com/apteryks/x-resize),
  [seife/spice-autorandr](https://github.com/seife/spice-autorandr),
  and [this superuser.com answer](https://superuser.com/questions/1183834/no-auto-resize-with-spice-and-virt-manager).

## 📄 License

[MIT](LICENSE)
