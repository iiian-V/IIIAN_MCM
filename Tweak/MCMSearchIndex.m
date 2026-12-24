#import "MCMSearchIndex.h"
#import <Contacts/Contacts.h>
#import <os/log.h>
#import "MCMNumbers.h"

#define MAX_WORDS 16

@implementation MCMParty
@end
@implementation MCMIndex
@end
@implementation MCMResults
@end

typedef struct { uint32_t offset, length; } Span;

static os_log_t gLog;
static dispatch_queue_t gQueue;
static MCMLoader gLoader;
static MCMIndex *gIndex;              // gQueue 전용
static BOOL gContactsStale;           // gQueue 전용
static NSString *gError;              // gQueue 전용
static _Atomic NSUInteger gGeneration; // 메인 스레드에서만 늘린다

static NSString *fold(NSString *s) {
	return [[s stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSWidthInsensitiveSearch locale:nil] precomposedStringWithCanonicalMapping];
}

NSData *MCMPartyKey(NSArray<NSString *> *parts) {
	return [fold([parts componentsJoinedByString:@"\n"]) dataUsingEncoding:NSUTF8StringEncoding];
}

#pragma mark - 색인

static NSString *contactKey(NSString *handle) {
	if ([handle containsString:@"@"]) return handle.lowercaseString;
	NSCharacterSet *other = [NSCharacterSet characterSetWithCharactersInString:@"+0123456789"].invertedSet;
	return domesticNumber([[handle componentsSeparatedByCharactersInSet:other] componentsJoinedByString:@""]);
}

// 번호·이메일 → 이름. labels가 YES면 이름 뒤에 "휴대전화" 같은 구분도 붙인다(바뀌었는지 비교할 때만 쓴다).
static NSDictionary<NSString *, NSString *> *contactNames(BOOL labels) {
	NSMutableDictionary *names = [NSMutableDictionary dictionary];
	CNContactFetchRequest *request = [[CNContactFetchRequest alloc] initWithKeysToFetch:@[
		CNContactPhoneNumbersKey, CNContactEmailAddressesKey, [CNContactFormatter descriptorForRequiredKeysForStyle:CNContactFormatterStyleFullName],
	]];
	[[CNContactStore new] enumerateContactsWithFetchRequest:request error:nil usingBlock:^(CNContact *contact, BOOL *stop) {
		NSString *name = [CNContactFormatter stringFromContact:contact style:CNContactFormatterStyleFullName];
		if (!name.length) return;
		for (CNLabeledValue<CNPhoneNumber *> *v in contact.phoneNumbers) names[contactKey(v.value.stringValue)] = labels ? [NSString stringWithFormat:@"%@\n%@", name, v.label] : name;
		for (CNLabeledValue<NSString *> *v in contact.emailAddresses) names[contactKey(v.value)] = name;
	}];
	return names;
}

// 연락처 변경 알림은 전화 앱을 쓰는 동안 몇 초마다 온다. 무언가가 연락처 저장소에 계속 기록하지만 이름과 번호는 그대로다.
// 그때마다 목록과 색인을 다시 만들면 화면이 멈추므로 내용을 비교한다.
void MCMObserveContacts(void (^changed)(void)) {
	static dispatch_queue_t queue;
	static NSMutableArray *observers; // queue 전용
	static NSDictionary *last;             // queue 전용
	static _Atomic BOOL waiting;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		queue = dispatch_queue_create("com.iiian.mcm.contacts", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
		observers = [NSMutableArray array];
		void (^compare)(void) = ^{
			waiting = NO;
			NSDictionary *now = contactNames(YES);
			BOOL same = !last || [now isEqualToDictionary:last];
			last = now;
			if (same) return;
			for (void (^observer)(void) in observers) observer();
		};
		// 앱이 켜지는 동안에는 방해하지 않는다. 그 전에 바뀐 연락처는 이름을 처음 찾을 때 이미 반영된다.
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), queue, compare);
		[NSNotificationCenter.defaultCenter addObserverForName:CNContactStoreDidChangeNotification object:nil queue:nil usingBlock:^(id _) {
			if (waiting) return; // 연달아 오는 알림은 한 번만 비교한다
			waiting = YES;
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), queue, compare);
		}];
	});
	dispatch_async(queue, ^{ [observers addObject:[changed copy]]; });
}

static MCMParty *makePerson(NSString *handle, NSDictionary *names) {
	NSString *number = withoutSuffix(handle), *pretty = prettyNumber(number);
	MCMParty *p = [MCMParty new];
	p.title = names[contactKey(number)] ?: pretty;
	p.key = MCMPartyKey(@[p.title, number, domesticNumber(number), pretty]);
	return p;
}

