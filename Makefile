.PHONY: build gen run clean

PROJECT_SPEC := project.yml

build: gen
	xcodebuild -project GitManager.xcodeproj -scheme GitManager -configuration Release -derivedDataPath build/DerivedData build
	rm -rf build/GitManager.app
	ditto build/DerivedData/Build/Products/Release/GitManager.app build/GitManager.app

gen:
	scripts/bootstrap.sh
	vendor/XcodeGen/xcodegen/bin/xcodegen generate --quiet --spec $(PROJECT_SPEC) --project .

run:
	open build/GitManager.app

clean:
	rm -rf build GitManager.xcodeproj
