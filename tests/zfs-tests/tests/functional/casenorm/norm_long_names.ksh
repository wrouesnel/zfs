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

. $STF_SUITE/tests/functional/casenorm/casenorm.kshlib

#
# DESCRIPTION:
# A valid name works on a normalizing or case-insensitive file system
# even when its normalized form is longer than the name: it can be
# created, listed, looked up and removed, in a micro ZAP and a fat ZAP
# directory, across a micro to fat ZAP upgrade, and after the directory
# is loaded again from disk.  Looking up such a name that does not exist
# fails with ENOENT.
#
# Normalization can make a name much longer: in formKC and formKD,
# U+FDFA (3 bytes) becomes 33 bytes, so 8 of them (24 bytes, short
# enough for a micro ZAP entry) become 264.  formD splits a Hangul
# syllable (3 bytes) into 9 bytes of jamo, formC splits U+0958 (3 bytes)
# into 6, and case folding turns U+026B (2 bytes) into U+2C62 (3 bytes).
#
# STRATEGY:
# For each normalization form, case-insensitive and mixed with no
# normalization, and formD with longname=on (Linux):
# 1. In directory m create two short names and, for formKC and formKD,
#    names short enough for a micro ZAP that normalize past 255 bytes.
#    Check it is a micro ZAP.
# 2. In directory n create the same long names and enough short names
#    that the micro ZAP is upgraded to a fat ZAP.
# 3. Check lookups of missing names that normalize past 255 bytes fail
#    with ENOENT.
# 4. Export and import the pool; check readdir returns every name, each
#    name looks up, m is still a micro ZAP, and missing names fail with
#    ENOENT.
# 5. Add names that are long in raw form too, which upgrades m to a fat
#    ZAP.  Check every name and that an equivalent spelling of a long
#    name finds the same file.
# 6. Export and import again and repeat the checks.
# 7. Remove every name, check both directories are empty, export and
#    import, check again and remove the directories.
#

verify_runnable "global"

function cleanup
{
	restore_tunable ZAP_MICRO_MAX_SIZE
	poolexists $TESTPOOL || zpool import $TESTPOOL
	destroy_testfs
}

log_onexit cleanup
log_assert "Names whose normalized form is longer than the name work"

# A micro ZAP of 1 KB holds 15 entries; the 16th upgrades it.
log_must save_tunable ZAP_MICRO_MAX_SIZE
log_must set_tunable64 ZAP_MICRO_MAX_SIZE 1024

typeset FDFA=$(printf '\357\267\272')	# U+FDFA, 33 bytes in NFKD
typeset AC01=$(printf '\352\260\201')	# U+AC01, 9 bytes in NFD
typeset U958=$(printf '\340\245\230')	# U+0958, 6 bytes in NFC
typeset U26B=$(printf '\311\253')	# U+026B, U+2C62 (3 bytes) in upper
typeset EACUTE=$(printf '\303\251')	# U+00E9
typeset ECOMB=$(printf 'e\314\201')	# e U+0301, equivalent in NF*
typeset EUPPER=$(printf '\303\211')	# U+00C9, equivalent ignoring case
typeset UUML=$(printf '\303\274')	# U+00FC, never created

# rep STRING COUNT: STRING repeated COUNT times
function rep
{
	typeset s=""
	typeset -i i
	for ((i = 0; i < $2; i++)); do
		s="$s$1"
	done
	print -rn -- "$s"
}

function blen
{
	print -rn -- "$1" | wc -c | tr -d ' '
}

function cold_load
{
	log_must zpool export $TESTPOOL
	log_must zpool import $TESTPOOL
}

function expect_zap
{
	typeset dir=$1 want=$2
	typeset obj=$(ls -di "$dir" | awk '{print $1}')

	log_must zpool sync $TESTPOOL
	typeset out=$(zdb -dddd $TESTPOOL/$TESTFS $obj 2>&1)
	typeset got=unknown
	if [[ "$out" == *"microzap:"* ]]; then
		got=micro
	elif [[ "$out" == *"Fat ZAP stats"* ]]; then
		got=fat
	fi
	[[ $got == $want ]] || \
	    log_fail "$cfg: $dir is a $got ZAP, expected $want"
}

# check_dir DIR NAME...: readdir returns exactly NAMEs and each looks up
function check_dir
{
	typeset dir=$1
	shift
	typeset n want got

	want=$(for n in "$@"; do print -r -- "$n"; done | LC_ALL=C sort)
	got=$(cd "$dir" && find . -mindepth 1 -maxdepth 1 2>&1 | \
	    sed 's,^\./,,' | LC_ALL=C sort)
	[[ "$got" == "$want" ]] || log_fail "$cfg: readdir of $dir" \
	    "returned $(print -r -- "$got" | grep -c .) names, expected $#"
	for n in "$@"; do
		[[ -f "$dir/$n" ]] || \
		    log_fail "$cfg: lookup of a $(blen "$n")-byte name failed"
	done
	log_note "$cfg: $dir has the $# expected names"
}

# check_enoent PATH: looking up or removing PATH fails with ENOENT
function check_enoent
{
	typeset path=$1 out
	typeset len=$(blen "$(basename "$path")")

	out=$(ls -d -- "$path" 2>&1) && \
	    log_fail "$cfg: a missing $len-byte name was found"
	[[ "$out" == *"No such file or directory"* ]] || \
	    log_fail "$cfg: lookup of a missing $len-byte name: $out"
	out=$(rmdir -- "$path" 2>&1) && \
	    log_fail "$cfg: rmdir of a missing $len-byte name succeeded"
	[[ "$out" == *"No such file or directory"* ]] || \
	    log_fail "$cfg: rmdir of a missing $len-byte name: $out"
}

