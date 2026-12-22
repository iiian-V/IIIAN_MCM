#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include "../Shared/MCMSearch.h"

static bool has(const char *hay, const char *text, uint32_t last) {
	mcm_term t = {text, strlen(text), 0, 0};
	if (last) assert(mcm_partial_range(last, &t.lo, &t.hi));
	char *copy = malloc(strlen(hay) + 1); // 끝에 NUL이 없는 버퍼로도 안전한지 ASan이 본다
	memcpy(copy, hay, strlen(hay));
	copy = realloc(copy, strlen(hay) ? strlen(hay) : 1);
	bool r = mcm_contains(copy, strlen(hay), &t);
	free(copy);
	return r;
}

int main(void) {
	assert(has("[web발신] [쿠팡] 1박스 문 앞", "쿠팡", 0));
	assert(!has("[web발신] 택배", "쿠팡", 0));
	assert(!has("", "쿠팡", 0) && !has("쿠", "쿠팡", 0) && !has("abc", "", 0));
	assert(has("aaab", "aab", 0)); // 겹치는 접두사

	// 입력 중: 쿠파 → 쿠팡, 쿠ㅍ → 쿠팡, ㅋ → 쿠
	assert(has("쿠팡 배송", "쿠", 0xD30C /* 파 */));
	assert(has("쿠팡 배송", "쿠", 0x314D /* ㅍ */));
	assert(has("쿠팡", "", 0x314B /* ㅋ */));
	assert(!has("쿠키", "쿠", 0xD30C) && !has("쿠", "쿠", 0xD30C) && !has("쿠 팡", "쿠", 0xD30C));
	assert(has("쿠키 쿠팡", "쿠", 0xD30C)); // 첫 후보가 아니어도 계속 찾는다

	uint32_t lo, hi;
	assert(!mcm_partial_range(0xD321 /* 팡: 받침 있음 */, &lo, &hi) && !mcm_partial_range('a', &lo, &hi));
	assert(mcm_partial_range(0x314E /* ㅎ */, &lo, &hi) && hi == 0xD7A3);
	assert(mcm_partial_range(0x3131 /* ㄱ */, &lo, &hi) && lo == 0xAC00);

	// 무작위: 단순 비교와 결과가 같고 범위를 넘지 않는다
	srand(3);
	for (int i = 0; i < 200000; i++) {
		char h[24], t[4];
		size_t n = rand() % 24, m = 1 + rand() % 3;
		char *b = malloc(n ? n : 1);
		for (size_t k = 0; k < n; k++) h[k] = b[k] = (char)("ab\xEC"[rand() % 3]);
		for (size_t k = 0; k < m; k++) t[k] = "ab\xEC"[rand() % 3];
		bool naive = false;
		for (size_t k = 0; k + m <= n; k++) naive |= !memcmp(h + k, t, m);
		mcm_term x = {t, m, 0, 0};
		assert(mcm_contains(b, n, &x) == naive);
		x.lo = 0xAC00; x.hi = 0xD7A3;
		mcm_contains(b, n, &x);
		free(b);
	}
	puts("search: ok");
	return 0;
}
