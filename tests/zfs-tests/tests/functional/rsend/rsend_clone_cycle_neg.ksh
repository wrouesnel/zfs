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

. $STF_SUITE/tests/functional/rsend/rsend.kshlib

#
# DESCRIPTION:
#	'zfs send -R' refuses a tree in which a file system is a clone of
#	one of its own descendants, with an error and before writing any
#	of the stream, instead of looping forever (#6066).
#
# STRATEGY:
#	1. Make a file system a clone of its descendant with 'zfs promote':
#	   the pool root, a send root, a file system below the send root,
#	   and a clone two levels down.
#	2. 'zfs send -R' and 'zfs send -R -nv' must exit 1 with the error
#	   naming the clone and its origin, write nothing, and leave no
#	   holds behind.
#	3. Undo the promotion; the same send must then work, and the
#	   received tree must match.
#

verify_runnable "both"

top=$POOL3/cyc
rcv=$POOL2/cyc
stream=$BACKDIR/cyc.zsend
errfile=$BACKDIR/cyc.err

function cleanup
{
	typeset ds

	if [[ $(get_prop origin $POOL3) != "-" ]]; then
		zfs promote $POOL3
	fi
	for ds in $top/a $top/d; do
		if datasetexists $ds && [[ $(get_prop origin $ds) != "-" ]]; then
			zfs promote $ds
		fi
	done
	datasetexists $top && destroy_dataset $top -R
	datasetexists $POOL3/pc && destroy_dataset $POOL3/pc -R
	datasetexists $rcv && destroy_dataset $rcv -R
	zfs destroy -r $POOL3@s1 2>/dev/null
	zfs destroy -r $POOL3@final 2>/dev/null
	rm -f $stream $errfile
}

#
# send_refused SNAPSHOT CLONE ORIGIN
# 'zfs send -R SNAPSHOT' must fail cleanly because CLONE is a clone of
# ORIGIN, a snapshot of one of its descendants.
#
function send_refused
{
	typeset snap=$1 clone=$2 origin=$3
	typeset msg="'$clone' is a clone of '$origin', which can only be sent after '$clone'"
	typeset -i ret
	typeset opts

	for opts in "-R" "-R -nv"; do
		rm -f $stream $errfile
		# A broken libzfs never returns: bound it.
		timeout 120 zfs send $opts $snap >$stream 2>$errfile
		ret=$?
		cat $errfile
		(( ret == 124 )) && \
		    log_fail "zfs send $opts $snap did not finish (hung)"
		(( ret == 1 )) || \
		    log_fail "zfs send $opts $snap exited $ret, expected 1"
		log_must grep -qF "cannot send '$snap'" $errfile
		log_must grep -qF "$msg" $errfile
		if [[ $opts == "-R" ]]; then
			[[ -s $stream ]] && log_fail \
			    "zfs send $opts $snap wrote $(wc -c <$stream) bytes"
		fi
		log_note "zfs send $opts $snap refused: $(cat $errfile)"
	done

	# No user holds left behind on any snapshot of the tree.
	typeset fs=${snap%@*}
	typeset holds=$(zfs list -H -r -t snapshot -o name $fs | \
	    xargs zfs holds -H | grep -F .send-)
	[[ -n $holds ]] && log_fail "holds left behind: $holds"
	return 0
}

log_assert "'zfs send -R' refuses a file system that is a clone of its" \
    "own descendant"
log_onexit cleanup

#
# 1. The pool root, as in #6066: the root becomes a clone of its child.
#
log_must zfs snapshot $POOL3@s1
log_must zfs clone $POOL3@s1 $POOL3/pc
log_must zfs promote $POOL3/pc
log_must eval "[[ $(get_prop origin $POOL3) == $POOL3/pc@s1 ]]"
log_must zfs snapshot -r $POOL3@final
send_refused $POOL3@final $POOL3 $POOL3/pc@s1
log_must zfs promote $POOL3
log_must zfs destroy -r $POOL3@final
log_must zfs destroy $POOL3/pc
log_must zfs destroy $POOL3@s1

#
# 2. Below an ordinary send root, and at a send root:
#    $top/a is a clone of $top/a/c@s1,
#    $top/d is a clone of $top/d/e/f@s1 (two levels down).
#
log_must zfs create $top
log_must zfs create $top/a
log_must zfs create -p $top/d/e
log_must mkfile 128k /$top/a/file
log_must mkfile 64k /$top/d/file
log_must zfs snapshot $top/a@s1
log_must zfs snapshot $top/d@s1
log_must zfs clone $top/a@s1 $top/a/c
log_must zfs clone $top/d@s1 $top/d/e/f
log_must mkfile 32k /$top/a/c/file2
log_must zfs promote $top/a/c
log_must zfs promote $top/d/e/f
log_must eval "[[ $(get_prop origin $top/a) == $top/a/c@s1 ]]"
log_must eval "[[ $(get_prop origin $top/d) == $top/d/e/f@s1 ]]"
log_must zfs snapshot -r $top@final

# The first stuck file system in the stream's order is named.
send_refused $top/a@final $top/a $top/a/c@s1
send_refused $top/d@final $top/d $top/d/e/f@s1
rm -f $stream $errfile
timeout 120 zfs send -R $top@final >$stream 2>$errfile
ret=$?
cat $errfile
(( ret == 1 )) || log_fail "zfs send -R $top@final exited $ret, expected 1"
[[ -s $stream ]] && log_fail "zfs send -R $top@final wrote a stream"
log_must grep -qE "'$top/(a|d)' is a clone of '$top/(a/c|d/e/f)@s1'" $errfile

#
# 3. Undo the promotions: the same snapshots now send and receive.
#
log_must zfs promote $top/a
log_must zfs promote $top/d
log_must eval "zfs send -R $top@final > $stream"
log_must eval "zfs receive $rcv < $stream"
log_must cmp_ds_subs $top $rcv
for ds in "" /a /a/c /d /d/e /d/e/f; do
	log_must cmp_ds_cont $top$ds $rcv$ds
done
log_must eval "[[ $(get_prop origin $rcv/a/c) == $rcv/a@s1 ]]"
log_must eval "[[ $(get_prop origin $rcv/d/e/f) == $rcv/d@s1 ]]"

log_pass "'zfs send -R' refuses a file system that is a clone of its own" \
    "descendant"
