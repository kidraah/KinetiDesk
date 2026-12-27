# KinetiDesk build / bundle / sign
#
#   make app     Build release binaries and assemble build/KinetiDesk.app (kdesk embedded)
#   make cli     Build just the kdesk CLI
#   make install Build and install /Applications/KinetiDesk.app (the copy macOS grants permissions to)
#   make run     Build, install and launch the installed app
#   make test    Run the swift-testing suite
#   make demo    Launch a fictional, sandboxed demo instance (safe next to your real copy)
#   make media   Regenerate README screenshots + restore GIF from the demo (needs ffmpeg, gifski)
#   make clean   Remove build products
#
#   make signing-identity   Create the local self-signed "KinetiDesk Dev" identity (done by `make app`)
#
# Signing is inside-out WITHOUT --deep: kdesk is signed first, then the bundle.
#
# Why a self-signed identity: an ad-hoc signature's designated requirement is the binary's cdhash,
# so macOS's Accessibility grant silently stops matching after every rebuild. A certificate-based
# signature's requirement is "identifier + certificate leaf", which stays stable across builds.
# The identity lives in its own keychain (never added to the search list, login keychain untouched);
# the certificate needs no trust settings. Its password is NOT a secret — it only guards a throwaway
# local dev key. Override with SIGN_IDENTITY=- (ad-hoc) or any identity from your login keychain.

CONFIG        ?= release
SIGN_KEYCHAIN ?= $(HOME)/Library/Keychains/kinetidesk-dev.keychain-db
SIGN_KC_PASS  := kinetidesk-dev
SIGN_IDENTITY ?= KinetiDesk Dev
USE_DEV_KC    := $(filter KinetiDesk Dev,$(SIGN_IDENTITY))
KC_FLAG       = $(if $(USE_DEV_KC),--keychain "$(SIGN_KEYCHAIN)",)
APP           := build/KinetiDesk.app
BIN_DIR       = $(shell swift build -c $(CONFIG) --show-bin-path)

.PHONY: all app cli run test clean install install-cli signing-identity demo media

all: app

cli:
	swift build -c $(CONFIG) --product kdesk

app: $(if $(USE_DEV_KC),signing-identity,)
	swift build -c $(CONFIG) --product KinetiDesk
	swift build -c $(CONFIG) --product kdesk
	rm -rf "$(APP)"
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources"
	cp Info.plist "$(APP)/Contents/Info.plist"
	printf 'APPL????' > "$(APP)/Contents/PkgInfo"
	cp "$(BIN_DIR)/KinetiDesk" "$(APP)/Contents/MacOS/KinetiDesk"
	cp "$(BIN_DIR)/kdesk" "$(APP)/Contents/MacOS/kdesk"
	@# Inside-out signing: nested executable first, then the bundle (no --deep).
	codesign --force --sign "$(SIGN_IDENTITY)" $(KC_FLAG) --identifier dev.kinetidesk.kdesk "$(APP)/Contents/MacOS/kdesk"
	codesign --force --sign "$(SIGN_IDENTITY)" $(KC_FLAG) --identifier dev.kinetidesk.KinetiDesk "$(APP)"
	codesign --verify --strict --verbose=1 "$(APP)"
	@echo "Built $(APP)"

# Idempotent: creates the keychain + identity once, then just unlocks it for codesign.
signing-identity:
	@if [ ! -f "$(SIGN_KEYCHAIN)" ]; then \
	  echo "Creating local signing identity \"KinetiDesk Dev\" in $(SIGN_KEYCHAIN)"; \
	  tmp=$$(mktemp -d) && trap 'rm -rf "$$tmp"' EXIT && \
	  printf '[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=KinetiDesk Dev\n[ext]\nbasicConstraints=critical,CA:false\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\n' > "$$tmp/cert.cnf" && \
	  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$$tmp/cert.cnf" -keyout "$$tmp/key.pem" -out "$$tmp/cert.pem" 2>/dev/null && \
	  { openssl pkcs12 -export -legacy -inkey "$$tmp/key.pem" -in "$$tmp/cert.pem" -name "KinetiDesk Dev" -out "$$tmp/id.p12" -passout pass:$(SIGN_KC_PASS) 2>/dev/null || \
	    openssl pkcs12 -export -inkey "$$tmp/key.pem" -in "$$tmp/cert.pem" -name "KinetiDesk Dev" -out "$$tmp/id.p12" -passout pass:$(SIGN_KC_PASS); } && \
	  security create-keychain -p $(SIGN_KC_PASS) "$(SIGN_KEYCHAIN)" && \
	  security set-keychain-settings "$(SIGN_KEYCHAIN)" && \
	  security unlock-keychain -p $(SIGN_KC_PASS) "$(SIGN_KEYCHAIN)" && \
	  security import "$$tmp/id.p12" -k "$(SIGN_KEYCHAIN)" -P $(SIGN_KC_PASS) -T /usr/bin/codesign >/dev/null && \
	  security set-key-partition-list -S apple-tool:,apple: -s -k $(SIGN_KC_PASS) "$(SIGN_KEYCHAIN)" >/dev/null; \
	fi
	@security unlock-keychain -p $(SIGN_KC_PASS) "$(SIGN_KEYCHAIN)"

# Accessibility grants are keyed to bundle ID + signature; keeping ONE installed copy at a fixed path
# (updated in place) means a single grant survives every rebuild.
INSTALL_DIR ?= /Applications
INSTALLED   := $(INSTALL_DIR)/KinetiDesk.app

install: app
	-@pkill -x KinetiDesk; while pgrep -x KinetiDesk >/dev/null; do sleep 0.2; done
	rm -rf "$(INSTALLED)"
	ditto "$(APP)" "$(INSTALLED)"
	codesign --verify --strict "$(INSTALLED)"
	@echo "Installed $(INSTALLED)"

run: install
	open "$(INSTALLED)"

# swift-testing with Command Line Tools: pass the framework path on the command line so SwiftPM's
# generated test runner sees Testing.framework too (per-target manifest flags make tests silently not run).
CLT_FW  := /Library/Developer/CommandLineTools/Library/Developer/Frameworks
CLT_LIB := /Library/Developer/CommandLineTools/Library/Developer/usr/lib
TEST_FLAGS := $(if $(wildcard $(CLT_FW)/Testing.framework),-Xswiftc -F$(CLT_FW) -Xlinker -F$(CLT_FW) -Xlinker -rpath -Xlinker $(CLT_FW) -Xlinker -rpath -Xlinker $(CLT_LIB),)

test:
	@mkdir -p .build
	swift test $(TEST_FLAGS) 2>&1 | tee .build/test.log | grep -vE '^(◇|↳)' 
	@grep -q "Test run with .* tests .* passed" .build/test.log || (echo "TESTS FAILED OR DID NOT RUN"; exit 1)

demo: app
	open -n "$(APP)" --args --demo

media: app
	Scripts/make-media.sh

install-cli: install
	mkdir -p "$(HOME)/.local/bin"
	ln -sf "$(INSTALLED)/Contents/MacOS/kdesk" "$(HOME)/.local/bin/kdesk"
	@echo "Linked ~/.local/bin/kdesk"

clean:
	rm -rf build .build .build-*