static MCMParty *makeChat(NSDictionary *d, NSDictionary *names) {
	MCMParty *chat;
	if ([d[kMCMChatGroup] boolValue]) {
		chat = [MCMParty new];
		chat.group = YES;
		NSMutableArray *titles = [NSMutableArray array], *keys = [NSMutableArray array];
		NSString *title = d[kMCMChatName];
		if (title.length) [keys addObject:title];
		for (NSString *handle in d[kMCMChatPeople]) {
			MCMParty *p = makePerson(handle, names);
			[titles addObject:p.title];
			[keys addObject:p.title];
			[keys addObject:domesticNumber(withoutSuffix(handle))];
		}
		chat.title = title.length ? title : titles.count ? [titles componentsJoinedByString:@", "] : @"그룹 대화";
		chat.key = MCMPartyKey(keys);
	} else {
		chat = makePerson(d[kMCMChatHandle], names);
	}
	chat.guid = d[kMCMChatGuid];
	chat.junk = [d[kMCMChatJunk] boolValue];
	return chat;
}

static MCMIndex *makeIndex(MCMRawIndex *raw) {
	MCMIndex *x = [MCMIndex new];
	x.raw = raw;
	NSDictionary *names = contactNames(NO);
	NSMutableArray *people = [NSMutableArray array], *chats = [NSMutableArray array];
	for (NSString *handle in raw.people) [people addObject:makePerson(handle, names)];
	for (NSDictionary *d in raw.chats) [chats addObject:makeChat(d, names)];
	x.people = people;
	x.chats = chats;

	const MCMRow *rows = raw.rows.bytes;
	const char *text = raw.text.bytes;
	NSUInteger total = raw.rows.length / sizeof(MCMRow);
	NSMutableData *spans = [NSMutableData dataWithCapacity:total * sizeof(Span)], *folded = [NSMutableData dataWithCapacity:raw.text.length];
	for (NSUInteger i = 0; i < total; i++) {
		@autoreleasepool {
			NSString *body = [[NSString alloc] initWithBytes:text + rows[i].raw length:rows[i].rawLength encoding:NSUTF8StringEncoding];
			NSData *d = [fold(body) dataUsingEncoding:NSUTF8StringEncoding];
			Span span = {(uint32_t)folded.length, (uint32_t)d.length};
			if (d) [folded appendData:d];
			[spans appendBytes:&span length:sizeof(span)];
			MCMParty *chat = chats[rows[i].chat];
			if (!chat.lastRow) {
				chat.lastRow = rows[i].rowid;
				chat.lastDate = rows[i].date;
			}
		}
	}
	x.spans = spans;
	x.folded = folded;
	return x;
}

static void refresh(void) {
	UIApplication *app = UIApplication.sharedApplication;
	__block UIBackgroundTaskIdentifier task = [app beginBackgroundTaskWithExpirationHandler:^{
		[app endBackgroundTask:task];
		task = UIBackgroundTaskInvalid;
	}];
	CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
	BOOL unchanged = NO, known = gIndex && !gContactsStale;
	NSString *error = nil;
	MCMRawIndex *raw = gLoader(known ? gIndex.raw.lastRow : -1, known ? gIndex.raw.count : -1, &unchanged, &error);
	gError = error;
	if (raw) {
		gIndex = makeIndex(raw);
		gContactsStale = NO;
		os_log(gLog, "indexed %lu messages in %.0f ms", (unsigned long)(raw.rows.length / sizeof(MCMRow)), (CFAbsoluteTimeGetCurrent() - start) * 1000);
	} else if (!unchanged) {
		os_log_error(gLog, "index failed: %{public}@", error);
	}
	if (task != UIBackgroundTaskInvalid) [app endBackgroundTask:task];
}

#pragma mark - 찾기

static uint32_t matchMask(NSData *key, const mcm_term *terms, size_t n) {
	uint32_t mask = 0;
	for (size_t i = 0; i < n; i++)
		if (mcm_contains(key.bytes, key.length, &terms[i])) mask |= 1u << i;
	return mask;
}

// 단어가 모두 들어 있는 것을 찾는다. 단어마다 보낸 사람, 대화방, 내용 중 어디에 있어도 된다.
// 그사이 검색어가 바뀌면 nil을 돌려주고 그만둔다.
static MCMResults *findTerms(MCMIndex *x, NSArray<MCMParty *> *calls, MCMTexts texts, const mcm_term *terms, size_t n, NSUInteger generation) {
	const uint32_t all = (1u << n) - 1;
	MCMResults *results = [MCMResults new];
	results.index = x;
	results.calls = [calls filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(MCMParty *c, id _) {
		return matchMask(c.key, terms, n) == all;
	}]];
	if (!x || texts == MCMTextsNone) return results;

	NSMutableData *personMasks = [NSMutableData dataWithLength:(x.people.count + 1) * sizeof(uint32_t)];
	NSMutableData *chatMasks = [NSMutableData dataWithLength:(x.chats.count + 1) * sizeof(uint32_t)];
	NSMutableData *skippedChats = [NSMutableData dataWithLength:x.chats.count + 1]; // 범위 밖이면 1
	uint8_t *skip = skippedChats.mutableBytes;
	uint32_t *pm = personMasks.mutableBytes, *cm = chatMasks.mutableBytes;
	NSUInteger i = 0;
	for (MCMParty *p in x.people) pm[i++] = matchMask(p.key, terms, n);
	i = 0;
	NSMutableArray<MCMParty *> *chats = [NSMutableArray array];
	for (MCMParty *c in x.chats) {
		cm[i] = matchMask(c.key, terms, n);
		skip[i] = texts != MCMTextsAll && c.junk != (texts == MCMTextsJunk);
		if (cm[i] == all && !skip[i] && c.lastRow) [chats addObject:c];
		i++;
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
	results.chats = distinct;

	NSMutableData *found = [NSMutableData data];
	const MCMRow *rows = x.raw.rows.bytes;
	const Span *spans = x.spans.bytes;
	const char *folded = x.folded.bytes;
	uint32_t total = (uint32_t)(x.raw.rows.length / sizeof(MCMRow));
	for (uint32_t r = 0; r < total; r++) {
		if (r % 2048 == 0 && gGeneration != generation) return nil;
		if (skip[rows[r].chat]) continue;
		uint32_t mask = cm[rows[r].chat] | (rows[r].person >= 0 ? pm[rows[r].person] : 0);
		for (size_t t = 0; t < n && mask != all; t++)
			if (!(mask & 1u << t) && mcm_contains(folded + spans[r].offset, spans[r].length, &terms[t])) mask |= 1u << t;
		if (mask == all) [found appendBytes:&r length:sizeof(r)];
	}
	results.rows = found;
	return results;
}

