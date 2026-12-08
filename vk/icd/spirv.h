// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
#ifndef KWVK_SPIRV_H
#define KWVK_SPIRV_H

#include <stddef.h>
#include <stdint.h>

int kw_spirv_writable(const uint32_t *words, size_t nwords, uint32_t *out, int cap);
int kw_spirv_base(const uint32_t *words, size_t nwords);

#endif
