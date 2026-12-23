TARGET := iphone:clang:16.5:16.0
INSTALL_TARGET_PROCESSES = MobilePhone MobileSMS

include $(THEOS)/makefiles/common.mk

# 전화 앱과 메시지 앱에 주입되는 트윅
TWEAK_NAME = IIIAN_MCM
IIIAN_MCM_ARCHS = arm64e
IIIAN_MCM_FILES = Tweak/Tweak.m Tweak/MCMLabelGuard.m Tweak/PhoneSearch.m Tweak/MessagesSearch.m Tweak/MessagesDates.m Tweak/MCMSearchIndex.m Tweak/MCMSearchView.m Shared/MCMRawIndex.m
IIIAN_MCM_FRAMEWORKS = UIKit Foundation Contacts
IIIAN_MCM_LIBRARIES = sqlite3
IIIAN_MCM_CFLAGS = -fobjc-arc -IShared

# sms.db를 읽기 전용으로 읽어 전화 앱에만 넘기는 데몬
TOOL_NAME = iiian-mcm-reader
iiian-mcm-reader_ARCHS = arm64
iiian-mcm-reader_FILES = Reader/main.m Shared/MCMRawIndex.m
iiian-mcm-reader_FRAMEWORKS = Foundation
iiian-mcm-reader_LIBRARIES = sqlite3
iiian-mcm-reader_CFLAGS = -fobjc-arc -IShared
iiian-mcm-reader_CODESIGN_FLAGS = -SReader/entitlements.plist
iiian-mcm-reader_INSTALL_PATH = /usr/libexec

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/tool.mk

# 설치 스크립트는 실행 가능해야 하고, launchd는 누구나 쓸 수 있는 plist를 거부한다
before-stage::
	@chmod 0755 layout/DEBIAN/postinst layout/DEBIAN/prerm layout/DEBIAN/postrm

after-stage::
	@chmod 0644 "$(THEOS_STAGING_DIR)/Library/LaunchDaemons/com.iiian.mcm.reader.plist"
