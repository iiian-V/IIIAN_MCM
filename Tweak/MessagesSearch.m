// 메시지 앱 검색 교체.
//
// 순정 검색은 Spotlight 색인에 물어보는 방식이라 메시지를 3건만 보여주고, 글자를 칠 때마다 화면이 멈춘다.
// 여기서는 sms.db를 메시지 앱 안에서 읽기 전용으로 읽어 메모리에 색인을 만들고 모두 찾는다(MCMSearchIndex).
#import <objc/runtime.h>
#import <os/log.h>
#import <substrate.h>
#import "MCMSearchView.h"

@interface CKMessagesController : UIViewController
- (void)showConversationAndMessageForChatGUID:(NSString *)chat messageGUID:(NSString *)message animate:(BOOL)animate;
@end

@interface CKSearchViewController : UIViewController
- (void)cancelCurrentQuery;
@end

static void openMessage(UIView *view, NSString *chat, int64_t rowid) {
	NSString *guid = [MCMRawIndex guidForMessage:rowid];
	Class cls = NSClassFromString(@"CKMessagesController");
	UIViewController *vc = view.window.rootViewController;
	while (vc && ![vc isKindOfClass:cls]) vc = vc.childViewControllers.firstObject;
	if (!guid || !vc) return os_log_error(OS_LOG_DEFAULT, "IIIAN_MCM: cannot open search result");
	[view.window endEditing:YES];
	[(CKMessagesController *)vc showConversationAndMessageForChatGUID:chat messageGUID:guid animate:YES];
}

static MCMSearchView *searchView(UIViewController *vc, BOOL create) {
	static const void *key = &key;
	MCMSearchView *view = objc_getAssociatedObject(vc, key);
	if (!view && create) {
		view = [[MCMSearchView alloc] initWithFrame:vc.view.bounds];
		__weak MCMSearchView *weakView = view;
		view.openMessage = ^(NSString *chat, int64_t rowid) { openMessage(weakView, chat, rowid); };
		objc_setAssociatedObject(vc, key, view, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	}
	return view;
}

static NSUInteger gUpdates; // 메인 스레드 전용

static void (*o_update)(id, SEL, UISearchController *);
static void h_update(CKSearchViewController *self, SEL _cmd, UISearchController *controller) {
	// 대화 목록의 검색만 바꾼다. 대화 상세의 사진·링크 검색 등은 그대로 둔다.
	if (![controller.delegate isKindOfClass:NSClassFromString(@"CKConversationListCollectionViewController")] ||
	    controller.searchResultsController != self)
		return o_update(self, _cmd, controller);

	NSString *query = [controller.searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	BOOL tokens = controller.searchBar.searchTextField.tokens.count > 0; // 순정의 "사람" 토큰을 고른 상태
	NSUInteger update = ++gUpdates;

	if (!query.length || tokens) {
		MCMSearchCancel();
		MCMSearchView *view = searchView(self, NO);
		view.hidden = YES;
		[view clear];
		if (tokens || !controller.isActive) return o_update(self, _cmd, controller);
		// 순정의 추천 화면(최근 상대, 링크, 사진)은 만드는 동안 화면이 멈춘다. 키보드가 올라온 뒤로 미룬다.
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 450 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
			if (gUpdates == update) o_update(self, _cmd, controller);
		});
		return;
	}

	if ([self respondsToSelector:@selector(cancelCurrentQuery)]) [self cancelCurrentQuery];
	MCMSearchView *view = searchView(self, YES);
	if (view.superview != self.view) {
		view.frame = self.view.bounds;
		[self.view addSubview:view];
	}
	[self.view bringSubviewToFront:view];
	view.hidden = NO;
	[view showWaiting];
	MCMSearchRun(query, nil, MCMTextsAll, ^(MCMResults *results, NSString *error) { [view show:results error:error]; });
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
	MCMSearchRefresh(NO);
}

void MCMInstallMessagesSearch(void) {
	Class results = NSClassFromString(@"CKSearchViewController"), list = NSClassFromString(@"CKConversationListCollectionViewController");
	SEL update = @selector(updateSearchResultsForSearchController:), present = @selector(willPresentSearchController:);
	SEL show = @selector(showConversationAndMessageForChatGUID:messageGUID:animate:), search = NSSelectorFromString(@"searchWithText:");
	if (!class_getInstanceMethod(results, update) || !class_getInstanceMethod(list, present) ||
	    !class_getInstanceMethod(NSClassFromString(@"CKMessagesController"), show))
		return os_log_error(OS_LOG_DEFAULT, "IIIAN_MCM: Messages search has a different structure; leaving it alone");

	MCMSearchSetUp(^MCMRawIndex *(int64_t lastRow, int64_t count, BOOL *unchanged, NSString **error) {
		return [MCMRawIndex readIfChangedFrom:lastRow count:count unchanged:unchanged error:error];
	});
	MSHookMessageEx(results, update, (IMP)h_update, (IMP *)&o_update);
	MSHookMessageEx(list, present, (IMP)h_willPresent, (IMP *)&o_willPresent);
	if (class_getInstanceMethod(results, search)) MSHookMessageEx(results, search, (IMP)h_searchWithText, (IMP *)&o_searchWithText);

	// 처음 검색할 때 기다리지 않도록 앱이 켜지고 조금 뒤에 미리 만들어 둔다
	__block id token = [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
	                                                                   object:nil queue:nil usingBlock:^(id _) {
		[NSNotificationCenter.defaultCenter removeObserver:token];
		token = nil;
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ MCMSearchRefresh(YES); });
	}];
}
