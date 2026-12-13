// SPDX-License-Identifier: CDDL-1.0
/*
 * This file and its contents are supplied under the terms of the
 * Common Development and Distribution License ("CDDL"), version 1.0.
 * You may only use this file in accordance with the terms of version
 * 1.0 of the CDDL.
 *
 * A full copy of the text of the CDDL should have accompanied this
 * source.  A copy of the CDDL is also available via the Internet at
 * https://opensource.org/license/CDDL-1.0.
 */

/*
 * Copyright (c) 2026 by Will Rouesnel. All rights reserved.
 */

/*
 * nvlist_xdr_kernel: how the kernel decodes and encodes the 1- and 2-byte
 * nvpair integer types in XDR.
 *
 * XDR pads every integer to 4 bytes.  For the types nvpair encodes with
 * xdr_char() (byte, int8, uint8 and their arrays) and xdr_short() (int16)
 * the padding of a value above the signed maximum can be zeros
 * (000000ff, 0000ffff) or a sign extension (ffffffff), depending on the
 * XDR implementation.
 *
 * nvlist_xdr_kernel decode <pool>
 *	For each case, pack an nvlist holding one narrow value in XDR three
 *	ways: as this userland's libnvpair packs it ("own"), and rewritten
 *	with zero padding ("zero") and with sign extension ("sign").  Each
 *	is passed to the kernel as the input nvlist of ZFS_IOC_POOL_SYNC on
 *	<pool>.  The pair's name is not a valid argument, so a list the
 *	kernel decodes is refused afterwards with ZFS_ERR_IOC_ARG_UNAVAIL;
 *	the same list packed NV_ENCODE_NATIVE is the control.  Any other
 *	error means the kernel could not unpack the stream.
 *	Prints one line per case and form, and fails if the kernel refuses
 *	this userland's own packing or the zero-padded form of any case.
 *
 * nvlist_xdr_kernel payload <stream>
 *	Walk the XDR nvlist in the DRR_BEGIN payload of a send stream written
 *	by the kernel (a raw send carries the key material as uint8 arrays)
 *	and check how every char-encoded value above 0x7f is padded.  Fails
 *	if any is not zero-padded, exits 2 if there was none to check.
 */

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <libzfs_core.h>
#include <sys/nvpair.h>
#include <sys/zfs_ioctl.h>

typedef enum { W_CHAR = 1, W_SHORT = 2 } width_t;

struct xcase {
	const char	*name;
	data_type_t	type;
	width_t		width;
	int		nelem;
	const void	*data;
};

static const uchar_t byte_v[] = {0xff};
static const int8_t int8_v[] = {0, 1, 127, -128, -1};
static const uint8_t uint8_v[] = {0, 1, 127, 128, 255};
static const int16_t int16_v[] = {0, 1, 32767, -32768, -1};

static const struct xcase cases[] = {
	{ "byte_ff",	DATA_TYPE_BYTE,		W_CHAR,	1, byte_v },
	{ "int8_-1",	DATA_TYPE_INT8,		W_CHAR,	1, &int8_v[4] },
	{ "int8_-128",	DATA_TYPE_INT8,		W_CHAR,	1, &int8_v[3] },
	{ "uint8_255",	DATA_TYPE_UINT8,	W_CHAR,	1, &uint8_v[4] },
	{ "uint8_128",	DATA_TYPE_UINT8,	W_CHAR,	1, &uint8_v[3] },
	{ "int8_array",	DATA_TYPE_INT8_ARRAY,	W_CHAR,	5, int8_v },
	{ "uint8_array", DATA_TYPE_UINT8_ARRAY,	W_CHAR,	5, uint8_v },
	{ "int16_-1",	DATA_TYPE_INT16,	W_SHORT, 1, &int16_v[4] },
	{ "int16_-32768", DATA_TYPE_INT16,	W_SHORT, 1, &int16_v[3] },
	{ "int16_array", DATA_TYPE_INT16_ARRAY,	W_SHORT, 5, int16_v },
};

static nvlist_t *
case_nvlist(const struct xcase *c)
{
	nvlist_t *nvl = fnvlist_alloc();
	const char *n = "nvlist_xdr_kernel_value";

	switch (c->type) {
	case DATA_TYPE_BYTE:
		fnvlist_add_byte(nvl, n, *(const uchar_t *)c->data);
		break;
	case DATA_TYPE_INT8:
		fnvlist_add_int8(nvl, n, *(const int8_t *)c->data);
		break;
	case DATA_TYPE_UINT8:
		fnvlist_add_uint8(nvl, n, *(const uint8_t *)c->data);
		break;
	case DATA_TYPE_INT16:
		fnvlist_add_int16(nvl, n, *(const int16_t *)c->data);
		break;
	case DATA_TYPE_INT8_ARRAY:
		fnvlist_add_int8_array(nvl, n, (int8_t *)c->data, c->nelem);
		break;
	case DATA_TYPE_UINT8_ARRAY:
		fnvlist_add_uint8_array(nvl, n, (uint8_t *)c->data, c->nelem);
		break;
	case DATA_TYPE_INT16_ARRAY:
		fnvlist_add_int16_array(nvl, n, (int16_t *)c->data, c->nelem);
		break;
	default:
		abort();
	}
	return (nvl);
}

