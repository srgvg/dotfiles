#!/usr/bin/env bash
# gocache-cap-test.sh — offline test for gocache-cap, on a fake Go build cache.
#
# Builds a throwaway cache tree with entries of known age and size and asserts
# what gocache-cap removes and keeps: entries last used over 24 h ago always
# (with Go's one-hour mtime margin), over 30 minutes ago only while free space
# is under the threshold and no go tool process holds this cache, cached
# executables as whole directories, never anything outside the -a/-d entries in
# the two-hex-digit directories, never a symlink or what it points to, and
# nothing at all when the directory is a symlink, resolves elsewhere, is missing
# or another run holds the lock. Every outcome is exactly one output line. Low
# disk is simulated by raising the threshold (GOCACHE_CAP_LOW_FREE_GIB), a
# failing df by a stub on PATH. A go tool process is a fake /proc tree
# (GOCACHE_CAP_PROC, one directory per pid with comm and environ) and, once, a
# real process with the fixture name in GOCACHE_CAP_GO_NAMES. A holder has this
# cache, an empty or no GOCACHE; a process of another name never holds it.
# Under the floor (GOCACHE_CAP_FLOOR_GIB, free space read from a `df` stub) and with no holder, every entry goes whatever
# its age, cached executables included; a holder or an unknown scan skips that as it skips the 30 minute pass.
# The timer must fire every 15 minutes (TIMER selects the file under test).
#
# The real cache is never touched: HOME is a fixture under $tmp and every run
# also sets GOCACHE_CAP_DIR there. CAP selects the script under test (default:
# the one beside this file). No root needed.
#
# Usage: bash gocache-cap-test.sh   (exit 0 = all pass)
set -u
export LC_ALL=C

here=$(realpath -e "$(dirname "${BASH_SOURCE[0]}")")
cap="${CAP:-$here/gocache-cap}"

timer="${TIMER:-$HOME/.config/systemd/user/gocache-cap.timer}"
tmp=$(mktemp -d) || exit 1
tmp=$(realpath -e "$tmp")
bgpid=""
trap '[ -n "$bgpid" ] && kill "$bgpid" 2>/dev/null; rm -rf "$tmp"' EXIT
export HOME="$tmp/home"
mkdir -p "$HOME"
procdir="$tmp/proc"
mkdir -p "$procdir"
names="go compile gocapfakego"

