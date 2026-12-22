// 메시지 앱 검색 교체.
//
// 순정 검색은 Spotlight 색인에 물어보는 방식이라 메시지를 3건만 보여주고, 글자를 칠 때마다 화면이 멈춘다.
// 여기서는 sms.db를 메시지 앱 안에서 읽기 전용으로 읽어 메모리에 색인을 만들고, 보낸 사람·번호·대화방
// 이름·내용을 모두 찾는다. 읽기와 찾기는 전부 gQueue에서 하므로 메인 스레드가 멈추지 않는다.
#import <Contacts/Contacts.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/log.h>
#import <sqlite3.h>
#import <substrate.h>
#import "MCMBody.h"
#import "MCMNumbers.h"
#import "MCMSearch.h"

#define SMS_DB_PATH "/var/mobile/Library/SMS/sms.db"
#define MAX_WORDS 16
#define COLLAPSED_CHATS 3

@interface CKMessagesController : UIViewController
- (void)showConversationAndMessageForChatGUID:(NSString *)chat messageGUID:(NSString *)message animate:(BOOL)animate;
@end

@interface CKSearchViewController : UIViewController
- (void)cancelCurrentQuery;
@end

static os_log_t gLog;
static dispatch_queue_t gQueue;

#pragma mark - 색인

typedef struct {
	int64_t rowid;
	double date;
	uint32_t raw, rawLength;       // 원문 (화면 표시용)
	uint32_t folded, foldedLength; // 접은 글 (비교용)
	int32_t person, chat;          // people / chats의 번호, 없으면 -1
	bool fromMe, junk, attachment;
} Row;

@interface MCMParty : NSObject // 사람 또는 대화
@property (nonatomic, copy) NSString *guid; // 대화만
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSData *key; // 이름과 번호를 접어 이어 붙인 것
@property (nonatomic) BOOL group, junk;
@property (nonatomic) int64_t lastRow;
@property (nonatomic) double lastDate;
@end
@implementation MCMParty
@end

// 만든 뒤에는 바뀌지 않으므로 어느 스레드에서 읽어도 된다.
@interface MCMIndex : NSObject {
@public
	NSMutableData *rows, *raw, *folded;
	NSMutableArray<MCMParty *> *people, *chats;
	int64_t lastRow, count;
}
@end
@implementation MCMIndex
@end

static MCMIndex *gIndex;    // gQueue 전용
static BOOL gContactsStale; // gQueue 전용

static NSString *fold(NSString *s) {
	return [[s stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSWidthInsensitiveSearch locale:nil] precomposedStringWithCanonicalMapping];
}

static NSString *column(sqlite3_stmt *st, int i) {
	const void *bytes = sqlite3_column_text(st, i);
	int n = sqlite3_column_bytes(st, i);
	return bytes && n > 0 ? [[NSString alloc] initWithBytes:bytes length:n encoding:NSUTF8StringEncoding] : nil;
}

static BOOL each(sqlite3 *db, const char *sql, void (^block)(sqlite3_stmt *)) {
	sqlite3_stmt *st = NULL;
	int rc = sqlite3_prepare_v2(db, sql, -1, &st, NULL);
	while (rc == SQLITE_OK || rc == SQLITE_ROW) {
		rc = sqlite3_step(st);
		if (rc != SQLITE_ROW) break;
		@autoreleasepool {
			block(st);
		}
	}
	if (rc != SQLITE_DONE) os_log_error(gLog, "search query failed: %{public}s", sqlite3_errmsg(db));
	sqlite3_finalize(st);
	return rc == SQLITE_DONE;
}

// 쓸 때만 열고 바로 닫는다. 열어 둔 채 앱이 정지되면 iOS가 앱을 강제 종료할 수 있다.
static BOOL withDatabase(BOOL (^block)(sqlite3 *)) {
	sqlite3 *db = NULL;
	BOOL ok = NO;
	if (sqlite3_open_v2(SMS_DB_PATH, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, NULL) == SQLITE_OK) {
		sqlite3_busy_timeout(db, 1000);
		ok = block(db);
	} else {
		os_log_error(gLog, "cannot open sms.db: %{public}s", db ? sqlite3_errmsg(db) : "no memory");
	}
	sqlite3_close(db);
	return ok;
}

