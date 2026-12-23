// 검색 결과 화면. 메시지 앱과 전화 앱이 같은 것을 쓴다.
#pragma once
#import "MCMSearchIndex.h"

NSString *MCMWhenText(NSDate *date); // 2026-04-26 (수) 15:20

@interface MCMSearchView : UIView
@property (nonatomic, copy) void (^openMessage)(NSString *chatGuid, int64_t rowid);
@property (nonatomic, copy) void (^openCall)(id call);
@property (nonatomic, copy) void (^showCall)(id call); // 통화 줄의 ⓘ
- (void)show:(MCMResults *)results error:(NSString *)error;
- (void)showWaiting; // 이전 결과가 없을 때만 "찾는 중…"
- (void)clear;
@end