@implementation MCMWord {
	NSData *_bytes; // term.text가 가리키는 곳
}

- (instancetype)initWithWord:(NSString *)word partial:(BOOL)partial {
	if (!(self = [super init])) return nil;
	_word = [word copy];
	NSString *folded = fold(word);
	_bytes = [folded dataUsingEncoding:NSUTF8StringEncoding];
	_term.text = _bytes.bytes;
	_term.length = _bytes.length;
	NSData *chars = [folded dataUsingEncoding:NSUTF32LittleEndianStringEncoding];
	mcm_make_units(&_term, chars.bytes, chars.length / 4, partial);
	return self;
}

- (NSRange)rangeIn:(NSString *)text from:(NSUInteger)from {
	NSRange plain = [text rangeOfString:_word options:NSCaseInsensitiveSearch | NSWidthInsensitiveSearch
	                              range:NSMakeRange(from, text.length - from)];
	if (!_term.count) return plain;
	NSMutableData *chars = [NSMutableData dataWithLength:(text.length + 1) * sizeof(unichar)];
	[text getCharacters:chars.mutableBytes range:NSMakeRange(0, text.length)];
	size_t at = mcm_find16(chars.bytes, text.length, from, _term.units, _term.count);
	if (at == MCM_NOT_FOUND || plain.location <= at) return plain;
	return NSMakeRange(at, _term.count);
}

@end

static MCMResults *find(NSString *query, NSArray<MCMParty *> *calls, MCMTexts texts, NSUInteger generation) {
	NSArray *parts = [query componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	parts = [parts filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]];
	if (parts.count > MAX_WORDS) parts = [parts subarrayWithRange:NSMakeRange(0, MAX_WORDS)];
	if (!parts.count) return nil;

	// 아무것도 없으면 마지막 글자를 아직 치는 중인 것으로 보고 한 번 더 찾는다
	MCMResults *results = nil;
	for (int partial = 0; partial < 2; partial++) {
		mcm_term terms[MAX_WORDS];
		NSMutableArray<MCMWord *> *words = [NSMutableArray array];
		for (NSString *part in parts) {
			MCMWord *w = [[MCMWord alloc] initWithWord:part partial:partial && part == parts.lastObject];
			terms[words.count] = w.term;
			[words addObject:w];
		}
		results = findTerms(gIndex, calls, texts, terms, words.count, generation);
		if (!results) return nil;
		results.words = words;
		if (results.calls.count || results.chats.count || results.rows.length) break;
	}
	return results;
}

#pragma mark - 바깥에서 쓰는 함수

void MCMSearchSetUp(MCMLoader loader) {
	gLog = os_log_create("com.iiian.mcm", "search");
	gLoader = [loader copy];
	gQueue = dispatch_queue_create("com.iiian.mcm.search", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
	MCMObserveContacts(^{
		dispatch_async(gQueue, ^{ gContactsStale = YES; });
	});
}

void MCMSearchRefresh(BOOL onlyIfMissing) {
	dispatch_async(gQueue, ^{ if (!onlyIfMissing || !gIndex) refresh(); });
}

void MCMSearchCancel(void) { gGeneration++; }

void MCMSearchRun(NSString *query, NSArray<MCMParty *> *calls, MCMTexts texts, void (^done)(MCMResults *, NSString *)) {
	NSUInteger generation = ++gGeneration;
	dispatch_async(gQueue, ^{
		if (gGeneration != generation) return;
		if (!gIndex && texts != MCMTextsNone) refresh();
		MCMResults *results = find(query, calls, texts, generation);
		NSString *error = gIndex || texts == MCMTextsNone ? nil : gError ?: @"문자를 읽지 못했습니다";
		dispatch_async(dispatch_get_main_queue(), ^{
			if (gGeneration == generation) done(results, error);
		});
	});
}
