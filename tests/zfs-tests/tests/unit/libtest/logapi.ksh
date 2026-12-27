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

# DESCRIPTION:
# The logapi functions that every test uses to run its commands report a
# command's success or failure correctly.
#
# STRATEGY:
# 1. Check the status of log_pos and log_neg for commands that succeed
#    and fail.
# 2. Check that log_pos fails a command that succeeds but reports an
#    internal error or an assertion failure.
# 3. Check that log_must_retry retries a command while it fails with the
#    retry keyword, and stops at a failure without it.
# 4. Check that an internal error is still noticed when a command in the
#    main shell ends while the one that reports it is in the background,
#    and when log_fail is called in a subshell, a pipeline or the
#    background.
# 5. Check that a failure inside a function shows the function's stderr.
# 6. Alternate between commands in functions that log_must runs, in a
#    command substitution and in the loop of a pipeline.  Some versions
#    of ksh crash there if logapi changes an array in a subshell.
# 7. Check that no temporary files are left behind.

. $STF_SUITE/include/libtest.shlib

verify_runnable "both"

typeset WORKDIR=$(mktemp -d $TEST_BASE_DIR/logapi.XXXXXX)
typeset COUNT=$WORKDIR/count

function cleanup
{
	unset -f sleep
	[[ -d $WORKDIR ]] && rm -rf $WORKDIR
}

log_assert "logapi reports the status of the commands it runs"
log_onexit cleanup

# Don't wait out log_must_retry's back-off.
function sleep
{
	return 0
}

function expect_status # <expected status: 0 or 1> <command...>
{
	typeset want=$1
	typeset -i got

	shift
	"$@" >/dev/null 2>&1
	got=$?
	if (( (want == 0 && got != 0) || (want != 0 && got == 0) )); then
		log_fail "'$*' returned $got, expected $want"
	fi
}

# Fail with $2 on stderr on each of the first $1 calls, then succeed.
function fail_n_times # <failures> <message>
{
	typeset -i calls=$(<$COUNT)

	echo $((calls + 1)) > $COUNT
	if (( calls < $1 )); then
		echo "$2" >&2
		return 1
	fi
	return 0
}

function calls
{
	echo $(<$COUNT)
}

expect_status 0 log_pos true
expect_status 1 log_pos false
expect_status 0 log_neg false
expect_status 1 log_neg true

expect_status 1 log_pos eval 'echo "internal error: x" >&2'
expect_status 1 log_pos eval 'echo "assertion failed: x" >&2'

echo 0 > $COUNT
expect_status 0 log_must_retry "busy" 5 fail_n_times 2 "resource busy"
[[ $(calls) == 3 ]] || log_fail "busy command ran $(calls) times, expected 3"

echo 0 > $COUNT
expect_status 1 log_must_retry "busy" 5 fail_n_times 9 "resource busy"
[[ $(calls) == 5 ]] || log_fail "busy command ran $(calls) times, expected 5"

echo 0 > $COUNT
expect_status 1 log_must_retry "busy" 5 fail_n_times 2 "no such file"
[[ $(calls) == 1 ]] || log_fail "failed command ran $(calls) times, expected 1"

function wait_for # <file>
{
	typeset -i i

	for ((i = 0; i < 600; i++)); do
		[[ -e $1 ]] && return 0
		command sleep 0.1
	done
	return 1
}

# The command in the background starts second, reports an internal error, and
# ends after the one in the main shell.
function fg_command
{
	touch $WORKDIR/fg_started
	wait_for $WORKDIR/bg_started
}

function bg_command
{
	echo "internal error: x" >&2
	touch $WORKDIR/bg_started
	wait_for $WORKDIR/fg_done
}

(wait_for $WORKDIR/fg_started; log_pos bg_command) >$WORKDIR/bg_out 2>&1 &
typeset bg_pid=$!
log_must fg_command
touch $WORKDIR/fg_done
wait $bg_pid
log_note "Output of the background job: $(<$WORKDIR/bg_out)"
grep -q "ERROR: bg_command internal error" $WORKDIR/bg_out || \
    log_fail "the internal error of a command in the background was lost"

# log_fail in a subshell, without this test's cleanup and callbacks.
function subshell_fail
{
	log_onexit true
	TESTFAIL_CALLBACKS=""
	log_fail "$@"
}

function fail_in_subshell
{
	echo "internal error: x" >&2
	typeset out=$(subshell_fail "x")
	return 0
}
expect_status 1 log_pos fail_in_subshell

function fail_in_pipeline
{
	echo "internal error: x" >&2
	subshell_fail "x" | cat
	return 0
}
expect_status 1 log_pos fail_in_pipeline

function fail_in_background
{
	echo "internal error: x" >&2
	subshell_fail "x" &
	wait $!
	return 0
}
expect_status 1 log_pos fail_in_background

# A failure inside a function that log_must runs shows what the function
# wrote to stderr before.
function fail_nested
{
	echo "outer message" >&2
	log_must false
}
typeset out=$(log_onexit true; TESTFAIL_CALLBACKS=""; log_must fail_nested 2>&1)
[[ $out == *"outer message"* ]] || \
    log_fail "the stderr of a function that called log_fail was lost: $out"

function nested
{
	log_must true
	log_must true
}

function subst
{
	typeset x=$(echo x)
	log_must true
	echo done
}

function in_subshells
{
	typeset -i i
	typeset line got

	for ((i = 0; i < 10; i++)); do
		log_must nested
		got=$(subst)
		[[ $got == *done ]] || log_fail "unexpected output: $got"
		log_must nested
		echo "$got" | while read -r line; do
			log_must true
		done
	done
	echo finished
}
# In a process of its own, as it may crash.
in_subshells >$WORKDIR/sub_out 2>&1 &
wait $! || log_fail "commands in subshells: exit status $?"
[[ $(tail -n 1 $WORKDIR/sub_out) == finished ]] || \
    log_fail "commands in subshells: $(tail -n 3 $WORKDIR/sub_out)"

# Without a file for its stderr, a command is not reported as checked.
function no_logfile
{
	log_onexit true
	TESTFAIL_CALLBACKS=""
	function mktemp
	{
		return 1
	}
	log_mustnot false
}
# In a process of its own, for its mktemp.
no_logfile >$WORKDIR/nofile_out 2>&1 </dev/null &
wait $! && log_fail "no file for stderr, but no failure:" \
    "$(<$WORKDIR/nofile_out)"
grep -q "cannot make a file" $WORKDIR/nofile_out || \
    log_fail "no file for stderr: $(<$WORKDIR/nofile_out)"

typeset left=$(ls /tmp | grep "^log\.$$\.")
[[ -z $left ]] || log_fail "logapi left temporary files behind:" $left

log_pass "logapi reports the status of the commands it runs"
