// 검색 색인과 찾기. 화면은 MCMSearchView, 앱별 연결은 MessagesSearch와 PhoneSearch가 맡는다.
#pragma once
#import <UIKit/UIKit.h>
#import "MCMRawIndex.h"
#import "MCMSearch.h"

@interface MCMParty : NSObject // 사람, 대화, 또는 통화 한 줄
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *detail; // 통화만
@property (nonatomic, copy) NSData *key;      // 이름과 번호를 접어 이어 붙인 것
@property (nonatomic, copy) NSString *guid;   // 대화만
@property (nonatomic, strong) id object;      // 통화만: CHRecentCall
@property (nonatomic) BOOL group, junk;
@property (nonatomic) int64_t lastRow;
@property (nonatomic) double lastDate;
@end

// 만든 뒤에는 바뀌지 않으므로 어느 스레드에서 읽어도 된다.
@interface MCMIndex : NSObject
@property (nonatomic, strong) MCMRawIndex *raw;
@property (nonatomic, strong) NSData *spans, *folded; // 줄마다 접은 본문의 위치(NSRange 대신 uint32_t 두 개)
@property (nonatomic, copy) NSArray<MCMParty *> *people, *chats;
@end

// 강조 표시할 말. 초성이면 term.units로, 아니면 word로 찾는다.
@interface MCMWord : NSObject
@property (nonatomic, copy) NSString *word;
@property (nonatomic) mcm_term term;
- (NSRange)rangeIn:(NSString *)text from:(NSUInteger)from;
@end

@interface MCMResults : NSObject
@property (nonatomic, strong) MCMIndex *index;
@property (nonatomic, copy) NSArray<MCMWord *> *words;
@property (nonatomic, copy) NSArray<MCMParty *> *calls, *chats;
@property (nonatomic, strong) NSData *rows; // 찾은 줄의 번호(uint32_t), 최신순
@end

NSData *MCMPartyKey(NSArray<NSString *> *parts);

// 연락처가 실제로 바뀌었을 때만 changed를 부른다. 어느 스레드에서 불릴지는 정해져 있지 않다.
void MCMObserveContacts(void (^changed)(void));

// 자료를 가져오는 방법. 검색용 큐에서 불린다. 바뀐 것이 없으면 *unchanged를 YES로 하고 nil.
typedef MCMRawIndex * (^MCMLoader)(int64_t lastRow, int64_t count, BOOL *unchanged, NSString **error);
void MCMSearchSetUp(MCMLoader loader);
void MCMSearchRefresh(BOOL onlyIfMissing); // 새 메시지나 연락처 변경이 있으면 색인을 다시 만든다
void MCMSearchCancel(void);

typedef NS_ENUM(NSInteger, MCMTexts) { MCMTextsAll, MCMTextsNormal, MCMTextsJunk, MCMTextsNone }; // 찾을 문자의 범위

// 메인 스레드에서 부르고 done도 메인 스레드에서 불린다. 그사이 다른 검색이나 취소가 있으면 done은 불리지 않는다.
void MCMSearchRun(NSString *query, NSArray<MCMParty *> *calls, MCMTexts texts, void (^done)(MCMResults *results, NSString *error));
