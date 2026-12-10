BINARY_NAME = dimwake
APP_NAME = Dimwake.app
APP_DIR = $(APP_NAME)/Contents/MacOS
INSTALL_PATH = /Applications

.PHONY: build run release app install update uninstall clean

build:
	swift build

run:
	swift run $(BINARY_NAME)

release:
	swift build -c release

app: release
	rm -rf $(APP_NAME)
	mkdir -p $(APP_DIR)
	cp .build/release/$(BINARY_NAME) $(APP_DIR)/$(BINARY_NAME)
	/usr/libexec/PlistBuddy -c "Add :CFBundleExecutable string $(BINARY_NAME)" $(APP_NAME)/Contents/Info.plist 2>/dev/null || true
	/usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string com.dimwake.app" $(APP_NAME)/Contents/Info.plist 2>/dev/null || true
	/usr/libexec/PlistBuddy -c "Add :CFBundleName string Dimwake" $(APP_NAME)/Contents/Info.plist 2>/dev/null || true
	/usr/libexec/PlistBuddy -c "Add :LSUIElement bool true" $(APP_NAME)/Contents/Info.plist 2>/dev/null || true

install: app
	@was_running=false; \
	if pgrep -x $(BINARY_NAME) > /dev/null 2>&1; then \
		was_running=true; \
		killall $(BINARY_NAME); \
		sleep 1; \
	fi; \
	rm -rf $(INSTALL_PATH)/$(APP_NAME); \
	cp -r $(APP_NAME) $(INSTALL_PATH)/$(APP_NAME); \
	tccutil reset Accessibility com.dimwake.app 2>/dev/null || true; \
	if $$was_running; then \
		open $(INSTALL_PATH)/$(APP_NAME); \
	fi
	@echo "installed to $(INSTALL_PATH)/$(APP_NAME)"

uninstall:
	-osascript -e 'quit app "Dimwake"' 2>/dev/null
	sudo /usr/bin/pmset disablesleep 0
	rm -rf $(INSTALL_PATH)/$(APP_NAME)
	sudo rm -f /etc/sudoers.d/dimwake
	-tccutil reset Accessibility com.dimwake.app
	-defaults delete com.dimwake.app 2>/dev/null
	@echo "removed $(INSTALL_PATH)/$(APP_NAME)"

clean:
	swift package clean
	rm -rf .build $(APP_NAME)
