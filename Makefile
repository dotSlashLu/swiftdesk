PROFILE ?= release

.PHONY: build package

build:
	./scripts/build-app.sh "$(PROFILE)"

package:
	./scripts/build-app.sh "$(PROFILE)" --dmg
