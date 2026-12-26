// sms.db 조회문. tests/test_query.py가 이 파일의 문자열을 그대로 꺼내 검증한다.
#pragma once

// 문자가 바뀌었는지 비교하는 값. 읽음 표시처럼 목록과 상관없는 변경에는 달라지지 않는다.
#define MCM_STATE_QUERY \
	"SELECT COALESCE(max(message_id), 0) || '|' || count(*) || '|' || (SELECT count(*) FROM chat WHERE is_filtered = 2) " \
	"FROM chat_message_join"

// chat_message_join과 INNER JOIN이므로 "최근 삭제된 항목"의 문자는 나오지 않는다.
// item_type != 0: 그룹 이름 변경 등 시스템 항목 / associated_message_type != 0: 탭백
// chat.style 43 = 그룹 대화
// chat.is_filtered: 0 일반, 1 알 수 없는 발신자(택배·카드 문자 등), 2 정크
// ?1 = 최대 개수, ?2 = 1이면 정크만, 0이면 정크를 뺀 나머지
#define MCM_QUERY \
	"SELECT m.guid, m.text, m.attributedBody, m.date, m.is_from_me, " \
	"m.cache_has_attachments, h.id, c.ROWID, c.chat_identifier, c.style, c.display_name, " \
	"CASE WHEN c.style = 43 THEN (SELECT group_concat(h2.id, char(10)) " \
	"FROM chat_handle_join chj JOIN handle h2 ON h2.ROWID = chj.handle_id " \
	"WHERE chj.chat_id = c.ROWID) END " \
	"FROM message m " \
	"JOIN chat_message_join cmj ON cmj.message_id = m.ROWID " \
	"JOIN chat c ON c.ROWID = cmj.chat_id " \
	"LEFT JOIN handle h ON h.ROWID = m.handle_id " \
	"WHERE m.item_type = 0 AND COALESCE(m.associated_message_type, 0) = 0 " \
	"AND (COALESCE(c.is_filtered, 0) = 2) = ?2 " \
	"ORDER BY m.date DESC, m.ROWID DESC LIMIT ?1"