pass=0 fail=0
ok() { printf 'ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf 'FAIL %s\n' "$1"; fail=$((fail + 1)); }

# entry <path> <age> <bytes>: a file of <bytes> bytes last used <age> ago.
entry() {
	mkdir -p "$(dirname "$1")"
	head -c "$3" /dev/zero >"$1"
	touch -d "-$2" "$1"
}

# fresh <dir>: a cache with entries of each age class, two cached executables
# and Go's own non-entry files, the latter all old enough to go if in scope.
fresh() {
	rm -rf "$1"
	entry "$1/00/old1-a" '30 hours' 1000
	entry "$1/ab/old2-d" '26 hours' 2000
	# Ages in plain minutes where they are not whole hours: `touch -d "-2 hours 30 minutes"`
	# reads as -2 h + 30 min (1.5 h ago), not 2.5 h.
	entry "$1/ab/edge24-d" '1470 minutes' 4000
	entry "$1/ab/mid-d" '5 hours' 8000
	entry "$1/cd/edge2-a" '150 minutes' 16000
	entry "$1/cd/edge-in-a" '80 minutes' 512
	entry "$1/cd/edge-out-a" '100 minutes' 256
	entry "$1/ff/new-a" '30 minutes' 32000
	entry "$1/ee/oldexe-d/tool" '1 hour' 64000
	touch -d '-30 hours' "$1/ee/oldexe-d"
	entry "$1/ee/newexe-d/tool" '30 hours' 128
	touch -d '-30 minutes' "$1/ee/newexe-d"
	entry "$1/README" '30 days' 100
	entry "$1/trim.txt" '30 days' 10
	entry "$1/fuzz/pkg/FuzzX/corpus1" '30 days' 100
	entry "$1/zz/notentry-a" '30 days' 100
	entry "$1/00/noentrysuffix" '30 days' 100
}

# run_cap [env...]: run gocache-cap on $cache; sets $rc, $out (stdout+stderr), $lines.
run_cap() {
	# the floor is off (0) unless a case sets it: the host's real free space must not decide the low-disk cases
	out=$(env GOCACHE_CAP_DIR="$cache" GOCACHE_CAP_GO_NAMES="$names" GOCACHE_CAP_PROC="$procdir" GOCACHE_CAP_FLOOR_GIB=0 "$@" bash "$cap" 2>&1)
	rc=$?
	lines=$(grep -c '' <<<"$out")
}

kept() { local f; for f in "$@"; do [ -e "$cache/$f" ] || return 1; done; }
gone() { local f; for f in "$@"; do [ ! -e "$cache/$f" ] && [ ! -L "$cache/$f" ] || return 1; done; }
always_kept=(README trim.txt fuzz/pkg/FuzzX/corpus1 zz/notentry-a 00/noentrysuffix ff/new-a ee/newexe-d/tool cd/edge-in-a)

# fakeproc <pid> <comm> [GOCACHE value]: a fake /proc entry. With no third
# argument GOCACHE is unset; with an empty one it is set and empty.
fakeproc() {
	mkdir -p "$procdir/$1"
	printf '%s\n' "$2" >"$procdir/$1/comm"
	if [ "$#" -lt 3 ]; then
		printf 'PATH=/usr/bin\0HOME=/x\0' >"$procdir/$1/environ"
	else
		printf 'PATH=/usr/bin\0GOCACHE=%s\0HOME=/x\0' "$3" >"$procdir/$1/environ"
	fi
}

cache="$HOME/.cache/go-build"

# 1. Plenty of free space: entries last used over 24 h (+1 h margin) go,
#    including an old cached executable as a whole; one line with the bytes.
fresh "$cache"
run_cap GOCACHE_CAP_LOW_FREE_GIB=0
if [ "$rc" = 0 ] && [ "$lines" = 1 ] && gone 00/old1-a ab/old2-d ee/oldexe-d &&
	kept ab/edge24-d ab/mid-d cd/edge2-a cd/edge-out-a "${always_kept[@]}" &&
	[[ "$out" == "gocache-cap: done; removed 67000 bytes"*" in 3 entries"*"free "*" GiB" ]]; then
	ok "1 normal: >25h entries and old executable removed, 24.5h kept, one line"
else
	bad "1 normal (rc=$rc lines=$lines out=$out)"
fi

# 2. Low disk, no holder: entries over 30 min (+1 h margin) go as well, so the
#    100 min entry goes and the 80 min one stays.
fresh "$cache"
run_cap GOCACHE_CAP_LOW_FREE_GIB=999999
if [ "$rc" = 0 ] && [ "$lines" = 1 ] && gone 00/old1-a ab/old2-d ab/edge24-d ab/mid-d cd/edge2-a cd/edge-out-a ee/oldexe-d &&
	kept cd/edge-in-a "${always_kept[@]}" &&
	[[ "$out" == "gocache-cap: done; removed 95256 bytes"*" in 7 entries"*">24h, then >30m (under 999999 GiB free)"* ]]; then
	ok "2 low disk: >90 min entries removed, 80 min and newest kept"
else
	bad "2 low disk (rc=$rc lines=$lines out=$out)"
fi

# 3. Low disk while a go tool holds this cache: the short-age pass is skipped
#    and the line names the holder. Real process, real /proc: the name is a
#    fixture one, so real go commands on the host never interfere. Control
#    pair: the same process on another cache does not block.
mkdir -p "$tmp/gobin"
cp /usr/bin/sleep "$tmp/gobin/gocapfakego"
GOCACHE="$cache" "$tmp/gobin/gocapfakego" 30 &
bgpid=$!
hpid=$bgpid
fresh "$cache"
run_cap GOCACHE_CAP_LOW_FREE_GIB=999999 GOCACHE_CAP_PROC=/proc GOCACHE_CAP_GO_NAMES=gocapfakego
kill "$bgpid" 2>/dev/null
wait "$bgpid" 2>/dev/null
bgpid=""
if [ "$rc" = 0 ] && [ "$lines" = 1 ] && gone 00/old1-a && kept ab/edge24-d ab/mid-d cd/edge2-a &&
	[[ "$out" == *">30m pass skipped: go process $hpid (gocapfakego)"* ]]; then
	ok "3 low disk with a real holder: only the 24h pass runs, holder named"
else
	bad "3 low disk with a real holder (rc=$rc lines=$lines out=$out)"
fi
GOCACHE="$tmp/othercache" "$tmp/gobin/gocapfakego" 30 &
bgpid=$!
fresh "$cache"
run_cap GOCACHE_CAP_LOW_FREE_GIB=999999 GOCACHE_CAP_PROC=/proc GOCACHE_CAP_GO_NAMES=gocapfakego
kill "$bgpid" 2>/dev/null
wait "$bgpid" 2>/dev/null
bgpid=""
if [ "$rc" = 0 ] && [ "$lines" = 1 ] && gone 00/old1-a ab/mid-d cd/edge2-a && kept cd/edge-in-a; then
	ok "3b real process on another cache does not block the pass"
else
	bad "3b real process on another cache (rc=$rc lines=$lines out=$out)"
fi

# lowpass <desc> <kept-or-gone> [env...]: fresh cache and the fake proc tree as
# the caller left it, low-disk run; "gone" expects the pass to run, "kept" that it was skipped.
lowpass() {
	fresh "$cache"
	run_cap GOCACHE_CAP_LOW_FREE_GIB=999999 "${@:3}"
	if [ "$2" = gone ]; then
		[ "$rc" = 0 ] && [ "$lines" = 1 ] && gone 00/old1-a ab/mid-d cd/edge2-a && kept cd/edge-in-a
	else
		[ "$rc" = 0 ] && [ "$lines" = 1 ] && gone 00/old1-a && kept ab/mid-d cd/edge2-a && [[ "$out" == *">30m pass skipped"* ]]
	fi
}
newproc() { rm -rf "$procdir"; mkdir -p "$procdir"; }

# 3c-3j. The holder rule on a fake /proc tree, one case per tree.
newproc
fakeproc 101 compile "$cache"
if lowpass x kept && [[ "$out" == *"go process 101 (compile)"* ]]; then
	ok "3c compile with this cache holds it, named by pid and comm"
else
	bad "3c compile holds (rc=$rc out=$out)"
fi
newproc
fakeproc 102 go "$tmp/other"
if lowpass x gone; then ok "3d go on another cache does not hold"; else bad "3d go on another cache (rc=$rc out=$out)"; fi
newproc
fakeproc 103 go
if lowpass x kept; then ok "3e go with GOCACHE unset holds (the default)"; else bad "3e unset GOCACHE (rc=$rc out=$out)"; fi
newproc
fakeproc 104 go ""
if lowpass x kept; then ok "3f go with GOCACHE empty holds (the default)"; else bad "3f empty GOCACHE (rc=$rc out=$out)"; fi
newproc
fakeproc 105 bash "$cache"
fakeproc 106 claude "$cache"
fakeproc 107 go "$tmp/other"
if lowpass x gone; then ok "3g non-go processes carrying this cache do not hold"; else bad "3g non-go processes (rc=$rc out=$out)"; fi
newproc
fakeproc 108 go "$cache"
chmod 000 "$procdir/108/environ"
if lowpass x kept && [[ "$out" == *"unreadable"* ]]; then
	ok "3h go with unreadable environ: pass skipped, says unreadable"
else
	bad "3h unreadable environ (rc=$rc out=$out)"
fi
newproc
mkdir -p "$procdir/109"
fakeproc 110 go "$tmp/other"
if lowpass x gone; then ok "3i proc entry without comm (exited) is ignored"; else bad "3i comm-less entry (rc=$rc out=$out)"; fi
newproc
fakeproc 111 golangci-lint "$cache"
if lowpass x kept GOCACHE_CAP_GO_NAMES=; then
	ok "3j default name list includes golangci-lint"
else
	bad "3j default list golangci-lint (rc=$rc out=$out)"
fi
newproc
fakeproc 112 gopls "$cache"
if lowpass x gone GOCACHE_CAP_GO_NAMES=; then
	ok "3k default name list leaves out gopls"
else
	bad "3k default list gopls (rc=$rc out=$out)"
fi
# The same directory under another spelling holds it.
newproc
fakeproc 113 go "$cache/"
if lowpass x kept && [[ "$out" == *"go process 113 (go)"* ]]; then
	ok "3l GOCACHE with a trailing slash holds this cache"
else
	bad "3l trailing slash (rc=$rc out=$out)"
fi
newproc
ln -s "$cache" "$tmp/cachelink"
fakeproc 114 go "$tmp/cachelink"
if lowpass x kept && [[ "$out" == *"go process 114 (go)"* ]]; then
	ok "3m GOCACHE as a symlink to this cache holds it"
else
	bad "3m symlink alias (rc=$rc out=$out)"
fi
# A read that fails without failing mapfile, and an empty environ, are unknown, never none.
newproc
fakeproc 115 go "$cache"
rm "$procdir/115/environ"
mkdir "$procdir/115/environ"
if lowpass x kept && [[ "$out" == *"go process 115 (go) environ unreadable"* ]]; then
	ok "3n environ that fails on read (a directory): pass skipped"
else
	bad "3n failing read (rc=$rc out=$out)"
fi
newproc
fakeproc 116 go "$cache"
: >"$procdir/116/environ"
if lowpass x kept && [[ "$out" == *"go process 116 (go) environ unreadable"* ]]; then
	ok "3o empty environ of a go tool: pass skipped"
else
	bad "3o empty environ (rc=$rc out=$out)"
fi
# A proc tree that cannot be read is no scan.
newproc
if lowpass x kept GOCACHE_CAP_PROC="$tmp/no-such-proc" && [[ "$out" == *"proc tree $tmp/no-such-proc unavailable"* ]]; then
	ok "3p missing proc tree: pass skipped"
else
	bad "3p missing proc tree (rc=$rc out=$out)"
fi
newproc

# 4. Symlinks out of the tree: an entry symlink, a symlinked entry directory
#    and a symlinked hex directory; no link and no target is touched.
fresh "$cache"
entry "$tmp/outside/victim" '30 days' 500
entry "$tmp/outside/exe/tool" '30 days' 500
entry "$tmp/outside/hex/old-a" '30 days' 500
touch -d '-30 days' "$tmp/outside/exe"
ln -s "$tmp/outside/victim" "$cache/ab/link-a"
ln -s "$tmp/outside/exe" "$cache/ab/linkexe-d"
ln -s "$tmp/outside/hex" "$cache/c1"
run_cap GOCACHE_CAP_LOW_FREE_GIB=999999
if [ "$rc" = 0 ] && [ "$lines" = 1 ] && [ -L "$cache/ab/link-a" ] && [ -L "$cache/ab/linkexe-d" ] &&
	[ -L "$cache/c1" ] && [ -f "$tmp/outside/victim" ] && [ -f "$tmp/outside/exe/tool" ] &&
	[ -f "$tmp/outside/hex/old-a" ] && gone 00/old1-a; then
	ok "4 symlinks out of the tree: links and targets kept"
else
	bad "4 symlinks out of the tree (rc=$rc lines=$lines out=$out)"
fi

# 5. The cache directory itself is a symlink: refused, target untouched.
real="$tmp/elsewhere/go-build"
fresh "$real"
rm -rf "$cache"
ln -s "$real" "$cache"
run_cap GOCACHE_CAP_LOW_FREE_GIB=999999
if [ "$rc" = 1 ] && [ "$lines" = 1 ] && [[ "$out" == *refused* ]] &&
	[ -f "$real/00/old1-a" ] && [ -f "$real/ab/mid-d" ]; then
	ok "5 cache dir is a symlink: refused, nothing removed"
else
	bad "5 cache dir is a symlink (rc=$rc lines=$lines out=$out)"
fi
rm -f "$cache"

# 6. A parent directory is a symlink, so the path resolves elsewhere: refused.
fresh "$tmp/realparent/go-build"
ln -s "$tmp/realparent" "$tmp/linkparent"
saved="$cache"
cache="$tmp/linkparent/go-build"
run_cap GOCACHE_CAP_LOW_FREE_GIB=999999
if [ "$rc" = 1 ] && [ "$lines" = 1 ] && [[ "$out" == *refused* ]] && [ -f "$tmp/realparent/go-build/00/old1-a" ]; then
	ok "6 path resolves elsewhere: refused, nothing removed"
else
	bad "6 path resolves elsewhere (rc=$rc lines=$lines out=$out)"
fi
cache="$saved"

# 7. Missing directory: exit 0, one line, creates nothing.
run_cap GOCACHE_CAP_LOW_FREE_GIB=0
if [ "$rc" = 0 ] && [ "$lines" = 1 ] && [[ "$out" == *absent* ]] && [ ! -e "$cache" ]; then
	ok "7 missing directory: exit 0, nothing created"
else
	bad "7 missing directory (rc=$rc lines=$lines out=$out)"
fi

# 8. Another run holds the lock (the cache directory): skipped, nothing removed,
#    and no lock file is created anywhere.
fresh "$cache"
exec 8<"$cache"
flock -n 8
run_cap GOCACHE_CAP_LOW_FREE_GIB=999999
exec 8<&-
if [ "$rc" = 0 ] && [ "$lines" = 1 ] && [[ "$out" == *skipped* ]] && kept 00/old1-a ab/mid-d &&
	[ -z "$(find "$tmp" -name '*lock*' -print -quit)" ]; then
	ok "8 lock held: run skipped, nothing removed"
else
	bad "8 lock held (rc=$rc lines=$lines out=$out)"
fi

# 9. Lock released: the next run proceeds.
run_cap GOCACHE_CAP_LOW_FREE_GIB=0
if [ "$rc" = 0 ] && gone 00/old1-a && kept ab/mid-d; then
	ok "9 lock released: next run proceeds"
else
	bad "9 lock released (rc=$rc lines=$lines out=$out)"
fi

# 10. df fails: exit 1, one line naming it, no low-disk pass on a guess.
fresh "$cache"
mkdir -p "$tmp/baddf"
printf '#!/bin/sh\nexit 1\n' >"$tmp/baddf/df"
chmod +x "$tmp/baddf/df"
run_cap GOCACHE_CAP_LOW_FREE_GIB=999999 PATH="$tmp/baddf:$PATH"
if [ "$rc" = 1 ] && [ "$lines" = 1 ] && [[ "$out" == *"free unknown; FAILED: df"* ]] && kept ab/mid-d; then
	ok "10 df fails: exit 1, one line, low-disk pass not run"
else
	bad "10 df fails (rc=$rc lines=$lines out=$out)"
fi

# stub <dir> < body: a PATH directory holding one bash stub named after <dir>'s
# basename, its body read from stdin.
stub() {
	mkdir -p "$1"
	{ printf '#!/bin/bash\n'; cat; } >"$1/$(basename "$1")"
	chmod +x "$1/$(basename "$1")"
}

# 11. The find that lists executable directories fails: exit 1, one line.
fresh "$cache"
stub "$tmp/stubs/find" <<'EOF'
case " $* " in *" -print0 "*) /usr/bin/find "$@"; exit 1 ;; esac
exec /usr/bin/find "$@"
EOF
run_cap GOCACHE_CAP_LOW_FREE_GIB=0 PATH="$tmp/stubs/find:$PATH"
if [ "$rc" = 1 ] && [ "$lines" = 1 ] && [[ "$out" == *"FAILED: find (executables"* ]]; then
	ok "11 executable listing fails: exit 1, one line"
