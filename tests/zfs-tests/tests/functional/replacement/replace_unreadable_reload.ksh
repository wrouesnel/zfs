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

. $STF_SUITE/tests/functional/replacement/replace_unreadable.kshlib

#
# DESCRIPTION:
# A replacement resilver that can't read some blocks from any device but
# the old one leaves their txgs in the new device's DTL, on disk.  That
# state must survive an export and import: a replacement that waits for a
# faulted old device keeps waiting, and one whose old device is gone stays
# complete.  The resilver txg stored in the label must lie within what is
# left of the DTL, so that the resilver started at import, which is scoped
# from the DTL, covers it (a release that doesn't keep such txgs asserts
# that when it imports the pool).
#
# STRATEGY:
# For a mirror, a raidz1, and a dRAID1 replaced by its distributed spare:
# 1. Make the first block of some files readable only from device a.
# 2. "held": fault a ("zpool offline -f").  "lost": remove a's file before
#    the import.  Replace a and wait for the resilver.
# 3. Export the pool.  The new device's label resilver_txg must lie in its
#    DTL, and the DTL must hold only the txgs of the damaged blocks.
# 4. Import it, twice.  Each import starts exactly one resilver, which
#    finishes, and the state is as before: "held" keeps a and says why
#    (for the spare, a stays in use); "lost" doesn't bring a back (the
#    spare keeps the unavailable a).  The damaged files are listed, and
#    the others are intact.
# 5. "held": "zpool clear"; the resilver copies the blocks from a, and the
#    replacement completes (the spare is released) with every file intact.
#    "lost": detach a from the spare, and delete the damaged files.
#    Scrub: the pool is healthy, also after an export and import.
#

verify_runnable "global"

log_assert "A replacement that couldn't read some blocks keeps its state" \
    "across export and import"
log_onexit unreadable_cleanup

# Check the label resilver_txg of the new device of the exported pool
# against its DTL: resilver_txg must be one of the txgs the DTL holds.
function check_resilver_txg_in_dtl # mode new
{
	typeset mode=$1 new=$2
	typeset rtxg dtl

	rtxg=$(zdb -e -p $UNREADABLE_DIR -C $TESTPOOL1 |
	    awk -v new="'$new'" '$1 == "path:" { p = $2 }
	    $1 == "resilver_txg:" && p == new { print $2; exit }')
	# "<path> [DTL-...]" then "  missing [start,end) length n".
	dtl=$(zdb -e -p $UNREADABLE_DIR -ddd $TESTPOOL1 |
	    awk -v new="$new" '/^Dirty time logs:/ { f = 1 }
	    f && $1 == new { p = 1; next }
	    f && p && $1 == "missing" { print $2; next }
	    f && p { exit }')
	log_note "$mode: $new resilver_txg ${rtxg:-none}, missing $dtl"
	[[ -n "$dtl" ]] || log_fail "$mode: $new has no DTL left"
	[[ -n "$rtxg" ]] || log_fail "$mode: $new has no resilver_txg"
	echo "$dtl" | awk -v t=$rtxg -F '[][,)]' '
	    { if (t >= $2 && t < $3) ok = 1 } END { exit !ok }' ||
	    log_fail "$mode: resilver_txg $rtxg is outside the DTL ($dtl)"
}

for layout in mirror raidz1 draid1; do
	for old in held lost; do
		mode=$layout-$old
		new=$(unreadable_new_device $layout)
		unreadable_layout_create $layout
		[[ $old == lost ]] &&
		    log_must mv $UNREADABLE_DIR/a $UNREADABLE_DIR/gone/a
		unreadable_import
		[[ $old == held ]] &&
		    log_must zpool offline -f $TESTPOOL1 $aguid
		log_must zpool replace $TESTPOOL1 $aguid $new
		log_must zpool wait -t resilver $TESTPOOL1
		sync_pool $TESTPOOL1
		sync_pool $TESTPOOL1
		sleep 5
		zpool status -v $TESTPOOL1
		(( $(resilver_errors) > 0 )) ||
		    log_fail "$mode: the resilver reported no errors"

		log_must zpool export $TESTPOOL1
		check_resilver_txg_in_dtl $mode $new

		for n in 1 2; do
			log_must zpool events -c
			unreadable_import
			log_must zpool wait -t resilver $TESTPOOL1
			sync_pool $TESTPOOL1
			sync_pool $TESTPOOL1
			sleep 5
			zpool status -v $TESTPOOL1
			starts=$(resilver_starts)
			(( starts == 1 )) || log_fail \
			    "$mode: import $n started $starts resilvers"
			if [[ $old == held ]]; then
				zpool status -g $TESTPOOL1 | grep -qw $aguid ||
				    log_fail "$mode: import $n dropped a"
				[[ $layout == draid1 ]] ||
				    check_replace_held "$mode import $n"
			elif [[ $layout == draid1 ]]; then
				# A spare stays until a is detached.
				zpool status -g $TESTPOOL1 | grep -w $aguid |
				    grep -q UNAVAIL ||
				    log_fail "$mode: import $n: a isn't UNAVAIL"
				check_not_replace_held "$mode import $n"
			else
				zpool status -g $TESTPOOL1 | grep -qw $aguid &&
				    log_fail "$mode: import $n brought a back"
				check_not_replace_held "$mode import $n"
			fi
			check_damaged_listed "$mode import $n"
			check_files "$mode import $n"
			log_must zpool export $TESTPOOL1
			check_resilver_txg_in_dtl "$mode import $n" $new
		done

		unreadable_import
		log_must zpool wait -t resilver $TESTPOOL1
		keep=
		if [[ $old == held && $layout == draid1 ]]; then
			# a is back: the distributed spare is released.
			log_must zpool clear $TESTPOOL1
			log_must zpool wait -t resilver $TESTPOOL1
			for i in $(seq 60); do
				zpool status $TESTPOOL1 | grep -q spare- ||
				    break
				sleep 1
			done
			zpool status -v $TESTPOOL1
			zpool status $TESTPOOL1 | grep -q spare- &&
			    log_fail "$mode: the spare wasn't released"
			zpool status -g $TESTPOOL1 | grep -w $aguid |
			    grep -q ONLINE || log_fail "$mode: a isn't ONLINE"
			check_files $mode all
			keep=keep
		elif [[ $old == held ]]; then
			log_must zpool clear $TESTPOOL1
			log_must zpool wait -t resilver $TESTPOOL1
			if ! timeout 60 zpool wait -t replace $TESTPOOL1; then
				zpool status -v $TESTPOOL1
				log_fail "$mode: the replacement didn't complete"
			fi
			zpool status -v $TESTPOOL1
			zpool status -g $TESTPOOL1 | grep -qw $aguid &&
			    log_fail "$mode: a is still in the pool"
			check_not_replace_held $mode
			check_files $mode all
		else
			# a is gone: detaching it gives up nothing.
			[[ $layout == draid1 ]] &&
			    log_must zpool detach $TESTPOOL1 $aguid
			for i in $BAD; do
				log_must rm $mnt/f$i
			done
		fi
		check_clean $mode $keep
	done
done

log_pass "A replacement that couldn't read some blocks keeps its state" \
    "across export and import"
