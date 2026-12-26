// IIIAN_MCM: 전화 앱의 최근 통화 목록에 문자 기록을 끼워 넣는다.
//
// 문자 한 묶음을 CHRecentCall 모양의 항목으로 만들어 목록 데이터에 섞는다. 행 번호, 정렬,
// 스와이프 삭제는 전화 앱 코드가 그대로 처리하고, 문자 항목이 통화로 취급되면 안 되는 곳
// (전화 걸기, 상세, 기록 삭제, 묶기)만 가로챈다.
//
// 훅은 메서드가 실제로 있을 때만 건다. 필수 메서드가 하나라도 없으면 아무것도 바꾸지 않는다.
#import <Contacts/Contacts.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/log.h>
#import <substrate.h>
#import "MCMMerge.h"
#import "MCMLabelGuard.h"
#import "MCMNumbers.h"
#import "PhoneApp.h"

#define TITLE @"History"
#define SIDE_MARGIN 8 // 구분 버튼과 검색창의 좌우 여백
#define FETCH_LIMIT 5000 // 통화 기록이 몇 달 전까지 있으므로 문자도 그만큼 거슬러 올라간다
#define UID_PREFIX @"IIIAN_MCM:"
#define HIDDEN_GUIDS_KEY @"IIIAN_MCM.hiddenGuids"
#define HIDDEN_BEFORE_KEY @"IIIAN_MCM.hiddenBefore"
#define HIDDEN_SPAM_BEFORE_KEY @"IIIAN_MCM.hiddenSpamBefore"
#define HIDDEN_FILTERS_KEY @"IIIAN_MCM.hiddenFilters" // 설정에서 끈 구분의 번호
#define MAX_HIDDEN_GUIDS 3000
// 통화가 이만큼 있으면 가장 오래된 통화보다 더 오래된 문자는 보여주지 않는다.
#define FULL_CALL_LIST 50

#pragma mark - 문자 항목

@interface MCMEntry : NSObject
@property (atomic, copy) NSArray<NSDictionary *> *messages; // 최신순, 1개 이상. 작업 큐에서도 쓴다
@property (nonatomic, strong) CHRecentCall *call;
@end
@implementation MCMEntry
@end

static os_log_t gLog;
static __weak MPRecentsTableViewController *gController;
static NSArray<NSDictionary *> *gMessages; // 메인 스레드 전용. 최신순, 숨긴 문자와 정크 제외
static NSArray<NSDictionary *> *gSpam;     // 위와 같고 정크만

// 상단 구분 버튼의 순서와 같다
typedef NS_ENUM(NSInteger, MCMFilter) { MCMFilterAll, MCMFilterCalls, MCMFilterMessages, MCMFilterMissed, MCMFilterSpam };
static NSArray<NSString *> *filterTitles(void) { return @[@"전체", @"전화", @"문자", @"부재중 전화", @"스팸"]; }
static NSArray *gCalls;   // 메인 스레드 전용. 마지막으로 받은 전체 통화
static MCMFilter gFilter; // 메인 스레드 전용. 저장하지 않으므로 앱을 새로 켜면 항상 첫 구분(보통 전체)
static NSArray *gMerged[MCMFilterSpam + 1]; // 메인 스레드 전용. 구분마다 합쳐 둔 목록. 통화나 문자가 바뀌면 비운다

static void dropMerged(void) {
	for (size_t i = 0; i < sizeof(gMerged) / sizeof(*gMerged); i++) gMerged[i] = nil;
}

// 설정에서 켜 둔 구분. 순서는 늘 같고 하나 이상이다.
static NSArray<NSNumber *> *shownFilters(void) {
	NSArray *hidden = [NSUserDefaults.standardUserDefaults arrayForKey:HIDDEN_FILTERS_KEY];
	NSMutableArray *shown = [NSMutableArray array];
	for (NSUInteger i = 0; i < filterTitles().count; i++)
		if (![hidden containsObject:@(i)]) [shown addObject:@(i)];
	return shown.count ? shown : @[@(MCMFilterAll)];
}

static NSDictionary<NSString *, NSString *> *gNames; // 번호 → 표시 이름. 교체만 하고 고치지 않는다
static NSMutableDictionary<NSString *, MCMEntry *> *gEntries; // uniqueId → 항목. gEntries로 잠근다
static BOOL gFetching;
static BOOL gReportedProblem;

static MCMEntry *entryForCall(id call) {
	if (![call respondsToSelector:@selector(uniqueId)]) return nil;
	NSString *uid = [call uniqueId];
	if (![uid isKindOfClass:NSString.class] || ![uid hasPrefix:UID_PREFIX]) return nil;
	@synchronized(gEntries) {
		return gEntries[uid];
	}
}

#pragma mark - 번호

// 가짜 통화에 넣는 번호. "+82 "(공백 포함)로 두면 NiceCaller가 업체명을 찾는 일이 대부분 없어진다.
// 그래도 찾아서 덮어쓰는 번호가 있어 화면의 글자는 applyTexts가 따로 지킨다.
static NSString *numberLine(NSString *handle) {
	if (isServiceNumber(handle)) return @"대표번호";
	if ([handle hasPrefix:@"+82"]) return [@"+82 " stringByAppendingString:[handle substringFromIndex:3]];
	return handle;
}

static NSString *displayName(NSString *handle) {
	NSString *name;
	@synchronized(gEntries) {
		name = gNames[handle];
	}
	return name ?: domesticNumber(withoutSuffix(handle));
}

static NSString *entryTitle(MCMEntry *e) {
	NSDictionary *m = e.messages.firstObject;
	NSString *group = m[kMCMGroupName];
	if (group.length) return group;
	NSString *name = displayName(m[kMCMHandle]);
	NSUInteger people = [m[kMCMParticipants] count];
	return people > 1 ? [NSString stringWithFormat:@"%@ 외 %lu명", name, (unsigned long)people - 1] : name;
}

// 번호 정리는 한 건에 수십 µs가 걸려 문자 수천 건이면 화면이 멈춘다. 번호마다 한 번만 하고,
// 문자를 가져올 때 미리 해 둔다. 어느 스레드에서 불러도 된다.
static CHHandle *callHandle(NSString *value) {
	static NSCache *cache;
	static dispatch_once_t once;
	dispatch_once(&once, ^{ cache = [NSCache new]; });
	CHHandle *known = [cache objectForKey:value];
	if (known) return known;

	Class H = NSClassFromString(@"CHHandle");
	CHHandle *handle = nil;
	if ([value containsString:@"@"]) {
		handle = [[H alloc] initWithType:3 value:value]; // 이메일
	} else if ([value rangeOfCharacterFromSet:NSCharacterSet.letterCharacterSet].location != NSNotFound) {
		handle = [[H alloc] initWithType:1 value:value]; // 문자로 된 발신자명
	} else if ([H respondsToSelector:@selector(normalizedPhoneNumberHandleForValue:isoCountryCode:)]) {
		handle = [H normalizedPhoneNumberHandleForValue:value isoCountryCode:@"kr"];
	}
	if (!handle) handle = [[H alloc] initWithType:2 value:value]; // 전화번호
	if (handle) [cache setObject:handle forKey:value];
	return handle;
}

static CHRecentCall *makeCall(NSString *uid, NSDictionary *m) {
	NSString *value = withoutSuffix(m[kMCMHandle]);
	CHHandle *handle = callHandle(value);
	CHRecentCall *call = [NSClassFromString(@"CHRecentCall") new];
	call.uniqueId = uid;
	call.callerId = numberLine(value);
	call.serviceProvider = @"com.apple.Telephony";
	if (handle) call.remoteParticipantHandles = [NSSet setWithObject:handle];
	call.date = m[kMCMDate];
	call.callStatus = 1; // 받은 통화. 부재중이면 "부재중 전화"와 빨간 글씨에 섞인다
	if ([call respondsToSelector:@selector(setRead:)]) call.read = YES;
	return [call.uniqueId isEqualToString:uid] ? call : nil;
}

static NSString *entryBody(MCMEntry *e) {
	NSArray *lines = [e.messages.firstObject[kMCMBody] componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
	NSString *body = [lines componentsJoinedByString:@" "];
	if (body.length > 100) body = [body substringWithRange:[body rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 100)]];
	return body;
}

static id makeItem(MCMEntry *e) {
	NSDictionary *m = e.messages.firstObject;
	PHRecentsItem *item = [(NSClassFromString(@"PHMutableRecentsItem") ?: NSClassFromString(@"PHRecentsItem")) new];
	item.localizedTitle = entryTitle(e);
	// iOS 16의 셀은 제목을 이 속성에서 읽는다
	if ([item respondsToSelector:@selector(setLocalizedValidHandlesTitle:)]) item.localizedValidHandlesTitle = item.localizedTitle;
	item.localizedSubtitle = entryBody(e); // 수신·발신은 날짜 칸에 나온다 (applyTexts)
	if (e.messages.count > 1)
		item.localizedCount = [NSString stringWithFormat:@"(%lu)", (unsigned long)e.messages.count];
	item.date = m[kMCMDate];
	return item;
}

#pragma mark - 합치기

static NSArray *callsWithoutMessages(NSArray *calls) {
	return [calls filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(id call, id _) {
		return ![[call uniqueId] hasPrefix:UID_PREFIX];
	}]];
}

