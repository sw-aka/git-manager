.PHONY: build gen run clean

# The development repository adds tests and maintenance targets here.
PROJECT_SPEC := project.yml
-include Makefile.dev

SWIFT_SANDBOX_FLAGS :=
ifneq ($(origin NONO_CAP_FILE),undefined)
SWIFT_SANDBOX_FLAGS := OTHER_SWIFT_FLAGS='$$(inherited) -Xfrontend -disable-sandbox'
endif

build: gen
	xcodebuild -project GitManager.xcodeproj -scheme GitManager -configuration Release -derivedDataPath build/DerivedData $(SWIFT_SANDBOX_FLAGS) build
	rm -rf build/GitManager.app
	ditto build/DerivedData/Build/Products/Release/GitManager.app build/GitManager.app

gen:
	scripts/bootstrap.sh
	vendor/XcodeGen/xcodegen/bin/xcodegen generate --quiet --spec $(PROJECT_SPEC) --project .

run:
	open build/GitManager.app

clean:
	rm -rf build GitManager.xcodeproj
