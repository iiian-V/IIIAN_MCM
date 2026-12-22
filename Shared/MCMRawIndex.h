// 검색용으로 sms.db에서 읽은 자료. 메시지 앱은 직접 읽고, 권한이 없는 전화 앱은 데몬이 읽어 넘겨준다.
#pragma once
#import <Foundation/Foundation.h>

typedef struct {
	int64_t rowid;
	double date;             // 2001년 기준 초
	uint32_t raw, rawLength; // MCMRawIndex.text 안의 본문 위치 (UTF-8)
	int32_t person, chat;    // people / chats의 번호, person은 없으면 -1
	uint8_t fromMe, attachment;
	uint8_t unused[6]; // 프로세스 사이로 넘기므로 빈칸까지 정해 둔다
} MCMRow;

@interface MCMRawIndex : NSObject
@property (nonatomic, copy) NSArray<NSString *> *people;                         // 번호, 이메일, 발신자명
@property (nonatomic, copy) NSArray<NSDictionary<NSString *, id> *> *chats;      // 아래 키
@property (nonatomic, strong) NSData *rows;                                      // MCMRow 배열, 최신순
@property (nonatomic, strong) NSData *text;
@property (nonatomic) int64_t lastRow, count; // DB가 바뀌었는지 비교하는 값

// 바뀐 것이 없으면 nil을 돌려주고 *unchanged가 YES, 실패하면 nil과 *error
+ (instancetype)readIfChangedFrom:(int64_t)lastRow count:(int64_t)count unchanged:(BOOL *)unchanged error:(NSString **)error;
+ (NSString *)guidForMessage:(int64_t)rowid;

// 프로세스 사이로 넘길 때 rows와 text를 뺀 나머지
- (NSData *)header;
+ (instancetype)indexWithHeader:(NSData *)header rows:(NSData *)rows text:(NSData *)text;
@end

#define kMCMChatGuid @"guid"
#define kMCMChatHandle @"handle" // 1:1 대화 상대
#define kMCMChatName @"name"     // 이름을 정한 그룹
#define kMCMChatPeople @"people" // 그룹 참가자
#define kMCMChatGroup @"group"
#define kMCMChatJunk @"junk"
