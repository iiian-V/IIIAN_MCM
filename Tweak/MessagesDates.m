// 메시지 앱의 대화 화면에서 모든 문자 위에 날짜와 시각을 보여준다.
//
// 순정은 시간이 한참 벌어졌을 때만 시각 줄을 넣는다. 그 판단만 바꾸면 줄의 크기, 스크롤, 애니메이션은 순정이 그대로 처리한다.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <os/log.h>
#import <substrate.h>
#import "MCMSearchView.h"

@interface IMItem : NSObject
- (NSDate *)time;
@end

@interface IMMessageItem : IMItem
- (BOOL)isTypingMessage;
@end

@interface CKDateChatItem : NSObject
- (NSDate *)date;
@end

static Class gMessageItem;

static BOOL (*o_shouldAppendDate)(id, SEL, IMItem *, IMItem *);
static BOOL h_shouldAppendDate(id self, SEL _cmd, IMItem *item, IMItem *previous) {
	if (o_shouldAppendDate(self, _cmd, item, previous)) return YES;
	// 이름 변경 같은 안내 줄과 "입력 중" 표시는 순정 판단을 따른다
	return [item isKindOfClass:gMessageItem] && ![(IMMessageItem *)item isTypingMessage] && item.time != nil;
}

static NSAttributedString *(*o_loadText)(id, SEL);
static NSAttributedString *h_loadText(CKDateChatItem *self, SEL _cmd) {
	NSAttributedString *text = o_loadText(self, _cmd);
	NSDate *date = self.date;
	if (!text.length || !date) return text;
	// 순정은 요일을 굵게, 시각을 보통 굵기로 쓴다. 글꼴과 색은 시각 쪽(맨 끝)을 따른다.
	NSDictionary *style = [text attributesAtIndex:text.length - 1 effectiveRange:NULL];
	return [[NSAttributedString alloc] initWithString:MCMWhenText(date) attributes:style];
}

void MCMInstallMessagesDates(void) {
	Class rules = NSClassFromString(@"IMTranscriptChatItemRules"), stamp = NSClassFromString(@"CKDateChatItem");
	SEL should = NSSelectorFromString(@"_shouldAppendDateForItem:previousItem:"), load = NSSelectorFromString(@"loadTranscriptText");
	gMessageItem = NSClassFromString(@"IMMessageItem");
	if (!class_getInstanceMethod(rules, should) || !class_getInstanceMethod(stamp, load) ||
	    !class_getInstanceMethod(stamp, @selector(date)) || !class_getInstanceMethod(gMessageItem, @selector(time)) ||
	    !class_getInstanceMethod(gMessageItem, @selector(isTypingMessage)))
		return os_log_error(OS_LOG_DEFAULT, "IIIAN_MCM: Messages transcript has a different structure; leaving dates alone");
	MSHookMessageEx(rules, should, (IMP)h_shouldAppendDate, (IMP *)&o_shouldAppendDate);
	MSHookMessageEx(stamp, load, (IMP)h_loadText, (IMP *)&o_loadText);
}