static NSString *contactKey(NSString *handle) {
	if ([handle containsString:@"@"]) return handle.lowercaseString;
	NSCharacterSet *other = [NSCharacterSet characterSetWithCharactersInString:@"+0123456789"].invertedSet;
	return domesticNumber([[handle componentsSeparatedByCharactersInSet:other] componentsJoinedByString:@""]);
}

static NSDictionary<NSString *, NSString *> *contactNames(void) {
	NSMutableDictionary *names = [NSMutableDictionary dictionary];
	CNContactFetchRequest *request = [[CNContactFetchRequest alloc] initWithKeysToFetch:@[
		CNContactPhoneNumbersKey, CNContactEmailAddressesKey, [CNContactFormatter descriptorForRequiredKeysForStyle:CNContactFormatterStyleFullName],
	]];
	[[CNContactStore new] enumerateContactsWithFetchRequest:request error:nil usingBlock:^(CNContact *contact, BOOL *stop) {
		NSString *name = [CNContactFormatter stringFromContact:contact style:CNContactFormatterStyleFullName];
		if (!name.length) return;
		for (CNLabeledValue<CNPhoneNumber *> *v in contact.phoneNumbers) names[contactKey(v.value.stringValue)] = name;
		for (CNLabeledValue<NSString *> *v in contact.emailAddresses) names[contactKey(v.value)] = name;
	}];
	return names;
}

static NSData *keyFrom(NSArray<NSString *> *parts) {
	return [fold([parts componentsJoinedByString:@"\n"]) dataUsingEncoding:NSUTF8StringEncoding];
}

static MCMParty *makePerson(NSString *handle, NSDictionary *names) {
	NSString *number = withoutSuffix(handle), *pretty = prettyNumber(number);
	MCMParty *p = [MCMParty new];
	p.title = names[contactKey(number)] ?: pretty;
	p.key = keyFrom(@[p.title, number, domesticNumber(number), pretty]);
	return p;
}

static uint32_t append(NSMutableData *blob, NSString *s, uint32_t *length) {
	uint32_t offset = (uint32_t)blob.length;
	NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
	if (d) [blob appendData:d];
	*length = (uint32_t)d.length;
	return offset;
}

static void databaseState(sqlite3 *db, int64_t *last, int64_t *count) {
	__block int64_t l = 0, c = 0;
	each(db, "SELECT max(message_id), count(*) FROM chat_message_join", ^(sqlite3_stmt *st) {
		l = sqlite3_column_int64(st, 0);
		c = sqlite3_column_int64(st, 1);
	});
	*last = l;
	*count = c;
}

