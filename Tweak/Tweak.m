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
#import "MCMProtocol.h"

#define TITLE @"History"
#define SIDE_MARGIN 8 // 구분 버튼과 검색창의 좌우 여백
#define FETCH_LIMIT 5000 // 통화 기록이 몇 달 전까지 있으므로 문자도 그만큼 거슬러 올라간다
#define UID_PREFIX @"IIIAN_MCM:"
#define HIDDEN_GUIDS_KEY @"IIIAN_MCM.hiddenGuids"
#define HIDDEN_BEFORE_KEY @"IIIAN_MCM.hiddenBefore"
#define HIDDEN_SPAM_BEFORE_KEY @"IIIAN_MCM.hiddenSpamBefore"
#define MAX_HIDDEN_GUIDS 3000
// 통화가 이만큼 있으면 가장 오래된 통화보다 더 오래된 문자는 보여주지 않는다.
#define FULL_CALL_LIST 50

#pragma mark - 비공개 클래스

@interface CHHandle : NSObject
+ (instancetype)normalizedPhoneNumberHandleForValue:(NSString *)value isoCountryCode:(NSString *)code;
- (instancetype)initWithType:(long long)type value:(NSString *)value;
@end

@interface CHRecentCall : NSObject
@property (nonatomic, copy) NSString *uniqueId;
@property (nonatomic, copy) NSString *callerId;
@property (nonatomic, copy) NSString *serviceProvider;
@property (nonatomic, copy) NSSet *remoteParticipantHandles;
@property (nonatomic, retain) NSDate *date;
@property (nonatomic) unsigned callStatus;
@property (nonatomic) BOOL read;
@end

@interface PHRecentsItem : NSObject
@property (nonatomic, copy) NSString *localizedTitle;
@property (nonatomic, copy) NSString *localizedSubtitle;
@property (nonatomic, copy) NSString *localizedCount;
@property (nonatomic, copy) NSString *localizedValidHandlesTitle;
@property (nonatomic, retain) NSDate *date;
@end

@interface PHRecentsController : NSObject
@property (copy) NSArray *recentCalls;
- (void)deleteRecentCalls:(NSArray *)calls;
- (void)deleteAllRecentCalls;
@end

@interface MPRecentsTableViewController : UIViewController
@property (readonly) PHRecentsController *recentsController;
@property (retain) NSMutableArray *recentCalls;
@property (readonly) UITableView *tableView;
@property BOOL dataSourceNeedsReload;
@property (readonly) UISegmentedControl *tableViewDisplayModeSegmentedControl;
- (void)setContentUnavailableViewTitle:(NSString *)title;
- (void)setNavigationItemsForEditing:(BOOL)editing animated:(BOOL)animated;
- (CHRecentCall *)recentCallAtTableViewIndex:(long long)index;
- (void)reloadDataSourceForCalls:(NSArray *)calls;
@end

@interface MPRecentsTableViewCell : UITableViewCell
@property (readonly) UIImageView *callTypeIconView; // 발신 통화 아이콘이 나오는 왼쪽 자리
@property (readonly) UILabel *titleLabel;
@property (readonly) UILabel *callerDateLabel;      // 순정 날짜 칸
@property (readonly) UILabel *ncdatelabel;          // NiceCaller가 순정 날짜 칸을 숨기고 대신 띄우는 칸
@end

@interface CNPhoneNumber (MCMPrivate)
- (NSString *)formattedStringValue;
@end

#pragma mark - 문자 항목

@interface MCMEntry : NSObject
@property (nonatomic, copy) NSArray<NSDictionary *> *messages; // 최신순, 1개 이상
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
static MCMFilter gFilter; // 메인 스레드 전용. 저장하지 않으므로 앱을 새로 켜면 항상 전체

#define CALL_STATUS_MISSED 8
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

static BOOL matches(NSString *s, NSString *regex) {
	return [s rangeOfString:regex options:NSRegularExpressionSearch].location != NSNotFound;
}

