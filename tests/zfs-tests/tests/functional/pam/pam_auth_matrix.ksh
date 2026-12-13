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
# pam_zfs_key's authentication and password change accept only the home
# dataset's passphrase, whatever the state of the dataset: locked, key
# loaded but not mounted, mounted by the administrator, or mounted by an
# open session of the user.  Authentication never loads or unloads a key,
# mounts or unmounts a dataset, or changes the session counter.
#
# STRATEGY:
# 0. Use home datasets of this test's own (other tests in the group change
#    the shared home's passphrase): the user's home (passphrase
#    "testpass"), a second user's home ("otherpass"), a second encrypted
#    home of the user with the same and with a different passphrase, and
#    an unencrypted one.
# 1. For each state of the home and each stack (pam_zfs_key "required",
#    and "sufficient" followed by pam_deny), authenticate with the right
#    passphrase (must pass) and with wrong, near-miss, empty and missing
#    ones (must fail).  The keystatus, the mount and the counter must not
#    change.
# 2. Another user's passphrase never authenticates the user, mounted or
#    not, and the other user's home is left alone.
# 3. With two homes, both must accept the passphrase, also when one of
#    them is mounted.
# 4. An unencrypted or missing home, or a user outside uid_min/uid_max,
#    is never authenticated by pam_zfs_key.
# 5. Password change with a wrong, empty or missing old passphrase fails
#    and leaves the passphrase unchanged, locked or mounted; with the
#    right one it changes it.
#

if [ -n "$ASAN_OPTIONS" ]; then
	export LD_PRELOAD=$(ldd "$(command -v zfs)" | awk '/libasan\.so/ {print $3}')
fi

typeset other="${username}am"
typeset homes="$TESTPOOL/pam-authm"
typeset home="$homes/${username}"
typeset ohome="$homes/${other}"
typeset homes2="$TESTPOOL/pam-authm2"
typeset home2="$homes2/${username}"
typeset homes3="$TESTPOOL/pam-authm3"
typeset home3="$homes3/${username}"
typeset plain="$TESTPOOL/pam-authm-plain"
typeset opts="runstatedir=${runstatedir}"
typeset -i bad=0

# Wrong, near-miss, empty and missing passphrases for "testpass".
set -A wrong "wrongpass" "testpas" "testpass2" "TESTPASS" "" "<none>"

function cleanup
{
	for ds in "$homes" "$homes2" "$homes3" "$plain"; do
		datasetexists "$ds" && destroy_dataset "$ds" -r
	done
	del_user "$other"
	log_must rm -f "${runstatedir}/$(id -u ${username})"
}
log_onexit cleanup

# writecfg required|sufficient OPTIONS
function writecfg
{
	if [ "$1" = "required" ]; then
		printf 'auth\trequired\t%s\t%s\n' "$pammodule" "$2"
	else
		printf 'auth\tsufficient\t%s\t%s\n' "$pammodule" "$2"
		printf 'auth\trequired\tpam_deny.so\n'
	fi > "${pamconfig}"
	printf '%s\trequired\t%s\t%s\n' \
	    session "$pammodule" "$2" \
	    password "$pammodule" "$2" >> "${pamconfig}"
}

# check OP pass|fail USER DATASET INPUT LABEL: run OP and compare the
# result; the dataset's state must not change.
function check
{
	typeset op=$1 expect=$2 user=$3 ds=$4 input="$5" label="$6"
	typeset before after
	typeset -i rc

	before="$(pam_state "$ds" "$user")"
	pam_try $op "$user" "$input" > /dev/null 2>&1
	rc=$?
	after="$(pam_state "$ds" "$user")"
	typeset got=fail
	((rc == 0)) && got=pass
	if [ "$got" != "$expect" ]; then
		log_note "WRONG: $op $label input='$input' rc=$rc," \
		    "expected $expect"
		bad=$((bad + 1))
	elif [ "$before" != "$after" ]; then
		log_note "WRONG: $op $label input='$input' changed" \
		    "'$before' to '$after'"
		bad=$((bad + 1))
	else
		log_note "ok: $op $label input='$input' $got ($after)"
	fi
}

# auth_matrix USER DATASET RIGHT LABEL: the right passphrase passes, the
# wrong ones fail, under both stacks.  The config options are in $cur.
function auth_matrix
{
	typeset user=$1 ds=$2 right="$3" label="$4"
	for mode in required sufficient; do
		writecfg $mode "$cur"
		check authenticate pass "$user" "$ds" "$right" "$label/$mode"
		for w in "${wrong[@]}"; do
			check authenticate fail "$user" "$ds" "$w" "$label/$mode"
		done
	done
}

