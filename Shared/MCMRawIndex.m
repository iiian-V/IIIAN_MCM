#import "MCMRawIndex.h"
#import <sqlite3.h>
#import "MCMBody.h"

#define SMS_DB_PATH "/var/mobile/Library/SMS/sms.db"

static NSString *column(sqlite3_stmt *st, int i) {
	const void *bytes = sqlite3_column_text(st, i);
	int n = sqlite3_column_bytes(st, i);
	return bytes && n > 0 ? [[NSString alloc] initWithBytes:bytes length:n encoding:NSUTF8StringEncoding] : nil;
}

static BOOL each(sqlite3 *db, const char *sql, void (^block)(sqlite3_stmt *)) {
	sqlite3_stmt *st = NULL;
	int rc = sqlite3_prepare_v2(db, sql, -1, &st, NULL);
	if (rc == SQLITE_OK) {
		while ((rc = sqlite3_step(st)) == SQLITE_ROW) {
			@autoreleasepool {
				block(st);
			}
		}
	}
	sqlite3_finalize(st);
	return rc == SQLITE_DONE;
}

// 쓸 때만 열고 바로 닫는다. 열어 둔 채 앱이 정지되면 iOS가 앱을 강제 종료할 수 있다.
static NSString *withDatabase(BOOL (^block)(sqlite3 *)) {
	sqlite3 *db = NULL;
	NSString *error = nil;
	int rc = sqlite3_open_v2(SMS_DB_PATH, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, NULL);
	if (rc == SQLITE_OK) sqlite3_busy_timeout(db, 1000);
	if (rc != SQLITE_OK || !block(db))
		error = [NSString stringWithFormat:@"sms.db 읽기 실패 (%s)", db ? sqlite3_errmsg(db) : sqlite3_errstr(rc)];
	sqlite3_close(db);
	return error;
}

@implementation MCMRawIndex

+ (instancetype)readIfChangedFrom:(int64_t)lastRow count:(int64_t)count unchanged:(BOOL *)unchanged error:(NSString **)error {
	MCMRawIndex *x = [MCMRawIndex new];
	__block BOOL same = NO;
	NSString *failure = withDatabase(^BOOL(sqlite3 *db) {
		BOOL ok = each(db, "SELECT max(message_id), count(*) FROM chat_message_join", ^(sqlite3_stmt *st) {
			x.lastRow = sqlite3_column_int64(st, 0);
			x.count = sqlite3_column_int64(st, 1);
		});
		same = ok && x.lastRow == lastRow && x.count == count;
		return ok && (same || [x readFrom:db]);
	});
	*unchanged = same;
	*error = failure;
	return failure || same ? nil : x;
}

