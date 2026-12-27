# The 6net client in a container: a userspace node beside an application, or
# inside an agent's container.
#
# Build from the repository root (or `make image` in client/). The context is
# the root, not client/, because the licence the image carries is there:
#
#   docker build -f client/Dockerfile .
#
# Runtime contract
#
#   User         nobody (uid 65534, gid 65534). A userspace node needs no
#                privilege, no TUN device and no capabilities.
#   State        /var/lib/6net, set as SIXNET_STATE_DIR. It holds the node's
#                identity, which is the only copy there is. Mount a NAMED
#                volume here, e.g. `-v 6net-data:/var/lib/6net`: Docker seeds a
#                new named volume with the image directory's ownership, so it
#                arrives writable by uid 65534. A bind mount must be chowned to
#                65534 and closed to group and others by hand. No VOLUME is
#                declared, because an anonymous volume would quietly lose the
#                identity when the container is re-created.
#   Entrypoint   release/entrypoint.sh. The first start joins from
#                SIXNET_ORIGIN and an enrollment (SIXNET_ENROLLMENT,
#                SIXNET_ENROLLMENT_FILE or stdin); later starts serve the stored
#                identity. Any arguments run `6net` with them instead.
#   Exit codes   The client's own (client/README.md). 2 and 3 are fatal and
#                must not be restarted into; 75 is retryable. Use a bounded
#                `on-failure` restart policy.
#   Licences     /usr/share/doc/6net/LICENSE is 6net's, and
#                THIRD-PARTY-NOTICES.txt beside it has those of everything
#                compiled into the binary, genscale's first.

# The Go version is client/go.mod's.
ARG GO_VERSION=1.26.4
ARG DEBIAN_VERSION=trixie-slim

FROM --platform=$BUILDPLATFORM golang:${GO_VERSION}-trixie AS builder

ARG TARGETOS=linux
ARG TARGETARCH
# Release string stamped into the binary; "dev" is reserved for local
# development endpoints and must not be used for an image.
ARG VERSION=unreleased
ARG COMMIT=

WORKDIR /src/client

COPY client/go.mod client/go.sum ./
RUN go mod download

COPY client/ ./

# The release build itself, so the image carries the binary a release ships,
# and the notices written beside it.
RUN make release-binary GOOS=$TARGETOS GOARCH=$TARGETARCH OUT=/out/6net VERSION=$VERSION COMMIT=$COMMIT

FROM debian:${DEBIAN_VERSION}

RUN apt-get update \
  && apt-get install -y --no-install-recommends ca-certificates \
  && rm -rf /var/lib/apt/lists/*

# Created here, owned by nobody, so a named volume mounted on it is seeded
# writable for the user the node runs as.
RUN mkdir -p /var/lib/6net \
  && chown 65534:65534 /var/lib/6net \
  && chmod 0700 /var/lib/6net

COPY --from=builder /out/6net /usr/local/bin/6net
# The image owns that binary: `6net update` inside a container replaces
# nothing and says to pull a newer image.
RUN mkdir -p /usr/lib/6net && echo 'image /usr/local/bin/6net' > /usr/lib/6net/installed-by
COPY --chmod=0755 client/release/entrypoint.sh /usr/local/bin/6net-entrypoint
COPY LICENSE /usr/share/doc/6net/LICENSE
COPY --from=builder /out/THIRD-PARTY-NOTICES.txt /usr/share/doc/6net/THIRD-PARTY-NOTICES.txt

# Fails the build, not the deploy, if the binary cannot run here.
RUN /usr/local/bin/6net version

ENV SIXNET_STATE_DIR=/var/lib/6net

USER 65534:65534
WORKDIR /var/lib/6net

ENTRYPOINT ["/usr/local/bin/6net-entrypoint"]
