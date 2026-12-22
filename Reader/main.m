// iiian-mcm-reader: sms.db를 읽기 전용으로 읽어 전화 앱에만 넘기는 데몬.
// - launchd가 요청이 있을 때만 띄우고, 한동안 요청이 없으면 스스로 끝난다.
// - 문자 내용은 파일이나 로그에 남기지 않는다.
#import <Foundation/Foundation.h>
#import <mach/message.h>
#import <objc/message.h>
#import <os/log.h>
#import <sqlite3.h>
#import "MCMProtocol.h"
#import "MCMQuery.h"
#import "MCMTypedStream.h"

#define SMS_DB_PATH "/var/mobile/Library/SMS/sms.db"
#define PHONE_APP_PATH "/Applications/MobilePhone.app/MobilePhone"
#define MAX_LIMIT 5000
#define MAX_BODY 2000
#define IDLE_SECONDS 60

extern int proc_pidpath_audittoken(audit_token_t *token, void *buffer, uint32_t size);

@interface NSXPCConnection (MCMPrivate)
@property (readonly) audit_token_t auditToken;
@end

static os_log_t gLog;
static dispatch_source_t gIdleTimer;

static void touchIdleTimer(void) {
	dispatch_source_set_timer(gIdleTimer, dispatch_time(DISPATCH_TIME_NOW, IDLE_SECONDS * NSEC_PER_SEC),
	                          DISPATCH_TIME_FOREVER, NSEC_PER_SEC);
}

static NSString *columnString(sqlite3_stmt *st, int col) {
	const void *bytes = sqlite3_column_text(st, col);
	int len = sqlite3_column_bytes(st, col);
	if (!bytes || len <= 0) return nil;
	return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
}

static NSString *cleanBody(NSString *s) {
	// U+FFFC는 첨부가 있던 자리 표시 문자
	s = [s stringByReplacingOccurrencesOfString:@"\uFFFC" withString:@""];
	s = [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	if (s.length > MAX_BODY) {
		NSRange r = [s rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, MAX_BODY)];
		s = [[s substringWithRange:r] stringByAppendingString:@"…"];
	}
	return s;
}

static NSString *messageBody(sqlite3_stmt *st) {
	NSString *body = cleanBody(columnString(st, 1));
	if (!body.length) {
		const uint8_t *blob = sqlite3_column_blob(st, 2);
		int n = sqlite3_column_bytes(st, 2);
		size_t off, len;
		if (blob && n > 0 && mcm_typedstream_text(blob, (size_t)n, &off, &len))
			body = cleanBody([[NSString alloc] initWithBytes:blob + off length:len encoding:NSUTF8StringEncoding]);
	}
	if (body.length) return body;
	return sqlite3_column_int(st, 5) ? @"첨부 파일" : @"내용 없음";
}

static int appendMessages(sqlite3 *db, NSInteger limit, BOOL junk, NSMutableArray *result) {
	sqlite3_stmt *st = NULL;
	int rc = sqlite3_prepare_v2(db, MCM_QUERY, -1, &st, NULL);
	if (rc != SQLITE_OK) return rc;
	sqlite3_bind_int64(st, 1, limit);
	sqlite3_bind_int(st, 2, junk);
	NSMutableSet *seen = [NSMutableSet set];
	while ((rc = sqlite3_step(st)) == SQLITE_ROW) {
		@autoreleasepool {
			NSString *guid = columnString(st, 0);
			BOOL group = sqlite3_column_int(st, 9) == 43;
			NSArray *people = group ? [columnString(st, 11) componentsSeparatedByString:@"\n"] : nil;
			// 받은 문자는 보낸 사람, 보낸 문자는 대화 상대(그룹이면 첫 참가자)
			NSString *handle = columnString(st, 6);
			if (!handle.length) handle = group ? people.firstObject : columnString(st, 8);
			if (!guid || !handle.length || [seen containsObject:guid]) continue;
			[seen addObject:guid];

			// iOS 11 이후는 나노초, 옛 레코드는 초 단위 (둘 다 2001년 기준)
			double when = (double)sqlite3_column_int64(st, 3);
			if (when > 1e11) when /= 1e9;

			NSMutableDictionary *d = [@{
				kMCMGuid: guid,
				kMCMChat: @(sqlite3_column_int64(st, 7)),
				kMCMHandle: handle,
				kMCMFromMe: @(sqlite3_column_int(st, 4) != 0),
				kMCMBody: messageBody(st),
				kMCMDate: [NSDate dateWithTimeIntervalSinceReferenceDate:when],
				kMCMJunk: @(junk),
			} mutableCopy];
			if (people.count) d[kMCMParticipants] = people;
			if (group) d[kMCMGroupName] = columnString(st, 10);
			[result addObject:d];
		}
	}
	sqlite3_finalize(st);
	return rc;
}