static NSArray *merge(NSArray *calls, NSArray<NSDictionary *> *messages) {
	if (!messages.count) return calls;

	size_t nc = calls.count, nm = messages.count;
	double *dates = calloc(nc + 1, sizeof(double));
	mcm_msg *msgs = calloc(nm, sizeof(mcm_msg));
	mcm_row *rows = calloc(nc + nm, sizeof(mcm_row));
	for (size_t i = 0; i < nc; i++) dates[i] = [[calls[i] date] timeIntervalSinceReferenceDate];
	size_t used = 0;
	for (NSDictionary *m in messages) {
		double date = [m[kMCMDate] timeIntervalSinceReferenceDate];
		if (nc >= FULL_CALL_LIST && date < dates[nc - 1]) break;
		msgs[used++] = (mcm_msg){date, [m[kMCMChat] longLongValue]};
	}
	size_t n = mcm_merge(dates, nc, msgs, used, rows);

	NSMutableArray *result = [NSMutableArray arrayWithCapacity:n];
	for (size_t i = 0; i < n; i++) {
		if (rows[i].isCall) {
			[result addObject:calls[rows[i].first]];
			continue;
		}
		NSArray *bunch = [messages subarrayWithRange:NSMakeRange(rows[i].first, rows[i].count)];
		NSString *uid = [NSString stringWithFormat:@"%@%@:%@", UID_PREFIX, bunch.firstObject[kMCMGuid], bunch.lastObject[kMCMGuid]];
		@synchronized(gEntries) {
			MCMEntry *e = gEntries[uid];
			if (!e) {
				CHRecentCall *call = makeCall(uid, bunch.firstObject);
				if (!call) continue;
				e = [MCMEntry new];
				e.call = call;
				gEntries[uid] = e;
			}
			e.messages = bunch;
			[result addObject:e.call];
		}
	}
	free(dates);
	free(msgs);
	free(rows);
	return result;
}

// 지금 고른 구분에 보일 목록. 이미 합친 목록을 다시 넣어도 결과가 같다.
static NSArray *rowsForFilter(NSArray *input) {
	NSArray *calls = callsWithoutMessages(input);
	switch (gFilter) {
		case MCMFilterAll: return merge(calls, gMessages);
		case MCMFilterCalls: return calls;
		case MCMFilterMessages: return merge(@[], gMessages);
		case MCMFilterSpam: return merge(@[], gSpam);
		case MCMFilterMissed:
			return [calls filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(CHRecentCall *call, id _) {
				return call.callStatus == CALL_STATUS_MISSED;
			}]];
	}
}

// 전화 앱 검색이 찾을 범위 (PhoneSearch.m)
NSArray *MCMCallsForSearch(void) {
	return gFilter == MCMFilterMessages || gFilter == MCMFilterSpam ? @[] : gFilter == MCMFilterMissed ? rowsForFilter(gCalls ?: @[]) : gCalls;
}

MCMTexts MCMTextsForSearch(void) {
	switch (gFilter) {
		case MCMFilterAll:
		case MCMFilterMessages: return MCMTextsNormal;
		case MCMFilterSpam: return MCMTextsJunk;
		case MCMFilterCalls:
		case MCMFilterMissed: return MCMTextsNone;
	}
}

// 최근 통화 탭의 화면인지. 다른 트윅이 같은 화면을 하나 더 만들어 쓰기도 하는데(NiceCaller는 T9 방식에 따라 키패드 안에
// 넣는다) 그 화면에 문자를 섞거나 버튼을 붙이면 안 되므로 모든 훅이 이것부터 확인하고 원래 구현으로 넘긴다.
static BOOL isHistory(MPRecentsTableViewController *vc) {
	UIViewController *parent = vc.parentViewController, *known = gController;
	return parent ? [parent isKindOfClass:UINavigationController.class] : !known || known == vc;
}

static void reloadList(void) {
	MPRecentsTableViewController *vc = gController;
	if (!vc) return;
	if (vc.isViewLoaded && !vc.isEditing) [vc reloadDataSourceForCalls:vc.recentsController.recentCalls ?: @[]];
	else vc.dataSourceNeedsReload = YES;
}

#pragma mark - 숨기기 (목록에서만 지우고 문자 자체는 건드리지 않는다)

static NSArray *visibleMessages(NSArray *messages) {
	NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
	NSSet *hidden = [NSSet setWithArray:[defaults arrayForKey:HIDDEN_GUIDS_KEY] ?: @[]];
	NSDate *normalBefore = [defaults objectForKey:HIDDEN_BEFORE_KEY];
	NSDate *spamBefore = [defaults objectForKey:HIDDEN_SPAM_BEFORE_KEY];
	return [messages filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *m, id _) {
		NSDate *before = [m[kMCMJunk] boolValue] ? spamBefore : normalBefore;
		return ![hidden containsObject:m[kMCMGuid]] && !(before && [m[kMCMDate] compare:before] != NSOrderedDescending);
	}]];
}

static void hideEntries(NSArray<MCMEntry *> *entries) {
	NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
	NSMutableArray *hidden = [[defaults arrayForKey:HIDDEN_GUIDS_KEY] ?: @[] mutableCopy];
	for (MCMEntry *e in entries) [hidden addObjectsFromArray:[e.messages valueForKey:kMCMGuid]];
	if (hidden.count > MAX_HIDDEN_GUIDS) [hidden removeObjectsInRange:NSMakeRange(0, hidden.count - MAX_HIDDEN_GUIDS)];
	[defaults setObject:hidden forKey:HIDDEN_GUIDS_KEY];
	gMessages = visibleMessages(gMessages);
	gSpam = visibleMessages(gSpam);
	dropMerged();
}

static void hideAll(BOOL spam) {
	[NSUserDefaults.standardUserDefaults setObject:[NSDate date] forKey:spam ? HIDDEN_SPAM_BEFORE_KEY : HIDDEN_BEFORE_KEY];
	if (spam) gSpam = @[];
	else gMessages = @[];
	dropMerged();
}

#pragma mark - 화면

static UIViewController *topController(void) {
	for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
		if (![scene isKindOfClass:UIWindowScene.class]) continue;
		for (UIWindow *window in ((UIWindowScene *)scene).windows) {
			if (!window.isKeyWindow) continue;
			UIViewController *vc = window.rootViewController;
			while (vc.presentedViewController) vc = vc.presentedViewController;
			return vc;
		}
	}
	return nil;
}

// 원인을 알 수 있게 전화 앱을 켤 때마다 한 번만 알린다.
static void reportProblem(NSString *text) {
	os_log_error(gLog, "%{public}@", text);
	dispatch_async(dispatch_get_main_queue(), ^{
		UIViewController *top = topController();
		if (gReportedProblem || !top) return;
		gReportedProblem = YES;
		UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"IIIAN_MCM"
		                                                               message:text
		                                                        preferredStyle:UIAlertControllerStyleAlert];
		[alert addAction:[UIAlertAction actionWithTitle:@"확인" style:UIAlertActionStyleDefault handler:nil]];
		[top presentViewController:alert animated:YES completion:nil];
	});
}

static NSString *escaped(NSString *s) {
	NSMutableCharacterSet *allowed = [NSMutableCharacterSet characterSetWithCharactersInString:@"+@.-_"];
	[allowed addCharactersInString:@"0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"];
	return [s stringByAddingPercentEncodingWithAllowedCharacters:allowed];
}

static void openURL(NSString *string) {
	NSURL *url = [NSURL URLWithString:string];
	if (!url) return;
	[UIApplication.sharedApplication openURL:url options:@{} completionHandler:^(BOOL ok) {
		if (!ok) os_log_error(gLog, "openURL failed");
	}];
}

static void openConversation(MCMEntry *e) {
	NSDictionary *m = e.messages.firstObject;
	NSArray *people = m[kMCMParticipants];
	if (people.count > 1) {
		NSMutableArray *list = [NSMutableArray array];
		for (NSString *p in people) [list addObject:escaped(p)];
		openURL([@"sms:/open?addresses=" stringByAppendingString:[list componentsJoinedByString:@","]]);
	} else {
		openURL([@"sms:" stringByAppendingString:escaped(m[kMCMHandle])]);
	}
}

static void showDetails(UIViewController *from, MCMEntry *e) {
	NSDictionary *m = e.messages.firstObject;
	NSString *handle = withoutSuffix(m[kMCMHandle]);
	NSString *when = [NSDateFormatter localizedStringFromDate:m[kMCMDate]
	                                                dateStyle:NSDateFormatterMediumStyle
	                                                timeStyle:NSDateFormatterShortStyle];
	NSString *text = [NSString stringWithFormat:@"%@ · %@\n\n%@", [m[kMCMFromMe] boolValue] ? @"보낸 문자" : @"받은 문자", when, m[kMCMBody]];
	UIAlertController *alert = [UIAlertController alertControllerWithTitle:entryTitle(e)
	                                                               message:text
	                                                        preferredStyle:UIAlertControllerStyleAlert];
	[alert addAction:[UIAlertAction actionWithTitle:@"대화 열기" style:UIAlertActionStyleDefault handler:^(id _) { openConversation(e); }]];
	BOOL isNumber = [handle rangeOfCharacterFromSet:NSCharacterSet.letterCharacterSet].location == NSNotFound && ![handle containsString:@"@"];
	if (isNumber && [m[kMCMParticipants] count] < 2)
		[alert addAction:[UIAlertAction actionWithTitle:@"전화 걸기" style:UIAlertActionStyleDefault handler:^(id _) {
			openURL([@"tel:" stringByAppendingString:escaped(handle)]);
		}]];
	[alert addAction:[UIAlertAction actionWithTitle:@"내용 복사" style:UIAlertActionStyleDefault handler:^(id _) {
		UIPasteboard.generalPasteboard.string = m[kMCMBody];
	}]];
	[alert addAction:[UIAlertAction actionWithTitle:@"닫기" style:UIAlertActionStyleCancel handler:nil]];
	[from presentViewController:alert animated:YES completion:nil];
}

#pragma mark - 문자 가져오기

