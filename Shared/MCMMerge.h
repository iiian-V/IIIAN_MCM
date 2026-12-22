// 통화 목록과 문자 목록을 시간순으로 합친다.
// 통화 순서는 전화 앱이 준 그대로 두고, 사이사이에 문자를 끼운다.
// 같은 대화의 문자가 연달아 있으면 통화의 "(3)"처럼 한 줄로 묶는다.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct { double date; int64_t chat; } mcm_msg;
typedef struct {
	bool isCall;
	size_t first; // 통화면 통화 인덱스, 문자면 묶음에서 가장 최신 문자의 인덱스
	size_t count; // 묶인 문자 수 (통화는 1)
} mcm_row;

// msgs는 최신순이어야 한다. out에는 nc + nm칸이 필요하다. 만든 줄 수를 돌려준다.
static inline size_t mcm_merge(const double *calls, size_t nc, const mcm_msg *msgs, size_t nm, mcm_row *out) {
	size_t c = 0, m = 0, r = 0;
	while (c < nc || m < nm) {
		if (m < nm && (c >= nc || msgs[m].date > calls[c])) {
			if (r > 0 && !out[r - 1].isCall && msgs[out[r - 1].first].chat == msgs[m].chat)
				out[r - 1].count++;
			else
				out[r++] = (mcm_row){false, m, 1};
			m++;
		} else {
			out[r++] = (mcm_row){true, c, 1};
			c++;
		}
	}
	return r;
}