static MCMIndex *buildIndex(sqlite3 *db) {
	MCMIndex *x = [MCMIndex new];
	x->rows = [NSMutableData data];
	x->raw = [NSMutableData data];
	x->folded = [NSMutableData data];
	x->people = [NSMutableArray array];
	x->chats = [NSMutableArray array];
	databaseState(db, &x->lastRow, &x->count);

	NSDictionary *names = contactNames();
	NSMutableDictionary<NSNumber *, NSNumber *> *personAt = [NSMutableDictionary dictionary], *chatAt = [NSMutableDictionary dictionary];
	BOOL ok = each(db, "SELECT ROWID, id FROM handle", ^(sqlite3_stmt *st) {
		personAt[@(sqlite3_column_int64(st, 0))] = @(x->people.count);
		[x->people addObject:makePerson(column(st, 1) ?: @"", names)];
	});
	ok = ok && each(db, "SELECT c.ROWID, c.guid, c.chat_identifier, c.display_name, c.style, c.is_filtered, "
	                    "CASE WHEN c.style = 43 THEN (SELECT group_concat(h.id, char(10)) FROM chat_handle_join j "
	                    "JOIN handle h ON h.ROWID = j.handle_id WHERE j.chat_id = c.ROWID) END FROM chat c", ^(sqlite3_stmt *st) {
		NSString *guid = column(st, 1);
		if (!guid) return;
		MCMParty *chat;
		if (sqlite3_column_int(st, 4) == 43) {
			chat = [MCMParty new];
			chat.group = YES;
			NSMutableArray *titles = [NSMutableArray array], *keys = [NSMutableArray array];
			NSString *title = column(st, 3);
			if (title.length) [keys addObject:title];
			for (NSString *handle in [column(st, 6) componentsSeparatedByString:@"\n"]) {
				MCMParty *p = makePerson(handle, names);
				[titles addObject:p.title];
				[keys addObject:p.title];
				[keys addObject:domesticNumber(withoutSuffix(handle))];
			}
			chat.title = title.length ? title : titles.count ? [titles componentsJoinedByString:@", "] : @"그룹 대화";
			chat.key = keyFrom(keys);
		} else {
			chat = makePerson(column(st, 2) ?: @"", names);
		}
		chat.guid = guid;
		chat.junk = sqlite3_column_int(st, 5) == 2;
		chatAt[@(sqlite3_column_int64(st, 0))] = @(x->chats.count);
		[x->chats addObject:chat];
	});

	__block int64_t previous = -1;
	ok = ok && each(db, "SELECT m.ROWID, m.text, CASE WHEN m.text IS NULL OR m.text = '' THEN m.attributedBody END, m.date, "
	                    "m.is_from_me, m.handle_id, j.chat_id, m.cache_has_attachments FROM message m "
	                    "JOIN chat_message_join j ON j.message_id = m.ROWID "
	                    "WHERE m.item_type = 0 AND COALESCE(m.associated_message_type, 0) = 0 "
	                    "ORDER BY m.date DESC, m.ROWID DESC", ^(sqlite3_stmt *st) {
		Row row = {.rowid = sqlite3_column_int64(st, 0)};
		NSNumber *chat = chatAt[@(sqlite3_column_int64(st, 6))];
		if (row.rowid == previous || !chat) return; // 한 메시지가 두 대화에 걸린 경우
		previous = row.rowid;

		NSString *body = MCMMessageBody(column(st, 1), sqlite3_column_blob(st, 2), sqlite3_column_bytes(st, 2));
		row.raw = append(x->raw, body, &row.rawLength);
		row.folded = append(x->folded, fold(body), &row.foldedLength);
		row.date = (double)sqlite3_column_int64(st, 3);
		if (row.date > 1e11) row.date /= 1e9; // iOS 11 이후는 나노초
		row.fromMe = sqlite3_column_int(st, 4) != 0;
		NSNumber *person = personAt[@(sqlite3_column_int64(st, 5))];
		row.person = person ? person.intValue : -1;
		row.chat = chat.intValue;
		row.attachment = sqlite3_column_int(st, 7) != 0;

		MCMParty *c = x->chats[row.chat];
		row.junk = c.junk;
		if (!c.lastRow) {
			c.lastRow = row.rowid;
			c.lastDate = row.date;
		}
		[x->rows appendBytes:&row length:sizeof(row)];
	});
	return ok ? x : nil;
}

// gQueue에서 부른다. 새 메시지나 삭제, 연락처 변경이 있을 때만 다시 만든다.
static void refreshIndex(void) {
	UIApplication *app = UIApplication.sharedApplication;
	__block UIBackgroundTaskIdentifier task = [app beginBackgroundTaskWithExpirationHandler:^{
		[app endBackgroundTask:task];
		task = UIBackgroundTaskInvalid;
	}];
	withDatabase(^BOOL(sqlite3 *db) {
		int64_t last, count;
		databaseState(db, &last, &count);
		if (gIndex && !gContactsStale && gIndex->lastRow == last && gIndex->count == count) return YES;
		CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
		MCMIndex *index = buildIndex(db);
		if (!index) return NO;
		gIndex = index;
		gContactsStale = NO;
		os_log(gLog, "indexed %lu messages in %.0f ms", (unsigned long)(index->rows.length / sizeof(Row)),
		       (CFAbsoluteTimeGetCurrent() - start) * 1000);
		return YES;
	});
	if (task != UIBackgroundTaskInvalid) [app endBackgroundTask:task];
}

static NSString *guidForRow(int64_t rowid) {
	__block NSString *guid;
	withDatabase(^BOOL(sqlite3 *db) {
		char sql[80];
		snprintf(sql, sizeof(sql), "SELECT guid FROM message WHERE ROWID = %lld", rowid);
		return each(db, sql, ^(sqlite3_stmt *st) { guid = column(st, 0); });
	});
	return guid;
}

#pragma mark - 찾기

