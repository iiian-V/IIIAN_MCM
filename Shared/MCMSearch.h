// 메시지 검색의 문자열 비교. 비교 대상은 모두 접어 둔(대소문자·전각 통일, NFC) UTF-8이다.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

// 찾을 말. lo가 0이 아니면 text 바로 뒤에 [lo, hi] 범위의 글자가 하나 더 와야 한다.
// 한글을 입력하는 도중("쿠파", "쿠ㅍ")에도 완성될 글자("쿠팡")를 찾기 위한 것이다.
typedef struct {
	const char *text;
	size_t length;
	uint32_t lo, hi;
} mcm_term;

// 입력 중인 마지막 글자가 앞으로 될 수 있는 글자의 범위. 받침 없는 글자나 초성만 해당한다.
static inline bool mcm_partial_range(uint32_t c, uint32_t *lo, uint32_t *hi) {
	if (c >= 0xAC00 && c <= 0xD7A3 && (c - 0xAC00) % 28 == 0) {
		*lo = c;
		*hi = c + 27;
		return true;
	}
	static const uint32_t initials[19] = {0x3131, 0x3132, 0x3134, 0x3137, 0x3138, 0x3139, 0x3141, 0x3142, 0x3143, 0x3145,
	                                      0x3146, 0x3147, 0x3148, 0x3149, 0x314A, 0x314B, 0x314C, 0x314D, 0x314E};
	for (uint32_t i = 0; i < 19; i++) {
		if (initials[i] != c) continue;
		*lo = 0xAC00 + i * 588;
		*hi = *lo + 587;
		return true;
	}
	return false;
}

static inline const char *mcm_memmem(const char *h, size_t n, const char *t, size_t tn) {
	if (tn == 0) return h;
	if (tn > n) return NULL;
	const char *end = h + (n - tn) + 1;
	while (h < end) {
		const char *p = (const char *)memchr(h, (unsigned char)t[0], (size_t)(end - h));
		if (!p) return NULL;
		if (memcmp(p, t, tn) == 0) return p;
		h = p + 1;
	}
	return NULL;
}

static inline bool mcm_contains(const char *h, size_t n, const mcm_term *t) {
	if (!t->lo) return t->length && mcm_memmem(h, n, t->text, t->length) != NULL;
	const char *end = h + n;
	while (h < end) {
		const char *p = mcm_memmem(h, (size_t)(end - h), t->text, t->length);
		if (!p) return false;
		const unsigned char *q = (const unsigned char *)p + t->length;
		if ((const char *)q + 3 <= end && (q[0] & 0xF0) == 0xE0) { // 한글 음절은 UTF-8에서 3바이트
			uint32_t c = (uint32_t)(q[0] & 0x0F) << 12 | (uint32_t)(q[1] & 0x3F) << 6 | (uint32_t)(q[2] & 0x3F);
			if (c >= t->lo && c <= t->hi) return true;
		}
		h = p + 1;
	}
	return false;
}