static dispatch_queue_t workQueue(void) {
	static dispatch_queue_t queue;
	static dispatch_once_t once;
	dispatch_once(&once, ^{ queue = dispatch_queue_create("com.iiian.mcm.work", DISPATCH_QUEUE_SERIAL); });
	return queue;
}

// workQueue에서만 부른다.
static NSMutableDictionary *nameCache(void) {
	static NSMutableDictionary *cache;
	if (!cache) cache = [NSMutableDictionary new];
	return cache;
}

static NSString *lookUpName(CNContactStore *store, NSString *original) {
	NSString *handle = withoutSuffix(original);
	BOOL email = [handle containsString:@"@"];
	CNPhoneNumber *number = email ? nil : [CNPhoneNumber phoneNumberWithStringValue:handle];
	NSPredicate *predicate = email ? [CNContact predicateForContactsMatchingEmailAddress:handle]
	                               : [CNContact predicateForContactsMatchingPhoneNumber:number];
	NSArray *keys = @[[CNContactFormatter descriptorForRequiredKeysForStyle:CNContactFormatterStyleFullName]];
	CNContact *contact = [store unifiedContactsMatchingPredicate:predicate keysToFetch:keys error:nil].firstObject;
	NSString *name = contact ? [CNContactFormatter stringFromContact:contact style:CNContactFormatterStyleFullName] : nil;
	return name.length ? name : prettyNumber(handle);
}

static NSDictionary *namesForMessages(NSArray *messages) {
	NSMutableDictionary *cache = nameCache();
	CNContactStore *store = [CNContactStore new];
	for (NSDictionary *m in messages) {
		NSString *handle = m[kMCMHandle];
		if (cache[handle]) continue;
		cache[handle] = lookUpName(store, handle);
		callHandle(withoutSuffix(handle)); // 메인 스레드가 기다리지 않도록 미리 만든다
	}
	return [cache copy];
}

static BOOL isValidMessage(NSDictionary *m) {
	return [m isKindOfClass:NSDictionary.class] && [m[kMCMGuid] isKindOfClass:NSString.class] &&
	       [m[kMCMHandle] isKindOfClass:NSString.class] && [m[kMCMBody] isKindOfClass:NSString.class] &&
	       [m[kMCMDate] isKindOfClass:NSDate.class] && [m[kMCMChat] isKindOfClass:NSNumber.class];
}

static BOOL gPositioned; // 앱을 켜고 처음 맨 위로 옮긴 뒤인지

// 목록을 내려 보고 있으면 보던 줄이 그 자리에 있게 한 채로 다시 만든다. 손가락으로 움직이거나 줄을 밀어 둔 동안에는 기다린다.
static void reloadKeepingPlace(void) {
	MPRecentsTableViewController *vc = gController;
	UITableView *table = vc.viewIfLoaded.window && gPositioned ? vc.tableView : nil;
	if (!table || vc.isEditing) return reloadList();
	if (table.isDragging || table.isDecelerating || table.isEditing) {
		static BOOL waiting;
		if (waiting) return;
		waiting = YES;
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
			waiting = NO;
			reloadKeepingPlace();
		});
		return;
	}
	if (table.contentOffset.y <= 1 - table.adjustedContentInset.top) return reloadList(); // 맨 위에서는 새 줄이 바로 보이게 한다

	NSMutableArray *seen = [NSMutableArray array]; // [통화 객체, 화면 위에서의 거리]
	for (NSIndexPath *path in table.indexPathsForVisibleRows) {
		CHRecentCall *call = [vc recentCallAtTableViewIndex:path.row];
		if (call) [seen addObject:@[call, @([table rectForRowAtIndexPath:path].origin.y - table.contentOffset.y)]];
	}
	reloadList();
	for (NSArray *pair in seen) {
		// 묶음에 새 문자가 붙으면 그 줄은 다른 객체가 된다. 그대로 남은 첫 줄을 기준으로 삼는다.
		NSUInteger row = [vc.recentCalls indexOfObjectIdenticalTo:pair[0]];
		if (row == NSNotFound) continue;
		NSIndexPath *path = [NSIndexPath indexPathForRow:row inSection:0];
		CGFloat distance = [pair[1] doubleValue];
		for (int i = 0; i < 4; i++) { // 줄 높이를 재면서 위치가 바뀔 수 있어 맞을 때까지 한다 (scrollToTop과 같다)
			[table setContentOffset:CGPointMake(0, [table rectForRowAtIndexPath:path].origin.y - distance) animated:NO];
			[table layoutIfNeeded];
			if (fabs([table rectForRowAtIndexPath:path].origin.y - table.contentOffset.y - distance) < 1) break;
		}
		return;
	}
}

static void applyMessages(NSArray *messages, NSDictionary *names) {
	NSMutableArray *normal = [NSMutableArray array], *spam = [NSMutableArray array];
	for (NSDictionary *m in visibleMessages(messages)) [[m[kMCMJunk] boolValue] ? spam : normal addObject:m];
	if ([normal isEqualToArray:gMessages] && [spam isEqualToArray:gSpam] && [names isEqualToDictionary:gNames]) return;
	gMessages = normal;
	gSpam = spam;
	dropMerged();
	// 문자·스팸 구분은 통화와 상관없으므로 미리 합쳐 둔다. 처음 눌렀을 때 기다리지 않는다.
	dispatch_async(workQueue(), ^{
		NSArray *messageRows = merge(@[], normal), *spamRows = merge(@[], spam);
		dispatch_async(dispatch_get_main_queue(), ^{
			if (gMessages == normal && !gMerged[MCMFilterMessages]) gMerged[MCMFilterMessages] = messageRows;
			if (gSpam == spam && !gMerged[MCMFilterSpam]) gMerged[MCMFilterSpam] = spamRows;
		});
	});
	@synchronized(gEntries) {
		gNames = names;
	}
	reloadKeepingPlace();
}

NSXPCConnection *MCMReaderConnection(void) {
	SEL init = NSSelectorFromString(@"initWithMachServiceName:options:");
	NSXPCConnection *connection = ((NSXPCConnection * (*)(id, SEL, NSString *, NSUInteger)) objc_msgSend)(
		[NSXPCConnection alloc], init, MCM_SERVICE_NAME, 0);
	connection.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(MCMReaderProtocol)];
	[connection resume];
	return connection;
}

// 메인 스레드에서 부른다. 바뀐 것이 없으면 화면을 건드리지 않는다.
// quiet는 앱이 막 켜질 때 미리 가져오는 것. 실패해도 알리지 않고 목록이 나타난 뒤 다시 가져온다.
static void refreshMessages(BOOL quiet) {
	if (gFetching) return;
	gFetching = YES;

	NSXPCConnection *connection = MCMReaderConnection();
	void (^finish)(NSArray *, NSDictionary *, NSString *) = ^(NSArray *messages, NSDictionary *names, NSString *error) {
		dispatch_async(dispatch_get_main_queue(), ^{
			gFetching = NO;
			[connection invalidate];
			if (messages) applyMessages(messages, names);
			else if (!error) return; // 지난번과 같다
			else if (!quiet) reportProblem([@"문자 기록을 가져오지 못했습니다.\n" stringByAppendingString:error]);
			else if (gController) refreshMessages(NO);
		});
	};
	id<MCMReaderProtocol> reader = [connection remoteObjectProxyWithErrorHandler:^(NSError *e) {
		finish(nil, nil, [NSString stringWithFormat:@"데몬 연결 실패 (%@ %ld)", e.domain, (long)e.code]);
	}];
	[reader fetchRecentMessagesWithLimit:FETCH_LIMIT reply:^(NSData *data, NSString *error) {
		dispatch_async(workQueue(), ^{
			static NSData *last; // workQueue 전용. 번호 이름까지 다 찾아 넘긴 마지막 자료
			if (data && [data isEqualToData:last] && nameCache().count) return finish(nil, nil, nil);
			NSArray *messages = data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:nil] : nil;
			if (![messages isKindOfClass:NSArray.class]) return finish(nil, nil, error ?: @"응답 형식 오류");
			messages = [messages filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(id m, id _) {
				return isValidMessage(m);
			}]];
			NSDictionary *names = namesForMessages(messages);
			last = data;
			finish(messages, names, nil);
		});
	}];
}

#pragma mark - 새 문자 기다리기 (메인 스레드 전용)

static NSXPCConnection *gWatch; // 데몬이 새 문자를 기다려 주는 연결. 목록이 보일 때만 있다
static NSString *gWatchState;   // 데몬이 마지막으로 알려 준 상태

static void stopWatching(void) {
	NSXPCConnection *connection = gWatch;
	gWatch = nil;
	[connection invalidate];
}

static BOOL listShowing(void) {
	return gController.viewIfLoaded.window && UIApplication.sharedApplication.applicationState != UIApplicationStateBackground;
}

static void refreshAfterChange(void) {
	if (!gFetching) return refreshMessages(YES);
	// 지금 가져오는 중인 자료에는 새 문자가 없을 수 있으므로 끝난 다음에 다시 가져온다
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ refreshAfterChange(); });
}

static void watchMessages(void) {
	if (gWatch || !listShowing()) return;
	NSXPCConnection *connection = gWatch = MCMReaderConnection();
	id<MCMReaderProtocol> reader = [connection remoteObjectProxyWithErrorHandler:^(NSError *e) {
		dispatch_async(dispatch_get_main_queue(), ^{
			if (gWatch != connection) return; // 직접 끊은 것
			stopWatching();
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ watchMessages(); });
		});
	}];
	[reader waitForChangeFrom:gWatchState reply:^(NSString *state) {
		dispatch_async(dispatch_get_main_queue(), ^{
			if (gWatch != connection) return;
			stopWatching();
			if (!listShowing()) return; // 다시 나타날 때 새로 가져온다
			gWatchState = state;
			refreshAfterChange();
			watchMessages();
		});
	}];
}

