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

. $STF_SUITE/include/libtest.shlib

#
# DESCRIPTION:
#	'zpool set comment=' and 'zpool set compatibility=' update the
#	cache file before they return, without waiting for the pool's
#	background config update.
#
# STRATEGY:
#	1. Create a pool with a cache file.
#	2. For each of comment and compatibility, set a value and then
#	   change it, each time with the background config update held by
#	   a pause at spa_async:config-update:
#	   a. Wait until the update is held.
#	   b. Check the property, and that the cache file has the new value.
#	   c. Clear the handler.
#	3. Export the pool without updating the cache file, import it with
#	   'zpool import -c', and check that the pool and the cache file
#	   have the last values.
#

verify_runnable "global"
verify_inject_points

typeset DIR=$TEST_BASE_DIR/zpool_set_cachefile_sync
typeset CACHE_FILE=$DIR/cachefile
typeset POINT=spa_async:config-update

function cleanup
{
	zinject -c all
	destroy_pool $TESTPOOL1
	rm -rf $DIR
}

#
# Print the value of property $1 in the cache file, or nothing if the
# cache file has none.  'zdb -C -U FILE' prints the cache file itself;
# with a pool name it would print the pool's own config.
#
function cache_value # prop
{
	zdb -C -U $CACHE_FILE | awk -v p="$1:" '
	    $1 == p { v = $0; sub(/^[^:]*: /, "", v); print v; exit }'
}

function check_set # prop value
{
	typeset prop=$1
	typeset value=$2
	typeset id cached

	id=$(zinject -q -n $POINT -A pause $TESTPOOL1)
	log_must test -n "$id"
	# Wait for any update already past the point (it holds the
	# namespace lock until it has written the cache file).
	log_must zpool get -H -o value name $TESTPOOL1

	log_must zpool set $prop="$value" $TESTPOOL1
	wait_inject_point $id 1 60 || \
	    log_fail "the config update did not reach $POINT"

	log_must test "$(get_pool_prop $prop $TESTPOOL1)" = "$value"
	cached=$(cache_value $prop)
	[[ "$cached" == "'$value'" ]] || log_fail "$prop=$value is not in" \
	    "the cache file when 'zpool set' returns: ${cached:-none}"

	log_must zinject -c $id
}

log_onexit cleanup

log_assert "'zpool set comment|compatibility' updates the cache file"

log_must mkdir -p $DIR
log_must truncate -s $MINVDEVSIZE $DIR/dev
log_must zpool create -o cachefile=$CACHE_FILE $TESTPOOL1 $DIR/dev
log_must zpool sync $TESTPOOL1

check_set comment "first comment"
check_set comment "second comment"
check_set compatibility legacy
check_set compatibility off

# Read back what was written: import from the cache file.
log_must zpool export -F $TESTPOOL1
log_must zpool import -c $CACHE_FILE $TESTPOOL1
log_must test "$(get_pool_prop comment $TESTPOOL1)" = "second comment"
log_must test "$(get_pool_prop compatibility $TESTPOOL1)" = "off"
log_must test "$(cache_value comment)" = "'second comment'"
log_must test "$(cache_value compatibility)" = "'off'"

log_pass "'zpool set comment|compatibility' updates the cache file"
