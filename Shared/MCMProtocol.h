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

@protocol MCMReaderProtocol
// 성공: binary plist(최신순 메시지 배열), error=nil / 실패: data=nil, error=이유
- (void)fetchRecentMessagesWithLimit:(NSInteger)limit
                               reply:(void (^)(NSData *data, NSString *error))reply;
@end
