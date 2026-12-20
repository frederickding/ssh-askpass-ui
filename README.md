# SSH askpass UI for macOS — FIDO2/SK notifications & agent confirmation

Native macOS dialogs for two things OpenSSH normally only surfaces on a terminal:

1. **FIDO2 / security-key (SK) user-presence** — a "touch your key" prompt.
2. **Agent key-use confirmation** — the Allow/Deny prompt for keys loaded with
   `ssh-add -c`.

It works with **Homebrew OpenSSH** (`/opt/homebrew/bin/ssh-agent`) — no rebuild
required. OpenSSH keeps the full `SSH_ASKPASS` code path; macOS just doesn't
ship an askpass *program*. This is that missing program plus the glue to wire it
into a launchd agent.

## Files

| File | What it is |
|------|------------|
| `ssh-askpass-ui` | Pure-AppleScript (`#!/usr/bin/osascript`) askpass program. |
| `com.homebrew.ssh-agent.plist` | LaunchAgent: Homebrew's `ssh-agent` on launchd's `SSH_AUTH_SOCK`, with askpass enabled. |
| `install.sh` | Installs/uninstalls the askpass (`/usr/local/bin`) and the LaunchAgent. |
| `README.md` | This file. |

## How it works

OpenSSH execs the askpass program with the prompt as `argv[1]` and selects the
behaviour through the `SSH_ASKPASS_PROMPT` environment variable. The script
maps each mode to a native dialog:

| `SSH_ASKPASS_PROMPT` | OpenSSH caller | Dialog | Result contract |
|----------------------|----------------|--------|-----------------|
| `none` | SK touch (`notify_start`) | persistent "SSH Security Key" notice | stays up until OpenSSH SIGTERMs it on completion |
| `confirm` | `ssh-add -c`, mux prompts (`ask_permission`) | Deny / Allow | `yes` + exit 0 = **allow**; any non-zero exit = **deny** |
| *(unset)* | passphrase / FIDO2 PIN (`read_passphrase`) | hidden-answer field | secret printed to stdout, exit 0 |

Two rules from OpenSSH's `readpass.c` shape the whole design:

