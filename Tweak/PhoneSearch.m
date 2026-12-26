// 전화 앱 검색창에서 통화와 문자를 함께 찾는다. 결과 화면은 메시지 앱과 같다.
//
// 순정 전화 앱의 기록 화면에는 검색창이 없다. NiceCaller가 붙였으면 그것을 쓰고, 없으면 여기서 만든다.
// NiceCaller의 검색은 걸러 낸 통화를 목록에 다시 넣는 방식이라 문자가 섞인 목록과 맞지 않는다.
// 검색어를 받는 곳(searchResultsUpdater)을 여기로 바꾸고 목록 자체는 건드리지 않는다.
// 검색을 열 때 고른 구분(전체, 전화, 문자, 부재중 전화, 스팸) 안에서만 찾는다. 검색 중에는 구분 버튼이 가려져 바뀌지 않는다.
#import "MCMNumbers.h"
#import "MCMSearchView.h"
#import "PhoneApp.h"

@interface MPRecentsTableViewController (MCMSearch) <UITableViewDelegate>
- (void)showRecentCallDetailsViewControllerForRecentCall:(id)call animated:(BOOL)animated;
@end

@interface PHRecentsController (MCMSearch)
- (PHRecentsItem *)itemForRecentCall:(id)call;
- (void)performDialRequestForRecentCall:(id)call;
@end

static MCMRawIndex *loadFromDaemon(int64_t lastRow, int64_t count, BOOL *unchanged, NSString **error) {
	__block MCMRawIndex *index;
	__block NSString *failure = @"데몬 응답 없음";
	__block BOOL same = NO;
	NSXPCConnection *connection = MCMReaderConnection();
	id<MCMReaderProtocol> reader = [connection synchronousRemoteObjectProxyWithErrorHandler:^(NSError *e) {
		failure = [NSString stringWithFormat:@"데몬 연결 실패 (%@ %ld)", e.domain, (long)e.code];
	}];
	[reader fetchSearchIndexIfChangedFrom:lastRow count:count reply:^(NSData *header, NSData *rows, NSData *text, NSString *message) {
		same = !header && !message;
		index = header ? [MCMRawIndex indexWithHeader:header rows:rows text:text] : nil;
		failure = index || same ? nil : message ?: @"응답 형식 오류";
	}];
	[connection invalidate];
	*unchanged = same;
	*error = failure;
	return index;
}

static void openMessage(int64_t rowid) {
	NSXPCConnection *connection = MCMReaderConnection();
	[[connection remoteObjectProxyWithErrorHandler:^(NSError *e) { [connection invalidate]; }] fetchGuidForMessage:rowid reply:^(NSString *guid) {
		dispatch_async(dispatch_get_main_queue(), ^{
			[connection invalidate];
			NSString *escaped = [guid stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLHostAllowedCharacterSet];
			NSURL *url = escaped ? [NSURL URLWithString:[@"sms://open?message-guid=" stringByAppendingString:escaped]] : nil;
			if (url) [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
		});
	}];
}

static BOOL hasLetters(NSString *s) { return s && [s rangeOfCharacterFromSet:NSCharacterSet.letterCharacterSet].location != NSNotFound; }

// 국가 번호 없이 저장된 통화는 전화 앱이 연락처를 못 찾아 목록 자료에 번호만 들어 있다. 통화가 따로 아는 이름이 있으면 그것을 쓴다.
static NSString *callTitle(CHRecentCall *call, NSString *listed) {
	if (hasLetters(listed) || ![call respondsToSelector:@selector(callerNameForDisplay)]) return listed;
	NSString *name = call.callerNameForDisplay;
	return hasLetters(name) ? name : listed;
}

// itemForRecentCall:은 자기 큐에서 처리하므로 어느 스레드에서 불러도 된다.
static NSArray<MCMParty *> *partiesForCalls(NSArray<CHRecentCall *> *source, PHRecentsController *data) {
	NSMutableArray *calls = [NSMutableArray array];
	for (CHRecentCall *call in source) {
		PHRecentsItem *item = [data itemForRecentCall:call];
		NSString *number = withoutSuffix(call.callerId ?: @""), *pretty = prettyNumber(number);
		NSString *kind = call.callStatus == CALL_STATUS_MISSED ? @"부재중 전화" : MCMIsOutgoing(call) ? @"발신" : @"수신";
		MCMParty *p = [MCMParty new];
		NSString *title = callTitle(call, item.localizedTitle);
		p.title = title.length ? title : pretty.length ? pretty : @"발신자 정보 없음";
		p.detail = pretty.length ? [NSString stringWithFormat:@"%@ · %@", kind, pretty] : kind;
		p.key = MCMPartyKey(@[p.title, number, domesticNumber(number), pretty]);
		p.object = call;
		p.lastDate = call.date.timeIntervalSinceReferenceDate;
		[calls addObject:p];
	}
	return calls;
}

@interface MCMPhoneSearch : NSObject <UISearchResultsUpdating>
@property (nonatomic, weak) MPRecentsTableViewController *owner;
@property (nonatomic, strong) MCMSearchView *view;
@property (nonatomic, copy) NSArray<MCMParty *> *calls; // 검색을 시작할 때 만든다
@property (nonatomic) NSUInteger session; // 검색을 열고 닫을 때마다 는다. 지난 구분의 통화가 늦게 들어오는 것을 막는다
@end

@implementation MCMPhoneSearch

- (void)prepare {
	MCMSearchRefresh(NO);
	NSArray *source = MCMCallsForSearch();
	NSUInteger session = self.session;
	PHRecentsController *data = self.owner.recentsController;
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		NSArray *calls = partiesForCalls(source, data);
		dispatch_async(dispatch_get_main_queue(), ^{ if (self.session == session && !self.calls) self.calls = calls; });
	});
}

