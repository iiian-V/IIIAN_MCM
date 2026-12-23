// 메시지 앱의 대화 화면에서는 모든 문자 위에, 대화 목록에서는 줄마다 날짜와 시각을 같은 형식으로 보여준다.
//
// 순정은 시간이 한참 벌어졌을 때만 시각 줄을 넣는다. 그 판단만 바꾸면 줄의 크기, 스크롤, 애니메이션은 순정이 그대로 처리한다.
#import <UIKit/UIKit.h>
#import <objc/message.h>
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

@interface CKDateLabel : UILabel
- (NSDate *)date;
- (NSString *)textForOverride;
@end

#pragma mark - 대화 화면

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

static void installTranscript(void) {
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

#pragma mark - 대화 목록

// 순정이 날짜 대신 다른 글자를 쓰라고 지정한 라벨이면 nil
static NSString *listText(CKDateLabel *label) {
	NSDate *date = label.date;
	return date && !label.textForOverride ? MCMWhenText(date) : nil;
}

static NSString *(*o_dateString)(id, SEL);
static NSString *h_dateString(CKDateLabel *self, SEL _cmd) {
	return listText(self) ?: o_dateString(self, _cmd);
}

static Class gDateLabelSuper;

// ExactTimeMessages는 줄을 배치할 때마다 이 라벨에 자기 형식을 쓴다. 누가 쓰든 같은 글자로 맞춘다.
static void h_setText(CKDateLabel *self, SEL _cmd, NSString *text) {
	struct objc_super parent = {self, gDateLabelSuper};
	((void (*)(struct objc_super *, SEL, NSString *))objc_msgSendSuper)(&parent, _cmd, listText(self) ?: text);
}

// 12시간제에서 순정이 시각 옆에 따로 그리는 "오전/오후". 24시간 형식에는 필요 없다.
static NSString *h_timeDesignator(CKDateLabel *self, SEL _cmd) {
	struct objc_super parent = {self, gDateLabelSuper};
	return listText(self) ? nil : ((NSString *(*)(struct objc_super *, SEL))objc_msgSendSuper)(&parent, _cmd);
}

// 일시가 길어진 만큼 이름이 잘리지 않도록 대화 화면의 일시와 같은 크기로 쓴다
static UIFont *(*o_listFont)(id, SEL);
static UIFont *h_listFont(id self, SEL _cmd) {
	UIFont *font = o_listFont(self, _cmd), *small = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption2];
	return font.pointSize > small.pointSize ? small : font;
}

static void installList(void) {
	Class label = NSClassFromString(@"CKDateLabel"), behavior = NSClassFromString(@"CKUIBehavior");
	SEL string = NSSelectorFromString(@"_dateString"), designator = NSSelectorFromString(@"timeDesignator"), font = NSSelectorFromString(@"conversationListDateFont");
	if (![label isSubclassOfClass:UILabel.class] || !class_getInstanceMethod(label, string) || !class_getInstanceMethod(label, designator) ||
	    !class_getInstanceMethod(label, @selector(date)) || !class_getInstanceMethod(label, @selector(textForOverride)) ||
	    !class_getInstanceMethod(behavior, font))
		return os_log_error(OS_LOG_DEFAULT, "IIIAN_MCM: Messages list has a different structure; leaving dates alone");
	gDateLabelSuper = class_getSuperclass(label);
	// 이 클래스에만 덧붙인다. 다른 라벨과 상위 클래스를 고치는 트윅(Ersatz 등)에는 영향이 없다.
	if (!class_addMethod(label, @selector(setText:), (IMP)h_setText, "v@:@") || !class_addMethod(label, designator, (IMP)h_timeDesignator, "@@:"))
		os_log_error(OS_LOG_DEFAULT, "IIIAN_MCM: date label already overrides a method");
	MSHookMessageEx(label, string, (IMP)h_dateString, (IMP *)&o_dateString);
	MSHookMessageEx(behavior, font, (IMP)h_listFont, (IMP *)&o_listFont);
}

void MCMInstallMessagesDates(void) {
	installTranscript();
	installList();
}
