// message.attributedBody(typedstream)에서 본문 문자열만 꺼낸다.
// iOS 16은 text 열이 비어 있고 attributedBody에만 본문이 있는 문자가 있다.
// 외부에서 온 데이터이므로 언아카이브하지 않고, 범위를 검사하며 문자열 위치만 찾는다.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

static inline bool mcm_typedstream_text(const uint8_t *p, size_t n, size_t *off, size_t *len) {
	static const char marker[] = "NSString";
	const size_t m = sizeof(marker) - 1;
	if (!p || n < m) return false;
	size_t i = 0;
	for (; i + m <= n; i++)
		if (memcmp(p + i, marker, m) == 0) break;
	if (i + m > n) return false;
	i += m;

	// 클래스 정보 몇 바이트 뒤의 '+'(바이트 문자열 타입)가 본문 시작 표시
	size_t limit = i + 12 < n ? i + 12 : n;
	while (i < limit && p[i] != 0x2B) i++;
	if (i >= limit) return false;
	i++;

	if (i >= n) return false;
	uint8_t tag = p[i++];
	size_t length;
	if (tag == 0x81) {
		if (n - i < 2) return false;
		length = (size_t)p[i] | (size_t)p[i + 1] << 8;
		i += 2;
	} else if (tag == 0x82) {
		if (n - i < 4) return false;
		length = (size_t)p[i] | (size_t)p[i + 1] << 8 | (size_t)p[i + 2] << 16 | (size_t)p[i + 3] << 24;
		i += 4;
	} else if (tag < 0x80) {
		length = tag;
	} else {
		return false;
	}
	if (length > n - i) return false;
	*off = i;
	*len = length;
	return true;
}
