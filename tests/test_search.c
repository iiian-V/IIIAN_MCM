#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include "../Shared/MCMSearch.h"

static size_t decode(const char *s, uint32_t *out) {
	const unsigned char *p = (const unsigned char *)s, *end = p + strlen(s);
	size_t n = 0;
	while (p < end) p = mcm_next(p, end, &out[n++]);
	return n;
}

static bool has(const char *hay, const char *word, bool partial) {
	uint32_t c[64];
	mcm_term t = {word, strlen(word), {{0, 0, 0}}, 0};
	mcm_make_units(&t, c, decode(word, c), partial);
	size_t n = strlen(hay);
	char *copy = malloc(n ? n : 1); // 끝에 NUL이 없는 버퍼. 범위를 넘으면 ASan이 잡는다
	memcpy(copy, hay, n);
	bool r = mcm_contains(copy, n, &t);
	free(copy);
	return r;
}

int main(void) {
	// 글자 그대로
	assert(has("[web발신] [쿠팡] 1박스 문 앞", "쿠팡", false));
	assert(!has("[web발신] 택배", "쿠팡", false) && !has("", "쿠팡", false) && !has("쿠", "쿠팡", false) && !has("abc", "", false));
	assert(has("aaab", "aab", false));
	assert(!has("쿠팡", "쿠파", false)); // 다 친 말로 찾을 때는 정확히

	// 초성
	assert(has("[쿠팡] 로켓배송", "ㅋㅍ", false) && has("남부 김효경", "ㄱㅎㄱ", false) && has("로켓배송", "ㄹㅋㅂㅅ", false));
	assert(!has("쿠키", "ㅋㅍ", false) && !has("김경효", "ㄱㅎㄱ", false) && !has("쿠 팡", "ㅋㅍ", false));
	assert(has("아빠", "ㅇㅃ", false) && !has("아바", "ㅇㅃ", false)); // 된소리는 구분한다
	assert(has("ㅋㅋㅋ 알았어", "ㅋㅋㅋ", false));                     // 낱자 그대로도 찾는다
	assert(has("쿠팡", "쿠ㅍ", false) && has("쿠팡", "ㅋ팡", false));   // 섞어 써도 된다
	assert(has("감사합니다", "ㄳ", false) && has("ㄳㄳ", "ㄳ", false)); // 키보드가 묶은 겹자음
	assert(has("박스", "ㅄ", false));
	assert(has("쿠키 쿠팡", "ㅋㅍ", false)); // 첫 후보가 아니어도 계속 찾는다
	assert(has("a쿠팡🙂", "ㅋㅍ", false) && has("🙂쿠팡", "ㅋㅍ", false));

	// 입력 중
	assert(has("쿠팡 배송", "쿠파", true) && !has("쿠키", "쿠파", true) && !has("쿠", "쿠파", true));
	assert(!has("쿠파스", "쿠팡", true));

	// 너무 긴 말은 글자 그대로만
	char lng[33 * 3 + 1] = "";
	for (int i = 0; i < 33; i++) strcat(lng, "ㅋ");
	assert(has(lng, lng, false));

	// 강조 위치
	const uint16_t text[] = {'a', 0xCFE0, 0xD321, 0xCFE0, 0xD321}; // a쿠팡쿠팡
	uint32_t c[8];
	mcm_term t = {"ㅋㅍ", 6, {{0, 0, 0}}, 0};
	mcm_make_units(&t, c, decode("ㅋㅍ", c), false);
	assert(mcm_find16(text, 5, 0, t.units, t.count) == 1 && mcm_find16(text, 5, 2, t.units, t.count) == 3);
	assert(mcm_find16(text, 5, 4, t.units, t.count) == MCM_NOT_FOUND && mcm_find16(text, 0, 0, t.units, t.count) == MCM_NOT_FOUND);

	// 깨진 데이터에서도 범위를 넘지 않고, 글자 그대로 찾기는 단순 비교와 같다
	srand(3);
	for (int i = 0; i < 200000; i++) {
		size_t n = rand() % 24, m = 1 + rand() % 3;
		char w[4] = "";
		char *b = malloc(n ? n : 1);
		for (size_t k = 0; k < n; k++) b[k] = "ab\xEC\xBF\xA0\xF0"[rand() % 6];
		for (size_t k = 0; k < m; k++) w[k] = "ab\xEC"[rand() % 3];
		bool naive = false;
		for (size_t k = 0; k + m <= n; k++) naive |= !memcmp(b + k, w, m);
		mcm_term x = {w, m, {{0, 0, 0}}, 0};
		assert(mcm_contains(b, n, &x) == naive);
		mcm_make_units(&x, (uint32_t[]){0x314B, 0x314D}, 2, false);
		mcm_contains(b, n, &x);
		free(b);
	}
	puts("search: ok");
	return 0;
}
