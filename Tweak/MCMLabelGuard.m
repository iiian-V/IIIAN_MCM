#import "MCMLabelGuard.h"
#import <objc/runtime.h>
#import <substrate.h>

// 잠근 라벨에만 붙는 상태. 이것이 없는 라벨은 훅에서 바로 지나간다.
//
// 라벨의 클래스를 바꾸는 방식(object_setClass)은 쓰면 안 된다. 셀을 배치하는 NUIContainerView가 라벨을 KVO로
// 지켜보고 있어서, 클래스를 바꾸면 셀이 해제될 때 앱이 죽는다.
@interface MCMLabelState : NSObject
@property (nonatomic, copy) MCMLabelFilter filter;
@property (nonatomic, copy) NSString *raw; // 다른 쪽이 마지막에 쓴 글자
@property (nonatomic) BOOL writing;
@end
@implementation MCMLabelState
@end

static const void *kState = &kState;

static void (*o_setText)(UILabel *, SEL, NSString *);
static void h_setText(UILabel *self, SEL _cmd, NSString *text) {
	MCMLabelState *state = objc_getAssociatedObject(self, kState);
	if (!state || state.writing) return o_setText(self, _cmd, text);
	state.raw = text;
	state.writing = YES;
	o_setText(self, _cmd, state.filter ? state.filter(text) : text);
	state.writing = NO;
}

static void (*o_setAttributedText)(UILabel *, SEL, NSAttributedString *);
static void h_setAttributedText(UILabel *self, SEL _cmd, NSAttributedString *text) {
	MCMLabelState *state = objc_getAssociatedObject(self, kState);
	if (!state.filter || state.writing) return o_setAttributedText(self, _cmd, text);
	self.text = text.string;
}

void MCMGuardLabel(UILabel *label, MCMLabelFilter filter) {
	// 처음 쓸 때는 모든 트윅이 올라온 뒤라 Ersatz보다 바깥에 걸린다. 여기서 정한 글자에 Ersatz의 치환이 적용된다.
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		MSHookMessageEx(UILabel.class, @selector(setText:), (IMP)h_setText, (IMP *)&o_setText);
		MSHookMessageEx(UILabel.class, @selector(setAttributedText:), (IMP)h_setAttributedText, (IMP *)&o_setAttributedText);
	});
	MCMLabelState *state = label ? objc_getAssociatedObject(label, kState) : nil;
	if (!label || (!filter && !state.filter)) return;
	if (!state) {
		state = [MCMLabelState new];
		state.raw = label.text;
		objc_setAssociatedObject(label, kState, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	}
	state.filter = filter;
	label.text = state.raw;
}
