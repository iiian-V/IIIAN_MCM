#import "MCMSearchView.h"

#define COLLAPSED_ROWS 3 // 통화와 대화는 "모두 보기"를 누르기 전까지 이만큼만

NSString *MCMWhenText(NSDate *date) {
	static NSDateFormatter *formatter;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		formatter = [NSDateFormatter new];
		formatter.locale = [NSLocale localeWithLocaleIdentifier:@"ko_KR"];
		formatter.calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
		formatter.dateFormat = @"yyyy-MM-dd (EEE) HH:mm";
	});
	return [formatter stringFromDate:date];
}

static NSString *whenText(double date) { return MCMWhenText([NSDate dateWithTimeIntervalSinceReferenceDate:date]); }

static NSAttributedString *highlighted(NSString *text, NSArray<MCMWord *> *words, UIFont *font, UIColor *color) {
	NSMutableAttributedString *s = [[NSMutableAttributedString alloc] initWithString:text
	                                                                      attributes:@{NSFontAttributeName: font, NSForegroundColorAttributeName: color}];
	NSDictionary *mark = @{
		NSForegroundColorAttributeName: UIColor.systemBlueColor,
		NSFontAttributeName: [UIFont systemFontOfSize:font.pointSize weight:UIFontWeightSemibold],
	};
	for (MCMWord *word in words) {
		NSRange r = {0, 0};
		while ((r = [word rangeIn:text from:NSMaxRange(r)]).location != NSNotFound && r.length) [s addAttributes:mark range:r];
	}
	return s;
}

// 두 줄 안에 찾은 말이 보이도록 그 앞부분부터 보여준다.
static NSString *snippet(NSString *body, NSArray<MCMWord *> *words) {
	NSArray *lines = [body componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
	NSString *text = [[lines filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]] componentsJoinedByString:@" "];
	NSUInteger first = NSNotFound;
	for (MCMWord *word in words) {
		NSRange r = [word rangeIn:text from:0];
		if (r.location != NSNotFound) first = MIN(first, r.location);
	}
	NSUInteger start = first == NSNotFound || first < 30 ? 0 : first - 15;
	if (start) start = [text rangeOfComposedCharacterSequenceAtIndex:start].location;
	NSRange range = NSMakeRange(start, MIN(text.length - start, 160));
	if (range.length) range = [text rangeOfComposedCharacterSequencesForRange:range];
	return [start ? @"…" : @"" stringByAppendingString:[text substringWithRange:range]];
}

@interface MCMSearchCell : UITableViewCell
@property (nonatomic, strong) UILabel *title, *when, *body;
@end

@implementation MCMSearchCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)identifier {
	if (!(self = [super initWithStyle:style reuseIdentifier:identifier])) return nil;
	self.backgroundColor = UIColor.clearColor;
	_title = [UILabel new];
	_when = [UILabel new];
	_when.font = [UIFont systemFontOfSize:13];
	_when.textColor = UIColor.secondaryLabelColor;
	_when.textAlignment = NSTextAlignmentRight;
	_body = [UILabel new];
	_body.numberOfLines = 2;
	for (UIView *v in @[_title, _when, _body]) [self.contentView addSubview:v];
	return self;
}
- (void)layoutSubviews {
	[super layoutSubviews];
	CGRect b = CGRectInset(self.contentView.bounds, 16, 0);
	CGFloat whenWidth = ceil(_when.intrinsicContentSize.width);
	_when.frame = CGRectMake(CGRectGetMaxX(b) - whenWidth, 9, whenWidth, 20);
	_title.frame = CGRectMake(b.origin.x, 8, b.size.width - whenWidth - 8, 22);
	CGFloat height = [_body sizeThatFits:CGSizeMake(b.size.width, CGFLOAT_MAX)].height;
	_body.frame = CGRectMake(b.origin.x, 31, b.size.width, MIN(height, b.size.height - 35));
}
@end

typedef NS_ENUM(NSInteger, Section) { SectionCalls, SectionChats, SectionMessages, SectionCount };

