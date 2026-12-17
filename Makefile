PROFILE ?= release

.PHONY: build package notarize \
        build-direct build-store build-host \
        package-direct package-host \
        notarize-direct notarize-host \
        archive-store test audit-store

# Backward-compatible defaults target Direct distribution
build: build-direct
package: package-direct
notarize: notarize-direct

build-direct:
	./scripts/build-app.sh "$(PROFILE)"

package-direct:
	./scripts/build-app.sh "$(PROFILE)" --dmg

notarize-direct:
	./scripts/build-app.sh "$(PROFILE)" --notarize

build-store:
	./scripts/build-store.sh "$(PROFILE)"

archive-store:
	./scripts/build-store.sh "$(PROFILE)" --archive

build-host:
	./scripts/build-host.sh "$(PROFILE)"

package-host:
	./scripts/build-host.sh "$(PROFILE)" --dmg

notarize-host:
	./scripts/build-host.sh "$(PROFILE)" --notarize

test:
	swift test --package-path Packages/SwiftDeskKit
	swift test --package-path app

audit-store:
	./scripts/audit-store.sh build/store/ScreenSwoop.app
