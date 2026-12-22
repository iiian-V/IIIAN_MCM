// 메시지 검색의 문자열 비교. 비교 대상은 모두 접어 둔(대소문자·전각 통일, NFC) UTF-8이다.
//
// 찾을 말은 글자 그대로(text)이거나, 글자마다 범위를 정한 무늬(units)이다. 무늬는 두 경우에 쓴다.
// - 초성 검색: "ㅋㅍ" → 쿠팡. 초성이 든 말은 글자 그대로("ㅋㅋㅋ")와 초성 둘 다로 찾는다.
// - 입력 중인 마지막 글자: "쿠파" → 쿠팡
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define MCM_MAX_UNITS 32
#define MCM_NOT_FOUND ((size_t)-1)

typedef struct {
	uint32_t lo, hi; // 이 범위의 글자이거나
	uint32_t alt;    // 이 글자이면 맞다
} mcm_unit;

typedef struct {
	const char *text;
	size_t length;
	mcm_unit units[MCM_MAX_UNITS];
	size_t count; // 0이면 글자 그대로만 찾는다
} mcm_term;

// 초성으로 쓰이는 낱자(ㄱ, ㄲ … ㅎ)면 0~18, 아니면 -1
static inline int mcm_initial(uint32_t c) {
	static const uint16_t initials[19] = {0x3131, 0x3132, 0x3134, 0x3137, 0x3138, 0x3139, 0x3141, 0x3142, 0x3143, 0x3145,
	                                      0x3146, 0x3147, 0x3148, 0x3149, 0x314A, 0x314B, 0x314C, 0x314D, 0x314E};
	for (int i = 0; i < 19; i++)
		if (initials[i] == c) return i;
	return -1;
}

// 키보드가 이어 친 초성을 겹받침으로 묶은 것(ㄱㅅ → ㄳ)을 다시 나눈다.
static inline bool mcm_split(uint32_t c, uint32_t *a, uint32_t *b) {
	static const uint16_t pairs[11][3] = {
		{0x3133, 0x3131, 0x3145}, {0x3135, 0x3134, 0x3148}, {0x3136, 0x3134, 0x314E}, {0x313A, 0x3139, 0x3131},
		{0x313B, 0x3139, 0x3141}, {0x313C, 0x3139, 0x3142}, {0x313D, 0x3139, 0x3145}, {0x313E, 0x3139, 0x314C},
		{0x313F, 0x3139, 0x314D}, {0x3140, 0x3139, 0x314E}, {0x3144, 0x3142, 0x3145},
	};
	for (int i = 0; i < 11; i++) {
		if (pairs[i][0] != c) continue;
		*a = pairs[i][1];
		*b = pairs[i][2];
		return true;
	}
	return false;
}

static inline mcm_unit mcm_unit_for(uint32_t c) {
	int i = mcm_initial(c);
	if (i < 0) return (mcm_unit){c, c, c};
	uint32_t lo = 0xAC00 + (uint32_t)i * 588;
	return (mcm_unit){lo, lo + 587, c};
}

// chars를 무늬로 만든다. partial이면 받침 없는 마지막 글자를 아직 치는 중인 것으로 본다.
// 무늬로 찾을 이유가 없거나 너무 길면 count가 0으로 남는다.
static inline void mcm_make_units(mcm_term *t, const uint32_t *chars, size_t n, bool partial) {
	bool useful = false;
	t->count = 0;
	mcm_unit units[MCM_MAX_UNITS];
	size_t k = 0;
	for (size_t i = 0; i < n; i++) {
		uint32_t a = chars[i], b = 0;
		bool two = mcm_split(a, &a, &b);
		if (k + (two ? 2 : 1) > MCM_MAX_UNITS) return;
		useful |= two || mcm_initial(a) >= 0;
		units[k++] = mcm_unit_for(a);
		if (two) units[k++] = mcm_unit_for(b);
	}
	if (partial && n) {
		uint32_t c = chars[n - 1];
		if (c >= 0xAC00 && c <= 0xD7A3 && (c - 0xAC00) % 28 == 0) {
			units[k - 1].hi = c + 27;
			useful = true;
		}
	}
	if (!useful) return;
	memcpy(t->units, units, k * sizeof(mcm_unit));
	t->count = k;
}

static inline bool mcm_unit_matches(mcm_unit u, uint32_t c) { return (c >= u.lo && c <= u.hi) || c == u.alt; }

static inline const char *mcm_memmem(const char *h, size_t n, const char *t, size_t tn) {
	if (tn == 0 || tn > n) return NULL;
	const char *end = h + (n - tn) + 1;
	while (h < end) {
		const char *p = (const char *)memchr(h, (unsigned char)t[0], (size_t)(end - h));
		if (!p) return NULL;
		if (memcmp(p, t, tn) == 0) return p;
		h = p + 1;
	}
	return NULL;
}

// 한 글자를 읽고 다음 위치를 돌려준다. 깨진 바이트는 한 칸씩 건너뛴다.
static inline const unsigned char *mcm_next(const unsigned char *p, const unsigned char *end, uint32_t *c) {
	size_t n = *p < 0x80 ? 1 : (*p & 0xE0) == 0xC0 ? 2 : (*p & 0xF0) == 0xE0 ? 3 : (*p & 0xF8) == 0xF0 ? 4 : 0;
	if (n == 0 || (size_t)(end - p) < n) {
		*c = 0;
		return p + 1;
	}
	uint32_t v = n == 1 ? *p : *p & (0xFFu >> (n + 1));
	for (size_t i = 1; i < n; i++) v = v << 6 | (p[i] & 0x3F);
	*c = v;
	return p + n;
}

static inline bool mcm_contains(const char *h, size_t n, const mcm_term *t) {
	if (mcm_memmem(h, n, t->text, t->length)) return true;
	if (!t->count) return false;
	const unsigned char *p = (const unsigned char *)h, *end = p + n;
	while (p < end) {
		uint32_t c;
		const unsigned char *next = mcm_next(p, end, &c), *q = next;
		size_t i = 0;
		while (mcm_unit_matches(t->units[i], c)) {
			if (++i == t->count) return true;
			if (q >= end) break;
			q = mcm_next(q, end, &c);
		}
		p = next;
	}
	return false;
}

// 강조 표시용: UTF-16 문자열에서 무늬의 위치. 한글 음절과 낱자는 모두 한 칸이라 길이는 count와 같다.
static inline size_t mcm_find16(const uint16_t *s, size_t n, size_t from, const mcm_unit *units, size_t count) {
	if (!count) return MCM_NOT_FOUND;
	for (size_t i = from; i + count <= n; i++) {
		size_t k = 0;
		while (k < count && mcm_unit_matches(units[k], s[i + k])) k++;
		if (k == count) return i;
	}
	return MCM_NOT_FOUND;
}
