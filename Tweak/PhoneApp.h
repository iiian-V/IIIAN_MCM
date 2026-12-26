// 전화 앱의 비공개 클래스와, 전화 앱 쪽 파일들이 함께 쓰는 함수
#pragma once
#import <UIKit/UIKit.h>
#import "MCMProtocol.h"
#import "MCMSearchIndex.h"

@interface CHHandle : NSObject
+ (instancetype)normalizedPhoneNumberHandleForValue:(NSString *)value isoCountryCode:(NSString *)code;
- (instancetype)initWithType:(long long)type value:(NSString *)value;
@end

@interface CHRecentCall : NSObject
@property (nonatomic, copy) NSString *uniqueId;
@property (nonatomic, copy) NSString *callerId;
@property (nonatomic, readonly) NSString *callerNameForDisplay;
@property (nonatomic, copy) NSString *serviceProvider;
@property (nonatomic, copy) NSSet *remoteParticipantHandles;
@property (nonatomic, retain) NSDate *date;
@property (nonatomic) unsigned callStatus;
@property (nonatomic) BOOL read;
@property (nonatomic) long long mediaType; // 2 = 영상
@end

#define CALL_STATUS_MISSED 8
static inline BOOL MCMIsOutgoing(CHRecentCall *call) { return call.callStatus == 2 || call.callStatus == 16; } // 16 = 받지 않은 발신

@interface PHRecentsItem : NSObject
@property (nonatomic, copy) NSString *localizedTitle;
@property (nonatomic, copy) NSString *localizedSubtitle;
@property (nonatomic, copy) NSString *localizedCount;
@property (nonatomic, copy) NSString *localizedValidHandlesTitle;
@property (nonatomic, retain) NSDate *date;
@end

@interface PHRecentsController : NSObject
@property (copy) NSArray *recentCalls;
- (void)deleteRecentCalls:(NSArray *)calls;
- (void)deleteAllRecentCalls;
@end

@interface MPRecentsTableViewController : UIViewController
@property (readonly) PHRecentsController *recentsController;
@property (retain) NSMutableArray *recentCalls;
@property (readonly) UITableView *tableView;
@property BOOL dataSourceNeedsReload;
@property (readonly) UISegmentedControl *tableViewDisplayModeSegmentedControl;
- (void)setContentUnavailableViewTitle:(NSString *)title;
- (void)setNavigationItemsForEditing:(BOOL)editing animated:(BOOL)animated;
- (CHRecentCall *)recentCallAtTableViewIndex:(long long)index;
- (void)reloadDataSourceForCalls:(NSArray *)calls;
@end

@interface MPRecentsTableViewCell : UITableViewCell
@property (readonly) UIImageView *callTypeIconView; // 발신 통화 아이콘이 나오는 왼쪽 자리
@property (readonly) UILabel *titleLabel;
@property (readonly) UILabel *subtitleLabel;
@property (readonly) UILabel *callerDateLabel;      // 순정 날짜 칸
@property (readonly) UILabel *ncdatelabel;          // NiceCaller가 순정 날짜 칸을 숨기고 대신 띄우는 칸
@property (readonly) UIImageView *blockView;        // NiceCaller의 차단 표시. 아이콘 자리에 겹쳐 놓는다
@property (readonly) UILabel *ncsecondlabel;        // NiceCaller의 셋째 줄 (번호 아래)
@end

NSArray *MCMCallsForSearch(void);             // 지금 고른 구분에서 찾을 통화. 메인 스레드에서 부른다 (Tweak.m)
MCMTexts MCMTextsForSearch(void);             // 지금 고른 구분에서 찾을 문자 (Tweak.m)
void MCMCatchUpCalls(void);                   // 검색하는 동안 놓친 통화가 있으면 목록을 다시 만든다 (Tweak.m)
NSXPCConnection *MCMReaderConnection(void);   // 데몬 연결. 다 쓰면 invalidate한다 (Tweak.m)
// 검색창에 문자 검색을 붙인다. 여러 번 불러도 된다. create면 검색창이 없을 때 만든다 (PhoneSearch.m)
void MCMAttachPhoneSearch(MPRecentsTableViewController *vc, BOOL create);
