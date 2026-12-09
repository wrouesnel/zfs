#!/usr/bin/env python3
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

#
# Usage: zap_micro_name_unterminated.py IN OUT NAME
#
# Copy the send stream IN (a plain "zfs send" stream: no -c, -w or -e)
# to OUT, overwriting the NUL that ends the micro ZAP entry name NAME
# with 'X', so the entry's name fills all MZAP_NAME_LEN bytes with no
# NUL.  NAME must be MZAP_NAME_LEN - 1 (49) bytes long.  The record
# checksums of IN are checked, and those of OUT recomputed, so that zfs
# receive accepts OUT.
#

import struct
import sys

RECORD_SIZE = 312
CKSUM_OFF = RECORD_SIZE - 32
DRR_BEGIN, DRR_OBJECT, DRR_FREEOBJECTS, DRR_WRITE, DRR_FREE, DRR_END, \
    DRR_WRITE_BYREF, DRR_SPILL, DRR_WRITE_EMBEDDED, DRR_OBJECT_RANGE, \
    DRR_REDACT = range(11)
DMU_BACKUP_MAGIC = 0x2F5BACBAC
ZBT_MICRO = (1 << 63) + 3
MZAP_ENT_LEN = 64
MZAP_NAME_LEN = 50
MZAP_NAME_OFF = 14
MASK = (1 << 64) - 1


def fail(msg):
    sys.exit(f"{sys.argv[0]}: {msg}")


def fletcher4(cksum, buf, bo):
    a, b, c, d = cksum
    for (w,) in struct.iter_unpack(f"{bo}I", buf):
        a = (a + w) & MASK
        b = (b + a) & MASK
        c = (c + b) & MASK
        d = (d + c) & MASK
    return (a, b, c, d)


def roundup8(n):
    return (n + 7) & ~7


def payload_len(bo, hdr):
    rtype, plen = struct.unpack_from(f"{bo}II", hdr, 0)
    if rtype == DRR_BEGIN:
        return plen
    if rtype == DRR_OBJECT:
        bonuslen, = struct.unpack_from(f"{bo}I", hdr, 28)
        raw_bonuslen, = struct.unpack_from(f"{bo}I", hdr, 36)
        return raw_bonuslen if raw_bonuslen else roundup8(bonuslen)
    if rtype == DRR_WRITE:
        lsize, = struct.unpack_from(f"{bo}Q", hdr, 32)
        psize, = struct.unpack_from(f"{bo}Q", hdr, 96)
        return psize if hdr[50] != 0 else lsize
    if rtype == DRR_SPILL:
        length, = struct.unpack_from(f"{bo}Q", hdr, 16)
        psize, = struct.unpack_from(f"{bo}Q", hdr, 40)
        return psize if psize else length
    if rtype == DRR_WRITE_EMBEDDED:
        psize, = struct.unpack_from(f"{bo}I", hdr, 52)
        return roundup8(psize)
    if rtype in (DRR_FREEOBJECTS, DRR_FREE, DRR_END, DRR_WRITE_BYREF,
                 DRR_OBJECT_RANGE, DRR_REDACT):
        return 0
    fail(f"unknown record type {rtype}")


def walk(stream, bo, fix):
    """Check (fix=False) or rewrite (fix=True) every record checksum,
    as dump_record() in dmu_send.c computes them.  Returns the list of
    (header offset, payload offset, payload length) of each record."""
    records = []
    cksum = (0, 0, 0, 0)
    off = 0
    while off < len(stream):
        hdr = stream[off:off + RECORD_SIZE]
        if len(hdr) != RECORD_SIZE:
            fail(f"truncated record at {off}")
        rtype, = struct.unpack_from(f"{bo}I", hdr, 0)
        if rtype == DRR_BEGIN:
            cksum = (0, 0, 0, 0)
        if rtype == DRR_END:
            want = struct.pack(f"{bo}4Q", *cksum)
            if fix:
                stream[off + 8:off + 40] = want
            elif stream[off + 8:off + 40] != want:
                fail(f"bad DRR_END checksum at {off}")
        hdr = stream[off:off + RECORD_SIZE]
        cksum = fletcher4(cksum, hdr[:CKSUM_OFF], bo)
        if rtype != DRR_BEGIN:
            want = struct.pack(f"{bo}4Q", *cksum)
            if fix:
                stream[off + CKSUM_OFF:off + RECORD_SIZE] = want
            elif hdr[CKSUM_OFF:] != want:
                fail(f"bad record checksum at {off}")
        cksum = fletcher4(cksum,
                          stream[off + CKSUM_OFF:off + RECORD_SIZE], bo)
        plen = payload_len(bo, hdr)
        poff = off + RECORD_SIZE
        if poff + plen > len(stream):
            fail(f"truncated payload at {poff}")
        cksum = fletcher4(cksum, stream[poff:poff + plen], bo)
        records.append((off, poff, plen))
        off = poff + plen
    return records


def main():
    if len(sys.argv) != 4:
        fail("usage: IN OUT NAME")
    stream = bytearray(open(sys.argv[1], "rb").read())
    name = sys.argv[3].encode()
    if len(name) != MZAP_NAME_LEN - 1:
        fail(f"NAME must be {MZAP_NAME_LEN - 1} bytes")

    magic_le, = struct.unpack_from("<Q", stream, 8)
    magic_be, = struct.unpack_from(">Q", stream, 8)
    if magic_le == DMU_BACKUP_MAGIC:
        bo = "<"
    elif magic_be == DMU_BACKUP_MAGIC:
        bo = ">"
    else:
        fail("not a send stream")

    patched = 0
    for off, poff, plen in walk(stream, bo, False):
        rtype, = struct.unpack_from(f"{bo}I", stream, off)
        if rtype != DRR_WRITE or plen < 2 * MZAP_ENT_LEN:
            continue
        btype, = struct.unpack_from(f"{bo}Q", stream, poff)
        if btype != ZBT_MICRO:
            continue
        if stream[off + 50] != 0:
            fail("compressed DRR_WRITE record; send without -c")
        for chunk in range(MZAP_ENT_LEN, plen, MZAP_ENT_LEN):
            n = poff + chunk + MZAP_NAME_OFF
            if stream[n:n + MZAP_NAME_LEN] == name + b"\0":
                stream[n + MZAP_NAME_LEN - 1] = ord("X")
                patched += 1
    if patched != 1:
        fail(f"found {patched} micro ZAP entries named {sys.argv[3]}")

    walk(stream, bo, True)
    walk(stream, bo, False)
    open(sys.argv[2], "wb").write(stream)


main()
