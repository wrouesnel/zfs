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
# A session opened without the password (an ssh key login, or su/sudo
# from another user) can't unlock the home dataset.  A later session of
# the same user that gives the right password must still unlock and mount
# it, while the first session is open.
#
# STRATEGY:
# 0. Use a home dataset of its own (passphrase "testpass"): other tests in
#    this group change the shared one's passphrase.
# 1. Open a session with no password on the PAM conversation: the counter
#    is 1 and the dataset stays locked and unmounted.
# 2. Open a second session with the right password: the counter is 2 and
#    the dataset is unlocked and mounted.
# 3. With the dataset mounted, authentication (pam_zfs_key required)
#    still checks the password: a wrong one fails, the right one passes.
# 4. Close both sessions: the dataset stays mounted until the last one
#    closes, then it is unmounted and its key unloaded.
#

if [ -n "$ASAN_OPTIONS" ]; then
	export LD_PRELOAD=$(ldd "$(command -v zfs)" | awk '/libasan\.so/ {print $3}')
fi

typeset homes="$TESTPOOL/pam-later"
typeset home="$homes/${username}"

function cleanup
{
	datasetexists "$homes" && destroy_dataset "$homes" -r
	log_must rm -f "${runstatedir}/$(id -u ${username})"
}
log_onexit cleanup

function home_keystatus
{
	log_must [ "$(get_prop keystatus "$home")" = "$1" ]
}

log_must zfs create -o mountpoint="$TESTDIR-later" "$homes"
log_must eval "echo testpass | zfs create -o encryption=aes-256-gcm \
    -o keyformat=passphrase -o keylocation=prompt $home"
log_must zfs unmount "$home"
log_must zfs unload-key "$home"
log_mustnot ismounted "$home"
home_keystatus unavailable

genconfig "homes=$homes runstatedir=${runstatedir}"

# No password: the conversation fails, as for an ssh key login.
pamtester ${pamservice} ${username} open_session < /dev/null
references 1
log_mustnot ismounted "$home"
home_keystatus unavailable

echo "testpass" | pamtester ${pamservice} ${username} open_session
references 2
log_must ismounted "$home"
home_keystatus available

# A mounted dataset must not make authentication skip the password check.
printf 'auth\trequired\t%s\t%s\n' "$pammodule" \
    "homes=$homes runstatedir=${runstatedir}" > "${pamconfig}"
log_mustnot eval \
    "echo wrongpass | pamtester ${pamservice} ${username} authenticate"
log_must eval \
    "echo testpass | pamtester ${pamservice} ${username} authenticate"
genconfig "homes=$homes runstatedir=${runstatedir}"

log_must pamtester ${pamservice} ${username} close_session
references 1
log_must ismounted "$home"
home_keystatus available

log_must pamtester ${pamservice} ${username} close_session
references 0
log_mustnot ismounted "$home"
home_keystatus unavailable

log_pass "done."