static NSArray *readMessages(NSInteger limit, NSString **error) {
	sqlite3 *db = NULL;
	NSMutableArray *result = [NSMutableArray array];

	int rc = sqlite3_open_v2(SMS_DB_PATH, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, NULL);
	if (rc == SQLITE_OK) {
		sqlite3_busy_timeout(db, 2000);
		sqlite3_exec(db, "PRAGMA query_only = 1", NULL, NULL, NULL);
		rc = appendMessages(db, limit, NO, result);
		if (rc == SQLITE_DONE) rc = appendMessages(db, limit, YES, result);
	}
	if (rc != SQLITE_DONE) {
		*error = [NSString stringWithFormat:@"sms.db 읽기 실패 (%d: %s)", db ? sqlite3_extended_errcode(db) : rc,
		                                    db ? sqlite3_errmsg(db) : sqlite3_errstr(rc)];
		result = nil;
	}
	sqlite3_close(db);
	return result;
}

@interface MCMReader : NSObject <MCMReaderProtocol, NSXPCListenerDelegate>
@end

@implementation MCMReader

// 문자는 민감하므로 순정 전화 앱 외에는 모두 거절한다.
// /Applications는 봉인된 시스템 볼륨이라 다른 앱이 이 경로를 쓸 수 없다.
- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)connection {
	audit_token_t token = connection.auditToken;
	char path[4096] = {0};
	if (proc_pidpath_audittoken(&token, path, sizeof(path)) <= 0 || strcmp(path, PHONE_APP_PATH) != 0) {
		os_log_error(gLog, "rejected client %{public}s", path);
		return NO;
	}
	connection.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(MCMReaderProtocol)];
	connection.exportedObject = self;
	[connection resume];
	return YES;
}

- (void)fetchRecentMessagesWithLimit:(NSInteger)limit reply:(void (^)(NSData *, NSString *))reply {
	touchIdleTimer();
	NSString *error = nil;
	NSArray *messages = readMessages(MAX(1, MIN(limit, MAX_LIMIT)), &error);
	NSData *data = nil;
	if (messages) {
		NSError *e = nil;
		data = [NSPropertyListSerialization dataWithPropertyList:messages
		                                                  format:NSPropertyListBinaryFormat_v1_0
		                                                 options:0
		                                                   error:&e];
		if (!data) error = e.localizedDescription ?: @"직렬화 실패";
	}
	if (error) os_log_error(gLog, "%{public}@", error);
	else os_log(gLog, "returned %lu messages", (unsigned long)messages.count);
	reply(data, error);
}

@end

int main(void) {
	@autoreleasepool {
		gLog = os_log_create("com.iiian.mcm", "reader");
		gIdleTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
		dispatch_source_set_event_handler(gIdleTimer, ^{ exit(0); });
		touchIdleTimer();
		dispatch_resume(gIdleTimer);

		// iOS SDK에는 공개돼 있지 않지만 Foundation에 들어 있는 초기화 메서드
		SEL init = NSSelectorFromString(@"initWithMachServiceName:");
		NSXPCListener *listener =
			((NSXPCListener * (*)(id, SEL, NSString *)) objc_msgSend)([NSXPCListener alloc], init, MCM_SERVICE_NAME);
		static MCMReader *reader;
		reader = [MCMReader new];
		listener.delegate = reader;
		[listener resume];
		dispatch_main();
	}
}