// iOS는 필터링한 발신자 번호 뒤에 "(filtered)" 같은 꼬리표를 붙여 저장한다.
// 대화를 열 때는 원본이 필요하고, 표시와 연락처 검색에는 꼬리표를 뗀다.
static NSString *withoutSuffix(NSString *handle) {
	return [handle stringByReplacingOccurrencesOfString:@"\\([a-z_]+\\)$" withString:@"" options:NSRegularExpressionSearch
	                                              range:NSMakeRange(0, handle.length)];
}

// 1588-0000 같은 대표번호는 지역번호 0이 붙지 않는다.
static BOOL isServiceNumber(NSString *handle) {
	return matches(handle, @"^(\\+82)?1[5-8][0-9]{6}$");
}

// +821012345678 → 01012345678, +8215880000 → 15880000. 국내 번호가 아니면 그대로 둔다.
static NSString *domesticNumber(NSString *handle) {
	if (![handle hasPrefix:@"+82"]) return handle;
	NSString *rest = [handle substringFromIndex:3];
	return isServiceNumber(handle) ? rest : [@"0" stringByAppendingString:rest];
}

// 셀의 번호 줄에 쓰는 값. 0으로 시작하는 국내 번호를 넣으면 NiceCaller가 문자 내용 자리를
// 업체명으로 덮어쓴다. "+82 "(공백 포함)로 두면 덮어쓰지 않고, Ersatz의 "+82 " → "0" 규칙에도 맞는다.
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