@interface MCMSearchView () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) UILabel *status;
@property (nonatomic, strong) MCMResults *results;
@property (nonatomic, strong) NSMutableIndexSet *expanded; // "모두 보기"를 누른 묶음
@end

@implementation MCMSearchView

- (instancetype)initWithFrame:(CGRect)frame {
	if (!(self = [super initWithFrame:frame])) return nil;
	self.backgroundColor = UIColor.systemBackgroundColor;
	self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

	_table = [[UITableView alloc] initWithFrame:self.bounds style:UITableViewStylePlain];
	_table.autoresizingMask = self.autoresizingMask;
	_table.dataSource = self;
	_table.delegate = self;
	_table.rowHeight = 76; // 고정 높이라서 결과가 수천 건이어도 바로 뜬다
	_table.estimatedRowHeight = 0;
	_table.sectionHeaderTopPadding = 0;
	_table.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
	_table.tableFooterView = [UIView new];
	[_table registerClass:MCMSearchCell.class forCellReuseIdentifier:@"cell"];
	[self addSubview:_table];

	_status = [UILabel new];
	_status.textColor = UIColor.secondaryLabelColor;
	_status.font = [UIFont systemFontOfSize:17];
	[self addSubview:_status];

	[NSNotificationCenter.defaultCenter addObserver:self selector:@selector(keyboardChanged:)
	                                           name:UIKeyboardWillChangeFrameNotification object:nil];
	return self;
}

- (void)keyboardChanged:(NSNotification *)note {
	if (!self.window) return;
	CGRect keyboard = [self convertRect:[note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue] fromView:nil];
	CGFloat covered = MAX(0, CGRectGetMaxY(self.bounds) - keyboard.origin.y - self.safeAreaInsets.bottom);
	_table.contentInset = UIEdgeInsetsMake(0, 0, covered, 0);
	_table.verticalScrollIndicatorInsets = _table.contentInset;
}

- (void)layoutSubviews {
	[super layoutSubviews];
	[_status sizeToFit];
	_status.center = CGPointMake(CGRectGetMidX(self.bounds), self.safeAreaInsets.top + 80);
}

- (void)show:(MCMResults *)results error:(NSString *)error {
	BOOL empty = !results.calls.count && !results.chats.count && !results.rows.length;
	[self setResults:results status:!empty ? nil : error ?: @"결과 없음"];
}

- (void)showWaiting {
	if (!self.results) [self setResults:nil status:@"찾는 중…"];
}

- (void)clear { [self setResults:nil status:nil]; }

- (void)setResults:(MCMResults *)results status:(NSString *)status {
	self.results = results;
	self.expanded = [NSMutableIndexSet indexSet];
	_status.text = status;
	[self setNeedsLayout];
	[_table reloadData];
	[_table layoutIfNeeded]; // 새 길이를 먼저 반영해야 이전 결과의 스크롤 위치로 되돌아가지 않는다
	[_table setContentOffset:CGPointMake(0, -_table.adjustedContentInset.top) animated:NO];
}

- (NSInteger)total:(NSInteger)section {
	if (section == SectionMessages) return self.results.rows.length / sizeof(uint32_t);
	return section == SectionCalls ? self.results.calls.count : self.results.chats.count;
}

- (MCMRow)rowAt:(NSInteger)i {
	const MCMRow *rows = self.results.index.raw.rows.bytes;
	return rows[((const uint32_t *)self.results.rows.bytes)[i]];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return SectionCount; }

- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
	NSInteger total = [self total:section];
	return section == SectionMessages || [self.expanded containsIndex:section] ? total : MIN(total, COLLAPSED_ROWS);
}

- (CGFloat)tableView:(UITableView *)table heightForRowAtIndexPath:(NSIndexPath *)path {
	return path.section == SectionMessages ? 76 : path.section == SectionCalls ? 58 : 40;
}

- (CGFloat)tableView:(UITableView *)table heightForHeaderInSection:(NSInteger)section { return [self total:section] ? 32 : 0; }

