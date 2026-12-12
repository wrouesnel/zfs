#!/bin/ksh -p
# SPDX-License-Identifier: CDDL-1.0
#
# This file and its contents are supplied under the terms of the
# Common Development and Distribution License ("CDDL"), version 1.0.
# You may only use this file in accordance with the terms of version
# 1.0 of the CDDL.
#
# A full copy of the text of the CDDL should have accompanied this
# source.  A copy of the CDDL is also available via the Internet at
# https://opensource.org/license/CDDL-1.0.
#

. $STF_SUITE/tests/functional/pam/utilities.kshlib

#
# DESCRIPTION:
# pam_zfs_key's session stack loads a key and mounts a home only with the
# home's passphrase, in whichever session it is given; a home that is
# already mounted is left alone without asking for one.  A session that
# isn't the last one never unmounts the home or unloads its key, and one
# user's sessions never touch another user's home.
#
# STRATEGY:
# 0. Use home datasets of this test's own (other tests in the group change
#    the shared home's passphrase): the user's home ("testpass"), a second
#    home of the user ("testpass") and another user's home ("otherpass").
#    pam_zfs_key is "required" in the session stack.
# 1. Locked home: the right passphrase unlocks and mounts it; wrong,
#    near-miss, empty and missing ones fail and leave it locked.
# 2. Key loaded by the administrator, not mounted: the right passphrase
#    mounts it; the others fail and mount nothing.
# 3. Mounted by the administrator: any session succeeds, without a
#    prompt, and leaves it mounted.
# 4. Mounted by an earlier session: later sessions succeed without a
#    passphrase; closing them keeps it mounted until the last one.
# 5. After a session that couldn't unlock the home, later sessions with a
#    wrong, empty or missing passphrase still fail, and one with the right
#    passphrase unlocks and mounts it.
# 6. Another user's passphrase never unlocks the user's home, and the
#    user's sessions leave the other user's mounted home alone.
# 7. nounmount: the last close leaves the home mounted.
# 8. Two homes, one mounted: a wrong passphrase mounts nothing and leaves
#    the mounted one alone; the right one mounts both.
#
# A session whose open fails is still counted, as before; the test closes
# it, which brings the counter back down.
#

if [ -n "$ASAN_OPTIONS" ]; then
	export LD_PRELOAD=$(ldd "$(command -v zfs)" | awk '/libasan\.so/ {print $3}')
fi

typeset other="${username}sm"
typeset homes="$TESTPOOL/pam-sessm"
typeset home="$homes/${username}"
typeset ohome="$homes/${other}"
typeset homes2="$TESTPOOL/pam-sessm2"
typeset home2="$homes2/${username}"
typeset opts="runstatedir=${runstatedir}"
typeset out="$TEST_BASE_DIR/pam_session_matrix.out"
typeset -i bad=0

# Wrong, near-miss, empty and missing passphrases for "testpass".
set -A wrong "wrongpass" "testpas" "testpass2" "" "<none>"

function cleanup
{
	for ds in "$homes" "$homes2"; do
		datasetexists "$ds" && destroy_dataset "$ds" -r
	done
	del_user "$other"
	log_must rm -f "$out" "${runstatedir}/$(id -u ${username})"
}
log_onexit cleanup

function writecfg # OPTIONS
{
	printf 'session\trequired\t%s\t%s\n' "$pammodule" "$1" > "${pamconfig}"
}

# step OP USER INPUT pass|fail|any DATASET STATE LABEL: run OP and check
# its result and the "<keystatus> <mounted> <counter>" of DATASET for USER
# (a ksh pattern).
function step
{
	typeset op=$1 user=$2 input="$3" expect=$4 ds=$5 state="$6"
	typeset label="$7"
	typeset -i rc

	pam_try $op "$user" "$input" > "$out" 2>&1
	rc=$?
	typeset after="$(pam_state "$ds" "$user")"
	typeset got=fail
	((rc == 0)) && got=pass
	if [ "$expect" != "any" ] && [ "$got" != "$expect" ]; then
		log_note "WRONG: $op $label input='$input' rc=$rc," \
		    "expected $expect ($after)"
		bad=$((bad + 1))
	elif [[ "$after" != $state ]]; then
		log_note "WRONG: $op $label input='$input' left '$after'," \
		    "expected '$state'"
		bad=$((bad + 1))
	else
		log_note "ok: $op $label input='$input' $got ($after)"
	fi
}

# expect_state DATASET USER STATE LABEL
function expect_state
{
	typeset now="$(pam_state "$1" "$2")"
	if [[ "$now" != $3 ]]; then
		log_note "WRONG: $4: $1 is '$now', expected '$3'"
		bad=$((bad + 1))
	fi
}

function no_prompt # LABEL
{
	if grep -qi password "$out"; then
		log_note "WRONG: $1: asked for a password"
		bad=$((bad + 1))
	fi
}