static CHRecentCall *makeCall(NSString *uid, NSDictionary *m) {
	NSString *value = withoutSuffix(m[kMCMHandle]);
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

static id makeItem(MCMEntry *e) {
	NSDictionary *m = e.messages.firstObject;
	PHRecentsItem *item = [(NSClassFromString(@"PHMutableRecentsItem") ?: NSClassFromString(@"PHRecentsItem")) new];
	NSArray *lines = [m[kMCMBody] componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
	NSString *body = [lines componentsJoinedByString:@" "];
	if (body.length > 100)
		body = [body substringWithRange:[body rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 100)]];
	item.localizedTitle = entryTitle(e);
	// iOS 16의 셀은 제목을 이 속성에서 읽는다
	if ([item respondsToSelector:@selector(setLocalizedValidHandlesTitle:)]) item.localizedValidHandlesTitle = item.localizedTitle;
	item.localizedSubtitle = body; // 수신·발신은 날짜 칸에 나온다 (h_willDisplay)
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
}

static void hideAll(BOOL spam) {
	[NSUserDefaults.standardUserDefaults setObject:[NSDate date] forKey:spam ? HIDDEN_SPAM_BEFORE_KEY : HIDDEN_BEFORE_KEY];
	if (spam) gSpam = @[];
	else gMessages = @[];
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
	if (name.length) return name;

	// 국내에서 쓰는 모양으로. 00으로 시작하는 국제발신 번호와 문자로 된 발신자명은 그대로 둔다.
	NSString *domestic = domesticNumber(handle);
	if (email || !matches(domestic, @"^\\+?[0-9]+$") || [domestic hasPrefix:@"00"]) return domestic;
	number = [CNPhoneNumber phoneNumberWithStringValue:domestic];
	if ([number respondsToSelector:@selector(formattedStringValue)]) name = number.formattedStringValue;
	return name.length ? name : domestic;
}

static NSDictionary *namesForMessages(NSArray *messages) {
	NSMutableDictionary *cache = nameCache();
	CNContactStore *store = [CNContactStore new];
	for (NSDictionary *m in messages) {
		NSString *handle = m[kMCMHandle];
		if (!cache[handle]) cache[handle] = lookUpName(store, handle);
	}
	return [cache copy];
}

static BOOL isValidMessage(NSDictionary *m) {
	return [m isKindOfClass:NSDictionary.class] && [m[kMCMGuid] isKindOfClass:NSString.class] &&
	       [m[kMCMHandle] isKindOfClass:NSString.class] && [m[kMCMBody] isKindOfClass:NSString.class] &&
	       [m[kMCMDate] isKindOfClass:NSDate.class] && [m[kMCMChat] isKindOfClass:NSNumber.class];
}

static void applyMessages(NSArray *messages, NSDictionary *names) {
	NSMutableArray *normal = [NSMutableArray array], *spam = [NSMutableArray array];
	for (NSDictionary *m in visibleMessages(messages)) [[m[kMCMJunk] boolValue] ? spam : normal addObject:m];
	if ([normal isEqualToArray:gMessages] && [spam isEqualToArray:gSpam] && [names isEqualToDictionary:gNames]) return;
	gMessages = normal;
	gSpam = spam;
	@synchronized(gEntries) {
		gNames = names;
	}
	reloadList();
}

// 메인 스레드에서 부른다. 바뀐 것이 없으면 화면을 건드리지 않는다.
static void refreshMessages(void) {
	if (gFetching) return;
	gFetching = YES;

	SEL init = NSSelectorFromString(@"initWithMachServiceName:options:");
	NSXPCConnection *connection = ((NSXPCConnection * (*)(id, SEL, NSString *, NSUInteger)) objc_msgSend)(
		[NSXPCConnection alloc], init, MCM_SERVICE_NAME, 0);
	connection.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(MCMReaderProtocol)];
	[connection resume];

	void (^finish)(NSArray *, NSDictionary *, NSString *) = ^(NSArray *messages, NSDictionary *names, NSString *error) {
		dispatch_async(dispatch_get_main_queue(), ^{
			gFetching = NO;
			[connection invalidate];
			if (messages) applyMessages(messages, names);
			else reportProblem([@"문자 기록을 가져오지 못했습니다.\n" stringByAppendingString:error ?: @""]);
		});
	};
	id<MCMReaderProtocol> reader = [connection remoteObjectProxyWithErrorHandler:^(NSError *e) {
		finish(nil, nil, [NSString stringWithFormat:@"데몬 연결 실패 (%@ %ld)", e.domain, (long)e.code]);
	}];
	[reader fetchRecentMessagesWithLimit:FETCH_LIMIT reply:^(NSData *data, NSString *error) {
		dispatch_async(workQueue(), ^{
			NSArray *messages = data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:nil] : nil;
			if (![messages isKindOfClass:NSArray.class]) return finish(nil, nil, error ?: @"응답 형식 오류");
			messages = [messages filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(id m, id _) {
				return isValidMessage(m);
			}]];
			finish(messages, namesForMessages(messages), nil);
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
static void moveTabsBelowTitle(MPRecentsTableViewController *vc) {
	if (![vc respondsToSelector:@selector(tableViewDisplayModeSegmentedControl)]) return;
	UISegmentedControl *control = vc.tableViewDisplayModeSegmentedControl;
	UINavigationBar *bar = vc.navigationController.navigationBar;
	UIView *row = largeTitleRow(bar);
	if (!row) return; // 구조가 다르면 원래 자리(윗줄)에 그대로 둔다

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
		control.frame = CGRectMake(SIDE_MARGIN, 8 + gTitleExtra, bar.bounds.size.width - 2 * SIDE_MARGIN, 34);
		control.autoresizingMask = UIViewAutoresizingFlexibleWidth;
		[row addSubview:control];
	}
}

static void setUpHeader(MPRecentsTableViewController *vc) {
	vc.title = TITLE;
	vc.navigationItem.title = TITLE;
	// 탭이 전환되는 도중에 바꾸면 선택 표시(파란색)가 풀리므로 전환이 끝난 뒤에 바꾼다
	dispatch_async(dispatch_get_main_queue(), ^{ replaceTabItem(vc, TITLE); });

	if (![vc respondsToSelector:@selector(tableViewDisplayModeSegmentedControl)]) return;
	UISegmentedControl *control = vc.tableViewDisplayModeSegmentedControl;
	NSArray *titles = filterTitles();
	if (control.numberOfSegments != titles.count) {
		[control removeAllSegments];
		for (NSUInteger i = 0; i < titles.count; i++) [control insertSegmentWithTitle:titles[i] atIndex:i animated:NO];
		control.apportionsSegmentWidthsByContent = NO; // 칸 폭을 모두 같게
		NSDictionary *font = @{NSFontAttributeName: [UIFont systemFontOfSize:13 weight:UIFontWeightMedium]};
		[control setTitleTextAttributes:font forState:UIControlStateNormal];
		[control setTitleTextAttributes:font forState:UIControlStateSelected];
	}
	control.selectedSegmentIndex = gFilter;
	moveTabsBelowTitle(vc);
	widenSearchBar(vc);
}

static void scrollToTop(MPRecentsTableViewController *vc) {
	UITableView *table = vc.tableView;
	[table layoutIfNeeded];
	[table setContentOffset:CGPointMake(0, -table.adjustedContentInset.top) animated:NO];
}

static void (*o_segmentChanged)(id, SEL, UISegmentedControl *);
static void h_segmentChanged(MPRecentsTableViewController *self, SEL _cmd, UISegmentedControl *sender) {
	if (sender != self.tableViewDisplayModeSegmentedControl) return o_segmentChanged(self, _cmd, sender);
	NSInteger index = sender.selectedSegmentIndex;
	if (index < 0 || index >= (NSInteger)filterTitles().count) return;
	[self setEditing:NO animated:NO];
	gFilter = index;
	reloadList();
	if ([self respondsToSelector:@selector(setNavigationItemsForEditing:animated:)]) [self setNavigationItemsForEditing:NO animated:NO];
	scrollToTop(self);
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

static void (*o_viewWillAppear)(id, SEL, BOOL);
static void h_viewWillAppear(MPRecentsTableViewController *self, SEL _cmd, BOOL animated) {
	gController = self;
	o_viewWillAppear(self, _cmd, animated);
	// 비어 있으면 iOS는 목록이 끝에 닿았다고 볼 때 하단 탭 배경을 투명하게 만든다
	UITabBar *bar = self.tabBarController.tabBar;
	if (bar && !bar.scrollEdgeAppearance) bar.scrollEdgeAppearance = bar.standardAppearance;
	setUpHeader(self);
	refreshMessages();
}

// 전화 앱은 마지막 스크롤 위치를 되살리는데 문자가 섞인 목록에서는 맞지 않는다. 새로 켰을 때는 맨 위에서 시작한다.
static void (*o_viewDidAppear)(id, SEL, BOOL);
static void h_viewDidAppear(MPRecentsTableViewController *self, SEL _cmd, BOOL animated) {
	o_viewDidAppear(self, _cmd, animated);
	static BOOL positioned;
	if (positioned) return;
	positioned = YES;
	moveTabsBelowTitle(self);
	widenSearchBar(self);
	[self.navigationController.view layoutIfNeeded];
	scrollToTop(self);
}

static void (*o_viewWillLayout)(id, SEL);
static void h_viewWillLayout(MPRecentsTableViewController *self, SEL _cmd) {
	o_viewWillLayout(self, _cmd);
	// 상세 화면으로 넘어가는 중에는 건드리지 않는다
	UINavigationController *nav = self.navigationController;
	if (nav.topViewController != self || !self.view.window || ![self respondsToSelector:@selector(tableViewDisplayModeSegmentedControl)]) return;
	UIView *row = largeTitleRow(nav.navigationBar);
	if (row && self.tableViewDisplayModeSegmentedControl.superview != row) moveTabsBelowTitle(self);
}

static void (*o_reloadForCalls)(id, SEL, NSArray *);
static void h_reloadForCalls(MPRecentsTableViewController *self, SEL _cmd, NSArray *calls) {
	gController = self;
	if (!NSThread.isMainThread) return o_reloadForCalls(self, _cmd, calls);
	// 거르는 일은 rowsForFilter가 하므로 순정의 "부재중만" 모드(1)는 쓰지 않는다
	Ivar mode = class_getInstanceVariable(object_getClass(self), "_tableViewDisplayMode");
	if (mode) *(long long *)((uint8_t *)(__bridge void *)self + ivar_getOffset(mode)) = 0;
	if ([self respondsToSelector:@selector(setContentUnavailableViewTitle:)])
		[self setContentUnavailableViewTitle:@[@"기록 없음", @"통화 없음", @"문자 없음", @"부재중 전화 없음", @"스팸 없음"][gFilter]];
	o_reloadForCalls(self, _cmd, rowsForFilter(calls));
}

// 원래 구현은 새 통화를 애니메이션으로 끼워 넣는데, 문자가 섞인 목록과 행 수가 어긋나면 크래시한다.
// 통화가 바뀔 때마다 통째로 다시 불러 그 경로를 피한다.
static void (*o_didChangeCalls)(id, SEL, id, NSArray *);
static void h_didChangeCalls(MPRecentsTableViewController *self, SEL _cmd, id controller, NSArray *calls) {
	gController = self;
	if (NSThread.isMainThread && self.isViewLoaded && !self.isEditing) {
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

static UITableViewCell *(*o_cellForRow)(id, SEL, UITableView *, NSIndexPath *);
static UITableViewCell *h_cellForRow(MPRecentsTableViewController *self, SEL _cmd, UITableView *tableView, NSIndexPath *indexPath) {
	UITableViewCell *cell = o_cellForRow(self, _cmd, tableView, indexPath);
	UIImageView *slot = [cell respondsToSelector:@selector(callTypeIconView)] ? ((MPRecentsTableViewCell *)cell).callTypeIconView : nil;
	UIImageView *own = ownIconView(cell);
	if (!slot || !own) return cell;

	CHRecentCall *call = [self recentCallAtTableViewIndex:indexPath.row];
	if (entryForCall(call)) own.image = symbol(@"message.fill");
	else if (call.callStatus == CALL_STATUS_MISSED) own.image = symbol(@"phone.arrow.down.left.fill"); // 순정에는 부재중 아이콘이 없다
	else own.image = slot.isHidden ? nil : slot.image; // 숨긴 자리에는 재사용 전 이미지가 남아 있을 수 있다

	// 이미 숨겨진 자리의 이미지만 비우면 높이를 다시 재지 않으므로 한 번 켰다가 숨긴다
	slot.hidden = NO;
	slot.image = nil;
	slot.hidden = YES;
	return cell;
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

// 날짜 칸은 "어제\n15:31\n9s"처럼 여러 줄이고 시간과 통화 시간은 다른 트윅이 붙인다. 첫 줄만 바꾼다.
// 다른 트윅들이 셀을 다 만든 다음이어야 하므로 화면에 나오기 직전에 한다.
static void (*o_willDisplay)(id, SEL, UITableView *, UITableViewCell *, NSIndexPath *);
static void h_willDisplay(MPRecentsTableViewController *self, SEL _cmd, UITableView *tableView, UITableViewCell *cell, NSIndexPath *indexPath) {
	if (o_willDisplay) o_willDisplay(self, _cmd, tableView, cell, indexPath);
	CHRecentCall *call = [self recentCallAtTableViewIndex:indexPath.row];
	UILabel *label = visibleDateLabel(cell);
	if (!call.date || !label.text.length) return;
	NSMutableArray *lines = [[label.text componentsSeparatedByString:@"\n"] mutableCopy];
	lines[0] = dateText(call.date);
	MCMEntry *e = entryForCall(call);
	if (e) {
		// 문자에는 통화 시간("0s")이 의미가 없으므로 그 자리에 수신·발신을 쓴다
		if (lines.count > 2) [lines removeObjectsInRange:NSMakeRange(2, lines.count - 2)];
		[lines addObject:[e.messages.firstObject[kMCMFromMe] boolValue] ? @"발신" : @"수신"];
	}
	label.text = [lines componentsJoinedByString:@"\n"];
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

// 문자 줄을 밀었을 때는 삭제만 남긴다. "리포트"는 통화 신고 버튼이다.
// iOS 16 전화 앱은 아직 이 옛 방식으로 버튼을 만든다.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static NSArray *(*o_editActions)(id, SEL, UITableView *, NSIndexPath *);
static NSArray *h_editActions(MPRecentsTableViewController *self, SEL _cmd, UITableView *tableView, NSIndexPath *indexPath) {
	NSArray *actions = o_editActions(self, _cmd, tableView, indexPath);
	if (!entryForCall([self recentCallAtTableViewIndex:indexPath.row])) return actions;
	return [actions filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(UITableViewRowAction *action, id _) {
		return action.style == UITableViewRowActionStyleDestructive;
	}]];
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

__attribute__((constructor)) static void init(void) {
	@autoreleasepool {
		gLog = os_log_create("com.iiian.mcm", "tweak");
		gEntries = [NSMutableDictionary new];

		Class VC = NSClassFromString(@"MPRecentsTableViewController");
		Class RC = NSClassFromString(@"PHRecentsController");
		Class item = NSClassFromString(@"PHMutableRecentsItem") ?: NSClassFromString(@"PHRecentsItem");

		NSMutableArray *missing = [NSMutableArray array];
		requireMethods(VC, @"MPRecentsTableViewController", @[
			@"viewWillAppear:", @"reloadDataSourceForCalls:", @"recentsController:didChangeCalls:", @"recentCallAtTableViewIndex:",
			@"tableView:didSelectRowAtIndexPath:", @"recentsController", @"recentCalls", @"setDataSourceNeedsReload:",
		], missing);
		requireMethods(RC, @"PHRecentsController", @[@"recentCalls", @"deleteRecentCalls:", @"deleteAllRecentCalls"], missing);
		requireMethods(item, @"PHRecentsItem", @[
			@"setLocalizedTitle:", @"setLocalizedSubtitle:", @"setLocalizedCount:", @"setDate:",
		], missing);
		requireMethods(NSClassFromString(@"CHHandle"), @"CHHandle", @[@"initWithType:value:"], missing);
		requireMethods(NSClassFromString(@"CHRecentCall"), @"CHRecentCall", @[
			@"uniqueId", @"setUniqueId:", @"setCallerId:", @"setServiceProvider:", @"setRemoteParticipantHandles:", @"date",
			@"setDate:", @"setCallStatus:",
		], missing);

		const Hook itemHooks[] = {
			HOOK("itemForRecentCall:", item),
			HOOK("itemForRecentCall:presentationStyle:", itemStyle),
			HOOK("itemForRecentCall:numberOfOccurences:", itemCount),
		};
		if (!missing.count) {
			BOOL any = NO;
			for (size_t i = 0; i < COUNT(itemHooks); i++) any |= class_getInstanceMethod(RC, sel_registerName(itemHooks[i].selector)) != NULL;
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
			HOOK("tableView:cellForRowAtIndexPath:", cellForRow),
			HOOK("tableView:didSelectRowAtIndexPath:", didSelect),
			HOOK("tableView:accessoryButtonTappedForRowWithIndexPath:", accessory),
			HOOK("showRecentCallDetailsViewControllerForRecentCall:animated:", showDetails),
			HOOK("tableView:editActionsForRowAtIndexPath:", editActions),
			HOOK("reportSwipeActionForCall:", reportAction),
			HOOK("showReportingExtensionForCall:", showReporting),
		};
		const Hook dataHooks[] = {
			HOOK("deleteRecentCalls:", deleteCalls),
			HOOK("deleteAllRecentCalls", deleteAll),
			HOOK("coalesceRecentCall:withRecentCall:", coalesce),
			HOOK("performDialRequestForRecentCall:", dial),
			HOOK("performJoinRequestForRecentCall:", join),
		};
		Class titleLayout = NSClassFromString(@"_UINavigationBarLargeTitleViewLayout");
		const Hook titleHooks[] = {HOOK("_textHeightForSize:titleType:", titleHeight)};
		if (titleLayout && installHooks(titleLayout, titleHooks, COUNT(titleHooks))) gTitleExtra = TITLE_EXTRA;

		int n = installHooks(RC, itemHooks, COUNT(itemHooks));
		n += installHooks(RC, dataHooks, COUNT(dataHooks));
		n += installHooks(VC, controllerHooks, COUNT(controllerHooks));

		// iOS 16의 전화 앱에는 없는 메서드라 보통은 새로 추가된다
		SEL willDisplay = @selector(tableView:willDisplayCell:forRowAtIndexPath:);
		if (class_getInstanceMethod(VC, willDisplay)) MSHookMessageEx(VC, willDisplay, (IMP)h_willDisplay, (IMP *)&o_willDisplay);
		else class_addMethod(VC, willDisplay, (IMP)h_willDisplay, "v@:@@@");
		os_log(gLog, "installed %d hooks", n);

		[center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(id _) {
			if (gController.viewIfLoaded.window) refreshMessages();
		}];
		[center addObserverForName:CNContactStoreDidChangeNotification object:nil queue:nil usingBlock:^(id _) {
			dispatch_async(workQueue(), ^{ [nameCache() removeAllObjects]; });
		}];
	}
}
