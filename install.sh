#!/bin/sh
#
# install.sh — install or remove ssh-askpass-ui and the Homebrew ssh-agent
# LaunchAgent for the current user.
#
#   ./install.sh              install ssh-askpass-ui to /usr/local/bin (via
#                             sudo) and (re)load the agent
#   ./install.sh --uninstall  unload the agent and remove the installed files
#
# Run it as yourself, not root; sudo is used only for /usr/local/bin. Re-run it
# to update the installed askpass. Requires Homebrew OpenSSH
# (/opt/homebrew/bin/ssh-agent).
#
# Shell and ssh configuration is not needed: the agent reuses the SSH_AUTH_SOCK
# that launchd already provides; see README.md.

set -eu

LABEL=com.homebrew.ssh-agent
PROGRAM=ssh-askpass-ui
BREW_AGENT=/opt/homebrew/bin/ssh-agent

REPO=$(cd "$(dirname "$0")" && pwd)
SOURCE=$REPO/$PROGRAM
BIN_DIR=/usr/local/bin
ASKPASS=$BIN_DIR/$PROGRAM
AGENTS_DIR=$HOME/Library/LaunchAgents
PLIST=$AGENTS_DIR/$LABEL.plist
DOMAIN=gui/$(id -u)

usage() {
	sed -n '3,/^$/s/^# \{0,1\}//p' "$0"
}

die() {
	printf '%s: %s\n' "${0##*/}" "$*" >&2
	exit 1
}

agent_loaded() {
	launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1
}

unload_agent() {
	if agent_loaded; then
		echo "Unloading $LABEL (keys loaded into it are dropped)"
		launchctl bootout "$DOMAIN/$LABEL"
	fi
}

# The socket path launchd hands to every job in the GUI domain.
agent_socket() {
	launchctl getenv SSH_AUTH_SOCK
}

# ssh-add -l exits 2 only if it cannot talk to an agent at all.
agent_responds() {
	sock=$(agent_socket)
	[ -n "$sock" ] || return 1
	rc=0
	SSH_AUTH_SOCK=$sock ssh-add -l >/dev/null 2>&1 || rc=$?
	[ "$rc" -ne 2 ]
}

install_askpass() {
	if [ -e "$ASKPASS" ] || [ -L "$ASKPASS" ]; then
		{ [ -f "$ASKPASS" ] && [ ! -L "$ASKPASS" ]; } ||
			die "$ASKPASS exists and is not a regular file; remove it first"
		if cmp -s "$ASKPASS" "$SOURCE" && [ -x "$ASKPASS" ]; then
			echo "$ASKPASS is already up to date"
			return 0
		fi
		echo "Updating $ASKPASS"
	fi
	sudo mkdir -p "$BIN_DIR"
	sudo install -m 755 "$SOURCE" "$ASKPASS"
	echo "Installed $ASKPASS"
}

install_plist() {
	plutil -lint -s "$REPO/$LABEL.plist" || die "$REPO/$LABEL.plist is invalid"
	mkdir -p "$AGENTS_DIR"
	install -m 644 "$REPO/$LABEL.plist" "$PLIST"
	echo "Installed $PLIST"
}

load_agent() {
	# Right after a bootout, launchd may still be tearing the old job down
	# and reject the bootstrap for a moment.
	i=1
	until launchctl bootstrap "$DOMAIN" "$PLIST" 2>/dev/null; do
		if [ "$i" -ge 5 ]; then
			# Last try, with launchctl's error message visible.
			launchctl bootstrap "$DOMAIN" "$PLIST" || die "could not load $PLIST"
			break
		fi
		i=$((i + 1))
		sleep 1
	done

	i=0
	until agent_responds; do
		i=$((i + 1))
		[ "$i" -lt 5 ] || die "agent loaded, but does not answer on \$SSH_AUTH_SOCK; check: launchctl print $DOMAIN/$LABEL"
		sleep 1
	done
	echo "Loaded $LABEL, listening on $(agent_socket)"
}

do_install() {
	[ -x "$BREW_AGENT" ] || die "$BREW_AGENT not found; run: brew install openssh"
	[ -n "$(agent_socket)" ] || die "launchd has no SSH_AUTH_SOCK; log out and back in"
	install_askpass
	install_plist
	unload_agent
	load_agent
	echo
	echo "Done. Load keys with confirmation using: ssh-add -c <key>"
}

do_uninstall() {
	unload_agent
	rm -f "$PLIST"
	sudo rm -f "$ASKPASS"
	echo "Removed $PLIST and $ASKPASS"
	cat <<EOF

Log out and back in (or reboot) so launchd restores the system ssh-agent
socket.
EOF
}

[ "$(uname -s)" = Darwin ] || die "macOS only"
[ "$(id -u)" -ne 0 ] || die "run as your own user, not root"
[ $# -le 1 ] || { usage >&2; exit 2; }

case ${1-} in
	'')          do_install ;;
	--uninstall) do_uninstall ;;
	-h|--help)   usage ;;
	*)           usage >&2; exit 2 ;;
esac