- (BOOL)readFrom:(sqlite3 *)db {
	NSMutableArray *people = [NSMutableArray array], *chats = [NSMutableArray array];
	NSMutableDictionary<NSNumber *, NSNumber *> *personAt = [NSMutableDictionary dictionary], *chatAt = [NSMutableDictionary dictionary];
	NSMutableData *rows = [NSMutableData data], *text = [NSMutableData data];

	BOOL ok = each(db, "SELECT ROWID, id FROM handle", ^(sqlite3_stmt *st) {
		personAt[@(sqlite3_column_int64(st, 0))] = @(people.count);
		[people addObject:column(st, 1) ?: @""];
	});
	ok = ok && each(db, "SELECT c.ROWID, c.guid, c.chat_identifier, c.display_name, c.style, c.is_filtered, "
	                    "CASE WHEN c.style = 43 THEN (SELECT group_concat(h.id, char(10)) FROM chat_handle_join j "
	                    "JOIN handle h ON h.ROWID = j.handle_id WHERE j.chat_id = c.ROWID) END FROM chat c", ^(sqlite3_stmt *st) {
		NSString *guid = column(st, 1);
		if (!guid) return;
		BOOL group = sqlite3_column_int(st, 4) == 43;
		NSMutableDictionary *chat = [@{kMCMChatGuid: guid, kMCMChatGroup: @(group), kMCMChatJunk: @(sqlite3_column_int(st, 5) == 2)} mutableCopy];
		if (group) {
			chat[kMCMChatName] = column(st, 3);
			chat[kMCMChatPeople] = [column(st, 6) componentsSeparatedByString:@"\n"];
		} else {
			chat[kMCMChatHandle] = column(st, 2) ?: @"";
		}
		chatAt[@(sqlite3_column_int64(st, 0))] = @(chats.count);
		[chats addObject:chat];
	});

	__block int64_t previous = -1;
	ok = ok && each(db, "SELECT m.ROWID, m.text, CASE WHEN m.text IS NULL OR m.text = '' THEN m.attributedBody END, m.date, "
	                    "m.is_from_me, m.handle_id, j.chat_id, m.cache_has_attachments FROM message m "
	                    "JOIN chat_message_join j ON j.message_id = m.ROWID "
	                    "WHERE m.item_type = 0 AND COALESCE(m.associated_message_type, 0) = 0 "
	                    "ORDER BY m.date DESC, m.ROWID DESC", ^(sqlite3_stmt *st) {
		MCMRow row = {.rowid = sqlite3_column_int64(st, 0)};
		NSNumber *chat = chatAt[@(sqlite3_column_int64(st, 6))];
		if (row.rowid == previous || !chat) return; // 한 메시지가 두 대화에 걸린 경우
		previous = row.rowid;

		NSString *body = MCMMessageBody(column(st, 1), sqlite3_column_blob(st, 2), sqlite3_column_bytes(st, 2));
		NSData *bytes = [body dataUsingEncoding:NSUTF8StringEncoding];
		row.raw = (uint32_t)text.length;
		row.rawLength = (uint32_t)bytes.length;
		if (bytes) [text appendData:bytes];
		row.date = (double)sqlite3_column_int64(st, 3);
		if (row.date > 1e11) row.date /= 1e9; // iOS 11 이후는 나노초
		row.fromMe = sqlite3_column_int(st, 4) != 0;
		NSNumber *person = personAt[@(sqlite3_column_int64(st, 5))];
		row.person = person ? person.intValue : -1;
		row.chat = chat.intValue;
		row.attachment = sqlite3_column_int(st, 7) != 0;
		[rows appendBytes:&row length:sizeof(row)];
	});
	self.people = people;
	self.chats = chats;
	self.rows = rows;
	self.text = text;
	return ok;
}

+ (NSString *)guidForMessage:(int64_t)rowid {
	__block NSString *guid;
	withDatabase(^BOOL(sqlite3 *db) {
		char sql[80];
		snprintf(sql, sizeof(sql), "SELECT guid FROM message WHERE ROWID = %lld", rowid);
		return each(db, sql, ^(sqlite3_stmt *st) { guid = column(st, 0); });
	});
	return guid;
}

- (NSData *)header {
	NSDictionary *d = @{@"people": self.people, @"chats": self.chats, @"last": @(self.lastRow), @"count": @(self.count)};
	return [NSPropertyListSerialization dataWithPropertyList:d format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
}

+ (instancetype)indexWithHeader:(NSData *)header rows:(NSData *)rows text:(NSData *)text {
	NSDictionary *d = header ? [NSPropertyListSerialization propertyListWithData:header options:0 format:NULL error:nil] : nil;
	if (![d isKindOfClass:NSDictionary.class] || !rows || !text || rows.length % sizeof(MCMRow)) return nil;
	MCMRawIndex *x = [self new];
	x.people = d[@"people"];
	x.chats = d[@"chats"];
	x.lastRow = [d[@"last"] longLongValue];
	x.count = [d[@"count"] longLongValue];
	x.rows = rows;
	x.text = text;
	const MCMRow *row = rows.bytes, *end = row + rows.length / sizeof(MCMRow);
	for (; row < end; row++) // 번호가 어긋난 자료로 범위를 넘어 읽지 않게 확인한다
		if (row->chat < 0 || row->chat >= (int32_t)x.chats.count || row->person >= (int32_t)x.people.count ||
		    (uint64_t)row->raw + row->rawLength > text.length)
			return nil;
	return x;
}

@end
