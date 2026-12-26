// 트윅(전화 앱)과 데몬이 함께 쓰는 정의
#pragma once
#import <Foundation/Foundation.h>

// Dopamine(RootHide)의 launchd 훅은 "lh:" 접두사 서비스의 mach-lookup을 항상 허용한다.
// 접두사를 바꾸면 샌드박스가 걸린 전화 앱에서 접속이 막힌다.
#define MCM_SERVICE_NAME @"lh:com.iiian.mcm.reader"

// 메시지 딕셔너리 키
#define kMCMGuid @"guid"                 // NSString
#define kMCMChat @"chat"                 // NSNumber (chat ROWID)
#define kMCMHandle @"handle"             // NSString 전화번호/이메일/발신자명
#define kMCMParticipants @"participants" // NSArray<NSString>, 그룹 대화만
#define kMCMGroupName @"groupName"       // NSString, 이름을 정한 그룹만
#define kMCMFromMe @"fromMe"             // NSNumber BOOL
#define kMCMBody @"body"                 // NSString
#define kMCMDate @"date"                 // NSDate
#define kMCMJunk @"junk"                 // NSNumber BOOL, 메시지 앱이 정크로 분류한 대화

@protocol MCMReaderProtocol
// limit은 일반 문자와 정크에 각각 적용된다.
// 성공: binary plist(일반 문자 최신순, 이어서 정크 최신순), error=nil / 실패: data=nil, error=이유
- (void)fetchRecentMessagesWithLimit:(NSInteger)limit
                               reply:(void (^)(NSData *data, NSString *error))reply;

// 검색용 전체 자료(MCMRawIndex). lastRow와 count가 지금 DB와 같으면 모두 nil로 답한다.
- (void)fetchSearchIndexIfChangedFrom:(int64_t)lastRow
                                count:(int64_t)count
                                reply:(void (^)(NSData *header, NSData *rows, NSData *text, NSString *error))reply;
// 문자가 늘거나 줄거나 스팸 분류가 바뀔 때까지 기다렸다가 답한다. state는 지난번 답을 그대로 넘긴다(처음에는 nil, 바로 답한다).
// 그만 기다리려면 연결을 끊는다.
- (void)waitForChangeFrom:(NSString *)state reply:(void (^)(NSString *state))reply;
- (void)fetchGuidForMessage:(int64_t)rowid reply:(void (^)(NSString *guid))reply;
@end
