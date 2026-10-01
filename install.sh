#!/bin/sh
#
# install.sh — install or remove ssh-askpass-ui and its private ssh-agent
# LaunchAgent for the current user.
#
#   ./install.sh              link ~/bin/ssh-askpass-ui to this checkout and
#                             (re)load the agent
#   ./install.sh --copy       install a standalone copy instead of the link
#   ./install.sh --uninstall  unload the agent and remove the installed files
#
# Linking is the default: in a git checkout, `git pull` updates the askpass in
# place; in a package install, run this script through the package's stable
# path (e.g. Homebrew's opt/ link, not the versioned Cellar) so upgrades do.
#
# An existing ~/bin/ssh-askpass-ui is never replaced. It must already be that
# same link or an identical copy, otherwise the script stops.
#
# Shell and ssh configuration (SSH_AUTH_SOCK, IdentityAgent) is left to you;
# see README.md.

set -eu

LABEL=de.sektioneins.ssh-agent-ui
PROGRAM=ssh-askpass-ui

# Logical, not physical (-P): the link must keep the path we were invoked
# through, e.g. a package manager's stable symlink rather than a versioned dir.
REPO=$(cd "$(dirname "$0")" && pwd)
SOURCE=$REPO/$PROGRAM
BIN_DIR=$HOME/bin
ASKPASS=$BIN_DIR/$PROGRAM
AGENTS_DIR=$HOME/Library/LaunchAgents
PLIST=$AGENTS_DIR/$LABEL.plist
SOCKET=$HOME/.ssh/agent-ui.sock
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

# ssh-add -l exits 2 only if it cannot talk to an agent at all.
agent_responds() {
	rc=0
	SSH_AUTH_SOCK=$SOCKET ssh-add -l >/dev/null 2>&1 || rc=$?
	[ "$rc" -ne 2 ]
}

# ssh-agent -a cannot bind over an existing socket file. Remove a stale one,
# but never one that another agent is still serving.
clear_socket() {
	[ -S "$SOCKET" ] || return 0
	! agent_responds ||
		die "another agent is still serving $SOCKET; stop it first"
	rm -f "$SOCKET"
}

# The agent runs the askpass on every confirm/PIN prompt, so a linked
# checkout must be as private as ~/bin: owned by us, not group/world-writable.
check_private() {
	[ "$(stat -L -f %u "$1")" = "$(id -u)" ] ||
		die "$1 is not owned by you; refusing to link to it"
	[ $(( 0$(stat -L -f %Lp "$1") & 022 )) -eq 0 ] ||
		die "$1 is group- or world-writable; refusing to link to it"
}

install_askpass() {
	if [ -L "$ASKPASS" ]; then
		target=$(readlink "$ASKPASS")
		[ "$target" = "$SOURCE" ] ||
			die "$ASKPASS links to $target, not $SOURCE; remove it first"
		check_private "$REPO"
		check_private "$SOURCE"
		echo "$ASKPASS already links to $SOURCE"
	elif [ -e "$ASKPASS" ]; then
		if ! { [ -f "$ASKPASS" ] && [ -x "$ASKPASS" ] && cmp -s "$ASKPASS" "$SOURCE"; }; then
			die "$ASKPASS exists and is not an identical, executable copy of $SOURCE; remove it first"
		fi
		echo "$ASKPASS is already an identical copy of $SOURCE"
	elif [ "$1" = link ]; then
		check_private "$REPO"
		check_private "$SOURCE"
		mkdir -p "$BIN_DIR"
		ln -s "$SOURCE" "$ASKPASS"
		echo "Linked $ASKPASS -> $SOURCE"
	else
		mkdir -p "$BIN_DIR"
		install -m 755 "$SOURCE" "$ASKPASS"
		echo "Installed $ASKPASS"
	fi
}

# Fill the absolute paths into the template; launchd does not expand ~.
install_plist() {
	tmp=$(mktemp "${TMPDIR:-/tmp}/$LABEL.XXXXXX")
	trap 'rm -f "$tmp"' EXIT
	cp "$REPO/$LABEL.plist" "$tmp"

	[ "$(plutil -extract ProgramArguments.2 raw "$tmp")" = "-a" ] ||
		die "unexpected ProgramArguments in template; expected socket path at index 3"
	plutil -remove ProgramArguments.3 "$tmp"
	plutil -insert ProgramArguments.3 -string "$SOCKET" "$tmp"
	plutil -replace EnvironmentVariables.SSH_ASKPASS -string "$ASKPASS" "$tmp"

	plutil -lint -s "$tmp" || die "generated plist is invalid"
	! grep -q CHANGEME "$tmp" || die "generated plist still contains CHANGEME"

	mkdir -p "$AGENTS_DIR"
	install -m 644 "$tmp" "$PLIST"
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
		[ "$i" -lt 5 ] || die "agent loaded, but does not answer on $SOCKET; check: launchctl print $DOMAIN/$LABEL"
		sleep 1
	done
	echo "Loaded $LABEL, listening on $SOCKET"
}

do_install() {
	[ -d "$HOME/.ssh" ] || mkdir -m 700 "$HOME/.ssh"
	install_askpass "$1"
	install_plist
	unload_agent
	clear_socket
	load_agent
	cat <<EOF

Done. If you haven't yet, point ssh at the agent (see README.md):
  ~/.zshrc:       export SSH_AUTH_SOCK="\$HOME/.ssh/agent-ui.sock"
  ~/.ssh/config:  Host *
                      IdentityAgent ~/.ssh/agent-ui.sock
EOF
}

do_uninstall() {
	unload_agent
	rm -f "$PLIST" "$ASKPASS"
	if [ -S "$SOCKET" ] && ! agent_responds; then
		rm -f "$SOCKET"
	fi
	echo "Removed $PLIST and $ASKPASS"
	cat <<EOF

Remove the SSH_AUTH_SOCK export from ~/.zshrc and the IdentityAgent
line from ~/.ssh/config yourself.
EOF
}

[ "$(uname -s)" = Darwin ] || die "macOS only"
[ "$(id -u)" -ne 0 ] || die "run as your own user, not root"
[ $# -le 1 ] || { usage >&2; exit 2; }

case ${1-} in
	'')          do_install link ;;
	--copy)      do_install copy ;;
	--uninstall) do_uninstall ;;
	-h|--help)   usage ;;
	*)           usage >&2; exit 2 ;;
esac