static uint32_t
get32(const unsigned char *p)
{
	return (((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
	    ((uint32_t)p[2] << 8) | p[3]);
}

static void
put32(unsigned char *p, uint32_t v)
{
	p[0] = v >> 24;
	p[1] = v >> 16;
	p[2] = v >> 8;
	p[3] = v;
}

/*
 * Offset of the first value word of the single pair in a packed list:
 * 4 header, 8 version and flags, 8 encode and decode sizes, the name,
 * 8 type and nelem, and for an array 4 more for xdr_array()'s count.
 */
static size_t
value_off(const unsigned char *b, int is_array)
{
	uint32_t nlen = get32(b + 20);

	return (24 + ((nlen + 3) & ~3u) + 8 + (is_array ? 4 : 0));
}

static int
is_array(data_type_t t)
{
	return (t == DATA_TYPE_INT8_ARRAY || t == DATA_TYPE_UINT8_ARRAY ||
	    t == DATA_TYPE_INT16_ARRAY);
}

/*
 * Set the padding of every value word above the signed maximum: sign != 0
 * sign-extends it, sign == 0 zero-pads it.  Returns how many words there
 * are above the signed maximum.
 */
static int
set_padding(unsigned char *b, const struct xcase *c, int sign)
{
	uint32_t lo = c->width == W_CHAR ? 0xff : 0xffff;
	uint32_t sb = c->width == W_CHAR ? 0x80 : 0x8000;
	size_t off = value_off(b, is_array(c->type));
	int n = 0;

	for (int i = 0; i < c->nelem; i++, off += 4) {
		uint32_t w = get32(b + off) & lo;
		if (!(w & sb))
			continue;
		put32(b + off, sign ? (w | ~lo) : w);
		n++;
	}
	return (n);
}

static void
words(char *out, size_t outlen, const unsigned char *b, const struct xcase *c)
{
	size_t off = value_off(b, is_array(c->type));

	out[0] = '\0';
	for (int i = 0; i < c->nelem; i++, off += 4) {
		size_t l = strlen(out);
		(void) snprintf(out + l, outlen - l, "%s%08x", i ? " " : "",
		    get32(b + off));
	}
}

static int
kernel_errno(int fd, const char *pool, char *buf, size_t len)
{
	zfs_cmd_t zc;

	memset(&zc, 0, sizeof (zc));
	(void) strlcpy(zc.zc_name, pool, sizeof (zc.zc_name));
	zc.zc_nvlist_src = (uint64_t)(uintptr_t)buf;
	zc.zc_nvlist_src_size = len;
	return (lzc_ioctl_fd(fd, ZFS_IOC_POOL_SYNC, &zc) == 0 ? 0 : errno);
}

static int
do_decode(const char *pool)
{
	int fd, bad = 0;

	if ((fd = open(ZFS_DEV, O_RDWR)) < 0) {
		perror(ZFS_DEV);
		return (1);
	}
	for (size_t i = 0; i < sizeof (cases) / sizeof (cases[0]); i++) {
		const struct xcase *c = &cases[i];
		nvlist_t *nvl = case_nvlist(c);
		char *own = NULL, *nat = NULL, w[128];
		size_t len = 0, nlen = 0;

		if (nvlist_pack(nvl, &own, &len, NV_ENCODE_XDR, 0) != 0 ||
		    nvlist_pack(nvl, &nat, &nlen, NV_ENCODE_NATIVE, 0) != 0) {
			(void) printf("%s: nvlist_pack failed\n", c->name);
			return (1);
		}
		int ctl = kernel_errno(fd, pool, nat, nlen);
		if (ctl == 0 || ctl == EFAULT || ctl == EINVAL) {
			(void) printf("%s: control (native) gave errno %d, "
			    "can't tell decoded from refused\n", c->name, ctl);
			return (1);
		}

		const char *form[] = { "own", "zero", "sign" };
		for (int f = 0; f < 3; f++) {
			char *b = malloc(len);
			memcpy(b, own, len);
			if (f > 0 && set_padding((unsigned char *)b, c,
			    f == 2) == 0)
				abort();
			words(w, sizeof (w), (unsigned char *)b, c);
			int e = kernel_errno(fd, pool, b, len);
			int ok = (e == ctl);
			(void) printf("%-13s %-4s %-45s kernel: %s",
			    c->name, form[f], w, ok ? "decoded" : "REFUSED");
			if (!ok)
				(void) printf(" (errno %d)", e);
			if (!ok && f < 2) {
				(void) printf("  <- %s",
				    f == 0 ? "the kernel can't read what this "
				    "userland packs" : "the kernel can't read "
				    "the zero-padded form");
				bad++;
			}
			(void) printf("\n");
			free(b);
		}
		free(own);
		free(nat);
		nvlist_free(nvl);
	}
	(void) close(fd);
	(void) printf("%d failure(s)\n", bad);
	return (bad != 0);
}

/* payload checking */
static int n_low, n_zero, n_sign, n_other;

static size_t
walk_nvlist(const unsigned char *p, size_t len, size_t o, int depth)
{
	o += 8;		/* version, nvflag */
	while (o + 8 <= len) {
		uint32_t esize = get32(p + o), dsize = get32(p + o + 4);
		if (esize == 0 && dsize == 0)
			return (o + 8);
		if (o + 12 > len)
			break;
		uint32_t nlen = get32(p + o + 8);
		size_t v = o + 12 + ((nlen + 3) & ~3u);
		if (v + 8 > len)
			break;
		uint32_t type = get32(p + v), nelem = get32(p + v + 4);
		v += 8;
		if (type == DATA_TYPE_NVLIST && depth < 8) {
			(void) walk_nvlist(p, len, v, depth + 1);
		} else if (type == DATA_TYPE_NVLIST_ARRAY && depth < 8) {
			for (uint32_t i = 0; i < nelem; i++)
				v = walk_nvlist(p, len, v, depth + 1);
		} else if (type == DATA_TYPE_BYTE || type == DATA_TYPE_INT8 ||
		    type == DATA_TYPE_UINT8 || type == DATA_TYPE_INT8_ARRAY ||
		    type == DATA_TYPE_UINT8_ARRAY) {
			uint32_t n = 1;
			if (type == DATA_TYPE_INT8_ARRAY ||
			    type == DATA_TYPE_UINT8_ARRAY) {
				v += 4;
				n = nelem;
			}
			for (uint32_t i = 0; i < n && v + 4 <= len;
			    i++, v += 4) {
				uint32_t w = get32(p + v);
				if (w <= 0x7f)
					n_low++;
				else if (w <= 0xff)
					n_zero++;
				else if (w >= 0xffffff80)
					n_sign++;
				else
					n_other++;
			}
			(void) printf("%.*s: %u char-encoded value(s)\n",
			    (int)nlen, (const char *)p + o + 12, n);
		}
		o += esize;
	}
	return (o);
}

static int
do_payload(const char *path)
{
	static unsigned char buf[1 << 20];
	int fd = open(path, O_RDONLY);
	ssize_t len;
	dmu_replay_record_t drr;

	if (fd < 0 || (len = read(fd, buf, sizeof (buf))) <
	    (ssize_t)sizeof (drr)) {
		perror(path);
		return (1);
	}
	(void) close(fd);
	memcpy(&drr, buf, sizeof (drr));
	if (drr.drr_type != DRR_BEGIN) {
		(void) printf("%s: first record is not DRR_BEGIN\n", path);
		return (1);
	}
	size_t plen = drr.drr_payloadlen;
	const unsigned char *p = buf + sizeof (drr);
	if (plen < 12 || sizeof (drr) + plen > (size_t)len) {
		(void) printf("%s: no BEGIN payload\n", path);
		return (1);
	}
	if (p[0] != NV_ENCODE_XDR) {
		(void) printf("%s: BEGIN payload encoding %d, not XDR\n",
		    path, p[0]);
		return (1);
	}
	(void) walk_nvlist(p, plen, 4, 0);
	(void) printf("values <= 0x7f: %d; above 0x7f: zero-padded %d, "
	    "sign-extended %d, other %d\n", n_low, n_zero, n_sign, n_other);
	if (n_zero + n_sign + n_other == 0)
		return (2);
	return (n_sign + n_other != 0);
}

int
main(int argc, char **argv)
{
	if (argc == 3 && strcmp(argv[1], "decode") == 0)
		return (do_decode(argv[2]));
	if (argc == 3 && strcmp(argv[1], "payload") == 0)
		return (do_payload(argv[2]));
	(void) fprintf(stderr, "usage: %s decode <pool>\n"
	    "       %s payload <stream>\n", argv[0], argv[0]);
	return (1);
}
