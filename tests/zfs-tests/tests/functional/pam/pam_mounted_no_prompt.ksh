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
# pam_zfs_key must not ask for a password when opening a session for a
# user whose home dataset is already unlocked and mounted, whether by an
# earlier session or by the administrator.
#
# STRATEGY:
# 0. Use a home dataset of its own (passphrase "testpass"): other tests in
#    this group change the shared one's passphrase.
# 1. The administrator loads the key and mounts the dataset.  A session
#    with no password on the PAM conversation succeeds without a prompt,
#    the counter is 1 and the dataset stays mounted.  Closing it unmounts
#    the dataset and unloads its key.
# 2. A session with the right password mounts the dataset.  A second
#    session with no password succeeds without a prompt and the counter
#    is 2.  The dataset is unmounted when the last session closes.
#

if [ -n "$ASAN_OPTIONS" ]; then
	export LD_PRELOAD=$(ldd "$(command -v zfs)" | awk '/libasan\.so/ {print $3}')
fi

typeset out="$TEST_BASE_DIR/pam_mounted_no_prompt.out"

typeset homes="$TESTPOOL/pam-noprompt"
typeset home="$homes/${username}"

function cleanup
{
	datasetexists "$homes" && destroy_dataset "$homes" -r
	log_must rm -f "${runstatedir}/$(id -u ${username})" "$out"
}
log_onexit cleanup

function home_keystatus
{
	log_must [ "$(get_prop keystatus "$home")" = "$1" ]
}

# Open a session with no password on the PAM conversation; it must succeed
# without asking for one.
function session_no_prompt
{
	log_must eval "pamtester ${pamservice} ${username} open_session \
	    < /dev/null > $out 2>&1"
	cat "$out"
	log_mustnot grep -qi password "$out"
}

log_must zfs create -o mountpoint="$TESTDIR-noprompt" "$homes"
log_must eval "echo testpass | zfs create -o encryption=aes-256-gcm \
    -o keyformat=passphrase -o keylocation=prompt $home"
log_must zfs unmount "$home"
log_must zfs unload-key "$home"
log_mustnot ismounted "$home"
home_keystatus unavailable

genconfig "homes=$homes runstatedir=${runstatedir}"

log_note "Unlocked and mounted by the administrator"
log_must eval "echo testpass | zfs load-key $home"
log_must zfs mount "$home"
session_no_prompt
references 1
log_must ismounted "$home"
home_keystatus available

log_must pamtester ${pamservice} ${username} close_session
references 0
log_mustnot ismounted "$home"
home_keystatus unavailable

log_note "Unlocked and mounted by an earlier session"
echo "testpass" | pamtester ${pamservice} ${username} open_session
references 1
log_must ismounted "$home"
home_keystatus available

session_no_prompt
references 2
log_must ismounted "$home"
home_keystatus available

log_must pamtester ${pamservice} ${username} close_session
references 1
log_must ismounted "$home"
home_keystatus available

log_must pamtester ${pamservice} ${username} close_session
references 0
log_mustnot ismounted "$home"
home_keystatus unavailable

log_pass "done."