else
	bad "11 executable listing fails (rc=$rc lines=$lines out=$out)"
fi

# 12. flock itself errors (not contention): exit 1, one line, nothing removed.
fresh "$cache"
stub "$tmp/stubs/flock" <<'EOF'
echo "flock: simulated error" >&2
exit 64
EOF
run_cap GOCACHE_CAP_LOW_FREE_GIB=0 PATH="$tmp/stubs/flock:$PATH"
if [ "$rc" = 1 ] && [ "$lines" = 1 ] && [[ "$out" == *"lock failed"* ]] && kept 00/old1-a; then
	ok "12 flock error: exit 1, one line, nothing removed"
else
	bad "12 flock error (rc=$rc lines=$lines out=$out)"
fi

# 12b. The cache directory can be entered but not opened for reading (mode
#      0300), so the lock cannot be taken: exit 1, one line, nothing removed.
fresh "$cache"
chmod 0300 "$cache"
run_cap GOCACHE_CAP_LOW_FREE_GIB=0
chmod 0755 "$cache"
if [ "$rc" = 1 ] && [ "$lines" = 1 ] && [[ "$out" == *"cannot open"*"for locking"* ]] && kept 00/old1-a; then
	ok "12b lock fd cannot be opened: exit 1, one line, nothing removed"