@interface MCMResults : NSObject
@property (nonatomic, strong) MCMIndex *index;
@property (nonatomic, copy) NSArray<NSString *> *words; // 강조 표시용
@property (nonatomic, copy) NSArray<MCMParty *> *chats;
@property (nonatomic, strong) NSData *rows; // 찾은 Row의 번호(uint32_t), 최신순
@end
@implementation MCMResults
@end

static uint32_t matchMask(NSData *key, const mcm_term *terms, size_t n) {
	uint32_t mask = 0;
	for (size_t i = 0; i < n; i++)
		if (mcm_contains(key.bytes, key.length, &terms[i])) mask |= 1u << i;
	return mask;
}

// 단어가 모두 들어 있는 것을 찾는다. 단어마다 보낸 사람, 대화방, 내용 중 어디에 있어도 된다.
// 그사이 검색어가 바뀌면(current가 NO) nil을 돌려주고 그만둔다.
static MCMResults *findTerms(MCMIndex *x, const mcm_term *terms, size_t n, BOOL (^current)(void)) {
	const uint32_t all = (1u << n) - 1;
	NSMutableData *personMasks = [NSMutableData dataWithLength:(x->people.count + 1) * sizeof(uint32_t)];
	NSMutableData *chatMasks = [NSMutableData dataWithLength:(x->chats.count + 1) * sizeof(uint32_t)];
	uint32_t *pm = personMasks.mutableBytes, *cm = chatMasks.mutableBytes;
	NSUInteger i = 0;
	for (MCMParty *p in x->people) pm[i++] = matchMask(p.key, terms, n);
	i = 0;
	NSMutableArray<MCMParty *> *chats = [NSMutableArray array];
	for (MCMParty *c in x->chats) {
		cm[i] = matchMask(c.key, terms, n);
		if (cm[i++] == all && c.lastRow) [chats addObject:c];
	}
	[chats sortUsingComparator:^NSComparisonResult(MCMParty *a, MCMParty *b) {
		return a.lastDate > b.lastDate ? NSOrderedAscending : a.lastDate < b.lastDate ? NSOrderedDescending : NSOrderedSame;
	}];
	// 같은 상대와의 SMS·iMessage 대화는 메시지 앱에서 하나로 보인다
	NSMutableSet *seen = [NSMutableSet set];
	NSMutableArray *distinct = [NSMutableArray array];
	for (MCMParty *c in chats) {
		if ([seen containsObject:c.key]) continue;
		[seen addObject:c.key];
		[distinct addObject:c];
	}

	NSMutableData *found = [NSMutableData data];
	const Row *rows = x->rows.bytes;
	const char *folded = x->folded.bytes;
	uint32_t total = (uint32_t)(x->rows.length / sizeof(Row));
	for (uint32_t r = 0; r < total; r++) {
		if (r % 4096 == 0 && !current()) return nil;
		uint32_t mask = cm[rows[r].chat] | (rows[r].person >= 0 ? pm[rows[r].person] : 0);
		for (size_t t = 0; t < n && mask != all; t++)
			if (!(mask & 1u << t) && mcm_contains(folded + rows[r].folded, rows[r].foldedLength, &terms[t])) mask |= 1u << t;
		if (mask == all) [found appendBytes:&r length:sizeof(r)];
	}
	MCMResults *results = [MCMResults new];
	results.index = x;
	results.chats = distinct;
	results.rows = found;
	return results;
}

static NSArray<NSString *> *splitWords(NSString *query) {
	NSArray *parts = [query componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	parts = [parts filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]];
	return parts.count > MAX_WORDS ? [parts subarrayWithRange:NSMakeRange(0, MAX_WORDS)] : parts;
}