#pragma mark - 훅: 목록 화면 (MPRecentsTableViewController)

// 순정 탭 항목은 시스템 항목이라 이름을 바꿀 수 없다. 같은 아이콘의 새 항목으로 바꾸고 배지는 옮긴다.
static void replaceTabItem(MPRecentsTableViewController *vc, NSString *title) {
	UITabBarItem *item = vc.tabBarItem;
	if ([item.title isEqualToString:title]) return;
	UITabBarItem *own = [[UITabBarItem alloc] initWithTitle:title image:[UIImage systemImageNamed:@"clock.fill"] tag:item.tag];
	own.badgeValue = item.badgeValue;
	vc.tabBarItem = own;
}

// 제목이 차지하는 공간(화면 위쪽 바 시작부터 구분 버튼까지 52pt)을 30% 넓히려고 그 아래 줄을 늘리는 양.
// 윗줄 높이 44pt는 iOS가 고정하므로 큰 제목 줄의 높이를 대신 늘린다. 훅을 걸지 못하면 0으로 남는다.
#define TITLE_EXTRA 16
// 상태 막대 글자와 제목 사이, 제목과 구분 버튼 사이가 같아 보이도록 제목을 내리는 양.
// 더 내리면 상세 화면에서 돌아올 때 글자 아래가 잘린다.
#define TITLE_DROP 2.9
static CGFloat gTitleExtra;

static CGFloat (*o_titleHeight)(id, SEL, CGSize, NSInteger);
static CGFloat h_titleHeight(id self, SEL _cmd, CGSize size, NSInteger type) {
	CGFloat height = o_titleHeight(self, _cmd, size, type);
	MPRecentsTableViewController *vc = gController;
	UINavigationController *nav = vc.navigationController;
	BOOL showing = nav && nav.topViewController == vc && nav.tabBarController.selectedViewController == nav;
	return showing && height > 0 ? height + gTitleExtra : height;
}

static UIView *largeTitleRow(UINavigationBar *bar) {
	Class cls = NSClassFromString(@"_UINavigationBarLargeTitleView");
	for (UIView *view in bar.subviews)
		if (cls && [view isKindOfClass:cls]) return view;
	return nil;
}

// 전화 앱은 목록 글자에 맞춰 검색창 왼쪽을 42pt 비운다. 구분 버튼과 똑같이 좌우로 꽉 차게 넓힌다.
static void widenSearchBar(MPRecentsTableViewController *vc) {
	UISearchBar *bar = vc.navigationItem.searchController.searchBar;
	SEL sel = NSSelectorFromString(@"_setOverrideContentInsets:forRectEdges:");
	if (![bar respondsToSelector:sel]) return;
	((void (*)(id, SEL, UIEdgeInsets, UIRectEdge)) objc_msgSend)(bar, sel, UIEdgeInsetsMake(0, SIDE_MARGIN, 0, SIDE_MARGIN),
	                                                             UIRectEdgeLeft | UIRectEdgeRight);
}

// 제목을 윗줄로 올리고, 큰 제목이 있던 줄에 구분 버튼을 검색창과 같은 폭으로 넣는다.
// 그 줄 안에 넣어야 검색 중이거나 상세 화면으로 갔을 때 줄과 함께 사라진다.
//
// 앱을 막 켰을 때는 그 줄이 아직 없어서, 화면을 배치할 때마다(h_viewWillLayout) 옮겨졌는지 보고 다시 시도한다.
//
// 한 칸의 폭은 늘 다섯 칸일 때와 같다. 설정에서 줄이면 남은 칸을 가운데에 모은다.
static void placeTabs(UISegmentedControl *control, UINavigationBar *bar) {
	CGFloat all = bar.bounds.size.width, width = (all - 2 * SIDE_MARGIN) / filterTitles().count * control.numberOfSegments;
	CGRect frame = CGRectMake((all - width) / 2, 8 + gTitleExtra, width, 34);
	if (!CGRectEqualToRect(control.frame, frame)) control.frame = frame;
}

static void moveTabsBelowTitle(MPRecentsTableViewController *vc) {
	if (![vc respondsToSelector:@selector(tableViewDisplayModeSegmentedControl)]) return;
	UISegmentedControl *control = vc.tableViewDisplayModeSegmentedControl;
	UINavigationBar *bar = vc.navigationController.navigationBar;
	if (!bar) return;
	if (!bar.prefersLargeTitles) bar.prefersLargeTitles = YES;
	if (!bar.prefersLargeTitles) {
		// 다른 트윅(Lynx 등)이 큰 제목을 쓰지 못하게 막아 두었다. 순정 자리(윗줄 가운데)에 두고, 좁으므로 칸을 글자에 맞춘다.
		if (vc.navigationItem.titleView == control) return;
		[control removeFromSuperview];
		control.apportionsSegmentWidthsByContent = YES;
		vc.navigationItem.titleView = control;
		return;
	}
	UIView *row = largeTitleRow(bar);
	if (!row) return; // 구조가 다르거나 아직 없으면 원래 자리(윗줄)에 그대로 둔다

	// 큰 제목 줄은 목록을 내리면 접힌다. 움직이지 않는 스크롤 뷰를 대신 지켜보게 해서 늘 펼쳐 둔다.
	static UIScrollView *still;
	if (!still) still = [UIScrollView new];
	[vc setContentScrollView:still forEdge:NSDirectionalRectEdgeTop];
	[vc setContentScrollView:vc.tableView forEdge:NSDirectionalRectEdgeBottom];

	UINavigationItem *item = vc.navigationItem;
	UINavigationBarAppearance *appearance = [UINavigationBarAppearance new];
	[appearance configureWithDefaultBackground];
	appearance.largeTitleTextAttributes = @{NSForegroundColorAttributeName: UIColor.clearColor};
	item.standardAppearance = item.scrollEdgeAppearance = appearance;
	item.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeAlways;
	[bar setNeedsLayout]; // 늘린 높이를 다시 재게 한다

	static UIView *titleBox;
	if (!titleBox) {
		UILabel *label = [UILabel new];
		label.text = TITLE;
		label.font = [UIFont systemFontOfSize:34 weight:UIFontWeightBold]; // 순정 큰 제목과 같은 크기
		label.accessibilityTraits = UIAccessibilityTraitHeader;
		[label sizeToFit];
		titleBox = [[UIView alloc] initWithFrame:label.bounds];
		label.frame = CGRectOffset(label.bounds, 0, TITLE_DROP);
		[titleBox addSubview:label];
	}
	if (item.titleView != titleBox) item.titleView = titleBox;
	if (control.superview != row) {
		row.clipsToBounds = YES;
		row.userInteractionEnabled = YES;
		control.autoresizingMask = UIViewAutoresizingNone; // 자리는 placeTabs가 정한다
		control.apportionsSegmentWidthsByContent = NO;
		[row addSubview:control];
	}
	placeTabs(control, bar);
}

// 켜 둔 구분만큼 버튼을 만들고 지금 구분을 고른 상태로 둔다.
static void fillTabs(UISegmentedControl *control) {
	NSArray<NSNumber *> *shown = shownFilters();
	BOOL same = control.numberOfSegments == shown.count;
	for (NSUInteger i = 0; same && i < shown.count; i++)
		same = [[control titleForSegmentAtIndex:i] isEqualToString:filterTitles()[shown[i].integerValue]];
	if (!same) {
		[control removeAllSegments];
		for (NSUInteger i = 0; i < shown.count; i++) [control insertSegmentWithTitle:filterTitles()[shown[i].integerValue] atIndex:i animated:NO];
		control.apportionsSegmentWidthsByContent = NO; // 칸 폭을 모두 같게
		NSDictionary *font = @{NSFontAttributeName: [UIFont systemFontOfSize:13 weight:UIFontWeightMedium]};
		[control setTitleTextAttributes:font forState:UIControlStateNormal];
		[control setTitleTextAttributes:font forState:UIControlStateSelected];
	}
	control.selectedSegmentIndex = [shown indexOfObject:@(gFilter)];
}

static void placeSettingsButton(MPRecentsTableViewController *vc);

static void setUpHeader(MPRecentsTableViewController *vc) {
	vc.title = TITLE;
	vc.navigationItem.title = TITLE;
	// 탭이 전환되는 도중에 바꾸면 선택 표시(파란색)가 풀리므로 전환이 끝난 뒤에 바꾼다
	dispatch_async(dispatch_get_main_queue(), ^{ replaceTabItem(vc, TITLE); });

	if (![vc respondsToSelector:@selector(tableViewDisplayModeSegmentedControl)]) return;
	UISegmentedControl *control = vc.tableViewDisplayModeSegmentedControl;
	fillTabs(control);
	moveTabsBelowTitle(vc);
	placeSettingsButton(vc);
	widenSearchBar(vc);
	MCMAttachPhoneSearch(vc, NO);
}

static void scrollToTop(MPRecentsTableViewController *vc) {
	UITableView *table = vc.tableView;
	// 멀리 내려가 있던 목록을 올리면 맨 위 줄들의 높이를 그제야 재면서 iOS가 위치를 두어 줄 밀어낸다.
	// 높이를 재게 한 다음 밀려났으면 다시 올린다. 한 번 잰 높이는 남으므로 보통 두 번째에 멈춘다.
	for (int i = 0; i < 4; i++) {
		CGFloat top = -table.adjustedContentInset.top;
		[table setContentOffset:CGPointMake(0, top) animated:NO];
		[table layoutIfNeeded];
		if (fabs(table.contentOffset.y - top) < 1) break;
	}
}