# check_same DIR NAME OTHER: OTHER is an equivalent spelling of NAME
function check_same
{
	typeset a=$(ls -di -- "$1/$2" 2>/dev/null | awk '{print $1}')
	typeset b=$(ls -di -- "$1/$3" 2>/dev/null | awk '{print $1}')

	[[ "$a" == +([0-9]) && "$a" == "$b" ]] || log_fail "$cfg: equivalent" \
	    "$(blen "$3")-byte name found inode '$b', not '$a'"
}

set -A configs \
    "normalization=formC" \
    "normalization=formD" \
    "normalization=formKC" \
    "normalization=formKD" \
    "casesensitivity=insensitive normalization=none" \
    "casesensitivity=mixed normalization=none"
is_linux && configs[${#configs[@]}]="normalization=formD longname=on"

for cfg in "${configs[@]}"; do
	log_note "Testing $cfg"
	typeset opts="" o
	for o in $cfg; do
		opts="$opts -o $o"
	done

	# micro: < 50 bytes (MZAP_NAME_LEN), > 255 normalized
	# fat: >= 50 bytes, > 255 normalized; equiv: equivalent suffix
	unset micro fat
	typeset equiv=$ECOMB
	case "$cfg" in
	*formC*)
		fat[0]="$(rep $U958 43)$EACUTE"		# 131 -> 260
		fat[1]="$(rep $U958 84)$EACUTE"		# 254 -> 506
		;;
	*longname=on*)
		fat[0]="$(rep $AC01 29)$EACUTE"		# 89 -> 264
		fat[1]="$(rep $AC01 84)$EACUTE"		# 254 -> 759
		fat[2]="$(rep $AC01 114)$EACUTE"	# 344 -> 1029
		fat[3]="$(rep $AC01 340)$EACUTE"	# 1022 -> 3063
		;;
	*formD*)
		fat[0]="$(rep $AC01 29)$EACUTE"		# 89 -> 264
		fat[1]="$(rep $AC01 84)$EACUTE"		# 254 -> 759
		;;
	*formK*)
		micro[0]="$(rep $FDFA 8)"		# 24 -> 264
		micro[1]="$(rep $FDFA 8)$EACUTE"	# 26 -> 267
		micro[2]="z$(rep $FDFA 15)"		# 46 -> 496
		fat[0]="$(rep $FDFA 20)$EACUTE"		# 62 -> 663
		fat[1]="$(rep $FDFA 84)$EACUTE"		# 254 -> 2775
		;;
	*casesensitivity=insensitive*)
		fat[0]="$(rep $U26B 86)$EACUTE"		# 174 -> 260
		fat[1]="$(rep $U26B 126)$EACUTE"	# 254 -> 380
		equiv=$EUPPER
		;;
	*casesensitivity=mixed*)
		fat[0]="$(rep $U26B 86)$EACUTE"		# 174 -> 260
		fat[1]="$(rep $U26B 126)$EACUTE"	# 254 -> 380
		equiv=""	# POSIX lookups stay case-sensitive
		;;
	esac
	typeset last=${fat[${#fat[@]} - 1]}
	typeset missing_fat="${last%$EACUTE}$UUML"
	typeset missing_micro=""
	(( ${#micro[@]} > 0 )) && missing_micro="$(rep $FDFA 8)$UUML"

	create_testfs "$opts"
	typeset dm=$TESTDIR/m dn=$TESTDIR/n
	log_must mkdir $dm $dn

	set -A names_m a b "${micro[@]}"
	set -A names_n "${micro[@]}"
	typeset -i i
	for ((i = 0; i < 16; i++)); do
		names_n[${#names_n[@]}]="s$i"
	done

	typeset n
	for n in "${names_m[@]}"; do
		log_must touch "$dm/$n"
	done
	expect_zap $dm micro
	for n in "${names_n[@]}"; do
		log_must touch "$dn/$n"
	done
	expect_zap $dn fat
	check_dir $dm "${names_m[@]}"
	check_dir $dn "${names_n[@]}"
	[[ -n "$missing_micro" ]] && check_enoent "$dm/$missing_micro"
	check_enoent "$dm/$missing_fat"

	cold_load
	check_dir $dm "${names_m[@]}"
	check_dir $dn "${names_n[@]}"
	expect_zap $dm micro
	[[ -n "$missing_micro" ]] && check_enoent "$dm/$missing_micro"
	check_enoent "$dm/$missing_fat"

	for n in "${fat[@]}"; do
		log_must touch "$dm/$n"
	done
	expect_zap $dm fat
	set -A names_m "${names_m[@]}" "${fat[@]}"
	check_dir $dm "${names_m[@]}"
	if [[ -n "$equiv" ]]; then
		check_same $dm "${fat[0]}" "${fat[0]%$EACUTE}$equiv"
		[[ ${#micro[@]} -gt 0 ]] && \
		    check_same $dm "${micro[1]}" "${micro[1]%$EACUTE}$equiv"
	fi

	cold_load
	check_dir $dm "${names_m[@]}"
	check_dir $dn "${names_n[@]}"
	[[ -n "$missing_micro" ]] && check_enoent "$dm/$missing_micro"
	check_enoent "$dm/$missing_fat"
	check_enoent "$dn/$missing_fat"

	for n in "${names_m[@]}"; do
		log_must rm -- "$dm/$n"
	done
	for n in "${names_n[@]}"; do
		log_must rm -- "$dn/$n"
	done
	check_dir $dm
	check_dir $dn

	cold_load
	check_dir $dm
	check_dir $dn
	log_must rmdir $dm $dn
	destroy_testfs
done

log_pass "Names whose normalized form is longer than the name work"
