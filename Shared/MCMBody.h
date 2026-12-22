// sms.db의 text / attributedBody에서 화면에 보일 본문을 꺼낸다. 데몬과 메시지 검색이 함께 쓴다.
#pragma once
#import <Foundation/Foundation.h>
#import "MCMTypedStream.h"

static inline NSString *MCMCleanBody(NSString *s) {
	// U+FFFC는 첨부가 있던 자리 표시 문자
	s = [s stringByReplacingOccurrencesOfString:@"\uFFFC" withString:@""];
	return [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static inline NSString *MCMMessageBody(NSString *text, const uint8_t *blob, int length) {
	NSString *body = MCMCleanBody(text);
	size_t off, len;
	if (!body.length && blob && length > 0 && mcm_typedstream_text(blob, (size_t)length, &off, &len))
		body = MCMCleanBody([[NSString alloc] initWithBytes:blob + off length:len encoding:NSUTF8StringEncoding]);
	return body ?: @"";
}