- (UIView *)tableView:(UITableView *)table viewForHeaderInSection:(NSInteger)section {
	NSInteger total = [self total:section];
	if (!total) return nil;
	UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, table.bounds.size.width, 32)];
	header.backgroundColor = UIColor.secondarySystemBackgroundColor;
	UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(16, 0, 220, 32)];
	label.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
	NSString *number = [NSNumberFormatter localizedStringFromNumber:@(total) numberStyle:NSNumberFormatterDecimalStyle];
	label.text = [NSString stringWithFormat:@[@"통화 %@건", @"대화 %@개", @"메시지 %@건"][section], number];
	[header addSubview:label];
	if ([self tableView:table numberOfRowsInSection:section] < total) {
		UIButton *more = [UIButton buttonWithType:UIButtonTypeSystem];
		[more setTitle:@"모두 보기" forState:UIControlStateNormal];
		more.titleLabel.font = [UIFont systemFontOfSize:15];
		more.frame = CGRectMake(header.bounds.size.width - 96, 0, 88, 32);
		more.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
		more.tag = section;
		[more addTarget:self action:@selector(expand:) forControlEvents:UIControlEventTouchUpInside];
		[header addSubview:more];
	}
	return header;
}

- (void)expand:(UIButton *)button {
	[self.expanded addIndex:button.tag];
	[_table reloadData];
}

- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
	MCMSearchCell *cell = [table dequeueReusableCellWithIdentifier:@"cell" forIndexPath:path];
	NSArray<MCMWord *> *words = self.results.words;
	NSString *title, *body = nil;
	BOOL junk = NO;
	double date;
	if (path.section != SectionMessages) {
		MCMParty *p = path.section == SectionCalls ? self.results.calls[path.row] : self.results.chats[path.row];
		title = p.title;
		body = p.detail;
		junk = p.junk;
		date = p.lastDate;
	} else {
		MCMIndex *x = self.results.index;
		MCMRow row = [self rowAt:path.row];
		MCMParty *chat = x.chats[row.chat];
		NSString *sender = row.person >= 0 ? x.people[row.person].title : chat.title;
		title = row.fromMe ? [@"나 → " stringByAppendingString:chat.title]
		                   : chat.group ? [NSString stringWithFormat:@"%@ · %@", sender, chat.title] : sender;
		junk = chat.junk;
		date = row.date;
		NSString *text = [[NSString alloc] initWithBytes:(const char *)x.raw.text.bytes + row.raw length:row.rawLength encoding:NSUTF8StringEncoding];
		body = snippet(text.length ? text : row.attachment ? @"첨부 파일" : @"내용 없음", words);
	}
	cell.title.attributedText = highlighted(title, words, [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold], UIColor.labelColor);
	cell.body.attributedText = body ? highlighted(body, words, [UIFont systemFontOfSize:15], UIColor.secondaryLabelColor) : nil;
	cell.when.text = junk ? [@"스팸 · " stringByAppendingString:whenText(date)] : whenText(date);
	cell.accessoryType = path.section == SectionCalls ? UITableViewCellAccessoryDetailButton : UITableViewCellAccessoryNone;
	[cell setNeedsLayout];
	return cell;
}

- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
	[table deselectRowAtIndexPath:path animated:YES];
	if (path.section == SectionCalls) {
		if (self.openCall) self.openCall(self.results.calls[path.row].object);
	} else if (path.section == SectionChats) {
		MCMParty *chat = self.results.chats[path.row];
		if (self.openMessage) self.openMessage(chat.guid, chat.lastRow);
	} else {
		MCMRow row = [self rowAt:path.row];
		if (self.openMessage) self.openMessage(self.results.index.chats[row.chat].guid, row.rowid);
	}
}

- (void)tableView:(UITableView *)table accessoryButtonTappedForRowWithIndexPath:(NSIndexPath *)path {
	if (path.section == SectionCalls && self.showCall) self.showCall(self.results.calls[path.row].object);
}

@end