static void selectFilter(MPRecentsTableViewController *vc, MCMFilter filter) {
	if (vc.isEditing) [vc setEditing:NO animated:NO];
	gFilter = filter;
	reloadList();
	if ([vc respondsToSelector:@selector(setNavigationItemsForEditing:animated:)]) [vc setNavigationItemsForEditing:NO animated:NO];
	scrollToTop(vc);
}

static void (*o_segmentChanged)(id, SEL, UISegmentedControl *);
static void h_segmentChanged(MPRecentsTableViewController *self, SEL _cmd, UISegmentedControl *sender) {
	if (!isHistory(self) || sender != self.tableViewDisplayModeSegmentedControl) return o_segmentChanged(self, _cmd, sender);
	NSArray<NSNumber *> *shown = shownFilters();
	NSInteger index = sender.selectedSegmentIndex;
	if (index >= 0 && index < (NSInteger)shown.count) selectFilter(self, shown[index].integerValue);
}

#pragma mark - 설정 버튼 (왼쪽 위)

static UIBarButtonItem *gSettings;
static BOOL gTogglingFilter; // 설정 메뉴에서 구분을 켜고 끄는 중

static void toggleFilter(MPRecentsTableViewController *vc, MCMFilter filter) {
	NSMutableArray<NSNumber *> *shown = [shownFilters() mutableCopy], *hidden = [NSMutableArray array];
	if (![shown containsObject:@(filter)]) [shown addObject:@(filter)];
	else if (shown.count > 1) [shown removeObject:@(filter)];
	for (NSUInteger i = 0; i < filterTitles().count; i++)
		if (![shown containsObject:@(i)]) [hidden addObject:@(i)];
	[NSUserDefaults.standardUserDefaults setObject:hidden forKey:HIDDEN_FILTERS_KEY];

	shown = [shownFilters() mutableCopy];
	gTogglingFilter = YES;
	if (![shown containsObject:@(gFilter)]) selectFilter(vc, shown.firstObject.integerValue); // 보고 있던 구분을 껐다
	gTogglingFilter = NO;
	UISegmentedControl *control = vc.tableViewDisplayModeSegmentedControl;
	fillTabs(control);
	if (largeTitleRow(vc.navigationController.navigationBar) == control.superview) placeTabs(control, vc.navigationController.navigationBar);
}

// @available은 WSL의 링커가 지원하지 않는다. iOS 버전은 canStay로 확인한다.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunguarded-availability-new"
static UIMenu *settingsMenu(MPRecentsTableViewController *vc) {
	NSArray<NSNumber *> *shown = shownFilters();
	__weak MPRecentsTableViewController *weakVC = vc;
	NSMutableArray *actions = [NSMutableArray array];
	BOOL canStay = [NSProcessInfo.processInfo isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion){16, 0, 0}];
	for (NSUInteger i = 0; i < filterTitles().count; i++) {
		UIAction *action = [UIAction actionWithTitle:filterTitles()[i] image:nil identifier:nil handler:^(id _) {
			if (!weakVC) return;
			toggleFilter(weakVC, i);
			gSettings.menu = settingsMenu(weakVC); // 열려 있는 메뉴의 체크 표시도 바뀐다
		}];
		BOOL on = [shown containsObject:@(i)];
		action.state = on ? UIMenuElementStateOn : UIMenuElementStateOff;
		if (on && shown.count == 1) action.attributes = UIMenuElementAttributesDisabled; // 하나는 남긴다
		if (canStay) action.attributes |= UIMenuElementAttributesKeepsMenuPresented; // 여러 개를 이어서 고르게
		[actions addObject:action];
	}
	return [UIMenu menuWithTitle:@"표시할 분류" children:actions];
}
#pragma clang diagnostic pop

// 편집 중에는 숨긴다(순정 "지우기"나 "완료"가 이 자리를 쓴다). 평소에는 다른 버튼이 있으면 그 뒤에 나란히 놓는다.
//
// 반드시 맨 뒤여야 한다. leftBarButtonItem을 정하면 iOS는 맨 앞 버튼만 바꾼다. "편집"이 왼쪽에 있는 iOS에서는
// 전화 앱이 그 방법으로 "편집"을 매번 새로 넣으므로, 이 버튼이 맨 앞에 있으면 이것만 밀려나고 "편집"이 계속 쌓인다.
static void placeSettingsButton(MPRecentsTableViewController *vc) {
	if (![vc respondsToSelector:@selector(tableViewDisplayModeSegmentedControl)]) return;
	if (!gSettings) {
		gSettings = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"gearshape"] menu:settingsMenu(vc)];
		gSettings.accessibilityLabel = @"설정";
	}
	NSArray *now = vc.navigationItem.leftBarButtonItems ?: @[];
	NSMutableArray *items = [now mutableCopy];
	[items removeObject:gSettings];
	if (!vc.isEditing) [items addObject:gSettings];
	if (![items isEqualToArray:now]) vc.navigationItem.leftBarButtonItems = items;
}

static void (*o_setNavigationItems)(id, SEL, BOOL, BOOL);
static void h_setNavigationItems(MPRecentsTableViewController *self, SEL _cmd, BOOL editing, BOOL animated) {
	if (!isHistory(self)) return o_setNavigationItems(self, _cmd, editing, animated);
	// 버튼을 다시 넣으면 열려 있던 설정 메뉴가 닫히므로 바꿀 것이 없으면 부르지 않는다. 순정 버튼은 줄이 있는지에 따라 달라진다.
	static BOOL hadRows;
	UINavigationItem *item = self.navigationItem;
	BOOL rows = self.recentCalls.count > 0;
	BOOL settled = !item.rightBarButtonItem == !rows || (gTogglingFilter && rows == hadRows);
	if (!self.isEditing && gSettings && [item.leftBarButtonItems containsObject:gSettings] && settled) return;
	hadRows = rows;
	o_setNavigationItems(self, _cmd, editing, animated);
	placeSettingsButton(self);
}

// 전화 앱은 켜질 때 이 함수로 탭의 배지를 정한다. 키패드로 켜져 목록이 아직 나타나지 않아도 탭 이름은 여기서 바뀐다.
static void (*o_updateTabBarItem)(id, SEL, unsigned long long);
static void h_updateTabBarItem(MPRecentsTableViewController *self, SEL _cmd, unsigned long long count) {
	replaceTabItem(self, TITLE);
	o_updateTabBarItem(self, _cmd, count);
}

// 순정 "지우기"는 어디서 누르든 통화 기록 전체를 지운다. 지금 보고 있는 구분의 항목만 지우게 바꾼다.
// 문자와 스팸은 목록에서 숨기기만 하고 메시지 앱의 문자는 지우지 않는다.
static void clearFilter(MPRecentsTableViewController *vc, MCMFilter filter) {
	PHRecentsController *data = vc.recentsController;
	switch (filter) {
		case MCMFilterAll:
			hideAll(NO);
			[data deleteAllRecentCalls];
			break;
		case MCMFilterCalls: [data deleteAllRecentCalls]; break;
		case MCMFilterMissed: [data deleteRecentCalls:rowsForFilter(data.recentCalls)]; break;
		case MCMFilterMessages: hideAll(NO); break;
		case MCMFilterSpam: hideAll(YES); break;
	}
	[vc setEditing:NO animated:NO];
	reloadList();
}

static void (*o_clear)(id, SEL, id);
static void h_clear(MPRecentsTableViewController *self, SEL _cmd, id sender) {
	if (!isHistory(self)) return o_clear(self, _cmd, sender);
	MCMFilter filter = gFilter;
	NSString *button = @[@"통화·문자 모두 지우기", @"모든 통화 지우기", @"모든 문자 숨기기", @"모든 부재중 전화 지우기", @"모든 스팸 숨기기"][filter];
	NSString *note = @[
		@"통화 기록을 모두 지우고 문자는 목록에서 숨깁니다. 메시지 앱의 문자와 스팸 목록은 그대로입니다.",
		@"통화 기록만 모두 지웁니다. 문자는 그대로입니다.",
		@"문자만 목록에서 숨깁니다. 메시지 앱의 문자와 통화 기록은 그대로입니다.",
		@"부재중 전화만 모두 지웁니다. 다른 통화와 문자는 그대로입니다.",
		@"스팸만 목록에서 숨깁니다. 메시지 앱의 문자와 통화 기록은 그대로입니다.",
	][filter];
	UIAlertController *sheet = [UIAlertController alertControllerWithTitle:nil message:note preferredStyle:UIAlertControllerStyleActionSheet];
	[sheet addAction:[UIAlertAction actionWithTitle:button style:UIAlertActionStyleDestructive handler:^(id _) { clearFilter(self, filter); }]];
	[sheet addAction:[UIAlertAction actionWithTitle:@"취소" style:UIAlertActionStyleCancel handler:nil]];
	[self presentViewController:sheet animated:YES completion:nil];
}

static void installRowHooks(void);

static void (*o_viewWillAppear)(id, SEL, BOOL);
static void h_viewWillAppear(MPRecentsTableViewController *self, SEL _cmd, BOOL animated) {
	if (!isHistory(self)) return o_viewWillAppear(self, _cmd, animated);
	gController = self;
	installRowHooks();
	o_viewWillAppear(self, _cmd, animated);
	// 비어 있으면 iOS는 목록이 끝에 닿았다고 볼 때 하단 탭 배경을 투명하게 만든다
	UITabBar *bar = self.tabBarController.tabBar;
	if (bar && !bar.scrollEdgeAppearance) bar.scrollEdgeAppearance = bar.standardAppearance;
	setUpHeader(self);
	// NiceCaller는 이 훅보다 바깥에서 검색창을 만든다. 그 다음 차례까지 없으면 직접 만든다.
	dispatch_async(dispatch_get_main_queue(), ^{
		MCMAttachPhoneSearch(self, YES);
		widenSearchBar(self);
	});
	refreshMessages(NO);
}

