TAGS := ts_omit_peerapiserver,ts_omit_advertiseexitnode,ts_omit_taildrop

.PHONY: build gateway gateway-image test
build:
	CGO_ENABLED=0 go build -tags $(TAGS) ./cmd/6net

gateway:
	CGO_ENABLED=0 go build -tags $(TAGS) ./cmd/6net-gateway

gateway-image:
	docker build --platform linux/amd64 -f Dockerfile.gateway -t 6net-gateway .

test:
	go test ./...
	CGO_ENABLED=0 go test -tags $(TAGS) ./...