- (void)dial:(CHRecentCall *)call {
	MPRecentsTableViewController *vc = self.owner;
	// 목록의 줄을 누른 것과 똑같이 처리해서 다른 트윅의 발신 확인 등이 그대로 동작하게 한다
	NSUInteger row = [vc.recentCalls indexOfObject:call];
	if (row != NSNotFound) return [vc tableView:vc.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:row inSection:0]];
	// 검색하는 사이에 목록이 바뀌어 그 통화가 없을 때
	UIAlertController *alert = [UIAlertController alertControllerWithTitle:callTitle(call, [vc.recentsController itemForRecentCall:call].localizedTitle)
	                                                               message:@"전화를 걸까요?" preferredStyle:UIAlertControllerStyleAlert];
	[alert addAction:[UIAlertAction actionWithTitle:@"취소" style:UIAlertActionStyleCancel handler:nil]];
	[alert addAction:[UIAlertAction actionWithTitle:@"전화 걸기" style:UIAlertActionStyleDefault handler:^(id _) {
		[vc.recentsController performDialRequestForRecentCall:call];
	}]];
	[vc.presentedViewController ?: vc presentViewController:alert animated:YES completion:nil];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)controller {
	MPRecentsTableViewController *vc = self.owner;
	NSString *query = [controller.searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	if (!controller.isActive || !query.length) {
		MCMSearchCancel();
		self.view.hidden = YES;
		[self.view clear];
		self.calls = nil;
		self.session++;
		if (controller.isActive) [self prepare]; // 검색창을 연 순간. 치기 시작할 때쯤 준비된다
		// NiceCaller는 검색 중에 온 통화 변경을 목록에 전하지 않는다. 다 닫힌 다음에 직접 확인한다.
		else dispatch_async(dispatch_get_main_queue(), ^{ if (!controller.isActive) MCMCatchUpCalls(); });
		return;
	}
	if (!self.view) {
		self.view = [[MCMSearchView alloc] initWithFrame:vc.view.bounds];
		__weak MCMPhoneSearch *weakSelf = self;
		self.view.openMessage = ^(NSString *chat, int64_t rowid) { openMessage(rowid); };
		self.view.openCall = ^(id call) { [weakSelf dial:call]; };
		self.view.showCall = ^(id call) { [weakSelf.owner showRecentCallDetailsViewControllerForRecentCall:call animated:YES]; };
	}
	if (self.view.superview != vc.view) {
		self.view.frame = vc.view.bounds;
		[vc.view addSubview:self.view];
	}
	[vc.view bringSubviewToFront:self.view];
	self.view.hidden = NO;
	[self.view showWaiting];
	if (!self.calls) self.calls = partiesForCalls(MCMCallsForSearch(), vc.recentsController);
	MCMSearchView *view = self.view;
	MCMSearchRun(query, self.calls, MCMTextsForSearch(), ^(MCMResults *results, NSString *error) { [view show:results error:error]; });
}

@end

void MCMAttachPhoneSearch(MPRecentsTableViewController *vc, BOOL create) {
	static MCMPhoneSearch *search;
	// 결과를 보여주고 누르는 데 필요한 메서드가 없는 iOS에서는 원래 검색을 그대로 둔다
	PHRecentsController *data = vc.recentsController;
	if (![data respondsToSelector:@selector(itemForRecentCall:)] || ![data respondsToSelector:@selector(performDialRequestForRecentCall:)] ||
	    ![vc respondsToSelector:@selector(showRecentCallDetailsViewControllerForRecentCall:animated:)]) return;
	UISearchController *controller = vc.navigationItem.searchController;
	if (!controller) {
		if (!create) return;
		controller = [[UISearchController alloc] initWithSearchResultsController:nil];
		controller.obscuresBackgroundDuringPresentation = NO;
		vc.navigationItem.hidesSearchBarWhenScrolling = NO;
		vc.navigationItem.searchController = controller;
	}
	if (!search) {
		search = [MCMPhoneSearch new];
		MCMSearchSetUp(^MCMRawIndex *(int64_t lastRow, int64_t count, BOOL *unchanged, NSString **error) {
			return loadFromDaemon(lastRow, count, unchanged, error);
		});
	}
	search.owner = vc;
	if (controller.searchResultsUpdater != search) controller.searchResultsUpdater = search;
}
