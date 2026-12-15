.PHONY: build release bundle install clean test smoke-ui

build:
	swift build

release:
	swift build -c release

test:
	swift test

smoke-ui:
	bash Scripts/smoke-test-ui.sh

bundle:
	bash Scripts/bundle.sh

install: bundle
	bash Scripts/install.sh

clean:
	swift package clean
	rm -rf Zcreen.app

run: build
	.build/debug/Zcreen
