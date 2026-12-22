// 전화번호 표기. 전화 앱과 메시지 앱 쪽이 함께 쓴다.
#pragma once
#import <Contacts/Contacts.h>

@interface CNPhoneNumber (MCMPrivate)
- (NSString *)formattedStringValue;
@end

static inline BOOL matches(NSString *s, NSString *regex) {
	return [s rangeOfString:regex options:NSRegularExpressionSearch].location != NSNotFound;
}

// iOS는 필터링한 발신자 번호 뒤에 "(filtered)" 같은 꼬리표를 붙여 저장한다.
// 대화를 열 때는 원본이 필요하고, 표시와 연락처 검색에는 꼬리표를 뗀다.
static inline NSString *withoutSuffix(NSString *handle) {
	return [handle stringByReplacingOccurrencesOfString:@"\\([a-z_]+\\)$" withString:@"" options:NSRegularExpressionSearch
	                                              range:NSMakeRange(0, handle.length)];
}

// 1588-0000 같은 대표번호는 지역번호 0이 붙지 않는다.
static inline BOOL isServiceNumber(NSString *handle) {
	return matches(handle, @"^(\\+82)?1[5-8][0-9]{6}$");
}

// +821012345678 → 01012345678, +8215880000 → 15880000. 국내 번호가 아니면 그대로 둔다.
static inline NSString *domesticNumber(NSString *handle) {
	if (![handle hasPrefix:@"+82"]) return handle;
	NSString *rest = [handle substringFromIndex:3];
	return isServiceNumber(handle) ? rest : [@"0" stringByAppendingString:rest];
}

// 국내에서 쓰는 모양(010-1234-5678)으로. 00으로 시작하는 국제발신 번호와 문자로 된 발신자명은 그대로 둔다.
static inline NSString *prettyNumber(NSString *handle) {
	NSString *domestic = domesticNumber(handle), *text = nil;
	if (!matches(domestic, @"^\\+?[0-9]+$") || [domestic hasPrefix:@"00"]) return domestic;
	CNPhoneNumber *number = [CNPhoneNumber phoneNumberWithStringValue:domestic];
	if ([number respondsToSelector:@selector(formattedStringValue)]) text = number.formattedStringValue;
	return text.length ? text : domestic;
}
