// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// Conservative SPIR-V reflection used by the guest ICD to decide which
// storage-buffer bindings submitted GPU work may write.
#include "spirv.h"

#include <stdint.h>
#include <stdlib.h>

enum {
	OP_CAPABILITY = 17,
	OP_TYPE_IMAGE = 25,
	OP_TYPE_ARRAY = 28,
	OP_TYPE_RUNTIME_ARRAY = 29,
	OP_TYPE_STRUCT = 30,
	OP_TYPE_POINTER = 32,
	OP_FUNCTION = 54,
	OP_VARIABLE = 59,
	OP_LOAD = 61,
	OP_ACCESS_CHAIN = 65,
	OP_IN_BOUNDS_ACCESS_CHAIN = 66,
	OP_PTR_ACCESS_CHAIN = 67,
	OP_ARRAY_LENGTH = 68,
	OP_IN_BOUNDS_PTR_ACCESS_CHAIN = 70,
	OP_DECORATE = 71,
	OP_MEMBER_DECORATE = 72,
	OP_COPY_OBJECT = 83,
	OP_ATOMIC_LOAD = 227,
	DEC_BLOCK = 2,
	DEC_BUFFER_BLOCK = 3,
	DEC_BUILTIN = 11,
	DEC_NON_WRITABLE = 24,
	DEC_NON_READABLE = 25,
	DEC_BINDING = 33,
	DEC_DESCRIPTOR_SET = 34,
	SC_UNIFORM = 2,
	SC_UNIFORM_CONSTANT = 0,
	SC_STORAGE_BUFFER = 12,
	CAP_VARIABLE_POINTERS_STORAGE_BUFFER = 4441,
	CAP_VARIABLE_POINTERS = 4442,
	DIM_BUFFER = 5,
};

struct scan {
	uint8_t *nonwr, *nonread, *bufblock, *imgbuf, *hasset, *hasbind, *storage, *written;
	uint16_t *mnw, *mcount;
	uint32_t *set, *bind, *ptr, *inner, *ptrsc, *root, *vars, *varptr;
};

static void scan_free(struct scan *s)
{
	free(s->nonwr);
	free(s->nonread);
	free(s->bufblock);
	free(s->imgbuf);
	free(s->hasset);
	free(s->hasbind);
	free(s->storage);
	free(s->written);
	free(s->mnw);
	free(s->mcount);
	free(s->set);
	free(s->bind);
	free(s->ptr);
	free(s->inner);
	free(s->ptrsc);
	free(s->root);
	free(s->vars);
	free(s->varptr);
}

static int scan_alloc(struct scan *s, uint32_t bound)
{
#define NEW(field, type) s->field = calloc(bound, sizeof(type))
	NEW(nonwr, uint8_t);
	NEW(nonread, uint8_t);
	NEW(bufblock, uint8_t);
	NEW(imgbuf, uint8_t);
	NEW(hasset, uint8_t);
	NEW(hasbind, uint8_t);
	NEW(storage, uint8_t);
	NEW(written, uint8_t);
	NEW(mnw, uint16_t);
	NEW(mcount, uint16_t);
	NEW(set, uint32_t);
	NEW(bind, uint32_t);
	NEW(ptr, uint32_t);
	NEW(inner, uint32_t);
	NEW(ptrsc, uint32_t);
	NEW(root, uint32_t);
	NEW(vars, uint32_t);
	NEW(varptr, uint32_t);
#undef NEW
	return s->nonwr && s->nonread && s->bufblock && s->imgbuf && s->hasset && s->hasbind &&
	       s->storage && s->written && s->mnw && s->mcount && s->set && s->bind && s->ptr &&
	       s->inner && s->ptrsc && s->root && s->vars && s->varptr;
}

static uint32_t unwrap_type(const struct scan *s, uint32_t type, uint32_t bound, int *bad)
{
	for (uint32_t n = 0; type < bound && s->inner[type]; n++) {
		if (n >= bound) {
			*bad = 1;
			return 0;
		}
		type = s->inner[type];
	}
	return type;
}

