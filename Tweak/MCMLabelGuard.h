// 라벨에 누가 언제 무엇을 쓰든 filter를 거쳐서 보이게 한다.
//
// 최근 통화의 셀은 전화 앱, NiceCaller, ExactTimePhone, TRCallHistory가 번갈아 글자를 쓴다. 쓰는 순서와 횟수는
// 트윅의 버전과 설정에 따라 달라지므로, 나중에 한 번 고치는 방식으로는 덮어쓰이는 경우가 남는다.
// 결과가 늘 같으므로 트윅끼리 서로 고쳐 쓰며 배치를 되풀이하는 일도 생기지 않는다.
// 마지막에는 원래 setText:를 부르기 때문에 Ersatz처럼 모든 라벨에 적용되는 치환은 그대로 적용된다.
#pragma once
#import <UIKit/UIKit.h>

typedef NSString * (^MCMLabelFilter)(NSString *incoming);

// filter가 nil이면 잠금을 풀고, 잠겨 있던 동안 다른 쪽이 마지막에 쓴 글자를 보여준다. 메인 스레드 전용.
void MCMGuardLabel(UILabel *label, MCMLabelFilter filter);
