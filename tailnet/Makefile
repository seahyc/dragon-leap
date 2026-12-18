.PHONY: build test integration
build:
	CGO_ENABLED=0 go build -o build/dragonplane ./cmd/dragonplane
	CGO_ENABLED=0 go build -o build/dragond ./cmd/dragond
test:
	go vet ./... && go test -count=1 ./...
	python3 ../tests/test_tailnet.py && python3 ../tests/test_engine.py
integration: # needs docker; runs only inside containers, never touches this host's network
	../tests/tailnet/run.sh