// 전화 앱은 마지막 스크롤 위치를 되살리는데 문자가 섞인 목록에서는 맞지 않는다. 새로 켰을 때는 맨 위에서 시작한다.
static void (*o_viewDidAppear)(id, SEL, BOOL);
static void h_viewDidAppear(MPRecentsTableViewController *self, SEL _cmd, BOOL animated) {
	o_viewDidAppear(self, _cmd, animated);
	if (!isHistory(self)) return;
	placeSettingsButton(self); // 그사이 다른 트윅이 왼쪽 버튼을 바꿨으면 다시 넣는다
	// NiceCaller는 이 훅보다 바깥에서 검색창을 준비하므로, 그 일이 끝난 다음에 다시 확인한다
	dispatch_async(dispatch_get_main_queue(), ^{ MCMAttachPhoneSearch(self, YES); });
	watchMessages();
	if (gPositioned) return;
	gPositioned = YES;
	moveTabsBelowTitle(self);
	widenSearchBar(self);
	MCMAttachPhoneSearch(self, NO);
	[self.navigationController.view layoutIfNeeded];
	scrollToTop(self);
}

static void (*o_viewWillLayout)(id, SEL);
static void h_viewWillLayout(MPRecentsTableViewController *self, SEL _cmd) {
	o_viewWillLayout(self, _cmd);
	if (!isHistory(self)) return;
	MCMAttachPhoneSearch(self, NO);
	// 상세 화면으로 넘어가는 중에는 건드리지 않는다
	UINavigationController *nav = self.navigationController;
	if (nav.topViewController != self || !self.view.window || ![self respondsToSelector:@selector(tableViewDisplayModeSegmentedControl)]) return;
	UIView *row = largeTitleRow(nav.navigationBar);
	if (!row || !nav.navigationBar.prefersLargeTitles || self.tableViewDisplayModeSegmentedControl.superview != row) moveTabsBelowTitle(self);
	else placeTabs(self.tableViewDisplayModeSegmentedControl, nav.navigationBar);
}

// exact는 같은 객체인지, 아니면 내용이 같은지
static BOOL sameCalls(NSArray<CHRecentCall *> *a, NSArray<CHRecentCall *> *b, BOOL exact) {
	if (a.count != b.count) return NO;
	for (NSUInteger i = 0; i < a.count; i++) {
		if (a[i] == b[i]) continue;
		if (exact || ![a[i].uniqueId isEqualToString:b[i].uniqueId] || a[i].callStatus != b[i].callStatus || ![a[i] isEqual:b[i]]) return NO;
	}
	return YES;
}

void MCMCatchUpCalls(void) {
	NSArray *calls = gController.recentsController.recentCalls;
	if (gCalls && calls.count && !sameCalls(gCalls, callsWithoutMessages(calls), NO)) reloadList();
}

static void (*o_reloadForCalls)(id, SEL, NSArray *);
static void h_reloadForCalls(MPRecentsTableViewController *self, SEL _cmd, NSArray *calls) {
	if (!NSThread.isMainThread || !isHistory(self)) return o_reloadForCalls(self, _cmd, calls);
	gController = self;
	// 거르는 일은 rowsForFilter가 하므로 순정의 "부재중만" 모드(1)는 쓰지 않는다
	Ivar mode = class_getInstanceVariable(object_getClass(self), "_tableViewDisplayMode");
	if (mode) *(long long *)((uint8_t *)(__bridge void *)self + ivar_getOffset(mode)) = 0;
	if ([self respondsToSelector:@selector(setContentUnavailableViewTitle:)])
		[self setContentUnavailableViewTitle:@[@"기록 없음", @"통화 없음", @"문자 없음", @"부재중 전화 없음", @"스팸 없음"][gFilter]];
	// NiceCaller는 검색어가 있는 동안 통화 목록을 자기가 거른 것으로 바꿔 돌려준다(이 트윅이 검색을 맡으면 빈 목록).
	// 그때는 마지막으로 받은 전체 목록을 쓴다.
	NSArray *real = callsWithoutMessages(calls ?: @[]);
	if (!real.count && self.navigationItem.searchController.isActive && gCalls.count) real = gCalls;
	if (!gCalls || !sameCalls(gCalls, real, YES)) {
		gCalls = real;
		dropMerged();
	}
	if (!gMerged[gFilter]) gMerged[gFilter] = [rowsForFilter(gCalls) copy];
	o_reloadForCalls(self, _cmd, [gMerged[gFilter] mutableCopy]); // 전화 앱이 줄을 지우며 고칠 수 있어 사본을 준다
}

// 원래 구현은 새 통화를 애니메이션으로 끼워 넣는데, 문자가 섞인 목록과 행 수가 어긋나면 크래시한다.
// 통화가 바뀔 때마다 통째로 다시 불러 그 경로를 피한다.
//
// 전화 앱은 앞으로 나올 때마다 바뀐 것이 없어도 이것을 두세 번 부른다. 그때마다 다시 그리면 화면이 잠깐씩 멈춘다.
static BOOL gContactsChanged; // 메인 스레드 전용. 통화는 같아도 이름이 달라졌을 수 있다
static void (*o_didChangeCalls)(id, SEL, id, NSArray *);
static void h_didChangeCalls(MPRecentsTableViewController *self, SEL _cmd, id controller, NSArray *calls) {
	if (!isHistory(self)) return o_didChangeCalls(self, _cmd, controller, calls);
	gController = self;
	if (NSThread.isMainThread && self.isViewLoaded && !self.isEditing) {
		if (!gContactsChanged && !self.dataSourceNeedsReload && gCalls.count && sameCalls(gCalls, callsWithoutMessages(calls ?: @[]), NO)) return;
		gContactsChanged = NO;
		[self reloadDataSourceForCalls:calls];
		self.dataSourceNeedsReload = NO;
	} else {
		self.dataSourceNeedsReload = YES;
	}
}

static UIImage *symbol(NSString *name) {
	return [UIImage systemImageNamed:name withConfiguration:[UIImageSymbolConfiguration configurationWithTextStyle:UIFontTextStyleHeadline
	                                                                                                         scale:UIImageSymbolScaleSmall]];
}

static const void *kIconView = &kIconView;

// 발신 통화 아이콘과 같은 위치에 따로 띄우는 아이콘 뷰.
// 전화 앱의 아이콘 자리(callTypeIconView)는 이미지가 있으면 행 높이가 76.33pt, 비어 있으면 78pt가 된다.
// 그 자리는 늘 비우고 아이콘은 여기에 그려서 수신·발신·문자 행의 높이를 78pt로 똑같이 맞춘다.
//
// 제목 라벨 안에 고정 좌표로 넣는다. 제목에 오토레이아웃 제약을 걸면 셀의 자동 높이 계산이 깨진다(10000pt가 됨).
static UIImageView *ownIconView(UITableViewCell *cell) {
	UILabel *title = [cell respondsToSelector:@selector(titleLabel)] ? ((MPRecentsTableViewCell *)cell).titleLabel : nil;
	if (!title) return nil;
	UIImageView *view = objc_getAssociatedObject(title, kIconView);
	if (view) return view;

	const CGFloat iconX = 12, titleX = 41.67; // 셀 안에서의 원래 아이콘과 제목의 왼쪽 위치
	CGSize size = symbol(@"phone.arrow.up.right.fill").size;
	view = [[UIImageView alloc] initWithFrame:CGRectMake(iconX - titleX, (title.bounds.size.height - size.height) / 2, size.width, size.height)];
	view.autoresizingMask = UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
	view.contentMode = UIViewContentModeScaleAspectFit;
	view.tintColor = UIColor.tertiaryLabelColor;
	[title addSubview:view];
	objc_setAssociatedObject(title, kIconView, view, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	return view;
}

// 셀에 남은 상태가 아니라 통화 정보로 정한다. 셀은 재사용되고 여러 트윅이 함께 고치므로,
// 전화 앱이 그려 둔 아이콘을 옮겨 오는 방식으로는 발신 아이콘이 가끔 사라진다.
static UIImage *iconForCall(CHRecentCall *call) {
	if (entryForCall(call)) return symbol(@"message.fill");
	// 순정은 발신에만 아이콘이 있다. 받은 전화와 부재중 전화는 들어오는 화살표로 표시한다.
	NSString *arrow = MCMIsOutgoing(call) ? @"arrow.up.right.fill" : @"arrow.down.left.fill";
	UIImage *video = [call respondsToSelector:@selector(mediaType)] && call.mediaType == 2 ? symbol([@"video." stringByAppendingString:arrow]) : nil;
	return video ?: symbol([@"phone." stringByAppendingString:arrow]);
}

static void applyIcon(UITableViewCell *cell, CHRecentCall *call) {
	UIImageView *slot = [cell respondsToSelector:@selector(callTypeIconView)] ? ((MPRecentsTableViewCell *)cell).callTypeIconView : nil;
	UIImageView *own = ownIconView(cell);
	if (!slot || !own) return;
	own.image = iconForCall(call);
	own.hidden = NO;
	// 이미 숨겨진 자리의 이미지만 비우면 높이를 다시 재지 않으므로 한 번 켰다가 숨긴다
	slot.hidden = NO;
	slot.image = nil;
	slot.hidden = YES;
	// NiceCaller는 차단한 번호의 표시를 같은 자리에 놓는다. 겹치지 않게 아이콘 바로 아래로 옮긴다.
	UIView *block = [cell respondsToSelector:@selector(blockView)] ? ((MPRecentsTableViewCell *)cell).blockView : nil;
	block.transform = CGAffineTransformMakeTranslation(-3, 24);
}

static UILabel *visibleDateLabel(UITableViewCell *cell) {
	MPRecentsTableViewCell *c = (MPRecentsTableViewCell *)cell;
	UILabel *label = [c respondsToSelector:@selector(ncdatelabel)] ? c.ncdatelabel : nil;
	if (label && !label.isHidden) return label;
	label = [c respondsToSelector:@selector(callerDateLabel)] ? c.callerDateLabel : nil;
	return label.isHidden ? nil : label;
}

static NSString *dateText(NSDate *date) {
	static NSDateFormatter *formatter;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		formatter = [NSDateFormatter new];
		formatter.locale = [NSLocale localeWithLocaleIdentifier:@"ko_KR"];
		formatter.calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
		formatter.dateFormat = @"yyyy-MM-dd (EEE)";
	});
	return [formatter stringFromDate:date];
}

