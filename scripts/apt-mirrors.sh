#!/bin/sh
# Point apt's Ubuntu sources at a mirror list, so a dead mirror falls through
# to the next one instead of failing `apt-get update`.
#
# Uses apt's own mirror transport (apt-transport-mirror(1), apt >= 1.6): a
# `mirror+file:` URI names a list of mirrors, and when a fetch from one fails
# apt "automatically" tries the next "until either the file is retrieved or no
# mirror is left". Lower `priority:` is tried first. There is no speed ranking
# (no yum `fastestmirror` equivalent); the order is fixed.
#
# The canonical archive goes LAST, not first. apt picks a mirror per file, so a
# dead first mirror costs its timeout on every file, and an unresolvable name
# also costs the resolver's own timeout, which Acquire::*::Timeout does not
# cover. Measured with archive.ubuntu.com unresolvable: archive first did not
# finish `apt-get update` in 280 s; an independent mirror first took 2 s.
# Independent mirrors trail the archive by a few hours, which CI does not mind.
#
# Why: when Canonical's DNS went down, `archive.ubuntu.com` stopped resolving
# and every job that ran `apt-get install` failed with "Unable to locate
# package", although independent mirrors were serving the same files.
#
# Rewrites archive.ubuntu.com and security.ubuntu.com, and regional names
# under them (us.archive…, azure.archive…), in sources.list and
# sources.list.d (both one-line `.list` and deb822 `.sources`). Third-party
# repos (PPAs) are left alone. Also lowers apt's connect timeout and turns off
# apt's same-mirror retries (below); both settings apply to PPAs too.
# Safe to run twice.
#
# Env:
#   APT_MIRRORS       newline-separated mirror URLs, highest priority first
#                     (default: two independent mirrors, then the canonical archive)
#   APT_MIRRORS_PROBE command run with one mirror URL; exit 0 means the mirror
#                     answers (default: curl, 5 s limit). Tests stub it.
#   APT_MIRRORS_ROOT  filesystem root to edit; tests only (default: /)
set -eu

ROOT="${APT_MIRRORS_ROOT:-}"
LIST_PATH=/etc/apt/apt-mirrors.txt
DEFAULT_MIRRORS='https://mirrors.edge.kernel.org/ubuntu/
https://mirror.math.princeton.edu/pub/ubuntu/
http://archive.ubuntu.com/ubuntu/'
MIRRORS="${APT_MIRRORS:-$DEFAULT_MIRRORS}"

# Drop a mirror that does not answer now, before apt meets it. apt does not
# remember a dead mirror: it tries the mirror again for every file and waits
# the full timeout each time. On 2026-11-27 mirrors.edge.kernel.org went dark
# and `apt-get update` was cancelled after 13 minutes in two jobs. A 5 s curl
# failed on that mirror the whole time. If no mirror answers (or curl is
# missing), keep the full list: the probe may be what is broken.
PROBE="${APT_MIRRORS_PROBE:-curl -fsS -m 5 -o /dev/null}"
LIVE=""
for m in $MIRRORS; do
	# shellcheck disable=SC2086 # PROBE is a command line, split on purpose
	if $PROBE "$m" >/dev/null 2>&1; then
		LIVE="$LIVE$m
"
	else
		echo "::warning::apt-mirrors: $m does not answer; left out of the list"
	fi
done
[ -n "$LIVE" ] && MIRRORS="$LIVE"

mkdir -p "$ROOT/etc/apt/apt.conf.d"
printf '%s\n' "$MIRRORS" | awk 'NF { printf "%s\tpriority:%d\n", $1, ++n }' >"$ROOT$LIST_PATH"

# apt waits up to 120 s on a mirror that does not answer before it moves on.
# 15 s bounds a mirror that accepts and then stalls; it is per attempt, so a
# slow but working mirror is fine. It does not bound a DNS lookup (see above).
#
# Retries "0": the mirror list is the retry. apt's own retry (default 3, on the
# SAME mirror, before it tries the next) made a stalled mirror cost 4 x 15 s per
# file. It also hangs for ever: when a mirror closes a connection that still
# has requests on it, apt 2.8.4 queues the retries and never sends them. That
# hang needs no dead mirror, and it matches what a runner showed on 2026-11-27
# with every mirror up (cshuttle/workflows#90). Measured against a test mirror that closes after
# two responses: default did not finish in 200 s; Retries "0" took 6 s.
printf 'Acquire::http::Timeout "15";\nAcquire::https::Timeout "15";\nAcquire::Retries "0";\n' >"$ROOT/etc/apt/apt.conf.d/99apt-mirrors"

changed=0
for f in "$ROOT/etc/apt/sources.list" "$ROOT"/etc/apt/sources.list.d/*.list "$ROOT"/etc/apt/sources.list.d/*.sources; do
	[ -f "$f" ] || continue
	grep -Eq 'https?://([a-z0-9-]+\.)*(archive|security)\.ubuntu\.com/ubuntu/?' "$f" || continue
	sed -Ei "s#https?://([a-z0-9-]+\.)*(archive|security)\.ubuntu\.com/ubuntu/?#mirror+file:$LIST_PATH#g" "$f"
	echo "apt-mirrors: rewrote ${f#"$ROOT"}"
	changed=$((changed + 1))
done

if [ "$changed" -eq 0 ]; then
	echo "::warning::apt-mirrors: no Ubuntu archive source found to rewrite; apt keeps its own sources"
fi
echo "apt-mirrors: $(grep -c . "$ROOT$LIST_PATH") mirrors in $LIST_PATH"