# all_fail USER DATASET LABEL: no passphrase passes, under both stacks.
function all_fail
{
	typeset user=$1 ds=$2 label="$3"
	for mode in required sufficient; do
		writecfg $mode "$cur"
		for p in "testpass" "otherpass" "${wrong[@]}"; do
			check authenticate fail "$user" "$ds" "$p" "$label/$mode"
		done
	done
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

log_must zfs create -o mountpoint="$TESTDIR-authm" "$homes"
log_must zfs create -o mountpoint="$TESTDIR-authm2" "$homes2"
log_must zfs create -o mountpoint="$TESTDIR-authm3" "$homes3"
log_must zfs create -o mountpoint="$TESTDIR-authm-plain" "$plain"
log_must add_user pamtestgroup "$other"
mkhome "$home" testpass
mkhome "$ohome" otherpass
mkhome "$home2" testpass
mkhome "$home3" otherpass
log_must zfs create "$plain/${username}"
log_must rm -f "${runstatedir}/$(id -u ${username})" \
    "${runstatedir}/$(id -u ${other})"

typeset cur="homes=$homes ${opts}"

log_note "1. Each state of the home"
for state in locked loaded mounted; do
	set_state "$home" testpass $state
	auth_matrix "${username}" "$home" testpass "$state"
done
set_state "$home" testpass locked
writecfg required "$cur"
log_must pam_try open_session "${username}" testpass
references 1
log_must ismounted "$home"
auth_matrix "${username}" "$home" testpass "session-mounted"
log_must pam_try close_session "${username}" "<none>"
references 0
log_mustnot ismounted "$home"

log_note "2. Another user's passphrase and home"
set_state "$ohome" otherpass mounted
for state in locked mounted; do
	set_state "$home" testpass $state
	for mode in required sufficient; do
		writecfg $mode "$cur"
		check authenticate fail "${username}" "$home" otherpass \
		    "other-mounted,own-$state/$mode"
		check authenticate pass "${username}" "$home" testpass \
		    "other-mounted,own-$state/$mode"
		check authenticate fail "$other" "$ohome" testpass \
		    "own-$state,other-mounted/$mode"
		check authenticate pass "$other" "$ohome" otherpass \
		    "own-$state,other-mounted/$mode"
	done
done
log_must ismounted "$ohome"
set_state "$ohome" otherpass locked
set_state "$home" testpass locked

log_note "3. Two homes"
cur="homes=$homes,$homes2 ${opts}"
set_state "$home2" testpass mounted
auth_matrix "${username}" "$home" testpass "two-homes,second-mounted"
set_state "$home2" testpass locked
set_state "$home" testpass mounted
auth_matrix "${username}" "$home2" testpass "two-homes,first-mounted"
set_state "$home" testpass locked
cur="homes=$homes,$homes3 ${opts}"
for state in locked mounted; do
	set_state "$home3" otherpass $state
	all_fail "${username}" "$home" "two-passphrases,second-$state"
done
set_state "$home3" otherpass locked

log_note "4. Homes and users pam_zfs_key can't authenticate"
cur="homes=$plain ${opts}"
all_fail "${username}" "$plain/${username}" "unencrypted-mounted"
log_must zfs unmount "$plain/${username}"
all_fail "${username}" "$plain/${username}" "unencrypted-unmounted"
cur="homes=$TESTPOOL/pam-authm-missing ${opts}"
all_fail "${username}" "$home" "missing-home"
cur="homes=$homes uid_min=$(($(id -u ${username}) + 1)) ${opts}"
for state in locked mounted; do
	set_state "$home" testpass $state
	all_fail "${username}" "$home" "uid-below-min,$state"
done
cur="homes=$homes uid_max=$(($(id -u ${username}) - 1)) ${opts}"
all_fail "${username}" "$home" "uid-above-max,mounted"
set_state "$home" testpass locked
cur="homes=$homes ${opts}"

log_note "5. Password change"
writecfg required "$cur"
for state in locked mounted; do
	set_state "$home" testpass $state
	for w in "wrongpass" "testpas" ""; do
		check chauthtok fail "${username}" "$home" \
		    "$(printf '%s\nnewpass12\nnewpass12' "$w")" \
		    "old-passphrase-$state"
	done
	check chauthtok fail "${username}" "$home" "<none>" \
	    "old-passphrase-$state"
	set_state "$home" testpass locked
	log_must eval "echo testpass | zfs load-key -n $home"
	log_mustnot eval "echo newpass12 | zfs load-key -n $home"
done
set_state "$home" testpass mounted
log_must pam_try chauthtok "${username}" \
    "$(printf 'testpass\nnewpass12\nnewpass12')"
set_state "$home" newpass12 locked
log_must eval "echo newpass12 | zfs load-key -n $home"
log_mustnot eval "echo testpass | zfs load-key -n $home"

((bad == 0)) || log_fail "$bad wrong results, see the WRONG lines"
log_pass "done."