else
	bad "12b lock fd cannot be opened (rc=$rc lines=$lines out=$out)"
fi

# 13. An old executable directory on another filesystem (stat reports another
#     device; a real mount needs root): its contents are kept, exit 1.
fresh "$cache"
entry "$cache/ee/mnt-d/tool" '30 hours' 100
touch -d '-30 hours' "$cache/ee/mnt-d"
stub "$tmp/stubs/stat" <<'EOF'
case "${*: -1}" in *mnt-d) echo 999999 ;; *) exec /usr/bin/stat "$@" ;; esac
EOF
run_cap GOCACHE_CAP_LOW_FREE_GIB=0 PATH="$tmp/stubs/stat:$PATH"
if [ "$rc" = 1 ] && [ "$lines" = 1 ] && kept ee/mnt-d/tool && gone ee/oldexe-d &&
	[[ "$out" == *"other filesystem at ./ee/mnt-d"* ]]; then
	ok "13 executable dir on another filesystem: kept, exit 1"
else
	bad "13 executable dir on another filesystem (rc=$rc lines=$lines out=$out)"
fi

# 15. The floor. Whole-clear survivors are Go's own non-entry files only; everything else goes, the 30 minute entry
#     and the newest executable included (127896 bytes in 10 entries, against 95256 in 7 for the 30 minute pass).
floor_gone=(00/old1-a ab/old2-d ab/edge24-d ab/mid-d cd/edge2-a cd/edge-in-a cd/edge-out-a ff/new-a ee/oldexe-d ee/newexe-d)
floor_kept=(README trim.txt fuzz/pkg/FuzzX/corpus1 zz/notentry-a 00/noentrysuffix)
# mkdf <free bytes>: a PATH directory $tmp/dfb<bytes> whose `df` reports that many bytes free
mkdf() {
	mkdir -p "$tmp/dfb$1"
	printf '#!/bin/bash\necho Avail\necho %s\n' "$1" >"$tmp/dfb$1/df"
	chmod +x "$tmp/dfb$1/df"
}
# floorrun <free bytes> [env...]: a fresh cache, `df` fixed at that many bytes, the thresholds named (30 and 20 GiB)
floorrun() {
	local bytes=$1
	shift
	fresh "$cache"
	[ -z "${FLOOR_RO:-}" ] || chmod a-w "$cache/$FLOOR_RO" # a case's read-only directory in the fresh cache
	mkdf "$bytes"
	run_cap GOCACHE_CAP_LOW_FREE_GIB=30 GOCACHE_CAP_FLOOR_GIB=20 PATH="$tmp/dfb$bytes:$PATH" "$@"
}
# defrun <free bytes>: the same, but with both thresholds unset, so the tool's own defaults decide
defrun() {
	fresh "$cache"
	mkdf "$1"
	out=$(env -u GOCACHE_CAP_LOW_FREE_GIB -u GOCACHE_CAP_FLOOR_GIB GOCACHE_CAP_DIR="$cache" GOCACHE_CAP_GO_NAMES="$names" GOCACHE_CAP_PROC="$procdir" PATH="$tmp/dfb$1:$PATH" bash "$cap" 2>&1)
	rc=$?
	lines=$(grep -c '' <<<"$out")
}
newproc
floorrun 1000
if [ "$rc" = 0 ] && [ "$lines" = 1 ] && gone "${floor_gone[@]}" && kept "${floor_kept[@]}" &&
	[[ "$out" == "gocache-cap: done; removed 127896 bytes"*" in 10 entries"*">24h, then all (under 20 GiB free)"* ]]; then
	ok "15 under the floor, no holder: every entry and executable removed, Go's own files kept, one line"