static MCMResults *find(MCMIndex *x, NSString *query, BOOL (^current)(void)) {
	NSArray<NSString *> *words = splitWords(query);
	if (!x || !words.count) return nil;
	NSMutableArray<NSData *> *data = [NSMutableArray array];
	mcm_term terms[MAX_WORDS] = {0};
	for (NSString *word in words) {
		NSData *d = [fold(word) dataUsingEncoding:NSUTF8StringEncoding];
		terms[data.count] = (mcm_term){d.bytes, d.length, 0, 0};
		[data addObject:d];
	}
	MCMResults *results = findTerms(x, terms, words.count, current);

	// 아무것도 없으면 마지막 글자를 아직 치는 중인 것으로 보고 다시 찾는다
	NSString *last = fold(words.lastObject);
	mcm_term *term = &terms[words.count - 1];
	if (results && !results.chats.count && !results.rows.length &&
	    mcm_partial_range([last characterAtIndex:last.length - 1], &term->lo, &term->hi)) {
		NSData *head = [[last substringToIndex:last.length - 1] dataUsingEncoding:NSUTF8StringEncoding];
		term->text = head.bytes;
		term->length = head.length;
		results = findTerms(x, terms, words.count, current);
	}
	results.words = words;
	return results;
}

#pragma mark - 결과 화면

static NSString *whenText(double date) {
	static NSDateFormatter *formatter;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		formatter = [NSDateFormatter new];
		formatter.locale = [NSLocale localeWithLocaleIdentifier:@"ko_KR"];
		formatter.calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
		formatter.dateFormat = @"yyyy-MM-dd (EEE) HH:mm";
	});
	return [formatter stringFromDate:[NSDate dateWithTimeIntervalSinceReferenceDate:date]];
}

static NSRange rangeOfWord(NSString *text, NSString *word, NSRange within) {
	return [text rangeOfString:word options:NSCaseInsensitiveSearch | NSWidthInsensitiveSearch range:within];
}

static NSAttributedString *highlighted(NSString *text, NSArray<NSString *> *words, UIFont *font, UIColor *color) {
	NSMutableAttributedString *s = [[NSMutableAttributedString alloc] initWithString:text
	                                                                      attributes:@{NSFontAttributeName: font, NSForegroundColorAttributeName: color}];
	NSDictionary *mark = @{
		NSForegroundColorAttributeName: UIColor.systemBlueColor,
		NSFontAttributeName: [UIFont systemFontOfSize:font.pointSize weight:UIFontWeightSemibold],
	};
	for (NSString *word in words) {
		NSRange rest = NSMakeRange(0, text.length), r;
		while (rest.length && (r = rangeOfWord(text, word, rest)).location != NSNotFound && r.length) {
			[s addAttributes:mark range:r];
			rest = NSMakeRange(NSMaxRange(r), text.length - NSMaxRange(r));
		}
	}
	return s;
}

// 두 줄 안에 찾은 말이 보이도록 그 앞부분부터 보여준다.
static NSString *snippet(NSString *body, NSArray<NSString *> *words) {
	NSArray *lines = [body componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
	NSString *text = [[lines filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]] componentsJoinedByString:@" "];
	NSUInteger first = NSNotFound;
	for (NSString *word in words) {
		NSRange r = rangeOfWord(text, word, NSMakeRange(0, text.length));
		if (r.location != NSNotFound) first = MIN(first, r.location);
	}
	NSUInteger start = first == NSNotFound || first < 30 ? 0 : first - 15;
	if (start) start = [text rangeOfComposedCharacterSequenceAtIndex:start].location;
	NSRange range = NSMakeRange(start, MIN(text.length - start, 160));
	if (range.length) range = [text rangeOfComposedCharacterSequencesForRange:range];
	return [start ? @"…" : @"" stringByAppendingString:[text substringWithRange:range]];
}

@interface MCMSearchCell : UITableViewCell
@property (nonatomic, strong) UILabel *title, *when, *body;
@end

@implementation MCMSearchCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)identifier {
	if (!(self = [super initWithStyle:style reuseIdentifier:identifier])) return nil;
	self.backgroundColor = UIColor.clearColor;
	_title = [UILabel new];
	_when = [UILabel new];
	_when.font = [UIFont systemFontOfSize:13];
	_when.textColor = UIColor.secondaryLabelColor;
	_when.textAlignment = NSTextAlignmentRight;
	_body = [UILabel new];
	_body.numberOfLines = 2;
	for (UIView *v in @[_title, _when, _body]) [self.contentView addSubview:v];
	return self;
}
- (void)layoutSubviews {
	[super layoutSubviews];
	CGRect b = CGRectInset(self.contentView.bounds, 16, 0);
	CGFloat whenWidth = ceil(_when.intrinsicContentSize.width);
	_when.frame = CGRectMake(CGRectGetMaxX(b) - whenWidth, 9, whenWidth, 20);
	_title.frame = CGRectMake(b.origin.x, 8, b.size.width - whenWidth - 8, 22);
	CGFloat height = [_body sizeThatFits:CGSizeMake(b.size.width, CGFLOAT_MAX)].height;
	_body.frame = CGRectMake(b.origin.x, 31, b.size.width, MIN(height, b.size.height - 35));
}
@end