// 날짜 칸에는 "어제\n15:31\n9s"처럼 여러 줄이 들어온다. 날짜와 시각은 통화 정보로 직접 쓰고,
// 나머지(통화 시간, Missed 등)만 다른 트윅이 쓴 것을 남긴다. ExactTimePhone이 시각을 또 붙여도 한 번만 나온다.
static NSString *dateColumn(NSString *incoming, NSDate *date, NSString *direction) {
	static NSDateFormatter *clock;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		clock = [NSDateFormatter new];
		clock.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
		clock.dateFormat = @"HH:mm";
	});
	NSMutableArray *lines = [NSMutableArray arrayWithObjects:dateText(date), [clock stringFromDate:date], nil];
	if (direction) {
		[lines addObject:direction]; // 문자에는 통화 시간("0s")이 의미가 없으므로 그 자리에 수신·발신을 쓴다
	} else {
		NSArray *given = [incoming componentsSeparatedByString:@"\n"];
		for (NSUInteger i = 1; i < given.count; i++) {
			NSString *line = [given[i] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
			if (line.length && ![lines containsObject:line] && !matches(line, @"^(오전|오후)? ?[0-9]{1,2}:[0-9]{2}(:[0-9]{2})?( ?[AaPp][Mm])?$"))
				[lines addObject:line];
		}
	}
	return [lines componentsJoinedByString:@"\n"];
}

static UILabel *cellLabel(UITableViewCell *cell, SEL name) {
	UILabel *label = [cell respondsToSelector:name] ? ((id (*)(id, SEL)) objc_msgSend)(cell, name) : nil;
	return [label isKindOfClass:UILabel.class] ? label : nil;
}

static void applyTexts(UITableViewCell *cell, CHRecentCall *call) {
	MCMEntry *e = entryForCall(call);
	NSDate *date = call.date;
	UILabel *dateLabel = visibleDateLabel(cell);
	if (date && dateLabel) {
		NSString *direction = !e ? nil : [e.messages.firstObject[kMCMFromMe] boolValue] ? @"발신" : @"수신";
		if (dateLabel.numberOfLines) dateLabel.numberOfLines = 0;
		MCMGuardLabel(dateLabel, ^(NSString *incoming) { return dateColumn(incoming, date, direction); });
	}

	// NiceCaller가 있으면 둘째 줄이 번호, 셋째 줄(ncsecondlabel)이 내용이다. 없으면 둘째 줄이 내용이다.
	UILabel *title = cellLabel(cell, @selector(titleLabel)), *second = cellLabel(cell, @selector(subtitleLabel));
	UILabel *third = cellLabel(cell, @selector(ncsecondlabel));
	if (!e) { // 통화 줄은 다른 트윅이 쓴 글자를 그대로 둔다
		MCMGuardLabel(title, nil);
		MCMGuardLabel(second, nil);
		MCMGuardLabel(third, nil);
		return;
	}
	NSString *name = entryTitle(e), *body = entryBody(e), *handle = withoutSuffix(e.messages.firstObject[kMCMHandle]);
	NSString *number = isServiceNumber(handle) ? @"대표번호" : domesticNumber(handle);
	BOOL threeLines = third && !third.isHidden;
	MCMGuardLabel(title, ^(NSString *incoming) { return name; });
	MCMGuardLabel(third, ^(NSString *incoming) { return body; });
	MCMGuardLabel(second, ^NSString *(NSString *incoming) {
		if (!threeLines) return body;
		return [incoming hasSuffix:@"\n"] ? [number stringByAppendingString:@"\n"] : number; // 줄바꿈은 NiceCaller가 셋째 줄 자리를 잡는 방법
	});
}

// 줄을 꾸미는 일은 두 번 한다. 여러 번 해도 결과가 같다.
// - cellForRow: 다른 트윅까지 셀을 다 만든 다음(가장 바깥 훅)
// - willDisplay: 화면에 나오기 직전. 그 사이에 다른 트윅이 고친 것을 바로잡는다
static UITableViewCell *(*o_cellForRow)(id, SEL, UITableView *, NSIndexPath *);
static UITableViewCell *h_cellForRow(MPRecentsTableViewController *self, SEL _cmd, UITableView *tableView, NSIndexPath *indexPath) {
	UITableViewCell *cell = o_cellForRow(self, _cmd, tableView, indexPath);
	if (!isHistory(self)) return cell;
	CHRecentCall *call = [self recentCallAtTableViewIndex:indexPath.row];
	applyIcon(cell, call);
	applyTexts(cell, call);
	return cell;
}

static void (*o_willDisplay)(id, SEL, UITableView *, UITableViewCell *, NSIndexPath *);
static void h_willDisplay(MPRecentsTableViewController *self, SEL _cmd, UITableView *tableView, UITableViewCell *cell, NSIndexPath *indexPath) {
	if (o_willDisplay) o_willDisplay(self, _cmd, tableView, cell, indexPath);
	if (!isHistory(self)) return;
	CHRecentCall *call = [self recentCallAtTableViewIndex:indexPath.row];
	applyIcon(cell, call);
	applyTexts(cell, call);
}

static void (*o_didSelect)(id, SEL, UITableView *, NSIndexPath *);
static void h_didSelect(MPRecentsTableViewController *self, SEL _cmd, UITableView *tableView, NSIndexPath *indexPath) {
	MCMEntry *e = entryForCall([self recentCallAtTableViewIndex:indexPath.row]);
	if (!e) return o_didSelect(self, _cmd, tableView, indexPath);
	if (tableView.isEditing) return;
	[tableView deselectRowAtIndexPath:indexPath animated:YES];
	openConversation(e);
}

static void (*o_accessory)(id, SEL, UITableView *, NSIndexPath *);
static void h_accessory(MPRecentsTableViewController *self, SEL _cmd, UITableView *tableView, NSIndexPath *indexPath) {
	MCMEntry *e = entryForCall([self recentCallAtTableViewIndex:indexPath.row]);
	if (e) showDetails(self, e);
	else o_accessory(self, _cmd, tableView, indexPath);
}

static void (*o_showDetails)(id, SEL, id, BOOL);
static void h_showDetails(id self, SEL _cmd, id call, BOOL animated) {
	MCMEntry *e = entryForCall(call);
	if (e) showDetails(self, e);
	else o_showDetails(self, _cmd, call, animated);
}

// 스와이프의 스팸 신고는 통화 신고용이라 문자 항목에는 쓰지 않는다.
static id (*o_reportAction)(id, SEL, id);
static id h_reportAction(id self, SEL _cmd, id call) {
	return entryForCall(call) ? nil : o_reportAction(self, _cmd, call);
}

// 문자 줄을 밀었을 때는 순정 삭제만 남긴다. "리포트"는 통화 신고 버튼이고, NiceCaller는 뒤에 차단 버튼을 덧붙인다.
// iOS 16 전화 앱은 아직 이 옛 방식으로 버튼을 만든다.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static NSArray *(*o_editActions)(id, SEL, UITableView *, NSIndexPath *);
static NSArray *h_editActions(MPRecentsTableViewController *self, SEL _cmd, UITableView *tableView, NSIndexPath *indexPath) {
	NSArray *actions = o_editActions(self, _cmd, tableView, indexPath);
	if (!entryForCall([self recentCallAtTableViewIndex:indexPath.row])) return actions;
	for (UITableViewRowAction *action in actions)
		if (action.style == UITableViewRowActionStyleDestructive) return @[action];
	return @[];
}
#pragma clang diagnostic pop

static void (*o_showReporting)(id, SEL, id);
static void h_showReporting(id self, SEL _cmd, id call) {
	if (!entryForCall(call)) o_showReporting(self, _cmd, call);
}

#pragma mark - 훅: 데이터 (PHRecentsController)

static id (*o_item)(id, SEL, id);
static id h_item(id self, SEL _cmd, id call) {
	MCMEntry *e = entryForCall(call);
	return e ? makeItem(e) : o_item(self, _cmd, call);
}

static id (*o_itemStyle)(id, SEL, id, long long);
static id h_itemStyle(id self, SEL _cmd, id call, long long style) {
	MCMEntry *e = entryForCall(call);
	return e ? makeItem(e) : o_itemStyle(self, _cmd, call, style);
}

static id (*o_itemCount)(id, SEL, id, unsigned long long);
static id h_itemCount(id self, SEL _cmd, id call, unsigned long long count) {
	MCMEntry *e = entryForCall(call);
	return e ? makeItem(e) : o_itemCount(self, _cmd, call, count);
}

static void (*o_deleteCalls)(id, SEL, NSArray *);
static void h_deleteCalls(id self, SEL _cmd, NSArray *calls) {
	NSMutableArray *entries = [NSMutableArray array];
	for (id call in calls) {
		MCMEntry *e = entryForCall(call);
		if (e) [entries addObject:e];
	}
	NSArray *real = callsWithoutMessages(calls);
	if (real.count) o_deleteCalls(self, _cmd, real);
	if (!entries.count) return;
	dispatch_async(dispatch_get_main_queue(), ^{ hideEntries(entries); });
	// 삭제 애니메이션이 끝난 뒤 목록을 실제 상태와 맞춘다
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 600 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ reloadList(); });
}