- **Askpass is only used when there is no controlling tty.** `notify_start`
  writes to the terminal if `stderr` is a tty; it only spawns askpass when there
  isn't one. A `ssh-agent` started by launchd has no tty, so it uses askpass.
  Plain interactive `ssh` in Terminal *does* have a tty — see
  [Scope & limitations](#scope--limitations).
- **macOS needs an explicit "display" signal.** Both notification and
  passphrase paths require `DISPLAY`/`WAYLAND_DISPLAY` to be set *or*
  `SSH_ASKPASS_REQUIRE=force`. There is no `DISPLAY` on macOS, so the agent's
  environment must set **`SSH_ASKPASS_REQUIRE=force`** alongside `SSH_ASKPASS`.

## Setup

Prerequisite: `brew install openssh` (the plist hardcodes the Apple-silicon
prefix `/opt/homebrew`).

Run `install.sh` from the repo checkout as your own user (not root):

```sh
./install.sh
```

The script:

1. copies the askpass program to `/usr/local/bin/ssh-askpass-ui` with `sudo`
   (creating the directory if needed);
2. installs `com.homebrew.ssh-agent.plist` unmodified into
   `~/Library/LaunchAgents`;
3. (re)loads the agent and checks that it answers on launchd's `SSH_AUTH_SOCK`.

Re-run it to update the installed askpass or plist. Reloading the agent drops
the keys loaded into it, so `ssh-add` them again afterwards.

The agent reuses the `SSH_AUTH_SOCK` that launchd already provides (set by
`com.openssh.ssh-agent`): it removes that socket file and binds Homebrew's
`ssh-agent` there, so no `~/.zshrc` or `~/.ssh/config` changes are needed.
Things to know:

- Keys already loaded into the system agent are dropped when the socket is
  replaced.
- The plist has no `KeepAlive`; if the agent exits, it is not restarted until
  you run `./install.sh` again or log in again.
- `SSH_ASKPASS_REQUIRE=force` is set only in this agent's environment, so
  interactive `ssh` passphrase prompts in Terminal are unaffected.

To check on the agent:

```sh
launchctl print gui/$(id -u)/com.homebrew.ssh-agent | grep -E 'state|SSH_ASKPASS'
ssh-add -l
```

## Usage

### Agent key-use confirmation (`ssh-add -c`)

Load a key with `-c` so the agent prompts on every use:

```sh
ssh-add -c ~/.ssh/id_ed25519          # ordinary key, confirm each use
```

Now each authentication pops a **Deny / Allow** dialog. Allow approves that one
signature; Deny (or Escape / closing the window) refuses it.

**FIDO2/SK keys usually don't need `-c`.** By default an SK key requires a
physical touch for every signature, and the agent shows the presence dialog
(below) each time, so the touch already is the per-use confirmation. Adding
`-c` just puts an extra Allow/Deny click in front of the touch.

The exception is a key created with `ssh-keygen -O no-touch-required`: the
agent signs with it silently, with no dialog and no touch. Always load those
with `-c`:

```sh
ssh-add -c ~/.ssh/id_ed25519_sk       # no-touch-required SK key: confirm each use
```

### FIDO2 / security-key touch notification

Load the SK key into the agent so signing happens in the (ttyless) agent:

```sh
ssh-add ~/.ssh/id_ed25519_sk
ssh you@host                          # "SSH Security Key — confirm presence" dialog appears; touch the key
```

If the key also has a PIN, you'll get the hidden-answer PIN dialog first.

### Quick standalone test of the dialogs

```sh
SSH_ASKPASS_PROMPT=none    /usr/local/bin/ssh-askpass-ui "Touch your security key"   # presence notice (close it)
SSH_ASKPASS_PROMPT=confirm /usr/local/bin/ssh-askpass-ui "Allow use of key X?"; echo "exit=$?"   # Allow->exit 0, Deny->1
SSH_ASKPASS_PROMPT=        /usr/local/bin/ssh-askpass-ui "Enter passphrase"          # secret echoed to stdout
```

## Scope & limitations

- **Interactive `ssh` with an on-disk SK key still prompts on the terminal,
  not the GUI.** When `ssh` runs in Terminal it has a tty, and OpenSSH sends the
  touch prompt there (`notify_start` only escalates to askpass in batch mode).
  **Fix:** load the SK key into the askpass-enabled agent (above) so signing
  goes through the ttyless agent and the prompt becomes a dialog. (The only
  other way is a source patch to `notify_start` — relevant only if you rebuild
  this tree.)
- **A GUI (Aqua) session is required.** `osascript display dialog` needs the
  user's window server. It works for a launchd *GUI*-domain agent and for
  Terminal, but not over a headless/remote SSH-in session.
- The presence dialog auto-dismisses after 300s as a safety net so an abandoned
  prompt can't linger; normally OpenSSH closes it as soon as the touch lands.

## Related work

[theseal/ssh-askpass](https://github.com/theseal/ssh-askpass) is a macOS askpass
implementation with a similar goal. Key differences:

| Feature | theseal/ssh-askpass | askpass-ui |
|---------|---------------------|-------------|
| **Agent strategy** | `launchctl setenv` to inject askpass into the *system* `ssh-agent`, then stops/restarts it | Runs a Homebrew `ssh-agent` launchd agent with `SSH_ASKPASS_REQUIRE=force` on the system agent's socket path; no global environment changes |
| **Prompt scope** | Handles `ssh` host-key prompts too (`host key ...`) | Only the three `SSH_ASKPASS_PROMPT` modes: `none`, `confirm`, passphrase/PIN |
| **FIDO2/SK touch** | Dialog auto-closes after 15 s timeout | Stays up until OpenSSH SIGTERMs it (300 s safety net) |
| **Button defaults** | "OK" is the default for simple dialogs | **Deny is default** — fails closed for confirmation prompts |
| **Sudo support** | Also sets `SUDO_ASKPASS` | SSH-only |
| **Install complexity** | Requires stopping the system agent | One `install.sh` run; needs Homebrew OpenSSH and `sudo` for `/usr/local/bin` |

## Security notes

The askpass program is intentionally pure AppleScript:

- **No shell is ever invoked** — no `do shell script`, no subprocess. There is
  no command line to inject into.
- **The prompt (`argv[1]`) and `SSH_ASKPASS_PROMPT` are consumed as string
  *values*** passed straight to `display dialog`; they are never concatenated
  into executable code, so a hostile prompt (server banner, key comment) can
  only ever be *displayed*, never executed.
- **The secret is written only to stdout** (the pipe OpenSSH provides) — never
  into an env var, argv, temp file, or log.
- **`confirm` fails closed** — Deny is the cancel button and there is no default
  button, so Escape, closing the window, or a stray Enter all deny; only a
  deliberate click on Allow approves key use.
- **Installed to `/usr/local/bin`, root-owned** — the agent runs whatever file
  `SSH_ASKPASS` points to, so changing it requires `sudo` rather than just
  write access as your user. `install.sh` installs a copy, not a link into a
  user-writable checkout.

## Uninstall

```sh
./install.sh --uninstall
```

This unloads the agent and removes the plist and `/usr/local/bin/ssh-askpass-ui`
(with `sudo`). Log out and back in so launchd restores the system agent socket.