@interface MCMSearchView : UIView <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, weak) UISearchController *controller;
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) UILabel *status;
@property (nonatomic, strong) MCMResults *results;
@property (nonatomic) BOOL allChats;
@end

@implementation MCMSearchView

- (instancetype)initWithFrame:(CGRect)frame {
	if (!(self = [super initWithFrame:frame])) return nil;
	self.backgroundColor = UIColor.systemBackgroundColor;
	self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

	_table = [[UITableView alloc] initWithFrame:self.bounds style:UITableViewStylePlain];
	_table.autoresizingMask = self.autoresizingMask;
	_table.dataSource = self;
	_table.delegate = self;
	_table.rowHeight = 76; // 고정 높이라서 결과가 수천 건이어도 바로 뜬다
	_table.estimatedRowHeight = 0;
	_table.sectionHeaderTopPadding = 0;
	_table.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
	_table.tableFooterView = [UIView new];
	[_table registerClass:MCMSearchCell.class forCellReuseIdentifier:@"cell"];
	[self addSubview:_table];

	_status = [UILabel new];
	_status.textColor = UIColor.secondaryLabelColor;
	_status.font = [UIFont systemFontOfSize:17];
	[self addSubview:_status];

	[NSNotificationCenter.defaultCenter addObserver:self selector:@selector(keyboardChanged:)
	                                           name:UIKeyboardWillChangeFrameNotification object:nil];
	return self;
}

- (void)keyboardChanged:(NSNotification *)note {
	if (!self.window) return;
	CGRect keyboard = [self convertRect:[note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue] fromView:nil];
	CGFloat covered = MAX(0, CGRectGetMaxY(self.bounds) - keyboard.origin.y - self.safeAreaInsets.bottom);
	_table.contentInset = UIEdgeInsetsMake(0, 0, covered, 0);
	_table.verticalScrollIndicatorInsets = _table.contentInset;
}

- (void)layoutSubviews {
	[super layoutSubviews];
	[_status sizeToFit];
	_status.center = CGPointMake(CGRectGetMidX(self.bounds), self.safeAreaInsets.top + 80);
}

- (void)show:(MCMResults *)results status:(NSString *)status {
	self.results = results;
	self.allChats = NO;
	_status.text = status;
	[self setNeedsLayout];
	[_table reloadData];
	[_table layoutIfNeeded]; // 새 길이를 먼저 반영해야 이전 결과의 스크롤 위치로 되돌아가지 않는다
	[_table setContentOffset:CGPointMake(0, -_table.adjustedContentInset.top) animated:NO];
}

- (NSInteger)shownChats {
	return self.allChats ? self.results.chats.count : MIN(self.results.chats.count, COLLAPSED_CHATS);
}

- (Row)rowAt:(NSInteger)i {
	const Row *rows = self.results.index->rows.bytes;
	return rows[((const uint32_t *)self.results.rows.bytes)[i]];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return self.results ? 2 : 0; }

- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
	return section == 0 ? [self shownChats] : (NSInteger)(self.results.rows.length / sizeof(uint32_t));
}

- (CGFloat)tableView:(UITableView *)table heightForRowAtIndexPath:(NSIndexPath *)path { return path.section == 0 ? 40 : 76; }

- (CGFloat)tableView:(UITableView *)table heightForHeaderInSection:(NSInteger)section {
	return [self tableView:table numberOfRowsInSection:section] ? 32 : 0;
}

