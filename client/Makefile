TAGS := ts_omit_peerapiserver,ts_omit_advertiseexitnode,ts_omit_taildrop,ts_omit_webclient

# A release is stamped with its version (0.3.4, no leading v) and the commit it
# was built from. An unstamped build says "unreleased".
VERSION ?= unreleased
COMMIT ?=
DIST ?= dist
PLATFORMS := darwin/amd64 darwin/arm64 linux/amd64 linux/arm64

VERSION_PKG := github.com/sho/6net/client/internal/version
RELEASE_LDFLAGS := -s -w -X $(VERSION_PKG).Connector=$(VERSION) -X $(VERSION_PKG).Commit=$(COMMIT)
# go.mod's Go version, exactly: a newer local toolchain would build different bytes.
RELEASE_GO := go$(shell sed -n 's/^go //p' go.mod)

.PHONY: build gateway gateway-image signer test release release-binary release-binaries release-packages image
build:
	CGO_ENABLED=0 go build -tags $(TAGS) ./cmd/6net

gateway:
	CGO_ENABLED=0 go build -tags $(TAGS) ./cmd/6net-gateway

# Its context is the repository root, where the licence is.
gateway-image:
	docker build --platform linux/amd64 -f Dockerfile.gateway -t 6net-gateway ..

# The program that signs a release's manifest.json, at OUT. It is handed the
# release key, and it links the engine, so it has the restricted profile too.
signer:
	CGO_ENABLED=0 go build -tags $(TAGS) -o $(OUT) ./release/sign

test:
	go test ./...
	CGO_ENABLED=0 go test -tags $(TAGS) ./...

# One release binary, for GOOS/GOARCH, at OUT. The same source, VERSION and
# COMMIT give the same bytes on any machine: the restricted profile, no local
# paths, no VCS stamp, and go.mod's toolchain. Beside it goes
# THIRD-PARTY-NOTICES.txt, the licences of what that binary compiled in.
release-binary:
	CGO_ENABLED=0 GOTOOLCHAIN=$(RELEASE_GO) GOFLAGS=-mod=readonly go build \
		-trimpath -buildvcs=false -tags $(TAGS) -ldflags "$(RELEASE_LDFLAGS)" \
		-o $(OUT) ./cmd/6net
	GOTOOLCHAIN=$(RELEASE_GO) GOFLAGS=-mod=readonly GOOS= GOARCH= \
		release/notices.sh $(OUT) $(dir $(OUT))THIRD-PARTY-NOTICES.txt

# $(DIST)/bin/<os>_<arch>/6net, and its notices, for every platform a release ships.
release-binaries:
	@set -e; for p in $(PLATFORMS); do \
		$(MAKE) --no-print-directory release-binary GOOS=$${p%/*} GOARCH=$${p#*/} OUT=$(DIST)/bin/$${p%/*}_$${p#*/}/6net; \
	done

# Tarballs, .deb and .rpm, the Homebrew formula, the update manifest and
# SHA256SUMS, from the binaries in $(DIST)/bin. Needs nfpm and GNU tar.
release-packages:
	VERSION=$(VERSION) DIST=$(DIST) release/package.sh

release: release-binaries release-packages

# The client image for this machine's architecture, not pushed anywhere. Its
# context is the repository root, where the licence is.
image:
	docker build -f Dockerfile --build-arg GO_VERSION=$(RELEASE_GO:go%=%) \
		--build-arg VERSION=$(VERSION) --build-arg COMMIT=$(COMMIT) -t 6net ..