else
	bad "15 floor clear (rc=$rc lines=$lines out=$out)"
fi
# 15b-15d. A holder, the default-cache holder (unset GOCACHE) and an unknown scan skip it; the 24 h pass still runs.
newproc
fakeproc 701 go "$cache"
floorrun 1000
if [ "$rc" = 0 ] && [ "$lines" = 1 ] && gone 00/old1-a && kept ab/mid-d ff/new-a ee/newexe-d cd/edge-in-a &&
	[[ "$out" == *">30m pass skipped: go process 701 (go)"* ]] && [[ "$out" != *"then all"* ]]; then
	ok "15b under the floor with a holder: only the 24h pass runs, holder named"
else
	bad "15b floor with a holder (rc=$rc lines=$lines out=$out)"
fi
newproc
fakeproc 702 go
floorrun 1000
if [ "$rc" = 0 ] && gone 00/old1-a && kept ab/mid-d ff/new-a && [[ "$out" == *"go process 702 (go)"* ]]; then
	ok "15c under the floor, go with GOCACHE unset holds the default cache: skipped"
else
	bad "15c floor, unset GOCACHE (rc=$rc out=$out)"
fi
newproc
fakeproc 703 go "$cache"
chmod 000 "$procdir/703/environ"
floorrun 1000
if [ "$rc" = 0 ] && gone 00/old1-a && kept ab/mid-d ff/new-a && [[ "$out" == *"unreadable"* ]]; then
	ok "15d under the floor, a scan that cannot say: skipped, says unreadable"