- (UIView *)tableView:(UITableView *)table viewForHeaderInSection:(NSInteger)section {
	NSInteger count = section == 0 ? self.results.chats.count : [self tableView:table numberOfRowsInSection:1];
	if (!count) return nil;
	UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, table.bounds.size.width, 32)];
	header.backgroundColor = UIColor.secondarySystemBackgroundColor;
	UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(16, 0, 220, 32)];
	label.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
	NSString *number = [NSNumberFormatter localizedStringFromNumber:@(count) numberStyle:NSNumberFormatterDecimalStyle];
	label.text = [NSString stringWithFormat:section == 0 ? @"대화 %@개" : @"메시지 %@건", number];
	[header addSubview:label];
	if (section == 0 && [self shownChats] < count) {
		UIButton *more = [UIButton buttonWithType:UIButtonTypeSystem];
		[more setTitle:@"모두 보기" forState:UIControlStateNormal];
		more.titleLabel.font = [UIFont systemFontOfSize:15];
		more.frame = CGRectMake(header.bounds.size.width - 96, 0, 88, 32);
		more.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
		[more addTarget:self action:@selector(showAllChats) forControlEvents:UIControlEventTouchUpInside];
		[header addSubview:more];
	}
	return header;
}

- (void)showAllChats {
	self.allChats = YES;
	[_table reloadData];
}

- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
	MCMSearchCell *cell = [table dequeueReusableCellWithIdentifier:@"cell" forIndexPath:path];
	NSArray *words = self.results.words;
	MCMIndex *x = self.results.index;
	UIFont *titleFont = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
	NSString *title;
	BOOL junk;
	double date;
	if (path.section == 0) {
		MCMParty *chat = self.results.chats[path.row];
		title = chat.title;
		junk = chat.junk;
		date = chat.lastDate;
		cell.body.attributedText = nil;
	} else {
		Row row = [self rowAt:path.row];
		MCMParty *chat = x->chats[row.chat];
		NSString *sender = row.person >= 0 ? x->people[row.person].title : chat.title;
		title = row.fromMe ? [@"나 → " stringByAppendingString:chat.title]
		                   : chat.group ? [NSString stringWithFormat:@"%@ · %@", sender, chat.title] : sender;
		junk = row.junk;
		date = row.date;
		NSString *body = [[NSString alloc] initWithBytes:(const char *)x->raw.bytes + row.raw length:row.rawLength encoding:NSUTF8StringEncoding];
		if (!body.length) body = row.attachment ? @"첨부 파일" : @"내용 없음";
		cell.body.attributedText = highlighted(snippet(body, words), words, [UIFont systemFontOfSize:15], UIColor.secondaryLabelColor);
	}
	cell.title.attributedText = highlighted(title, words, titleFont, UIColor.labelColor);
	cell.when.text = junk ? [@"스팸 · " stringByAppendingString:whenText(date)] : whenText(date);
	[cell setNeedsLayout];
	return cell;
}

- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
	[table deselectRowAtIndexPath:path animated:YES];
	int64_t rowid;
	MCMParty *chat;
	if (path.section == 0) {
		chat = self.results.chats[path.row];
		rowid = chat.lastRow;
	} else {
		Row row = [self rowAt:path.row];
		chat = self.results.index->chats[row.chat];
		rowid = row.rowid;
	}
	NSString *guid = guidForRow(rowid);
	Class cls = NSClassFromString(@"CKMessagesController");
	UIViewController *vc = self.window.rootViewController;
	while (vc && ![vc isKindOfClass:cls]) vc = vc.childViewControllers.firstObject;
	if (!guid || !vc) return os_log_error(gLog, "cannot open search result");
	[self.controller.searchBar resignFirstResponder];
	[(CKMessagesController *)vc showConversationAndMessageForChatGUID:chat.guid messageGUID:guid animate:YES];
}

@end

#pragma mark - 연결

static NSUInteger gGeneration; // 메인 스레드 전용. 검색어가 바뀔 때마다 늘어난다
static _Atomic NSUInteger gCurrent;