/*
 * Return the set/binding pairs of storage buffers and storage texel buffers
 * the module may write. Plain storage buffers that the module provably only
 * loads are omitted even when the source did not declare them readonly.
 * Anything malformed or not understood returns -1, making the caller mark
 * every storage descriptor writable.
 */
int kw_spirv_writable(const uint32_t *w, size_t nw, uint32_t *out, int cap)
{
	if (nw < 5 || w[0] != 0x07230203 || cap < 0)
		return -1;
	uint32_t bound = w[3];
	if (!bound || bound > (1u << 22))
		return -1;
	struct scan s = {0};
	if (!scan_alloc(&s, bound)) {
		scan_free(&s);
		return -1;
	}
	int bad = 0, variable_ptrs = 0;
	uint32_t nvars = 0;
#define ID(x) ((x) < bound)
	for (size_t i = 5; !bad && i < nw;) {
		uint32_t op = w[i] & 0xffff, len = w[i] >> 16;
		if (!len || i + len > nw) {
			bad = 1;
			break;
		}
		const uint32_t *a = w + i + 1;
		if (op == OP_CAPABILITY && len >= 2 &&
		    (a[0] == CAP_VARIABLE_POINTERS || a[0] == CAP_VARIABLE_POINTERS_STORAGE_BUFFER)) {
			variable_ptrs = 1;
		} else if (op == OP_DECORATE && len >= 3 && ID(a[0])) {
			if (a[1] == DEC_NON_WRITABLE)
				s.nonwr[a[0]] = 1;
			else if (a[1] == DEC_NON_READABLE)
				s.nonread[a[0]] = 1;
			else if (a[1] == DEC_BUFFER_BLOCK)
				s.bufblock[a[0]] = 1;
			else if (a[1] == DEC_DESCRIPTOR_SET && len >= 4)
				s.set[a[0]] = a[2], s.hasset[a[0]] = 1;
			else if (a[1] == DEC_BINDING && len >= 4)
				s.bind[a[0]] = a[2], s.hasbind[a[0]] = 1;
		} else if (op == OP_MEMBER_DECORATE && len >= 4 && ID(a[0]) && a[2] == DEC_NON_WRITABLE) {
			s.mnw[a[0]]++;
		} else if (op == OP_TYPE_IMAGE && len >= 9 && ID(a[0])) {
			/* Dim Buffer, Sampled 0 or 2: a storage texel buffer. */
			s.imgbuf[a[0]] = a[2] == DIM_BUFFER && a[6] != 1;
		} else if (op == OP_TYPE_STRUCT && len >= 2 && ID(a[0])) {
			s.mcount[a[0]] = (uint16_t)(len - 2);
		} else if ((op == OP_TYPE_ARRAY || op == OP_TYPE_RUNTIME_ARRAY) && len >= 3 && ID(a[0]) && ID(a[1])) {
			s.inner[a[0]] = a[1];
		} else if (op == OP_TYPE_POINTER && len >= 4 && ID(a[0]) && ID(a[2])) {
			s.ptr[a[0]] = a[2];
			s.ptrsc[a[0]] = a[1];
		} else if (op == OP_VARIABLE && len >= 4 && ID(a[0]) && ID(a[1])) {
			uint32_t ty = unwrap_type(&s, s.ptr[a[0]], bound, &bad);
			uint32_t sc = s.ptrsc[a[0]];
			if (sc == SC_STORAGE_BUFFER || (sc == SC_UNIFORM && ID(ty) && s.bufblock[ty]) ||
			    (sc == SC_UNIFORM_CONSTANT && ID(ty) && s.imgbuf[ty])) {
				s.vars[nvars++] = a[1];
				s.varptr[a[1]] = a[0];
				s.root[a[1]] = a[1];
				s.storage[a[1]] = sc != SC_UNIFORM_CONSTANT;
			}
		}
		i += len;
	}

	/* Follow pointers derived from each storage variable. Unknown uses,
	 * calls, stores and all atomics except AtomicLoad make it writable. */
	int in_function = 0;
	for (size_t i = 5; !bad && !variable_ptrs && i < nw;) {
		uint32_t op = w[i] & 0xffff, len = w[i] >> 16;
		if (!len || i + len > nw) {
			bad = 1;
			break;
		}
		const uint32_t *a = w + i + 1;
		if (op == OP_FUNCTION)
			in_function = 1;
		if (in_function &&
		    (op == OP_ACCESS_CHAIN || op == OP_IN_BOUNDS_ACCESS_CHAIN || op == OP_PTR_ACCESS_CHAIN ||
		     op == OP_IN_BOUNDS_PTR_ACCESS_CHAIN || op == OP_COPY_OBJECT) &&
		    len >= 4 && ID(a[1]) && ID(a[2]) && s.root[a[2]]) {
			s.root[a[1]] = s.root[a[2]];
		} else if (in_function && op != OP_LOAD && op != OP_ATOMIC_LOAD && op != OP_ARRAY_LENGTH) {
			for (uint32_t k = 0; k + 1 < len; k++)
				if (ID(a[k]) && s.root[a[k]])
					s.written[s.root[a[k]]] = 1;
		}
		i += len;
	}

	/* A write through any variable at a set/binding makes every view of the
	 * same binding writable. Variable pointers disable inference entirely. */
	for (uint32_t i = 0; i < nvars; i++) {
		uint32_t v = s.vars[i];
		if (!s.storage[v] || (!variable_ptrs && !s.written[v]))
			continue;
		for (uint32_t k = 0; k < nvars; k++) {
			uint32_t x = s.vars[k];
			if (s.storage[x] && s.hasset[v] && s.hasset[x] && s.hasbind[v] && s.hasbind[x] &&
			    s.set[v] == s.set[x] && s.bind[v] == s.bind[x])
				s.written[x] = 1;
		}
	}

	int n = 0;
	for (uint32_t k = 0; !bad && k < nvars; k++) {
		uint32_t v = s.vars[k], pt = s.varptr[v], ty = ID(pt) ? s.ptr[pt] : 0;
		ty = unwrap_type(&s, ty, bound, &bad);
		if (bad)
			break;
		int declared_ro = s.nonwr[v] || (ID(ty) && s.mcount[ty] && s.mnw[ty] >= s.mcount[ty]);
		int inferred_ro = s.storage[v] && !variable_ptrs && !s.nonread[v] && !s.written[v];
		if (declared_ro || inferred_ro)
			continue;
		if (!s.hasset[v] || !s.hasbind[v]) {
			bad = 1;
			break;
		}
		uint32_t slot = s.set[v] << 16 | (s.bind[v] & 0xffff);
		int duplicate = 0;
		for (int i = 0; i < n; i++)
			duplicate |= out[i] == slot;
		if (!duplicate) {
			if (n >= cap) {
				bad = 1;
				break;
			}
			out[n++] = slot;
		}
	}
#undef ID
	scan_free(&s);
	return bad ? -1 : n;
}

int kw_spirv_base(const uint32_t *w, size_t nw)
{
	if (nw < 5 || w[0] != 0x07230203)
		return 0;
	for (size_t i = 5; i < nw;) {
		uint32_t op = w[i] & 0xffff, len = w[i] >> 16;
		if (!len || i + len > nw)
			return 0;
		if (op == OP_DECORATE && len >= 4 && w[i + 2] == DEC_BUILTIN &&
		    w[i + 3] >= 4424 && w[i + 3] <= 4426)
			return 1;
		if (op == OP_MEMBER_DECORATE && len >= 5 && w[i + 3] == DEC_BUILTIN &&
		    w[i + 4] >= 4424 && w[i + 4] <= 4426)
			return 1;
		if (op == OP_FUNCTION)
			return 0;
		i += len;
	}
	return 0;
}