else
	bad "15d floor, unreadable environ (rc=$rc out=$out)"
fi
# 15e. Between the floor and the low mark (25 GiB): the 30 minute rule, as before. 15f exactly at the floor is not
#      under it; 15g one byte less is.
newproc
floorrun 26843545600
if [ "$rc" = 0 ] && gone 00/old1-a ab/mid-d cd/edge2-a && kept cd/edge-in-a ff/new-a ee/newexe-d &&
	[[ "$out" == *">24h, then >30m (under 30 GiB free)"* ]]; then
	ok "15e between floor and low mark: the 30 minute rule, newest entries kept"
else
	bad "15e between floor and low mark (rc=$rc out=$out)"
fi
floorrun 21474836480
if [ "$rc" = 0 ] && gone ab/mid-d && kept cd/edge-in-a ff/new-a && [[ "$out" != *"then all"* ]]; then
	ok "15f free space exactly at the floor is not under it"
else
	bad "15f at the floor (rc=$rc out=$out)"
fi
floorrun 21474836479
if [ "$rc" = 0 ] && gone ff/new-a cd/edge-in-a && [[ "$out" == *"then all"* ]]; then
	ok "15g one byte under the floor clears whole"
else
	bad "15g one byte under the floor (rc=$rc out=$out)"
fi
# 15h. A delete that fails in the whole clear is reported, not swallowed.
FLOOR_RO=ff floorrun 1000
chmod u+w "$cache/ff"
if [ "$rc" = 1 ] && [ "$lines" = 1 ] && [[ "$out" == *"FAILED: find (files"* ]]; then
	ok "15h delete failure in the whole clear: exit 1, one line"
