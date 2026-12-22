// Shared/의 순수 C 로직 테스트: 목록 합치기와 typedstream 본문 추출
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include "../Shared/MCMMerge.h"
#include "../Shared/MCMTypedStream.h"

static size_t merge(const double *c, size_t nc, const mcm_msg *m, size_t nm, mcm_row *out) { return mcm_merge(c, nc, m, nm, out); }

static void test_merge(void) {
	mcm_row r[16];
	assert(merge(NULL, 0, NULL, 0, r) == 0);

	// 통화만 / 문자만
	double calls[] = {100, 80, 60};
	assert(merge(calls, 3, NULL, 0, r) == 3 && r[2].isCall && r[2].first == 2);
	mcm_msg only[] = {{9, 1}, {8, 1}, {7, 2}, {6, 1}};
	assert(merge(NULL, 0, only, 4, r) == 3);
	assert(r[0].count == 2 && r[1].first == 2 && r[1].count == 1 && r[2].first == 3);

	// 사이에 끼우기: 통화를 사이에 두면 같은 대화라도 묶지 않는다
	mcm_msg msgs[] = {{110, 1}, {90, 1}, {85, 1}, {70, 1}, {50, 2}};
	assert(merge(calls, 3, msgs, 5, r) == 7);
	bool kinds[] = {false, true, false, true, false, true, false};
	for (int i = 0; i < 7; i++) assert(r[i].isCall == kinds[i]);
	assert(r[2].first == 1 && r[2].count == 2);

	// 같은 시각이면 통화가 먼저
	mcm_msg same[] = {{100, 1}};
	assert(merge(calls, 1, same, 1, r) == 2 && r[0].isCall);
}

// 무작위 입력: 모든 통화와 문자가 빠짐없이 한 번씩, 순서대로 나온다
static void test_merge_random(void) {
	srand(1);
	for (int t = 0; t < 20000; t++) {
		double c[20]; mcm_msg m[20]; mcm_row r[40];
		size_t nc = rand() % 20, nm = rand() % 20;
		double v = 1000;
		for (size_t i = 0; i < nc; i++) c[i] = v -= rand() % 5;
		v = 1000;
		for (size_t i = 0; i < nm; i++) m[i] = (mcm_msg){v -= rand() % 5, rand() % 3};
		size_t n = merge(c, nc, m, nm, r), ci = 0, mi = 0;
		assert(n <= nc + nm);
		double last = 1e9;
		for (size_t i = 0; i < n; i++) {
			if (r[i].isCall) { assert(r[i].first == ci++); assert(c[r[i].first] <= last); last = c[r[i].first]; continue; }
			assert(r[i].first == mi && r[i].count >= 1);
			for (size_t k = 0; k < r[i].count; k++, mi++) { assert(m[mi].chat == m[r[i].first].chat); assert(m[mi].date <= last); last = m[mi].date; }
		}
		assert(ci == nc && mi == nm);
	}
}

// 실제 NSMutableAttributedString typedstream의 앞부분
static const uint8_t head[] =
	"\x04\x0bstreamtyped\x81\xe8\x03\x84\x01@\x84\x84\x84\x19NSMutableAttributedString\x00\x84\x84\x12NSAttributedString"
	"\x00\x84\x84\x08NSObject\x00\x85\x92\x84\x84\x84\x0fNSMutableString\x01\x84\x84\x08NSString\x01\x95\x84\x01+";

static size_t build(uint8_t *buf, const uint8_t *lenBytes, size_t nl, const char *text, size_t nt) {
	size_t n = sizeof(head) - 1;
	memcpy(buf, head, n);
	memcpy(buf + n, lenBytes, nl); n += nl;
	memcpy(buf + n, text, nt); n += nt;
	memcpy(buf + n, "\x86\x84\x02iI", 5);
	return n + 5;
}

static void test_typedstream(void) {
	static uint8_t buf[80000];
	static char big[70000];
	size_t off, len;
	memset(big, 'a', sizeof(big));

	const char *ko = "안녕하세요 [인증번호] 1234";
	uint8_t l1[] = {(uint8_t)strlen(ko)};
	size_t n = build(buf, l1, 1, ko, strlen(ko));
	assert(mcm_typedstream_text(buf, n, &off, &len) && len == strlen(ko) && !memcmp(buf + off, ko, len));

	uint8_t l2[] = {0x81, 0x2C, 0x01};
	n = build(buf, l2, 3, big, 300);
	assert(mcm_typedstream_text(buf, n, &off, &len) && len == 300 && buf[off] == 'a' && buf[off + 299] == 'a');

	uint8_t l3[] = {0x82, 0x70, 0x11, 0x01, 0x00};
	n = build(buf, l3, 5, big, 70000);
	assert(mcm_typedstream_text(buf, n, &off, &len) && len == 70000);

	// 잘린 데이터와 거짓 길이는 거절한다
	assert(!mcm_typedstream_text(NULL, 0, &off, &len));
	assert(!mcm_typedstream_text((const uint8_t *)"hello", 5, &off, &len));
	uint8_t lie[] = {0x82, 0xFF, 0xFF, 0xFF, 0xFF};
	n = build(buf, lie, 5, "x", 1);
	assert(!mcm_typedstream_text(buf, n, &off, &len));

	// 어디서 잘려도, 어떤 바이트가 깨져도 범위를 넘지 않는다 (ASan으로 확인)
	n = build(buf, l2, 3, big, 300);
	for (size_t cut = 0; cut <= n; cut++) {
		uint8_t *copy = malloc(cut ? cut : 1);
		memcpy(copy, buf, cut);
		if (mcm_typedstream_text(copy, cut, &off, &len)) assert(off + len <= cut);
		free(copy);
	}
	srand(2);
	for (int t = 0; t < 50000; t++) {
		uint8_t *copy = malloc(n);
		memcpy(copy, buf, n);
		for (int k = 0; k < 4; k++) copy[rand() % n] = (uint8_t)rand();
		if (mcm_typedstream_text(copy, n, &off, &len)) assert(off + len <= n);
		free(copy);
	}
}

int main(void) {
	test_merge();
	test_merge_random();
	test_typedstream();
	puts("core: ok");
	return 0;
}
