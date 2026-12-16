TAGS := ts_omit_peerapiserver,ts_omit_advertiseexitnode,ts_omit_taildrop

.PHONY: build test
build:
	CGO_ENABLED=0 go build -tags $(TAGS) ./cmd/6net

test:
	go test ./...
	CGO_ENABLED=0 go test -tags $(TAGS) ./...