# set_state DATASET PASSPHRASE locked|loaded|mounted
function set_state
{
	typeset ds=$1 pass=$2
	ismounted "$ds" && log_must zfs unmount "$ds"
	[ "$(get_prop keystatus "$ds")" = "available" ] && \
	    log_must zfs unload-key "$ds"
	[ "$3" = "locked" ] && return
	log_must eval "echo $pass | zfs load-key $ds"
	[ "$3" = "loaded" ] && return
	log_must zfs mount "$ds"
}

function mkhome # DATASET PASSPHRASE
{
	log_must eval "echo $2 | zfs create -o encryption=aes-256-gcm \
	    -o keyformat=passphrase -o keylocation=prompt $1"
	set_state "$1" "$2" locked
}

log_must zfs create -o mountpoint="$TESTDIR-sessm" "$homes"
log_must zfs create -o mountpoint="$TESTDIR-sessm2" "$homes2"
log_must add_user pamtestgroup "$other"
mkhome "$home" testpass
mkhome "$ohome" otherpass
mkhome "$home2" testpass
log_must rm -f "${runstatedir}/$(id -u ${username})" \
    "${runstatedir}/$(id -u ${other})"

typeset u="${username}"
writecfg "homes=$homes ${opts}"

log_note "1. Locked home"
step open_session $u testpass pass "$home" "available yes 1" locked
step close_session $u "<none>" pass "$home" "unavailable no 0" locked
for w in "${wrong[@]}"; do
	step open_session $u "$w" fail "$home" "unavailable no 1" locked
	step close_session $u "<none>" any "$home" "unavailable no 0" locked
done

log_note "2. Key loaded by the administrator, not mounted"
set_state "$home" testpass loaded
step open_session $u testpass pass "$home" "available yes 1" loaded
step close_session $u "<none>" pass "$home" "unavailable no 0" loaded
for w in "${wrong[@]}"; do
	set_state "$home" testpass loaded
	step open_session $u "$w" fail "$home" "available no 1" loaded
	step close_session $u "<none>" any "$home" "* no 0" loaded
done
set_state "$home" testpass locked

log_note "3. Mounted by the administrator"
for p in testpass "${wrong[@]}"; do
	set_state "$home" testpass mounted
	step open_session $u "$p" pass "$home" "available yes 1" admin-mounted
	no_prompt "admin-mounted input='$p'"
	step close_session $u "<none>" pass "$home" "unavailable no 0" \
	    admin-mounted
done

log_note "4. Mounted by an earlier session"
step open_session $u testpass pass "$home" "available yes 1" first
typeset -i n=1
for w in "${wrong[@]}"; do
	n=$((n + 1))
	step open_session $u "$w" pass "$home" "available yes $n" later
	no_prompt "later input='$w'"
done
while ((n > 1)); do
	n=$((n - 1))
	step close_session $u "<none>" pass "$home" "available yes $n" later
done
step close_session $u "<none>" pass "$home" "unavailable no 0" last

log_note "5. Later sessions after one that couldn't unlock the home"
n=0
for w in "<none>" "${wrong[@]}"; do
	n=$((n + 1))
	step open_session $u "$w" fail "$home" "unavailable no $n" \
	    "locked-later"
done
n=$((n + 1))
step open_session $u testpass pass "$home" "available yes $n" "locked-later"
while ((n > 1)); do
	n=$((n - 1))
	step close_session $u "<none>" pass "$home" "available yes $n" \
	    "locked-later"
done
step close_session $u "<none>" pass "$home" "unavailable no 0" "locked-later"

log_note "6. Another user's passphrase and home"
step open_session $other otherpass pass "$ohome" "available yes 1" other
step open_session $u otherpass fail "$home" "unavailable no 1" cross
expect_state "$ohome" $other "available yes 1" "cross open"
step close_session $u "<none>" any "$home" "unavailable no 0" cross
expect_state "$ohome" $other "available yes 1" "cross close"
step open_session $u testpass pass "$home" "available yes 1" cross
step close_session $u "<none>" pass "$home" "unavailable no 0" cross
expect_state "$ohome" $other "available yes 1" "own close"
step close_session $other "<none>" pass "$ohome" "unavailable no 0" other

log_note "7. nounmount"
writecfg "homes=$homes nounmount ${opts}"
step open_session $u wrongpass fail "$home" "unavailable no 1" nounmount
step close_session $u "<none>" any "$home" "unavailable no 0" nounmount
step open_session $u testpass pass "$home" "available yes 1" nounmount
step close_session $u "<none>" pass "$home" "available yes 0" nounmount
set_state "$home" testpass locked

log_note "8. Two homes, one mounted"
writecfg "homes=$homes,$homes2 ${opts}"
set_state "$home" testpass mounted
step open_session $u wrongpass fail "$home2" "unavailable no 1" two-homes
expect_state "$home" $u "available yes 1" "two-homes wrong"
step open_session $u testpass pass "$home2" "available yes 2" two-homes
expect_state "$home" $u "available yes 2" "two-homes right"
step close_session $u "<none>" pass "$home2" "available yes 1" two-homes
step close_session $u "<none>" pass "$home2" "unavailable no 0" two-homes
expect_state "$home" $u "unavailable no 0" "two-homes last close"

((bad == 0)) || log_fail "$bad wrong results, see the WRONG lines"
log_pass "done."