static void (*o_deleteAll)(id, SEL);
static void h_deleteAll(id self, SEL _cmd) {
	// 전체·전화에서만 허용한다. 다른 구분에서 어떤 경로로든 통화 기록이 통째로 지워지지 않게 막는다
	if (gFilter == MCMFilterAll || gFilter == MCMFilterCalls) o_deleteAll(self, _cmd);
}

// 행을 지워 이웃하게 된 항목을 전화 앱이 하나로 묶으려 할 때, 문자와 통화는 묶지 않는다.
static id (*o_coalesce)(id, SEL, id, id);
static id h_coalesce(id self, SEL _cmd, id a, id b) {
	return entryForCall(a) || entryForCall(b) ? nil : o_coalesce(self, _cmd, a, b);
}

// 어떤 경로로든 문자 항목으로 전화가 걸리지 않게 막는 마지막 안전장치
static void (*o_dial)(id, SEL, id);
static void h_dial(id self, SEL _cmd, id call) {
	MCMEntry *e = entryForCall(call);
	if (e) openConversation(e);
	else o_dial(self, _cmd, call);
}

static void (*o_join)(id, SEL, id);
static void h_join(id self, SEL _cmd, id call) {
	MCMEntry *e = entryForCall(call);
	if (e) openConversation(e);
	else o_join(self, _cmd, call);
}

#pragma mark - 설치

void MCMInstallMessagesSearch(void); // MessagesSearch.m
void MCMInstallMessagesDates(void); // MessagesDates.m

typedef struct { const char *selector; void *hook; void *original; } Hook;

static int installHooks(Class cls, const Hook *hooks, size_t n) {
	int installed = 0;
	for (size_t i = 0; i < n; i++) {
		SEL sel = sel_registerName(hooks[i].selector);
		if (!class_getInstanceMethod(cls, sel)) {
			os_log(gLog, "optional method missing: %{public}s", hooks[i].selector);
			continue;
		}
		MSHookMessageEx(cls, sel, (IMP)hooks[i].hook, (IMP *)hooks[i].original);
		installed++;
	}
	return installed;
}

static void requireMethods(Class cls, NSString *name, NSArray *selectors, NSMutableArray *missing) {
	if (!cls) {
		[missing addObject:name];
		return;
	}
	for (NSString *s in selectors)
		if (!class_getInstanceMethod(cls, NSSelectorFromString(s))) [missing addObject:[NSString stringWithFormat:@"%@ %@", name, s]];
}

#define HOOK(sel, name) {sel, (void *)h_##name, (void *)&o_##name}
#define COUNT(a) (sizeof(a) / sizeof(*(a)))

static const Hook kItemHooks[] = {
	HOOK("itemForRecentCall:", item),
	HOOK("itemForRecentCall:presentationStyle:", itemStyle),
	HOOK("itemForRecentCall:numberOfOccurences:", itemCount),
};

// 줄 하나를 다루는 훅은 목록이 처음 나타날 때 건다. 그때는 다른 트윅이 모두 올라와 있으므로, 트윅 이름순과
// 상관없이 이 훅들이 가장 바깥이 된다. 그래서 문자 줄은 여기서 끝나고 NiceCaller, TRCallHistory, ConfirmToDo 등
// 통화만 다루는 트윅에는 넘어가지 않는다. 통화 줄은 그대로 넘긴다.
// 문자 줄은 이 다음에 부르는 refreshMessages()가 처음 만들기 때문에 그 전에는 막을 것이 없다.
static void installRowHooks(void) {
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		const Hook dataHooks[] = {
			HOOK("deleteRecentCalls:", deleteCalls),
			HOOK("deleteAllRecentCalls", deleteAll),
			HOOK("coalesceRecentCall:withRecentCall:", coalesce),
			HOOK("performDialRequestForRecentCall:", dial),
			HOOK("performJoinRequestForRecentCall:", join),
		};
		const Hook rowHooks[] = {
			HOOK("tableView:cellForRowAtIndexPath:", cellForRow),
			HOOK("tableView:didSelectRowAtIndexPath:", didSelect),
			HOOK("tableView:accessoryButtonTappedForRowWithIndexPath:", accessory),
			HOOK("showRecentCallDetailsViewControllerForRecentCall:animated:", showDetails),
			HOOK("tableView:editActionsForRowAtIndexPath:", editActions),
			HOOK("reportSwipeActionForCall:", reportAction),
			HOOK("showReportingExtensionForCall:", showReporting),
		};
		Class VC = NSClassFromString(@"MPRecentsTableViewController"), RC = NSClassFromString(@"PHRecentsController");
		int n = installHooks(RC, kItemHooks, COUNT(kItemHooks)) + installHooks(RC, dataHooks, COUNT(dataHooks)) + installHooks(VC, rowHooks, COUNT(rowHooks));
		os_log(gLog, "installed %d row hooks", n);
	});
}

__attribute__((constructor)) static void init(void) {
	@autoreleasepool {
		if ([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.MobileSMS"]) {
			MCMInstallMessagesSearch();
			MCMInstallMessagesDates();
			return;
		}

		gLog = os_log_create("com.iiian.mcm", "tweak");
		gEntries = [NSMutableDictionary new];

		Class VC = NSClassFromString(@"MPRecentsTableViewController");
		Class RC = NSClassFromString(@"PHRecentsController");
		Class item = NSClassFromString(@"PHMutableRecentsItem") ?: NSClassFromString(@"PHRecentsItem");

		NSMutableArray *missing = [NSMutableArray array];
		requireMethods(VC, @"MPRecentsTableViewController", @[
			@"viewWillAppear:", @"reloadDataSourceForCalls:", @"recentsController:didChangeCalls:", @"recentCallAtTableViewIndex:",
			@"tableView:didSelectRowAtIndexPath:", @"recentsController", @"recentCalls", @"dataSourceNeedsReload", @"setDataSourceNeedsReload:", @"tableView",
		], missing);
		requireMethods(RC, @"PHRecentsController", @[@"recentCalls", @"deleteRecentCalls:", @"deleteAllRecentCalls"], missing);
		requireMethods(item, @"PHRecentsItem", @[
			@"setLocalizedTitle:", @"setLocalizedSubtitle:", @"setLocalizedCount:", @"setDate:",
		], missing);
		requireMethods(NSClassFromString(@"CHHandle"), @"CHHandle", @[@"initWithType:value:"], missing);
		requireMethods(NSClassFromString(@"CHRecentCall"), @"CHRecentCall", @[
			@"uniqueId", @"setUniqueId:", @"setCallerId:", @"setServiceProvider:", @"setRemoteParticipantHandles:", @"date",
			@"setDate:", @"callStatus", @"setCallStatus:", @"callerId",
		], missing);

		if (!missing.count) {
			BOOL any = NO;
			for (size_t i = 0; i < COUNT(kItemHooks); i++) any |= class_getInstanceMethod(RC, sel_registerName(kItemHooks[i].selector)) != NULL;
			if (!any) [missing addObject:@"PHRecentsController itemForRecentCall:"];
		}

		NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
		if (missing.count) {
			NSString *text = [@"이 iOS의 전화 앱 구조가 예상과 달라 꺼 두었습니다.\n" stringByAppendingString:[missing componentsJoinedByString:@"\n"]];
			[center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(id _) {
				reportProblem(text);
			}];
			return;
		}

		const Hook controllerHooks[] = {
			HOOK("viewWillAppear:", viewWillAppear),
			HOOK("viewDidAppear:", viewDidAppear),
			HOOK("viewWillLayoutSubviews", viewWillLayout),
			HOOK("selectedSegmentDidChangeForSender:", segmentChanged),
			HOOK("clearButtonAction:", clear),
			HOOK("reloadDataSourceForCalls:", reloadForCalls),
			HOOK("recentsController:didChangeCalls:", didChangeCalls),
			HOOK("setNavigationItemsForEditing:animated:", setNavigationItems),
			HOOK("updateTabBarItemWithCount:", updateTabBarItem),
		};
		Class titleLayout = NSClassFromString(@"_UINavigationBarLargeTitleViewLayout");
		const Hook titleHooks[] = {HOOK("_textHeightForSize:titleType:", titleHeight)};
		if (titleLayout && installHooks(titleLayout, titleHooks, COUNT(titleHooks))) gTitleExtra = TITLE_EXTRA;

		int n = installHooks(VC, controllerHooks, COUNT(controllerHooks));

		// iOS 16의 전화 앱에는 없는 메서드라 보통은 새로 추가된다
		SEL willDisplay = @selector(tableView:willDisplayCell:forRowAtIndexPath:);
		if (class_getInstanceMethod(VC, willDisplay)) MSHookMessageEx(VC, willDisplay, (IMP)h_willDisplay, (IMP *)&o_willDisplay);
		else class_addMethod(VC, willDisplay, (IMP)h_willDisplay, "v@:@@@");
		os_log(gLog, "installed %d hooks", n);

		[center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(id _) {
			if (gController.viewIfLoaded.window) refreshMessages(NO);
			watchMessages();
		}];
		[center addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(id _) {
			stopWatching();
		}];
		MCMObserveContacts(^{
			dispatch_async(workQueue(), ^{ [nameCache() removeAllObjects]; });
			dispatch_async(dispatch_get_main_queue(), ^{ gContactsChanged = YES; });
		});

		gFilter = shownFilters().firstObject.integerValue;
		refreshMessages(YES); // 미리 가져와서 목록이 처음 나올 때부터 문자가 섞여 있게 한다
	}
}