else
	bad "15h floor delete failure (rc=$rc lines=$lines out=$out)"
fi
# 15k. A leading zero is decimal: floor 020 is 20 GiB (octal would read 16), so one byte under 20 GiB clears whole.
newproc
floorrun 21474836479 GOCACHE_CAP_FLOOR_GIB=020 GOCACHE_CAP_LOW_FREE_GIB=030
if [ "$rc" = 0 ] && gone ff/new-a cd/edge-in-a && [[ "$out" == *"then all (under 20 GiB free)"* ]]; then
	ok "15k leading zeros are decimal"
else
	bad "15k leading zero (rc=$rc out=$out)"
fi
# 15kb. The same for the low mark: 030 is 30 GiB (octal would read 24), so 27 GiB free is under it and the 30 minute
#      rule runs; with 24 it would not.
floorrun 28991029248 GOCACHE_CAP_LOW_FREE_GIB=030 GOCACHE_CAP_FLOOR_GIB=020
if [ "$rc" = 0 ] && gone ab/mid-d cd/edge2-a && kept cd/edge-in-a ff/new-a && [[ "$out" == *">24h, then >30m (under 30 GiB free)"* ]]; then
	ok "15kb leading zero on the low mark is decimal"
else
	bad "15kb leading zero on the low mark (rc=$rc out=$out)"
