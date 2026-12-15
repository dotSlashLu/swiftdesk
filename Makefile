PROFILE ?= release

.PHONY: build package notarize

build:
	./scripts/build-app.sh "$(PROFILE)"

package:
	./scripts/build-app.sh "$(PROFILE)" --dmg

notarize:
	./scripts/build-app.sh "$(PROFILE)" --notarize
