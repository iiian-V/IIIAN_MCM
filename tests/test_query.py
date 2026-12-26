"""Shared/MCMQuery.h의 SQL을 sms.db와 같은 모양의 임시 DB에서 검증한다."""
import pathlib
import re
import sqlite3

root = pathlib.Path(__file__).resolve().parent.parent
header = (root / 'Shared/MCMQuery.h').read_text(encoding='utf-8')
query = ''.join(re.findall(r'"((?:[^"\\]|\\.)*)"', header.split('#define MCM_QUERY', 1)[1]))

db = sqlite3.connect(':memory:')
db.executescript('''
CREATE TABLE message (ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, attributedBody BLOB, date INTEGER,
  is_from_me INTEGER, cache_has_attachments INTEGER, handle_id INTEGER, item_type INTEGER, associated_message_type INTEGER);
CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT);
CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, chat_identifier TEXT, style INTEGER, display_name TEXT, is_filtered INTEGER);
CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER);
CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER);
INSERT INTO handle VALUES (1,'+821011112222'),(2,'+821033334444'),(3,'15881588'),(4,'15990000(filtered)');
INSERT INTO chat VALUES (1,'+821011112222',45,'',0),(2,'chat99',43,'가족',NULL),(3,'15881588',45,NULL,1),
  (4,'15990000(filtered)',45,NULL,2);
INSERT INTO chat_handle_join VALUES (1,1),(2,1),(2,2),(3,3);
''')
rows = [
    # guid, text, body, date, me, att, handle, item, assoc, chat
    ('in', '안녕', None, 100, 0, 0, 1, 0, 0, 1),
    ('out', '응', None, 200, 1, 0, 0, 0, None, 1),
    ('group-in', 'g', None, 300, 0, 0, 2, 0, 0, 2),
    ('group-out', None, b'x', 400, 1, 1, 0, 0, 0, 2),
    ('rename', None, None, 500, 0, 0, 1, 2, 0, 2),
    ('tapback', '좋아요', None, 600, 0, 0, 1, 0, 2001, 1),
    ('deleted', '삭제됨', None, 700, 0, 0, 1, 0, 0, None),
    ('short', '[Web발신]', None, 800, 0, 0, 3, 0, 0, 3),   # 알 수 없는 발신자: 보인다
    ('junk', '광고', None, 900, 0, 0, 4, 0, 0, 4),          # 정크: 따로 조회한다
]
for i, (*m, chat) in enumerate(rows, 1):
    db.execute('INSERT INTO message VALUES (?,?,?,?,?,?,?,?,?,?)', (i, *m))
    if chat:
        db.execute('INSERT INTO chat_message_join VALUES (?,?)', (chat, i))

got = db.execute(query, (100, 0)).fetchall()
assert [r[0] for r in got] == ['short', 'group-out', 'group-in', 'out', 'in'], got
by = {r[0]: r for r in got}
assert by['out'][6] is None and by['out'][8] == '+821011112222'       # 보낸 문자: 상대는 chat_identifier
assert by['in'][6] == '+821011112222' and by['in'][11] is None
assert by['group-in'][6] == '+821033334444' and by['group-in'][10] == '가족'
assert sorted(by['group-out'][11].split('\n')) == ['+821011112222', '+821033334444']
assert len(got[0]) == 12
assert [r[0] for r in db.execute(query, (2, 0))] == ['short', 'group-out']
assert [r[0] for r in db.execute(query, (100, 1))] == ['junk']
state_query = ''.join(re.findall(r'"((?:[^"\\]|\\.)*)"', header.split('#define MCM_STATE_QUERY', 1)[1].split('\n\n', 1)[0]))
def state():
    return db.execute(state_query).fetchone()[0]
before = state()
assert before == '9|8|1', before
db.execute("UPDATE message SET text = '읽음' WHERE ROWID = 1")
assert state() == before                                  # 목록과 상관없는 변경
db.execute("INSERT INTO chat_message_join VALUES (1, 10)")
assert state() != before; before = state()                # 새 문자
db.execute("UPDATE chat SET is_filtered = 2 WHERE ROWID = 3")
assert state() != before; before = state()                # 스팸으로 분류
db.execute("DELETE FROM chat_message_join WHERE message_id = 1")
assert state() != before                                  # 삭제
print('query: ok')