fi
# 15m-15o. The defaults themselves (thresholds unset): one byte under 20 GiB clears whole, exactly 20 GiB thins, 31 GiB
#      leaves the 30 minute pass off.
defrun 21474836479
if [ "$rc" = 0 ] && gone ff/new-a cd/edge-in-a && [[ "$out" == *"then all (under 20 GiB free)"* ]]; then
	ok "15m default floor is 20 GiB: one byte under clears whole"
else
	bad "15m default floor (rc=$rc out=$out)"
fi
defrun 21474836480
if [ "$rc" = 0 ] && gone ab/mid-d && kept ff/new-a cd/edge-in-a && [[ "$out" == *">24h, then >30m (under 30 GiB free)"* ]]; then
	ok "15n default low mark is 30 GiB: exactly 20 GiB free thins"
else
	bad "15n default low mark (rc=$rc out=$out)"
fi
defrun 33285996544
if [ "$rc" = 0 ] && gone 00/old1-a && kept ab/mid-d ff/new-a && [[ "$out" == *"; rule >24h; free "* ]]; then
	ok "15o 31 GiB free: only the 24h pass runs"
else
	bad "15o 31 GiB free (rc=$rc out=$out)"
fi
# 15l. A malformed threshold is refused before the cache is looked at: an absent directory does not hide it.
run_cap GOCACHE_CAP_FLOOR_GIB=abc GOCACHE_CAP_DIR="$tmp/no-such-cache"
if [ "$rc" = 1 ] && [ "$lines" = 1 ] && [[ "$out" == *refused*GOCACHE_CAP_FLOOR_GIB* ]] && [[ "$out" != *absent* ]]; then
	ok "15l malformed floor with an absent directory: refused, not absent"
else
	bad "15l malformed floor, absent directory (rc=$rc lines=$lines out=$out)"
fi
# 15i-15j. A malformed threshold is refused with one line and nothing removed, before the cache is read.
fresh "$cache"
run_cap GOCACHE_CAP_FLOOR_GIB=abc
if [ "$rc" = 1 ] && [ "$lines" = 1 ] && [[ "$out" == *refused*GOCACHE_CAP_FLOOR_GIB* ]] && kept 00/old1-a; then
	ok "15i malformed floor: refused, nothing removed"
else
	bad "15i malformed floor (rc=$rc lines=$lines out=$out)"
fi
run_cap GOCACHE_CAP_LOW_FREE_GIB=1234567890
if [ "$rc" = 1 ] && [ "$lines" = 1 ] && [[ "$out" == *refused*GOCACHE_CAP_LOW_FREE_GIB* ]] && kept 00/old1-a; then
	ok "15j oversized low mark: refused, nothing removed"
else
	bad "15j oversized low mark (rc=$rc lines=$lines out=$out)"
fi

# 14. The timer fires every 15 minutes: four consecutive elapse times of its
#     OnCalendar, read with systemd-analyze in UTC, are 900 s apart.
spec=$(sed -n 's/^OnCalendar=//p' "$timer")
cal=$(TZ=UTC systemd-analyze calendar --iterations=4 "$spec" 2>&1)
mapfile -t times < <(sed -n -e 's/^ *Next elapse: //p' -e 's/^ *Iter[a-z.]* #[0-9]*: //p' <<<"$cal")
gapok=0
if [ -n "$spec" ] && [ "${#times[@]}" = 4 ]; then
	gapok=1
	for i in 1 2 3; do
		a=$(date -u -d "${times[$((i - 1))]}" +%s) || gapok=0
		b=$(date -u -d "${times[$i]}" +%s) || gapok=0
		[ "$((b - a))" = 900 ] || gapok=0
	done
fi
if [ "$gapok" = 1 ]; then
	ok "14 timer: OnCalendar=$spec fires every 15 minutes"
else
	bad "14 timer (spec='$spec' times=${#times[@]} cal=$cal)"
fi

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