static MCMSearchView *searchView(UIViewController *vc, BOOL create) {
	static const void *key = &key;
	MCMSearchView *view = objc_getAssociatedObject(vc, key);
	if (!view && create) {
		view = [[MCMSearchView alloc] initWithFrame:vc.view.bounds];
		objc_setAssociatedObject(vc, key, view, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	}
	return view;
}

static void (*o_update)(id, SEL, UISearchController *);
static void h_update(CKSearchViewController *self, SEL _cmd, UISearchController *controller) {
	// 대화 목록의 검색만 바꾼다. 대화 상세의 사진·링크 검색 등은 그대로 둔다.
	if (![controller.delegate isKindOfClass:NSClassFromString(@"CKConversationListCollectionViewController")] ||
	    controller.searchResultsController != self)
		return o_update(self, _cmd, controller);

	NSString *query = [controller.searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	BOOL tokens = controller.searchBar.searchTextField.tokens.count > 0; // 순정의 "사람" 토큰을 고른 상태
	NSUInteger generation = ++gGeneration;
	gCurrent = generation;

	if (!query.length || tokens) {
		searchView(self, NO).hidden = YES;
		if (tokens || !controller.isActive) return o_update(self, _cmd, controller);
		// 순정의 추천 화면(최근 상대, 링크, 사진)은 만드는 동안 화면이 멈춘다. 키보드가 올라온 뒤로 미룬다.
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 450 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
			if (gGeneration == generation) o_update(self, _cmd, controller);
		});
		return;
	}

	if ([self respondsToSelector:@selector(cancelCurrentQuery)]) [self cancelCurrentQuery];
	MCMSearchView *view = searchView(self, YES);
	view.controller = controller;
	if (view.superview != self.view) {
		view.frame = self.view.bounds;
		[self.view addSubview:view];
	}
	[self.view bringSubviewToFront:view];
	if (view.isHidden || !view.results) {
		view.hidden = NO;
		[view show:nil status:@"찾는 중…"];
	}
	dispatch_async(gQueue, ^{
		if (gCurrent != generation) return;
		if (!gIndex) refreshIndex();
		MCMResults *results = find(gIndex, query, ^BOOL { return gCurrent == generation; });
		if (gCurrent != generation) return;
		dispatch_async(dispatch_get_main_queue(), ^{
			if (gGeneration != generation) return;
			BOOL empty = !results.chats.count && !results.rows.length;
			[view show:results status:!results ? @"문자를 읽지 못했습니다" : empty ? @"결과 없음" : nil];
		});
	});
}

// 다른 경로로 순정 검색이 함께 돌아 화면이 멈추는 것을 막는다.
static void (*o_searchWithText)(id, SEL, NSString *);
static void h_searchWithText(CKSearchViewController *self, SEL _cmd, NSString *text) {
	MCMSearchView *view = searchView(self, NO);
	if (view && !view.isHidden && text.length) return;
	o_searchWithText(self, _cmd, text);
}

static void (*o_willPresent)(id, SEL, UISearchController *);
static void h_willPresent(id self, SEL _cmd, UISearchController *controller) {
	o_willPresent(self, _cmd, controller);
	dispatch_async(gQueue, ^{ refreshIndex(); });
}

void MCMInstallMessagesSearch(void) {
	gLog = os_log_create("com.iiian.mcm", "search");
	gQueue = dispatch_queue_create("com.iiian.mcm.search", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));

	Class results = NSClassFromString(@"CKSearchViewController"), list = NSClassFromString(@"CKConversationListCollectionViewController");
	SEL update = @selector(updateSearchResultsForSearchController:), present = @selector(willPresentSearchController:);
	SEL show = @selector(showConversationAndMessageForChatGUID:messageGUID:animate:), search = NSSelectorFromString(@"searchWithText:");
	if (!class_getInstanceMethod(results, update) || !class_getInstanceMethod(list, present) ||
	    !class_getInstanceMethod(NSClassFromString(@"CKMessagesController"), show)) {
		os_log_error(gLog, "Messages search has a different structure; leaving it alone");
		return;
	}
	MSHookMessageEx(results, update, (IMP)h_update, (IMP *)&o_update);
	MSHookMessageEx(list, present, (IMP)h_willPresent, (IMP *)&o_willPresent);
	if (class_getInstanceMethod(results, search)) MSHookMessageEx(results, search, (IMP)h_searchWithText, (IMP *)&o_searchWithText);

	NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
	[center addObserverForName:CNContactStoreDidChangeNotification object:nil queue:nil usingBlock:^(id _) {
		dispatch_async(gQueue, ^{ gContactsStale = YES; });
	}];
	// 처음 검색할 때 기다리지 않도록 앱이 켜지고 조금 뒤에 미리 만들어 둔다
	__block id token = [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(id _) {
		[NSNotificationCenter.defaultCenter removeObserver:token];
		token = nil;
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), gQueue, ^{ if (!gIndex) refreshIndex(); });
	}];
}
